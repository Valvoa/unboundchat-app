// SPDX-License-Identifier: MIT
import { DurableObject } from "cloudflare:workers";
import { cloudLog, cloudPlanEnforcement, cloudQuotaCheck } from "./grants/cloud-plan";
import { OperationControl, isOperationQuarantine, type OperationIdentity, sameOperationIdentity, validOperationIdentity, OperationUnavailableError, type OperationChangeInput, type OperationChangeResult, type OperationInspection, type OperationPermit } from "./operation-control";
import {
  type AccountHealthEvidenceV1,
  boundedHealthEnvelope,
  isSaneHealthInteger,
  type OperationHealthEnvelope,
} from "./operation-health";
import { isUuid } from "./auth";
import {
  APP_RATE_WINDOW_MS,
  APP_READ_RATE_LIMIT,
  APP_WRITE_RATE_LIMIT,
  ENROLLMENT_RATE_LIMIT,
  ENROLLMENT_RATE_WINDOW_MS,
  MAX_ENROLLMENT_TTL_SECONDS,
  MAX_GATEWAYS_PER_ACCOUNT,
  MAX_PENDING_ENROLLMENTS,
} from "./limits";
import type { GatewayAccess } from "./types";
import { isGatewayId } from "./protocol";
import {
  validMediaIdentityInput,
  type MediaIdentityInput,
  type AccountMediaIdentity,
  validMediaAbsenceAuthority,
  validMediaInventoryQualification,
  type MediaInventoryQualification,
} from "./media-inventory-qualification";
import {
  runTerminalPurgeRound,
  runBoundedCleanupRpc,
  TERMINAL_CHILD_RPC_BUDGET_MS,
  TERMINAL_INVENTORY_VERSION,
  TERMINAL_MAX_AUTOMATIC_ROUNDS,
  terminalRetryDelayMs,
  type OrdinaryTokenCleanup,
  type TerminalGatewayProof,
  type TerminalDirectoryProof,
  type TerminalAccountChildSnapshot,
  type TerminalGatewayWork,
  type TerminalMediaExpectation,
  type TerminalPurgeLookup,
  type TerminalPurgeStatus,
  type TerminalPurgeStore,
  type TerminalPreparedGatewayProof,
  type TerminalTokenProof,
  type TerminalTokenWork,
  type TerminalWorkSnapshot,
} from "./terminal-account-purge";

type AccountState = "ACTIVE" | "DELETING";
type ReservationState =
  | "PENDING"
  | "ACTIVATING"
  | "ACTIVE_GATEWAY"
  | "CANCELLED"
  | "EXPIRED";

interface AccountMetaRow extends Record<string, SqlStorageValue> {
  account_id: string;
  generation: string;
  state: AccountState;
  created_at: number;
}

interface ReservationRow extends Record<string, SqlStorageValue> {
  reservation_id: string;
  token_do_id: string;
  token_generation: string;
  state: ReservationState;
  expires_at: number;
  activation_id: string | null;
  gateway_id: string | null;
  gateway_generation: string | null;
  prepared_activation_id: string | null;
  prepared_gateway_id: string | null;
  prepared_gateway_generation: string | null;
  token_terminal: number;
  gateway_terminal: number;
  terminal_token_verified: number;
  terminal_gateway_verified: number;
  terminal_token_proof_json: string | null;
  terminal_directory_proof_json: string | null;
  terminal_gateway_proof_json: string | null;
  media_proof_required: number;
  media_admission_epoch: string | null;
  media_qualification_id: string | null;
  cleanup_attempts: number;
  cleanup_next_at: number | null;
  created_at: number;
}

interface TerminalOperationRow extends Record<string, SqlStorageValue> {
  account_id: string;
  operation_id: string;
  account_generation: string | null;
  state: "PURGING" | "COMPLETED";
  inventory_version: number;
  expected_token_count: number;
  expected_gateway_count: number;
  started_at: number;
  verified_at: number | null;
  automatic_attempts: number;
  next_retry_at: number | null;
  pending_reason:
    | "cleanup_pending"
    | "cleanup_retry"
    | "inventory_unqualified"
    | "automatic_retries_exhausted";
  inventory_baseline_id: string | null;
  proof_unqualified: number;
  child_snapshots_json: string | null;
}

interface InventoryQualificationRow extends Record<string, SqlStorageValue> {
  state: "UNKNOWN" | "COMPLETE";
  baseline_id: string | null;
}

export interface ReservationFence {
  accountId: string;
  accountGeneration: string;
  reservationId: string;
  tokenDoId: string;
  tokenGeneration: string;
}

type AccountIssuanceLifecycle =
  | { state: "ABSENT" }
  | {
      state: "ACTIVE" | "DELETING" | "DELETED";
      accountGeneration: string;
    };

export interface ActivationFence extends ReservationFence {
  activationId: string;
  gatewayId: string;
  gatewayGeneration: string;
}

/** Verdict of a read-only media pre-flight: `clear` means nothing media-related
 * would refuse an ordinary purge, `media_proof_required` means it is certain to
 * refuse, `mismatch` means the identity does not match and the caller must fall
 * through to the unchanged path. */
export type OrdinaryMediaVerdict =
  | "clear"
  | "media_proof_required"
  | "mismatch";

/** Input of the single-gateway proof-carrying revoke. The operation id is not
 * carried separately: it is `fence.activationId`, and both proofs must agree. */
interface OrdinaryGatewayRevoke {
  fence: ActivationFence;
  directoryProof: TerminalDirectoryProof;
  gatewayProof: TerminalGatewayProof;
}

export type OrdinaryGatewayRevokeResult =
  | "RECORDED"
  | "ALREADY_GONE"
  | "TERMINAL_FENCED"
  | "MISMATCH";

/** Rolls the recording transaction back on a refused path. `transactionSync`
 * only rolls back on a throw, and a half-applied verification claim would make
 * a later account-wide purge skip the gateway while refusing its proof. */
class OrdinaryRevokeMismatch extends Error {}

type ReservationResult =
  | (ReservationFence & { ok: true; expiresAt: number })
  | {
      ok: false;
      code:
        | "account_deleting"
        | "gateway_quota_exceeded"
        | "cloud_binding_quota_exceeded"
        | "pending_enrollment_quota_exceeded"
        | "rate_limited"
        | "account_lifecycle_changed";
      retryAfter?: number;
    };

interface AccountRateResult {
  allowed: boolean;
  retryAfter: number;
  deleting: boolean;
  terminal: boolean;
}

type OrdinaryTokenProofResult =
  | "RECORDED"
  | "ALREADY_GONE"
  | "TERMINAL_FENCED"
  | "MISMATCH";

interface AccountDeletionWork {
  exists: boolean;
  state: "ABSENT" | "DELETING" | "DELETED" | "PRECONDITION_FAILED";
  accountGeneration?: string;
  tokens: ReservationFence[];
  gateways: ActivationFence[];
}

/** One gateway object's own authenticated answer about its bounded coverage.
 * `covered` is only ever set from that object's drain readback; the account
 * never infers it from local rows, absence, or elapsed time. */
interface ScopedGatewayEvidence {
  readonly identity: OperationIdentity;
  readonly covered: boolean;
}

export class RelayAccount extends DurableObject<Env> {
  private mediaQualificationBarrier: {
    stage: "identity" | "recorded";
    entered: Promise<void>; held: Promise<void>;
    enter: () => void; release: () => void;
  } | null = null;
  private reservationBarrier: { entered:Promise<void>;held:Promise<void>;enter:()=>void;release:()=>void } | null = null;
  private readonly operation: OperationControl;
  private erased = false;
  private deletedGeneration: string | null = null;
  private schemaReady = false;
  /** Tables this instance has seen exist. Production never drops an account
   * table outside `applySchema`, which clears this set; a miss is re-checked,
   * so a table created later is still found. Saves a sqlite_master scan per
   * existence check on every route. */
  private readonly knownTables = new Set<string>();
  private activeTerminalRound: {
    operationId: string;
    response: Promise<TerminalPurgeStatus>;
  } | null = null;
  private terminalCheckpointFailure: "token" | "gateway" | null = null;
  private terminalFinishFailure = false;
  private terminalScheduleFailure = false;
  private activeExpiredCleanups = new Set<string>();

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    this.operation = new OperationControl(ctx.storage, env, () => this.operationIdentity(), undefined, () => this.operationCoverageComplete());
    ctx.blockConcurrencyWhile(async () => {
      if (isOperationQuarantine(env)) return;
      const sql = ctx.storage.sql;
      const hasStoredAccount = tableExists(sql, "_sql_schema_migrations") ||
        tableExists(sql, "account_meta") ||
        tableExists(sql, "account_tombstones") ||
        tableExists(sql, "reservations") ||
        tableExists(sql, "terminal_account_deletions") ||
        tableExists(sql, "inventory_qualification");
      if (!hasStoredAccount) return;
      this.migrate();
      const tombstone = sql
        .exec<{ generation: string }>(
          "SELECT generation FROM account_tombstones WHERE singleton = 1",
        )
        .toArray()[0];
      if (tombstone !== undefined && isUuid(tombstone.generation)) {
        this.erased = true;
        this.deletedGeneration = tombstone.generation;
      }
    });
  }


  /** Private bounded identity read. Never admits, migrates or repairs storage. */
  inspectOperationIdentity(accountId: string) {
    let schemaVersion: number | null = null;
    const result = (
      state: "KNOWN" | "ABSENT" | "UNKNOWN",
      identity: OperationIdentity | null = null,
    ) => ({
      version: 1 as const,
      objectKind: "account" as const,
      state,
      identity,
      schemaVersion,
      schemaStatus: schemaVersion === 5
        ? "SUPPORTED"
        : state === "ABSENT"
        ? "ABSENT"
        : "UNSUPPORTED",
      inventoryQualified: false as const,
    });
    try {
      if (
        !isUuid(accountId) ||
        this.env.RELAY_ACCOUNT.idFromName(accountId).toString() !==
          this.ctx.id.toString()
      ) return result("UNKNOWN");
      const sql = this.ctx.storage.sql;
      const tables = sql.exec<{ name: string }>(
        "SELECT name FROM sqlite_master WHERE type='table' AND name NOT GLOB 'sqlite_*' AND name NOT IN ('_cf_KV','_cf_METADATA') ORDER BY name LIMIT 9",
      ).toArray();
      const kv = [...this.ctx.storage.kv.list({ limit: 257 })];
      if (tables.length === 0 && kv.length === 0) {
        return result(tableExists(sql, "_cf_METADATA") ? "UNKNOWN" : "ABSENT");
      }
      const columns: Record<string, string> = {
        _sql_schema_migrations: "version applied_at",
        account_meta: "singleton account_id generation state created_at",
        account_tombstones: "singleton generation deleted_at",
        reservations:
          "reservation_id token_do_id token_generation state expires_at activation_id gateway_id gateway_generation prepared_activation_id prepared_gateway_id prepared_gateway_generation token_terminal gateway_terminal terminal_token_verified terminal_gateway_verified terminal_token_proof_json terminal_directory_proof_json terminal_gateway_proof_json media_proof_required media_admission_epoch media_qualification_id cleanup_attempts cleanup_next_at created_at",
        rate_windows: "scope window_start request_count",
        inventory_qualification: "singleton state baseline_id initialized_at",
        terminal_account_deletions:
          "singleton account_id operation_id account_generation state inventory_version expected_token_count expected_gateway_count started_at verified_at automatic_attempts next_retry_at pending_reason inventory_baseline_id proof_unqualified child_snapshots_json",
      };
      if (
        tables.length !== Object.keys(columns).length || tables.some((t) =>
          columns[t.name] === undefined
        ) || kv.length > 256
      ) return result("UNKNOWN");
      for (const [table, required] of Object.entries(columns)) {
        const saved = sql.exec<{ name: string }>(`PRAGMA table_info(${table})`)
          .toArray();
        if (
          saved.length !== required.split(" ").length ||
          required.split(" ").some((name) =>
            !saved.some((c) => c.name === name)
          )
        ) return result("UNKNOWN");
      }
      const version =
        sql.exec<{ version: number }>(
          "SELECT MAX(version) AS version FROM _sql_schema_migrations",
        ).one().version;
      schemaVersion = Number.isSafeInteger(version) && version >= 0
        ? version
        : null;
      if (schemaVersion !== 5) return result("UNKNOWN");
      let identity: Extract<OperationIdentity, { kind: "account" }> | null =
        null;
      const agree = (value: unknown) => {
        if (
          !validOperationIdentity(value) || value.kind === "provider" || value.accountId !== accountId ||
          (identity !== null &&
            identity.accountGeneration !== value.accountGeneration)
        ) throw new Error("identity_unknown");
        identity = {
          kind: "account",
          accountId: value.accountId,
          accountGeneration: value.accountGeneration,
        };
      };
      const meta = sql.exec<{ account_id: string; generation: string }>(
        "SELECT account_id,generation FROM account_meta LIMIT 2",
      ).toArray();
      const terminal = sql.exec<
        { account_id: string; account_generation: string | null }
      >("SELECT account_id,account_generation FROM terminal_account_deletions LIMIT 2")
        .toArray();
      const tombstones = sql.exec<{ generation: string }>(
        "SELECT generation FROM account_tombstones LIMIT 2",
      ).toArray();
      if (meta.length > 1 || terminal.length > 1 || tombstones.length > 1) {
        return result("UNKNOWN");
      }
      for (const row of meta) {
        agree({
          kind: "account",
          accountId: row.account_id,
          accountGeneration: row.generation,
        });
      }
      for (const row of terminal) {
        agree({
          kind: "account",
          accountId: row.account_id,
          accountGeneration: row.account_generation,
        });
      }
      const operation = this.operation.inspect();
      if (
        operation.state === "UNKNOWN" || operation.drain.state === "UNKNOWN"
      ) return result("UNKNOWN");
      if (operation.identity !== null) agree(operation.identity);
      for (const [key, value] of kv) {
        if (
          typeof value !== "object" || value === null ||
          !("identity" in value) || !validOperationIdentity(value.identity)
        ) return result("UNKNOWN");
        const saved = value.identity;
        const prefix = saved.kind === "account"
          ? "operation-control:v1:object:"
          : saved.kind === "gateway"
          ? `operation-control:v1:gateway:${saved.gatewayId}:`
          : null;
        if (
          prefix === null ||
          (key !== `${prefix}control` && !key.startsWith(`${prefix}hold:`))
        ) return result("UNKNOWN");
        agree(saved);
        if (saved.kind === "gateway") {
          const scoped = this.gatewayOperation(saved.gatewayId).inspect();
          if (
            scoped.state !== "KNOWN" || scoped.drain.state === "UNKNOWN" ||
            scoped.identity === null ||
            !sameOperationIdentity(scoped.identity, saved)
          ) return result("UNKNOWN");
        }
      }
      // A bare tombstone supplies only a generation, never its account binding.
      if (
        identity === null || tombstones.some((row) =>
          !isUuid(row.generation) ||
          row.generation !== (identity as Extract<OperationIdentity, { kind: "account" }>).accountGeneration
        )
      ) return result("UNKNOWN");
      return result("KNOWN", identity);
    } catch {
      // Private caller receives a fixed unknown result; never raw SQL or KV data.
      return result("UNKNOWN");
    }
  }

  /** Private bounded metadata read. It never admits or progresses cleanup. */
  inspectOperationHealth(
    identity: OperationIdentity,
  ): OperationHealthEnvelope<AccountHealthEvidenceV1> {
    const startedAt = Date.now();
    let minimumCompletionAt = startedAt;
    let schemaVersion: number | null = null;
    let schemaStatus: "SUPPORTED" | "UNSUPPORTED" = "UNSUPPORTED";
    let actualIdentity: OperationIdentity | null = null;
    const finish = (
      state: "KNOWN" | "UNKNOWN",
      evidence: AccountHealthEvidenceV1 | null,
    ): OperationHealthEnvelope<AccountHealthEvidenceV1> => {
      const completedAt = Date.now();
      const soundClock = isSaneHealthInteger(startedAt) &&
        isSaneHealthInteger(completedAt) &&
        isSaneHealthInteger(minimumCompletionAt) &&
        completedAt >= startedAt && completedAt >= minimumCompletionAt;
      const sourceObservationAt = isSaneHealthInteger(completedAt)
        ? completedAt
        : 0;
      const envelope: OperationHealthEnvelope<AccountHealthEvidenceV1> = {
        version: 1,
        objectKind: "account",
        state: soundClock ? state : "UNKNOWN",
        identity: actualIdentity,
        schemaVersion,
        schemaStatus,
        sourceObservationAt,
        evidence: soundClock && state === "KNOWN" ? evidence : null,
        inventoryQualified: false,
        providerProof: false,
      };
      if (boundedHealthEnvelope(envelope)) return envelope;
      return { ...envelope, state: "UNKNOWN", evidence: null };
    };

    try {
      if (!validOperationIdentity(identity) || identity.kind !== "account") {
        return finish("UNKNOWN", null);
      }
      const inspected = this.inspectOperationIdentity(identity.accountId);
      schemaVersion = inspected.schemaVersion;
      if (
        inspected.state !== "KNOWN" ||
        inspected.schemaStatus !== "SUPPORTED" ||
        inspected.identity === null ||
        !sameOperationIdentity(inspected.identity, identity)
      ) return finish("UNKNOWN", null);
      schemaStatus = "SUPPORTED";
      actualIdentity = inspected.identity;

      const deletion = this.ctx.storage.sql.exec<{
        purging_count: number;
        oldest_started_at: number | null;
        newest_started_at: number | null;
        invalid_started_at: number;
      }>(`SELECT COUNT(*) AS purging_count,
          MIN(started_at) AS oldest_started_at,
          MAX(started_at) AS newest_started_at,
          COALESCE(SUM(CASE WHEN typeof(started_at)!='integer' OR started_at<0
            THEN 1 ELSE 0 END),0) AS invalid_started_at
        FROM terminal_account_deletions WHERE state='PURGING'`).one();
      const reservations = this.ctx.storage.sql.exec<{
        pending_count: number;
        pending_oldest_created_at: number | null;
        pending_newest_created_at: number | null;
        cleanup_count: number;
        cleanup_oldest_created_at: number | null;
        cleanup_newest_created_at: number | null;
        invalid_created_at: number;
      }>(`SELECT
          COALESCE(SUM(state IN ('PENDING','ACTIVATING')),0) AS pending_count,
          MIN(CASE WHEN state IN ('PENDING','ACTIVATING') THEN created_at END)
            AS pending_oldest_created_at,
          MAX(CASE WHEN state IN ('PENDING','ACTIVATING') THEN created_at END)
            AS pending_newest_created_at,
          COALESCE(SUM(state IN ('CANCELLED','EXPIRED')),0) AS cleanup_count,
          MIN(CASE WHEN state IN ('CANCELLED','EXPIRED') THEN created_at END)
            AS cleanup_oldest_created_at,
          MAX(CASE WHEN state IN ('CANCELLED','EXPIRED') THEN created_at END)
            AS cleanup_newest_created_at,
          COALESCE(SUM(CASE WHEN state IN
            ('PENDING','ACTIVATING','CANCELLED','EXPIRED') AND
            (typeof(created_at)!='integer' OR created_at<0)
            THEN 1 ELSE 0 END),0) AS invalid_created_at
        FROM reservations`).one();
      const completedAtBound = Date.now();
      minimumCompletionAt = completedAtBound;
      if (
        !isSaneHealthInteger(completedAtBound) || completedAtBound < startedAt ||
        !isSaneHealthInteger(deletion.purging_count) ||
        deletion.purging_count > 1 ||
        !isSaneHealthInteger(deletion.invalid_started_at) ||
        deletion.invalid_started_at !== 0 ||
        !isSaneHealthInteger(reservations.pending_count) ||
        !isSaneHealthInteger(reservations.cleanup_count) ||
        !isSaneHealthInteger(reservations.invalid_created_at) ||
        reservations.invalid_created_at !== 0 ||
        !validHealthRange(
          deletion.purging_count,
          deletion.oldest_started_at,
          deletion.newest_started_at,
          completedAtBound,
        ) ||
        !validHealthRange(
          reservations.pending_count,
          reservations.pending_oldest_created_at,
          reservations.pending_newest_created_at,
          completedAtBound,
        ) ||
        !validHealthRange(
          reservations.cleanup_count,
          reservations.cleanup_oldest_created_at,
          reservations.cleanup_newest_created_at,
          completedAtBound,
        )
      ) return finish("UNKNOWN", null);

      return finish("KNOWN", {
        deletion: {
          purgingCount: deletion.purging_count as 0 | 1,
          oldestStartedAt: deletion.oldest_started_at,
        },
        reservations: {
          pendingCount: reservations.pending_count,
          pendingOldestCreatedAt: reservations.pending_oldest_created_at,
          cleanupCount: reservations.cleanup_count,
          cleanupOldestCreatedAt: reservations.cleanup_oldest_created_at,
        },
      });
    } catch {
      return finish("UNKNOWN", null);
    }
  }

  /** Operator inspection. Every answer here is a local, synchronous read: the
   * observation must replay byte-identically inside one bounded read budget, so
   * it never wakes another object. A scoped drain that would need the target's
   * own coverage answer reports UNAVAILABLE; only `changeGatewayOperation`
   * spends an RPC on it. */
  inspectOperation(identity: OperationIdentity, page: {reservationCursor?:string; gatewayCursor?:string; limit?:number} = {}) {
    const limit = page.limit ?? 50;
    if (!Number.isSafeInteger(limit) || limit < 1 || limit > 100 || (page.reservationCursor !== undefined && !isUuid(page.reservationCursor)) || (page.gatewayCursor !== undefined && (!page.gatewayCursor.startsWith("operation-control:v1:gateway:") || page.gatewayCursor.length > 200))) throw new Error("invalid_inspection_page");
    const operation = this.operation.inspect();
    const matches = operation.identity !== null && sameOperationIdentity(operation.identity,identity);
    const sql = this.ctx.storage.sql;
    const version = tableExists(sql,"_sql_schema_migrations") ? sql.exec<{version:number}>("SELECT COALESCE(MAX(version),0) AS version FROM _sql_schema_migrations").one().version : null;
    const base = {operation,schemaVersion:version,schemaStatus:version === 5 ? "SUPPORTED" : version === null ? "ABSENT" : "UNSUPPORTED",matches,inventoryQualified:false as const};
    if (!matches || version !== 5) return {...base,state:"UNKNOWN",reservations:[],gatewayControls:[],nextReservationCursor:null,nextGatewayCursor:null,counts:null,keyPurposes:[]};
    const refs = sql.exec<{reservation_id:string;token_do_id:string;token_generation:string;state:string;gateway_id:string|null;gateway_generation:string|null;prepared_gateway_id:string|null;prepared_gateway_generation:string|null;token_terminal:number;gateway_terminal:number}>(
      `SELECT reservation_id,token_do_id,token_generation,state,gateway_id,gateway_generation,
       prepared_gateway_id,prepared_gateway_generation,token_terminal,gateway_terminal
       FROM reservations WHERE reservation_id > ? ORDER BY reservation_id LIMIT ?`,page.reservationCursor ?? "",limit+1,
    ).toArray();
    const nextReservationCursor = refs.length > limit ? refs[limit-1]!.reservation_id : null;
    const scoped = [...this.ctx.storage.kv.list({prefix:"operation-control:v1:gateway:",startAfter:page.gatewayCursor,limit:limit+1})];
    const nextGatewayCursor = scoped.length > limit ? scoped[limit-1]![0] : null;
    const gatewayControls = scoped.slice(0,limit).map(([key]) => key.endsWith(":control") ? this.scopedInspection(key.slice("operation-control:v1:gateway:".length,-":control".length)) : {state:"UNKNOWN"});
    const counts = sql.exec<{reservations:number;pending:number;cleanup:number}>(`SELECT COUNT(*) AS reservations,COALESCE(SUM(state IN ('PENDING','ACTIVATING')),0) AS pending,COALESCE(SUM(state IN ('CANCELLED','EXPIRED')),0) AS cleanup FROM reservations`).one();
    const terminal = sql.exec<{state:string}>("SELECT state FROM terminal_account_deletions WHERE singleton=1").toArray()[0];
    const accountState = sql.exec<{state:string}>("SELECT state FROM account_meta WHERE singleton=1").toArray()[0]?.state;
    const deleted = sql.exec("SELECT 1 FROM account_tombstones WHERE singleton=1").toArray().length > 0;
    return {...base,state:terminal?.state ?? accountState ?? (deleted ? "DELETED" : "UNKNOWN"),reservations:refs.slice(0,limit),gatewayControls,nextReservationCursor,nextGatewayCursor,counts,keyPurposes:[]};
  }

  /** Read-only operator projection behind the internal deletion token. It
   * resolves its own identity through the bounded identity read and so does not
   * admit, which is why it stays answerable while the deployment is paused. It
   * is not a claim that nothing runs: a cold account object still performs its
   * constructor recovery, as it would for any other call. Identity, schema,
   * control, drain and counts only: reservations and gateway control rows are
   * deliberately not projected. */
  operatorInspect(accountId: string) {
    const identity = this.inspectOperationIdentity(accountId).identity;
    if (identity === null) return null;
    const inspection = this.inspectOperation(identity);
    return {
      version: 1 as const,
      objectKind: "account" as const,
      identity,
      state: inspection.state,
      matches: inspection.matches,
      schemaVersion: inspection.schemaVersion,
      schemaStatus: inspection.schemaStatus,
      deploymentMode: inspection.operation.deploymentMode,
      control: inspection.operation.control,
      drain: inspection.operation.drain,
      counts: inspection.counts,
      keyPurposes: inspection.keyPurposes,
      inventoryQualified: false as const,
    };
  }

  /** Object-scoped drain. It reads local inventory only: the account's own
   * control is never covered by a gateway's evidence, and it never pages the
   * scoped controls it would immediately discard. */
  drainOperation(identity: OperationIdentity) {
    const operation = this.operation.inspect();
    const sql = this.ctx.storage.sql;
    const version = tableExists(sql,"_sql_schema_migrations") ? sql.exec<{version:number}>("SELECT COALESCE(MAX(version),0) AS version FROM _sql_schema_migrations").one().version : null;
    const matches = operation.identity !== null && sameOperationIdentity(operation.identity,identity);
    const counts = matches && version === 5
      ? sql.exec<{pending:number;cleanup:number}>(`SELECT COALESCE(SUM(state IN ('PENDING','ACTIVATING')),0) AS pending,COALESCE(SUM(state IN ('CANCELLED','EXPIRED')),0) AS cleanup FROM reservations`).one()
      : null;
    const drain = this.operation.drainStatus();
    return {...drain, state:counts !== null ? drain.state : "UNKNOWN", pendingReservations:counts?.pending ?? null, cleanupDebt:counts?.cleanup ?? null};
  }

  /** Private durable controls. Cleanup uses its existing proof-bearing RPCs. */
  changeOperation(input: OperationChangeInput): OperationChangeResult {
    if (input.identity.kind !== "account" || input.action === "retire") return { ok: false, code: "invalid_input" };
    return this.operation.change(input);
  }

  /** Pausing and retiring stay local and synchronous: a subject that cannot be
   * reached must still be fenceable. Only resume spends one RPC on the target's
   * own coverage answer, because only resume needs a DRAINED readback.
   *
   * The remote half of that readback is evidence as of the moment it was read,
   * not as of the CAS: the target can take on new work immediately afterwards,
   * exactly as `GatewayRelay.changeOperation` already treats its own pre-CAS
   * drain check. The account-side half — its cleanup debt for this gateway —
   * stays inside the synchronous coverage predicate, so it is re-evaluated
   * during the CAS itself and cannot go stale across the await. */
  async changeGatewayOperation(input: OperationChangeInput): Promise<OperationChangeResult> {
    if (input.identity.kind !== "gateway" || !isGatewayId(input.identity.gatewayId)) {
      return { ok: false, code: "invalid_input" };
    }
    const evidence = input.action === "resume"
      ? await this.scopedGatewayEvidence(input.identity.gatewayId)
      : null;
    return this.gatewayOperation(input.identity.gatewayId, evidence).change(input);
  }

  private operationCoverageComplete(): boolean {
    const sql = this.ctx.storage.sql;
    if (!this.schemaReady || !this.hasTable("reservations") || this.activeExpiredCleanups.size !== 0 || this.activeTerminalRound !== null) return false;
    try {
      if (sql.exec<{version:number}>("SELECT MAX(version) AS version FROM _sql_schema_migrations").one().version !== 5) return false;
      if (this.meta()?.state !== "ACTIVE") return false;
      return sql.exec<{count:number}>("SELECT COUNT(*) AS count FROM reservations WHERE state IN ('PENDING','ACTIVATING','CANCELLED','EXPIRED')").one().count === 0 && this.terminalOperation()?.state !== "PURGING";
    } catch { return false; } // Unsupported/malformed inventories never certify coverage.
  }

  private admitAccount(accountId: string): OperationPermit {
    return this.operation.admission(this.operationIdentity() ?? {
      kind: "account", accountId, accountGeneration: crypto.randomUUID(),
    });
  }

  private async withOperationMaintenance<T>(work: () => Promise<T>): Promise<T> {
    this.assertOperationMutable();
    const identity = this.operationIdentity() ?? this.operation.inspect().identity;
    // An absent/unqualified object cannot certify coverage or be resumed.
    if (identity === null || !validOperationIdentity(identity)) return work();
    const hold = this.operation.beginMaintenanceIo("mutation", identity);
    try {
      const result = await work();
      this.operation.settleIo(hold);
      return result;
    } catch (error) {
      // A failed child RPC does not establish whether its remote effect settled.
      this.operation.abandonIo(hold);
      throw error;
    }
  }

  private assertOperationMutable(): void {
    if (isOperationQuarantine(this.env)) throw new OperationUnavailableError();
  }

  private operationIdentity(): Extract<OperationIdentity, { kind: "account" }> | null {
    const sql = this.ctx.storage.sql;
    if (!this.hasTable("account_meta")) return null;
    const row = sql.exec<{account_id:string; generation:string}>(
      "SELECT account_id,generation FROM account_meta WHERE singleton=1",
    ).toArray()[0];
    return row ? {kind:"account",accountId:row.account_id,accountGeneration:row.generation} : null;
  }

  private admitReservationGateway(row: ReservationRow): void {
    const gatewayId = row.gateway_id ?? row.prepared_gateway_id;
    if (gatewayId !== null) this.gatewayOperation(gatewayId).admission();
  }

  private gatewayOperation(gatewayId: string, evidence: ScopedGatewayEvidence | null = null): OperationControl {
    return new OperationControl(this.ctx.storage, this.env, () => this.savedGatewayIdentity(gatewayId),
      `gateway:${gatewayId}`, () => this.scopedCoverage(gatewayId, evidence).complete);
  }

  private savedGatewayIdentity(gatewayId: string): OperationIdentity | null {
    const identity = this.operationIdentity();
    const sql = this.ctx.storage.sql;
    if (identity === null || !this.hasTable("reservations")) return null;
    const rows = sql.exec<{gateway_id:string|null;gateway_generation:string|null;prepared_gateway_id:string|null;prepared_gateway_generation:string|null}>(
      `SELECT gateway_id,gateway_generation,prepared_gateway_id,prepared_gateway_generation
       FROM reservations WHERE gateway_id=? OR prepared_gateway_id=? LIMIT 2`,gatewayId,gatewayId,
    ).toArray();
    if (rows.length > 1) throw new OperationUnavailableError();
    const row = rows[0];
    if (!row) return null;
    const generation = row.gateway_id === gatewayId ? row.gateway_generation : row.prepared_gateway_generation;
    return {kind:"gateway",accountId:identity.accountId,accountGeneration:identity.accountGeneration,gatewayId,gatewayGeneration:generation!};
  }

  /** The exact gateway a scoped control is bound to. A retained control record
   * is identity evidence after its reservation row was compacted away. It never
   * reads the control through `inspect()`: that path consumes this answer. */
  private scopedGatewayIdentity(gatewayId: string): OperationIdentity | null {
    let saved: OperationIdentity | null = null;
    try { saved = this.savedGatewayIdentity(gatewayId); } catch { return null; }
    if (saved !== null) return validOperationIdentity(saved) ? saved : null;
    const record = this.ctx.storage.kv.get<unknown>(`operation-control:v1:gateway:${gatewayId}:control`);
    const retained = record !== undefined && typeof record === "object" && record !== null
      ? (record as {identity?:unknown}).identity : undefined;
    return validOperationIdentity(retained) && retained.kind === "gateway" &&
      retained.gatewayId === gatewayId ? retained : null;
  }

  /** Account-side cleanup debt owed for one gateway. `null` means the local
   * inventory could not be read, which is never zero debt. */
  private scopedCleanupDebt(gatewayId: string): number | null {
    try {
      const sql = this.ctx.storage.sql;
      if (!this.hasTable("reservations")) return null;
      return sql.exec<{count:number}>(
        `SELECT COUNT(*) AS count FROM reservations
         WHERE (gateway_id=? OR prepared_gateway_id=?)
           AND state IN ('PENDING','ACTIVATING','CANCELLED','EXPIRED')`,gatewayId,gatewayId,
      ).one().count;
    } catch { return null; }
  }

  /** Bounded coverage for one gateway-scoped control: the account's own
   * obligations for that gateway, plus the gateway object's authenticated
   * answer about its own. Neither side is inferred from the other. */
  private scopedCoverage(gatewayId: string, evidence: ScopedGatewayEvidence | null, localOnly = false): {complete:boolean; known:boolean; debt:number|null} {
    const unknown = {complete:false, known:false, debt:null};
    if (!localOnly && (evidence === null || !evidence.covered)) return unknown;
    const sql = this.ctx.storage.sql;
    if (!this.schemaReady || !this.hasTable("reservations") || this.activeExpiredCleanups.size !== 0 || this.activeTerminalRound !== null) return unknown;
    try {
      if (sql.exec<{version:number}>("SELECT MAX(version) AS version FROM _sql_schema_migrations").one().version !== 5) return unknown;
      if (this.meta()?.state !== "ACTIVE" || this.terminalOperation()?.state === "PURGING") return unknown;
      const identity = this.scopedGatewayIdentity(gatewayId);
      if (identity === null || (evidence !== null && !sameOperationIdentity(identity, evidence.identity))) return unknown;
      const debt = this.scopedCleanupDebt(gatewayId);
      // `localOnly` answers the readback's "is there bounded work left" question.
      // It never certifies coverage: that always needs the target's own answer.
      return {complete: !localOnly && debt === 0, known: debt !== null, debt};
    } catch { return unknown; } // Unsupported/malformed inventories never certify coverage.
  }

  /** Local scoped readback. Outstanding account-side work for the gateway is
   * bounded and enumerable, so it reports DRAINING; a clean scope still reports
   * UNAVAILABLE, because DRAINED needs the target's own coverage answer and
   * inspection does not spend RPCs to get it. */
  private scopedInspection(gatewayId: string): OperationInspection {
    const inspection = this.gatewayOperation(gatewayId).inspect();
    if (inspection.drain.state === "UNKNOWN" || inspection.drain.state === "DRAINING") return inspection;
    const local = this.scopedCoverage(gatewayId, null, true);
    const outstanding = local.known && ((local.debt ?? 0) > 0 || inspection.drain.active > 0);
    return {...inspection, drain:{...inspection.drain, state: outstanding ? "DRAINING" : "UNAVAILABLE"}};
  }

  /** The target gateway's own authenticated coverage answer, read by the exact
   * identity the account already binds its gateway rows to. Only DRAINED
   * certifies: a target that is still draining its own work has outstanding
   * obligations, and an unreachable one proves nothing at all. Quarantine reads
   * local storage only and never wakes another object. */
  private async scopedGatewayEvidence(gatewayId: string): Promise<ScopedGatewayEvidence | null> {
    if (isOperationQuarantine(this.env) || !isGatewayId(gatewayId)) return null;
    const identity = this.scopedGatewayIdentity(gatewayId);
    if (identity === null) return null;
    try {
      const drain = await this.env.GATEWAY_RELAY.getByName(gatewayId).drainOperation(identity);
      return {identity, covered: drain.state === "DRAINED"};
    } catch {
      return {identity, covered:false};
    }
  }

  testArmReservationBarrier(): void {
    this.assertTestMode();
    let enter!:()=>void; let release!:()=>void;
    const entered=new Promise<void>(resolve=>{enter=resolve;});
    const held=new Promise<void>(resolve=>{release=resolve;});
    this.reservationBarrier={entered,held,enter,release};
  }
  async testWaitForReservationBarrier(): Promise<void> {
    this.assertTestMode();
    if (!this.reservationBarrier) throw new Error("test_barrier_not_armed");
    await this.reservationBarrier.entered;
  }
  testReleaseReservationBarrier(): void {
    this.assertTestMode(); this.reservationBarrier?.release(); this.reservationBarrier=null;
  }

  private async scheduleAdmissionAlarm(now: number): Promise<void> {
    const hold = this.operation.beginIo("enrollment");
    try {
      const barrier=this.reservationBarrier;
      if (barrier) {barrier.enter();await barrier.held;this.operation.recheck(hold);}
      await this.scheduleCombinedAlarm(now);
      this.operation.recheck(hold);
      this.operation.settleIo(hold);
    } catch (error) {
      // Alarm and local writes have settled even if the revision changed.
      this.operation.settleIo(hold);
      throw error;
    }
  }

  async beginTerminalPurge(input: {
    accountId: string;
    operationId: string;
  }): Promise<TerminalPurgeLookup> {
    return this.withOperationMaintenance(() => this.beginTerminalPurgeMaintenance(input));
  }

  private async beginTerminalPurgeMaintenance(input: {
    accountId: string;
    operationId: string;
  }): Promise<TerminalPurgeLookup> {
    this.assertOperationMutable();
    if (!isUuid(input.accountId) || !isUuid(input.operationId)) {
      throw new Error("invalid_terminal_operation");
    }
    if (!this.schemaReady) this.migrate();
    const prepared = this.ctx.storage.transactionSync(() => {
      const existing = this.terminalOperation();
      if (existing !== null) {
        if (existing.account_id !== input.accountId ||
            existing.operation_id !== input.operationId) {
          return { state: "MISMATCH" } as const;
        }
        if (existing.state === "PURGING" &&
            existing.pending_reason === "automatic_retries_exhausted") {
          this.ctx.storage.sql.exec(
            `UPDATE terminal_account_deletions
             SET pending_reason = 'cleanup_retry'
             WHERE singleton = 1 AND operation_id = ? AND state = 'PURGING'`,
            input.operationId,
          );
        }
        return this.terminalStatus(this.terminalOperation() ?? existing);
      }
      const meta = this.meta();
      if (meta !== null && meta.account_id !== input.accountId) {
        throw new Error("account_access_denied");
      }
      const qualification = this.inventoryQualification();
      const expectedTokenCount = this.ctx.storage.sql
        .exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM reservations",
        )
        .one().count;
      const expectedGatewayCount = this.ctx.storage.sql
        .exec<{ count: number }>(
          `SELECT COUNT(*) AS count FROM reservations
           WHERE gateway_id IS NOT NULL`,
        )
        .one().count;
      const startedAt = Date.now();
      this.ctx.storage.sql.exec(
        `UPDATE reservations
         SET terminal_token_verified = 0, terminal_gateway_verified = 0,
             terminal_token_proof_json = NULL,
             terminal_directory_proof_json = NULL,
             terminal_gateway_proof_json = NULL`,
      );
      this.ctx.storage.sql.exec(
        `INSERT INTO terminal_account_deletions
         (singleton, account_id, operation_id, account_generation, state,
          inventory_version, expected_token_count, expected_gateway_count,
          started_at, verified_at, automatic_attempts, next_retry_at,
          pending_reason, inventory_baseline_id, proof_unqualified,
          child_snapshots_json)
         VALUES (1, ?, ?, ?, 'PURGING', ?, ?, ?, ?, NULL, 0, ?,
                 'cleanup_pending', ?, 0, NULL)`,
        input.accountId,
        input.operationId,
        meta?.generation ?? this.deletedGeneration,
        TERMINAL_INVENTORY_VERSION,
        expectedTokenCount,
        expectedGatewayCount,
        startedAt,
        startedAt,
        qualification?.state === "COMPLETE" ? qualification.baseline_id : null,
      );
      return this.terminalStatus(this.terminalOperation()!);
    });
    if (prepared.state === "MISMATCH" || prepared.state === "COMPLETED") {
      await this.scheduleCombinedAlarm(Date.now());
      return prepared;
    }
    await this.scheduleCombinedAlarm(Date.now());
    return this.runTerminalRound(input.operationId);
  }

  readTerminalPurge(input: {
    accountId: string;
    operationId: string;
  }): TerminalPurgeLookup | null {
    if (!isUuid(input.accountId) || !isUuid(input.operationId)) {
      throw new Error("invalid_terminal_operation");
    }
    const row = this.terminalOperation();
    if (row === null) return null;
    if (row.account_id !== input.accountId || row.operation_id !== input.operationId) {
      return { state: "MISMATCH" };
    }
    return this.terminalStatus(row);
  }

  testArmMediaQualificationBarrier(stage: "identity" | "recorded"): void {
    this.assertTestMode();
    let enter = () => {};
    let release = () => {};
    const entered = new Promise<void>((resolve) => { enter = resolve; });
    const held = new Promise<void>((resolve) => { release = resolve; });
    this.mediaQualificationBarrier = { stage, entered, held, enter, release };
  }

  async testWaitForMediaQualificationBarrier(): Promise<void> {
    this.assertTestMode();
    await this.mediaQualificationBarrier?.entered;
  }

  testReleaseMediaQualificationBarrier(): void {
    this.assertTestMode();
    this.mediaQualificationBarrier?.release();
  }

  private async waitAtMediaQualificationBarrier(stage: "identity" | "recorded"): Promise<void> {
    const barrier = this.mediaQualificationBarrier;
    if (barrier === null || barrier.stage !== stage) return;
    barrier.enter();
    await barrier.held;
    if (this.mediaQualificationBarrier === barrier) this.mediaQualificationBarrier = null;
  }

  testFailNextTerminalCheckpoint(step: "token" | "gateway"): void {
    this.assertTestMode();
    this.terminalCheckpointFailure = step;
  }

  testFailNextTerminalFinish(): void {
    this.assertTestMode();
    this.terminalFinishFailure = true;
  }

  testFailNextTerminalSchedule(): void {
    this.assertTestMode();
    this.terminalScheduleFailure = true;
  }

  async reserveEnrollment(input: {
    serviceGrant?: import("./grants/service-grant").ServiceGrant | null;
    accountId: string;
    tokenDoId: string;
    tokenGeneration: string;
    expiresInSeconds: number;
    observedLifecycle: AccountIssuanceLifecycle;
  }): Promise<ReservationResult> {
    this.admitAccount(input.accountId);
    if (
      !isUuid(input.accountId) ||
      !/^[0-9a-f]{64}$/.test(input.tokenDoId) ||
      !isUuid(input.tokenGeneration) ||
      !Number.isInteger(input.expiresInSeconds) ||
      input.expiresInSeconds < 1 ||
      input.expiresInSeconds > MAX_ENROLLMENT_TTL_SECONDS ||
      !validObservedLifecycle(input.observedLifecycle)
    ) {
      throw new Error("invalid_enrollment_reservation");
    }
    if (this.terminalOperation() !== null) {
      return { ok: false, code: "account_deleting" };
    }
    if (this.erased) {
      if (
        input.observedLifecycle.state !== "DELETED" ||
        input.observedLifecycle.accountGeneration !== this.deletedGeneration
      ) {
        return { ok: false, code: "account_lifecycle_changed" };
      }
      this.startFreshLifecycle(input.accountId);
    } else {
      const current = this.meta();
      if (current === null) {
        if (input.observedLifecycle.state !== "ABSENT") {
          return { ok: false, code: "account_lifecycle_changed" };
        }
      } else {
        if (current.account_id !== input.accountId) {
          throw new Error("account_access_denied");
        }
        if (current.state === "DELETING") {
          return { ok: false, code: "account_deleting" };
        }
        const prior = this.reservationByToken(
          input.tokenDoId,
          input.tokenGeneration,
        );
        if (prior !== null) {
          const retryNow = Date.now();
          if (prior.state === "PENDING" && prior.expires_at <= retryNow) {
            this.ctx.storage.sql.exec(
              `UPDATE reservations SET state = 'EXPIRED', cleanup_next_at = ?
               WHERE reservation_id = ? AND token_do_id = ?
                 AND token_generation = ? AND state = 'PENDING'
                 AND expires_at <= ?`,
              retryNow,
              prior.reservation_id,
              prior.token_do_id,
              prior.token_generation,
              retryNow,
            );
            await this.scheduleCombinedAlarm(retryNow);
            return { ok: false, code: "account_lifecycle_changed" };
          }
          this.admitReservationGateway(prior);
          await this.scheduleAdmissionAlarm(retryNow);
          return {
            ok: true,
            accountId: current.account_id,
            accountGeneration: current.generation,
            reservationId: prior.reservation_id,
            tokenDoId: prior.token_do_id,
            tokenGeneration: prior.token_generation,
            expiresAt: prior.expires_at,
          };
        }
        if (
          input.observedLifecycle.state === "ABSENT" ||
          input.observedLifecycle.state === "DELETED" ||
          input.observedLifecycle.accountGeneration !== current.generation
        ) {
          return { ok: false, code: "account_lifecycle_changed" };
        }
      }
    }
    if (!this.schemaReady) this.migrate();
    const now = Date.now();
    const candidateAccountGeneration = crypto.randomUUID();
    const candidateReservationId = crypto.randomUUID();
    const result = this.ctx.storage.transactionSync((): ReservationResult => {
        if (this.terminalOperation() !== null) {
          return { ok: false, code: "account_deleting" };
        }
        this.ctx.storage.sql.exec(
          `UPDATE reservations SET state = 'EXPIRED', cleanup_next_at = ?
           WHERE state = 'PENDING' AND expires_at <= ?`,
          now,
          now,
        );
        const meta = this.ensureInitialAccount(
          input.accountId,
          now,
          candidateAccountGeneration,
        );
        if (meta.state !== "ACTIVE") {
          return { ok: false, code: "account_deleting" };
        }
        const prior = this.reservationByToken(
          input.tokenDoId,
          input.tokenGeneration,
        );
        if (prior !== null) {
          return {
            ok: true,
            accountId: meta.account_id,
            accountGeneration: meta.generation,
            reservationId: prior.reservation_id,
            tokenDoId: prior.token_do_id,
            tokenGeneration: prior.token_generation,
            expiresAt: prior.expires_at,
          };
        }
        const pending = this.countPending(now);
        const gateways = this.countActiveGateways();
        if (pending >= MAX_PENDING_ENROLLMENTS) {
          return { ok: false, code: "pending_enrollment_quota_exceeded" };
        }
        const cloudBindingLimit = input.serviceGrant?.limits.paid_writes && input.serviceGrant.exp * 1000 > now ? MAX_GATEWAYS_PER_ACCOUNT * input.serviceGrant.limits.members : 1;
        const cloudMode = cloudPlanEnforcement(this.env);
        if (gateways >= cloudBindingLimit) {
          if (cloudMode === "on") {
            cloudLog("quota", "blocked", { errorType: "CloudPlanError", errorCode: "cloud_binding_quota_exceeded", count: gateways });
            return { ok: false, code: "cloud_binding_quota_exceeded" };
          }
          cloudQuotaCheck(cloudMode, "cloud_binding_quota_exceeded", gateways);
        }
        if (cloudMode !== "on" && gateways >= MAX_GATEWAYS_PER_ACCOUNT) {
          console.log(JSON.stringify({ code: "relay.quota.blocked", errorCode: "gateway_quota_exceeded", errorType: "Error", count: gateways }));
          return { ok: false, code: "gateway_quota_exceeded" };
        }
        const rate = this.consumeWindow(
          "enrollment_issue",
          now,
          ENROLLMENT_RATE_WINDOW_MS,
          ENROLLMENT_RATE_LIMIT,
        );
        if (!rate.allowed) {
          return {
            ok: false,
            code: "rate_limited",
            retryAfter: rate.retryAfter,
          };
        }
        const expiresAt = now + input.expiresInSeconds * 1_000;
        this.ctx.storage.sql.exec(
          `INSERT INTO reservations
           (reservation_id, token_do_id, token_generation, state, expires_at,
            token_terminal, gateway_terminal, created_at)
           VALUES (?, ?, ?, 'PENDING', ?, 0, 0, ?)`,
          candidateReservationId,
          input.tokenDoId,
          input.tokenGeneration,
          expiresAt,
          now,
        );
        return {
          ok: true,
          accountId: meta.account_id,
          accountGeneration: meta.generation,
          reservationId: candidateReservationId,
          tokenDoId: input.tokenDoId,
          tokenGeneration: input.tokenGeneration,
          expiresAt,
        };
    });
    await this.scheduleAdmissionAlarm(now);
    return result;
  }

  getIssuanceLifecycle(accountId: string): AccountIssuanceLifecycle {
    this.admitAccount(accountId);
    if (!isUuid(accountId)) throw new Error("invalid_account_id");
    const terminal = this.terminalOperation();
    if (terminal !== null) {
      if (terminal.account_id !== accountId) throw new Error("account_access_denied");
      return terminal.account_generation === null
        ? { state: "ABSENT" }
        : { state: "DELETED", accountGeneration: terminal.account_generation };
    }
    if (this.erased) {
      if (this.deletedGeneration === null) {
        throw new Error("invalid_account_tombstone");
      }
      return {
        state: "DELETED",
        accountGeneration: this.deletedGeneration,
      };
    }
    const meta = this.meta();
    if (meta === null) return { state: "ABSENT" };
    if (meta.account_id !== accountId) throw new Error("account_access_denied");
    return {
      state: meta.state,
      accountGeneration: meta.generation,
    };
  }

  confirmTokenIssued(input: ReservationFence): boolean {
    this.admitAccount(input.accountId);
    return this.ctx.storage.transactionSync(() => {
      if (this.terminalOperation() !== null ||
          this.exactActiveMeta(input.accountId, input.accountGeneration) === null) {
        return false;
      }
      const row = this.exactReservation(input);
      if (row !== null) this.admitReservationGateway(row);
      return row !== null &&
        ["PENDING", "ACTIVATING", "ACTIVE_GATEWAY"].includes(row.state) &&
        row.expires_at > Date.now();
    });
  }

  beginActivation(input: ActivationFence, grant?: import("./grants/service-grant").ServiceGrant): boolean {
    this.admitAccount(input.accountId);
    this.gatewayOperation(input.gatewayId).admission({ kind: "gateway", accountId: input.accountId, accountGeneration: input.accountGeneration, gatewayId: input.gatewayId, gatewayGeneration: input.gatewayGeneration });
    if (!this.validActivation(input)) return false;
    const changed = this.ctx.storage.transactionSync(() => {
      if (this.terminalOperation() !== null ||
          this.exactActiveMeta(input.accountId, input.accountGeneration) === null) {
        return false;
      }
      const row = this.exactReservation(input);
      if (row === null || row.expires_at <= Date.now() ||
          !preparedTupleAgrees(row, input)) return false;
      if (row.state === "ACTIVATING" || row.state === "ACTIVE_GATEWAY") {
        return this.sameActivation(row, input);
      }
      if (row.state !== "PENDING") return false;
      const bindingLimit = grant?.limits.paid_writes && grant.exp * 1000 > Date.now() ? MAX_GATEWAYS_PER_ACCOUNT * grant.limits.members : 1;
      const occupied = this.ctx.storage.sql.exec<{ count: number }>("SELECT COUNT(*) AS count FROM reservations WHERE state IN ('ACTIVATING','ACTIVE_GATEWAY')").one().count;
      const cloudMode = cloudPlanEnforcement(this.env);
      if (occupied >= bindingLimit) cloudQuotaCheck(cloudMode, "cloud_binding_quota_exceeded", occupied);
      if (cloudMode !== "on" && occupied >= MAX_GATEWAYS_PER_ACCOUNT) {
        console.log(JSON.stringify({ code: "relay.quota.blocked", errorCode: "gateway_quota_exceeded", errorType: "Error", count: occupied }));
        throw new Error("gateway_quota_exceeded");
      }
      const changed = this.ctx.storage.sql.exec(
        `UPDATE reservations
         SET state = 'ACTIVATING', activation_id = ?, gateway_id = ?,
             gateway_generation = ?
         WHERE reservation_id = ? AND token_generation = ? AND state = 'PENDING'`,
        input.activationId,
        input.gatewayId,
        input.gatewayGeneration,
        input.reservationId,
        input.tokenGeneration,
      );
      changed.toArray();
      return changed.rowsWritten > 0;
    });
    const current = this.exactReservation(input);
    return changed &&
      current !== null &&
      (current.state === "ACTIVATING" || current.state === "ACTIVE_GATEWAY") &&
      this.sameActivation(current, input);
  }

  commitActivation(input: ActivationFence): boolean {
    this.admitAccount(input.accountId);
    this.gatewayOperation(input.gatewayId).admission({ kind: "gateway", accountId: input.accountId, accountGeneration: input.accountGeneration, gatewayId: input.gatewayId, gatewayGeneration: input.gatewayGeneration });
    if (!this.validActivation(input)) return false;
    const changed = this.ctx.storage.transactionSync(() => {
      if (this.terminalOperation() !== null ||
          this.exactActiveMeta(input.accountId, input.accountGeneration) === null) {
        return false;
      }
      const row = this.exactReservation(input);
      if (row === null) return false;
      if (!this.sameActivation(row, input)) return false;
      if (row.state === "ACTIVE_GATEWAY") return true;
      if (row.state !== "ACTIVATING") return false;
      const changed = this.ctx.storage.sql.exec(
        `UPDATE reservations SET state = 'ACTIVE_GATEWAY'
         WHERE reservation_id = ? AND token_generation = ?
           AND state = 'ACTIVATING' AND activation_id = ?
           AND gateway_id = ? AND gateway_generation = ?`,
        input.reservationId,
        input.tokenGeneration,
        input.activationId,
        input.gatewayId,
        input.gatewayGeneration,
      );
      changed.toArray();
      return changed.rowsWritten > 0;
    });
    const current = this.exactReservation(input);
    return changed &&
      current !== null &&
      current.state === "ACTIVE_GATEWAY" &&
      this.sameActivation(current, input);
  }

  rejectActivation(input: ActivationFence): boolean {
    this.assertOperationMutable();
    if (!this.validActivation(input)) return false;
    return this.ctx.storage.transactionSync(() => {
      if (this.terminalOperation() !== null ||
          this.exactActiveMeta(input.accountId, input.accountGeneration) === null) {
        return false;
      }
      const row = this.exactReservation(input);
      if (row === null || row.state !== "ACTIVATING" ||
          !this.sameActivation(row, input)) return false;
      const changed = this.ctx.storage.sql.exec(
        `UPDATE reservations SET state='PENDING',activation_id=NULL,
             gateway_id=NULL,gateway_generation=NULL
         WHERE reservation_id=? AND token_generation=? AND state='ACTIVATING'
           AND activation_id=? AND gateway_id=? AND gateway_generation=?`,
        input.reservationId,
        input.tokenGeneration,
        input.activationId,
        input.gatewayId,
        input.gatewayGeneration,
      );
      changed.toArray();
      return changed.rowsWritten > 0;
    });
  }

  /** Read-only exact-target evidence, including a partial account-only latch. */
  /** Private identity observation only: no authority, repair or credential read. */
  getMediaIdentity(input: MediaIdentityInput): AccountMediaIdentity | null {
    if (!validMediaIdentityInput(input) || !this.schemaReady || this.erased) return null;
    const sql = this.ctx.storage.sql;
    const meta = sql.exec<Pick<AccountMetaRow, "account_id" | "generation" | "state">>(
      "SELECT account_id, generation, state FROM account_meta WHERE singleton=1",
    ).toArray()[0];
    if (!meta || meta.account_id !== input.accountId || meta.generation !== input.accountGeneration) return null;
    // Join to this generation; limit two detects ambiguity without listing inventory.
    const rows = sql.exec<Pick<ReservationRow, "reservation_id" | "state" | "activation_id" |
      "gateway_id" | "gateway_generation" | "token_terminal" | "gateway_terminal">>(
      `SELECT r.reservation_id, r.state, r.activation_id, r.gateway_id,
              r.gateway_generation, r.token_terminal, r.gateway_terminal
       FROM reservations r JOIN account_meta a ON a.singleton=1
       WHERE a.account_id=? AND a.generation=? AND r.gateway_id=? LIMIT 2`,
      input.accountId, input.accountGeneration, input.gatewayId,
    ).toArray();
    if (rows.length !== 1) return null;
    const row = rows[0]!;
    if (!isUuid(row.reservation_id) || !isUuid(row.activation_id ?? "") ||
        !isUuid(row.gateway_generation ?? "") ||
        (row.token_terminal !== 0 && row.token_terminal !== 1) ||
        (row.gateway_terminal !== 0 && row.gateway_terminal !== 1)) return null;
    const terminal = sql.exec("SELECT state FROM terminal_account_deletions WHERE singleton=1").toArray().length !== 0;
    const baseline = this.inventoryQualification();
    return { ...input, gatewayGeneration: row.gateway_generation!, accountState: meta.state,
      reservationId: row.reservation_id, reservationState: row.state, activationId: row.activation_id!,
      tokenTerminal: row.token_terminal, gatewayTerminal: row.gateway_terminal, terminal,
      inventory: baseline === null ? null : { state: baseline.state, baselineId: baseline.baseline_id } };
  }

  getMediaQualification(access: GatewayAccess): {
    lifecycle: string; qualification: MediaInventoryQualification | null;
  } | null {
    const meta = this.meta();
    if (meta === null || meta.account_id !== access.accountId ||
        meta.generation !== access.accountGeneration) return null;
    const rows = this.reservations().filter((row) =>
      (row.gateway_id === access.gatewayId && row.gateway_generation === access.gatewayGeneration) ||
      (row.prepared_gateway_id === access.gatewayId &&
        row.prepared_gateway_generation === access.gatewayGeneration));
    if (rows.length !== 1) return null;
    const row = rows[0]!;
    const baseline = this.inventoryQualification();
    const qualification = row.media_proof_required !== 1 ||
      row.media_admission_epoch === null || row.media_qualification_id === null ||
      baseline?.state !== "COMPLETE" || baseline.baseline_id === null ? null : {
        accountId: access.accountId, accountGeneration: access.accountGeneration,
        gatewayId: access.gatewayId, gatewayGeneration: access.gatewayGeneration,
        mediaAdmissionEpoch: row.media_admission_epoch,
        qualificationId: row.media_qualification_id,
        inventoryBaselineId: baseline.baseline_id,
      };
    return {
      lifecycle: this.erased ? "ERASED" : this.terminalOperation()?.state ??
        (row.state === "ACTIVE_GATEWAY" ? meta.state : row.state),
      qualification: qualification !== null && validTerminalReservation(row) &&
        validMediaInventoryQualification(qualification) ? qualification : null,
    };
  }

  /** Read-only view of the sticky media latch `fenceOrdinaryGateway` refuses
   * on. It mutates nothing and never fences, so a deletion can consult it
   * before its first side effect. `fenceOrdinaryGateway` keeps every check. */
  readOrdinaryGatewayMediaLatch(access: GatewayAccess): OrdinaryMediaVerdict {
    return this.readOrdinaryGatewayMediaExpectation(access).verdict;
  }

  /** The same read-only latch verdict, plus the latched pair the gateway needs
   * as its `expectedMedia`. One authority, so the verdict and the pair can
   * never disagree. `expectedMedia` is `undefined` whenever this account cannot
   * attest — a mismatched identity, or a latch whose pair is missing. */
  readOrdinaryGatewayMediaExpectation(access: GatewayAccess): {
    verdict: OrdinaryMediaVerdict;
    expectedMedia?: TerminalMediaExpectation | null;
  } {
    this.assertOperationMutable();
    const meta = this.meta();
    if (meta === null || meta.account_id !== access.accountId ||
        meta.generation !== access.accountGeneration) {
      return { verdict: "mismatch", expectedMedia: undefined };
    }
    const rows = this.reservations().filter((row) =>
      (row.gateway_id === access.gatewayId &&
        row.gateway_generation === access.gatewayGeneration) ||
      (row.prepared_gateway_id === access.gatewayId &&
        row.prepared_gateway_generation === access.gatewayGeneration));
    if (rows.length !== 1) {
      return { verdict: "mismatch", expectedMedia: undefined };
    }
    const row = rows[0]!;
    return {
      verdict: row.media_proof_required === 1
        ? "media_proof_required"
        : "clear",
      expectedMedia: reservationMediaExpectation(row),
    };
  }

  /** Read-only preview of the gateways an ordinary account purge would visit
   * and whether any of them carries the sticky media latch. Deliberately does
   * NOT begin the deletion: `beginDeletion` moves the account to `DELETING`,
   * which is already a side effect, so the caller must be able to refuse
   * first. `applicable` is false whenever `beginDeletion` would not reach its
   * gateway loop, so the caller then behaves exactly as before. */
  previewOrdinaryAccountPurge(accountId: string, expectedGeneration: string): {
    applicable: boolean;
    latched: boolean;
    gateways: ActivationFence[];
  } {
    this.assertOperationMutable();
    const absent = { applicable: false, latched: false, gateways: [] };
    if (!isUuid(accountId) || !isUuid(expectedGeneration)) return absent;
    if (this.terminalOperation() !== null || this.erased) return absent;
    const meta = this.meta();
    if (meta === null || meta.account_id !== accountId ||
        meta.generation !== expectedGeneration) return absent;
    const rows = this.reservations().filter((row) =>
      (row.state === "ACTIVATING" || row.state === "ACTIVE_GATEWAY") &&
      row.activation_id !== null && row.gateway_id !== null &&
      row.gateway_generation !== null);
    return {
      applicable: true,
      // Only the reservations the purge actually visits can refuse it.
      latched: rows.some((row) => row.media_proof_required === 1),
      gateways: rows.map((row) => this.activationFence(meta, row)),
    };
  }

  async recordMediaAdmission(input: MediaInventoryQualification): Promise<boolean> {
    this.admitAccount(input.accountId);
    const hold = this.operation.beginIo("mutation");
    try {
      const result = await this.recordMediaAdmissionAdmitted(input,hold);
      this.operation.recheck(hold);
      this.operation.settleIo(hold);
      return result;
    } catch (error) {
      if (error instanceof OperationUnavailableError) this.operation.settleIo(hold);
      else this.operation.abandonIo(hold);
      throw error;
    }
  }

  private async recordMediaAdmissionAdmitted(input: MediaInventoryQualification, permit: OperationPermit): Promise<boolean> {
    if (!validMediaInventoryQualification(input) ||
        this.terminalOperation() !== null) return false;
    const meta = this.exactActiveMeta(input.accountId, input.accountGeneration);
    if (meta === null) return false;
    // Only the token named by our durable reservation can attest preparation.
    const candidates = this.reservations().filter((row) =>
      row.state === "PENDING" ||
      (row.gateway_id === input.gatewayId && row.gateway_generation === input.gatewayGeneration));
    for (const candidate of candidates) {
      if (!validTerminalReservation(candidate) || candidate.gateway_terminal !== 0 ||
          (candidate.state !== "ACTIVE_GATEWAY" && (candidate.token_terminal !== 0 || candidate.expires_at <= Date.now()))) continue;
      const fence = this.reservationFence(meta, candidate);
      let identity: ActivationFence | null;
      if (candidate.state === "PENDING") {
        const prepared = await this.env.ENROLLMENT_TOKEN.get(
          this.env.ENROLLMENT_TOKEN.idFromString(candidate.token_do_id),
        ).readPreparedIdentity(fence);
        await this.waitAtMediaQualificationBarrier("identity");
        identity = prepared?.state === "PREPARED" || prepared?.state === "CLAIMED"
          ? prepared : null;
        if (identity !== null) {
          const current = await this.env.ENROLLMENT_TOKEN.get(
            this.env.ENROLLMENT_TOKEN.idFromString(candidate.token_do_id),
          ).readPreparedIdentity(fence);
          if (current === null || (current.state !== "PREPARED" && current.state !== "CLAIMED") ||
              current.activationId !== identity.activationId || current.gatewayId !== identity.gatewayId ||
              current.gatewayGeneration !== identity.gatewayGeneration || current.accountId !== identity.accountId ||
              current.accountGeneration !== identity.accountGeneration || current.reservationId !== identity.reservationId ||
              current.tokenDoId !== identity.tokenDoId || current.tokenGeneration !== identity.tokenGeneration) return false;
        }
      } else {
        identity = this.activationFence(meta, candidate);
      }
      if (identity === null || !this.validActivation(identity) ||
          identity.accountId !== fence.accountId ||
          identity.accountGeneration !== fence.accountGeneration ||
          identity.reservationId !== fence.reservationId ||
          identity.tokenDoId !== fence.tokenDoId ||
          identity.tokenGeneration !== fence.tokenGeneration ||
          identity.gatewayId !== input.gatewayId ||
          identity.gatewayGeneration !== input.gatewayGeneration) continue;
      const exact = identity;
      const recorded = this.ctx.storage.transactionSync(() => {
        this.operation.recheck(permit);
        this.gatewayOperation(input.gatewayId).admission({kind:"gateway",accountId:input.accountId,accountGeneration:input.accountGeneration,gatewayId:input.gatewayId,gatewayGeneration:input.gatewayGeneration});
        if (this.terminalOperation() !== null ||
            this.exactActiveMeta(input.accountId, input.accountGeneration) === null) return false;
        const baseline = this.inventoryQualification();
        if (baseline?.state !== "COMPLETE" || baseline.baseline_id !== input.inventoryBaselineId) return false;
        const row = this.exactReservation(fence);
        if (row === null || !validTerminalReservation(row) || row.gateway_terminal !== 0 ||
            (row.state !== "ACTIVE_GATEWAY" && (row.token_terminal !== 0 || row.expires_at <= Date.now())) ||
            !preparedTupleAgrees(row, exact) ||
            (row.state !== "PENDING" &&
              (!['ACTIVATING', 'ACTIVE_GATEWAY'].includes(row.state) ||
                !this.sameActivation(row, exact)))) return false;
        if (row.media_proof_required === 1 &&
            (row.media_admission_epoch !== input.mediaAdmissionEpoch ||
              row.media_qualification_id !== input.qualificationId)) return false;
        this.ctx.storage.sql.exec(
          `UPDATE reservations SET media_proof_required=1,
           media_admission_epoch=?,media_qualification_id=?,
           prepared_activation_id=?,prepared_gateway_id=?,prepared_gateway_generation=?
           WHERE reservation_id=? AND token_generation=?`,
          input.mediaAdmissionEpoch, input.qualificationId,
          exact.activationId, exact.gatewayId, exact.gatewayGeneration,
          row.reservation_id, row.token_generation,
        );
        return true;
      });
      await this.waitAtMediaQualificationBarrier("recorded");
      return recorded;
    }
    return false;
  }

  async fenceOrdinaryGateway(access: GatewayAccess): Promise<boolean> {
    return this.withOperationMaintenance(() => this.fenceOrdinaryGatewayMaintenance(access));
  }

  private async fenceOrdinaryGatewayMaintenance(access: GatewayAccess): Promise<boolean> {
    this.assertOperationMutable();
    if (this.terminalOperation() !== null || this.erased) return false;
    const meta = this.meta();
    if (meta === null || meta.account_id !== access.accountId ||
        meta.generation !== access.accountGeneration) return false;
    for (const candidate of this.reservations()) {
      if (!this.neverMediaReservation(candidate)) continue;
      let identity: ActivationFence | null = null;
      const fence = this.reservationFence(meta, candidate);
      if (candidate.activation_id !== null) {
        identity = this.activationFence(meta, candidate);
      } else {
        identity = await this.env.ENROLLMENT_TOKEN.get(
          this.env.ENROLLMENT_TOKEN.idFromString(candidate.token_do_id),
        ).readPreparedIdentity(fence);
      }
      if (identity === null || !this.validActivation(identity) ||
          identity.accountId !== fence.accountId || identity.accountGeneration !== fence.accountGeneration ||
          identity.reservationId !== fence.reservationId || identity.tokenDoId !== fence.tokenDoId ||
          identity.tokenGeneration !== fence.tokenGeneration ||
          identity.gatewayId !== access.gatewayId || identity.gatewayGeneration !== access.gatewayGeneration) continue;
      const exact = identity;
      return this.ctx.storage.transactionSync(() => {
        const current = this.meta();
        const row = this.exactReservation(fence);
        if (this.terminalOperation() !== null || this.erased || current === null ||
            current.account_id !== meta.account_id || current.generation !== meta.generation ||
            row === null || !this.neverMediaReservation(row) ||
            (row.activation_id !== null && !this.sameActivation(row, exact))) return false;
        // This reservation cannot qualify or activate after the fence, even
        // when a prior RPC reply arrives after the reset has started.
        this.ctx.storage.sql.exec(
          "UPDATE reservations SET state='CANCELLED' WHERE reservation_id=? AND token_generation=?",
          row.reservation_id, row.token_generation,
        );
        return true;
      });
    }
    return false;
  }

  /** A media-latched reservation whose gateway has already been erased under a
   * recorded terminal proof. Mirrors, deliberately field for field, the escape
   * that `account_blocks_weak_media_reservation_delete` already encodes for a
   * gateway-bearing row, so this can never permit a delete the trigger aborts.
   * Narrow on purpose: it is consulted only by the ordinary token cleanup. */
  private revokedMediaReservation(row: ReservationRow): boolean {
    // Same inventory-baseline authority `neverMediaReservation` requires: an
    // account whose baseline is unknown or belongs to another deployment
    // cannot certify any ordinary cleanup, proof or no proof.
    const baseline = this.inventoryQualification();
    return baseline?.state === "COMPLETE" && baseline.baseline_id !== null &&
      inventoryBaselineId(this.env) === baseline.baseline_id &&
      row.media_proof_required === 1 && row.gateway_id !== null &&
      row.terminal_gateway_verified === 1 &&
      row.terminal_gateway_proof_json !== null &&
      row.terminal_directory_proof_json !== null &&
      validTerminalReservation(row);
  }

  private neverMediaReservation(row: ReservationRow): boolean {
    const baseline = this.inventoryQualification();
    return baseline?.state === "COMPLETE" && inventoryBaselineId(this.env) === baseline.baseline_id &&
      baseline.baseline_id !== null && validTerminalReservation(row) &&
      row.media_proof_required === 0 && row.prepared_activation_id === null;
  }

  cancelReservation(input: ReservationFence): boolean {
    this.assertOperationMutable();
    return this.ctx.storage.transactionSync(() => {
      if (this.terminalOperation() !== null) return false;
      if (this.erased || this.meta() === null) return true;
      const meta = this.meta();
      if (
        meta === null ||
        meta.account_id !== input.accountId ||
        meta.generation !== input.accountGeneration
      ) {
        return false;
      }
      const row = this.exactReservation(input);
      if (row === null) return true;
      const terminalState = row.state === "PENDING" ? "CANCELLED" : row.state;
      this.ctx.storage.sql.exec(
        `UPDATE reservations SET state = ?, token_terminal = 1
         WHERE reservation_id = ? AND token_generation = ?`,
        terminalState,
        input.reservationId,
        input.tokenGeneration,
      );
      return true;
    });
  }

  markTokenTerminal(input: ReservationFence): boolean {
    return this.cancelReservation(input);
  }

  async recordOrdinaryTokenCleanup(proof: OrdinaryTokenCleanup): Promise<OrdinaryTokenProofResult> {
    return this.withOperationMaintenance(() => this.recordOrdinaryTokenCleanupMaintenance(proof));
  }

  private async recordOrdinaryTokenCleanupMaintenance(proof: OrdinaryTokenCleanup): Promise<OrdinaryTokenProofResult> {
    this.assertOperationMutable();
    const result = this.ctx.storage.transactionSync((): OrdinaryTokenProofResult => {
      if (this.terminalOperation() !== null) return "TERMINAL_FENCED";
      const meta = this.meta();
      if (this.erased || meta === null) return "ALREADY_GONE";
      if (proof.purpose !== "ordinary_reset" || proof.payloadAbsent !== true ||
          proof.accountId !== meta.account_id || proof.accountGeneration !== meta.generation) return "MISMATCH";
      const row = this.exactReservation(proof);
      if (row === null) return "ALREADY_GONE";
      // A media-latched reservation is normally uncleanable here. The one
      // exception is a reservation whose gateway has already been erased under
      // a recorded terminal proof: that is exactly the condition
      // `account_blocks_weak_media_reservation_delete` permits a DELETE for,
      // and it is how the single-gateway revoke hands the row's disposal to
      // the token, which owns the token's own lifetime.
      const revoked = this.revokedMediaReservation(row);
      if (!revoked && !this.neverMediaReservation(row)) return "MISMATCH";
      const prepared = proof.preparedGateway;
      if (prepared === undefined) {
        if (revoked || !this.removeOrdinaryUnusedReservation(row)) {
          return "MISMATCH";
        }
      } else {
        const exact = { ...proof, ...prepared };
        // A revoked reservation is still ACTIVE_GATEWAY: `purge` answered from
        // the gateway tombstone and so never ran `fenceOrdinaryGateway`, which
        // is what CANCELs an ordinary one.
        if (!this.validActivation(exact) || prepared.accountId !== meta.account_id ||
            prepared.accountGeneration !== meta.generation ||
            (row.state !== "CANCELLED" &&
              !(revoked && row.state === "ACTIVE_GATEWAY")) ||
            (row.activation_id !== null && !this.sameActivation(row, exact))) return "MISMATCH";
        this.ctx.storage.sql.exec("DELETE FROM reservations WHERE reservation_id=? AND token_generation=?",
          row.reservation_id, row.token_generation);
      }
      return "RECORDED";
    });
    if (result === "RECORDED") await this.scheduleCombinedAlarm(Date.now());
    return result;
  }

  async recordOrdinaryTokenProof(proof: TerminalTokenProof): Promise<OrdinaryTokenProofResult> {
    return this.withOperationMaintenance(() => this.recordOrdinaryTokenProofMaintenance(proof));
  }

  private async recordOrdinaryTokenProofMaintenance(proof: TerminalTokenProof): Promise<OrdinaryTokenProofResult> {
    this.assertOperationMutable();
    const now = Date.now();
    const result = this.ctx.storage.transactionSync((): OrdinaryTokenProofResult => {
      if (this.terminalOperation() !== null) return "TERMINAL_FENCED";
      if (this.erased) return "ALREADY_GONE";
      const meta = this.meta();
      if (meta === null) return "ALREADY_GONE";
      if (meta.account_id !== proof.accountId ||
          meta.generation !== proof.accountGeneration) {
        return "MISMATCH";
      }
      const row = this.exactReservation(proof);
      if (row === null) return "ALREADY_GONE";
      const expected: TerminalTokenWork = {
        ...this.reservationFence(meta, row),
        verified: false,
        proofSnapshot: null,
      };
      if (!sameTerminalTokenProof(expected, proof, row.reservation_id)) {
        return "MISMATCH";
      }
      const removed = proof.preparedGateway === undefined
        ? this.removeOrdinaryUnusedReservation(row)
        : this.removeOrdinaryPreparedReservation(row, proof.preparedGateway);
      return removed ? "RECORDED" : "MISMATCH";
    });
    if (result === "RECORDED") await this.scheduleCombinedAlarm(now);
    return result;
  }

  private removeOrdinaryUnusedReservation(
    row: ReservationRow,
  ): boolean {
    const changed = this.ctx.storage.sql.exec(
      `DELETE FROM reservations
       WHERE reservation_id = ? AND token_do_id = ? AND token_generation = ?
         AND state IN ('PENDING', 'CANCELLED', 'EXPIRED')
         AND activation_id IS NULL AND gateway_id IS NULL
         AND gateway_generation IS NULL`,
      row.reservation_id,
      row.token_do_id,
      row.token_generation,
    );
    changed.toArray();
    return changed.rowsWritten > 0;
  }

  private removeOrdinaryPreparedReservation(
    row: ReservationRow,
    proof: TerminalPreparedGatewayProof,
  ): boolean {
    if (!isUuid(proof.activationId) ||
        !isGatewayId(proof.gatewayId) || !isUuid(proof.gatewayGeneration)) {
      return false;
    }
    const expected = {
      ...proof,
      reservationId: row.reservation_id,
      tokenDoId: row.token_do_id,
      tokenGeneration: row.token_generation,
      verified: false,
      directoryProofSnapshot: null,
      gatewayProofSnapshot: null,
      expectedMedia: reservationMediaExpectation(row),
    } satisfies TerminalGatewayWork;
    if (!sameTerminalDirectoryProof(expected, proof.directoryProof,
      proof.directoryProof.currentOperationId) ||
        !sameTerminalGatewayProof(expected, proof.gatewayProof,
          proof.gatewayProof.currentOperationId)) return false;
    const activationValues = [
      row.activation_id,
      row.gateway_id,
      row.gateway_generation,
    ];
    const present = activationValues.filter((value) => value !== null).length;
    if (present === 0) {
      const changed = this.ctx.storage.sql.exec(
        `DELETE FROM reservations
         WHERE reservation_id = ? AND token_do_id = ? AND token_generation = ?
           AND state IN ('PENDING', 'CANCELLED', 'EXPIRED')
           AND activation_id IS NULL AND gateway_id IS NULL
           AND gateway_generation IS NULL`,
        row.reservation_id,
        row.token_do_id,
        row.token_generation,
      );
      changed.toArray();
      return changed.rowsWritten > 0;
    }
    if (present !== activationValues.length ||
        row.activation_id !== proof.activationId ||
        row.gateway_id !== proof.gatewayId ||
        row.gateway_generation !== proof.gatewayGeneration) {
      return false;
    }
    const changed = this.ctx.storage.sql.exec(
      `DELETE FROM reservations
       WHERE reservation_id = ? AND token_do_id = ? AND token_generation = ?
         AND state IN ('ACTIVATING', 'ACTIVE_GATEWAY', 'CANCELLED', 'EXPIRED')
         AND activation_id = ? AND gateway_id = ? AND gateway_generation = ?`,
      row.reservation_id,
      row.token_do_id,
      row.token_generation,
      proof.activationId,
      proof.gatewayId,
      proof.gatewayGeneration,
    );
    changed.toArray();
    return changed.rowsWritten > 0;
  }

  /** Single-gateway "remove agent" for a media-latched reservation: records
   * the two terminal child proofs on the reservation and nothing else.
   *
   * The row is NOT deleted here. It must survive until the enrollment token is
   * invalidated, because tokens are only ever enumerated from `reservations`:
   * deleting first and invalidating afterwards leaves a crash in between with
   * an orphaned, permanently CLAIMED token DO that nothing will ever visit
   * again. The token's own ordinary cleanup removes the row
   * (`recordOrdinaryTokenCleanup`), so one owner ends both together, and
   * `account_blocks_weak_media_reservation_delete` permits that delete
   * precisely because of the verification recorded here.
   *
   * The reservation must eventually go: `reservation_prepared_immutable` can
   * never let `media_proof_required` go back to 0, and a surviving latched
   * reservation fails `neverMediaReservation`, which would make the account
   * undeletable by the ordinary purge.
   *
   * Deliberately writes nothing to `terminal_account_deletions`: a single
   * gateway revoke must not fence the whole account. */
  async recordOrdinaryGatewayRevoke(
    input: OrdinaryGatewayRevoke,
  ): Promise<OrdinaryGatewayRevokeResult> {
    return this.withOperationMaintenance(() =>
      this.recordOrdinaryGatewayRevokeMaintenance(input));
  }

  private async recordOrdinaryGatewayRevokeMaintenance(
    input: OrdinaryGatewayRevoke,
  ): Promise<OrdinaryGatewayRevokeResult> {
    this.assertOperationMutable();
    const { fence, directoryProof, gatewayProof } = input;
    // Cheap refusals first, so a fenced or already-finished account never
    // makes a cross-object call.
    const early = this.ctx.storage.transactionSync(
      (): OrdinaryGatewayRevokeResult | null => {
        if (this.terminalOperation() !== null) return "TERMINAL_FENCED";
        const meta = this.meta();
        if (this.erased || meta === null) return "ALREADY_GONE";
        if (meta.account_id !== fence.accountId ||
            meta.generation !== fence.accountGeneration ||
            !this.validActivation(fence)) return "MISMATCH";
        return this.exactReservation(fence) === null ? "ALREADY_GONE" : null;
      },
    );
    if (early !== null) return early;
    // A well-formed proof is not evidence that anything was erased. Check the
    // supplied proof against what the gateway actually committed to its own
    // tombstone; `readTerminalGatewayProof` is read-only and calls nothing
    // back, so there is no re-entrancy with the worker awaiting this account.
    let committed: TerminalGatewayProof | null;
    try {
      committed = await this.env.GATEWAY_RELAY.getByName(fence.gatewayId)
        .readTerminalGatewayProof(accessFromActivationFence(fence));
    } catch (error) {
      void error;
      return "MISMATCH";
    }
    if (!sameCommittedGatewayProof(committed, gatewayProof)) return "MISMATCH";
    let result: OrdinaryGatewayRevokeResult;
    try {
      result = this.ctx.storage.transactionSync(
      (): OrdinaryGatewayRevokeResult => {
        if (this.terminalOperation() !== null) return "TERMINAL_FENCED";
        const meta = this.meta();
        if (this.erased || meta === null) return "ALREADY_GONE";
        if (meta.account_id !== fence.accountId ||
            meta.generation !== fence.accountGeneration ||
            !this.validActivation(fence)) return "MISMATCH";
        const row = this.exactReservation(fence);
        // Idempotent retry: the reservation is already gone.
        if (row === null) return "ALREADY_GONE";
        if (!this.sameActivation(row, fence)) return "MISMATCH";
        // The operation id is the activation id; both child proofs must carry
        // it, so a proof minted for another gateway or another incarnation
        // cannot be replayed here.
        const expected: TerminalGatewayWork = {
          ...fence,
          verified: false,
          directoryProofSnapshot: null,
          gatewayProofSnapshot: null,
          expectedMedia: reservationMediaExpectation(row),
        };
        if (!sameTerminalDirectoryProof(expected, directoryProof,
              fence.activationId) ||
            !sameTerminalGatewayProof(expected, gatewayProof,
              fence.activationId)) return "MISMATCH";
        // The same cross-check the account-wide round applies: the proof must
        // be about THIS gateway's admission epoch, not a stale replay.
        if (row.media_proof_required === 1 &&
            (gatewayProof.mediaAbsence?.mediaAdmissionEpoch !==
                row.media_admission_epoch ||
              gatewayProof.mediaAbsence.qualificationId !==
                row.media_qualification_id)) {
          return "MISMATCH";
        }
        // Record only. The row must SURVIVE until the enrollment token is
        // invalidated, so that one owner — the token's own ordinary cleanup —
        // ends the reservation and the token together. Deleting here and
        // invalidating afterwards orphans the token DO forever on a crash in
        // between, because tokens are only ever enumerated from `reservations`.
        const recorded = this.ctx.storage.sql.exec(
          `UPDATE reservations SET terminal_gateway_verified = 1,
               terminal_directory_proof_json = ?, terminal_gateway_proof_json = ?
           WHERE reservation_id = ? AND token_do_id = ? AND token_generation = ?
             AND activation_id = ? AND gateway_id = ? AND gateway_generation = ?`,
          JSON.stringify(directoryProof),
          JSON.stringify(gatewayProof),
          fence.reservationId,
          fence.tokenDoId,
          fence.tokenGeneration,
          fence.activationId,
          fence.gatewayId,
          fence.gatewayGeneration,
        );
        recorded.toArray();
        // `transactionSync` rolls back only on a throw, so a refused path must
        // throw rather than return: returning here would commit a verification
        // claim whose write never landed.
        if (recorded.rowsWritten === 0) throw new OrdinaryRevokeMismatch();
        return "RECORDED";
      },
      );
    } catch (error) {
      if (!(error instanceof OrdinaryRevokeMismatch)) throw error;
      return "MISMATCH";
    }
    if (result === "RECORDED") await this.scheduleCombinedAlarm(Date.now());
    return result;
  }

  markGatewayTerminal(input: ActivationFence): boolean {
    this.assertOperationMutable();
    return this.ctx.storage.transactionSync(() => {
      if (this.terminalOperation() !== null) return false;
      if (this.erased || this.meta() === null) return true;
      const meta = this.meta();
      if (
        meta === null ||
        meta.account_id !== input.accountId ||
        meta.generation !== input.accountGeneration
      ) {
        return false;
      }
      const row = this.exactReservation(input);
      if (row === null) return true;
      if (!this.sameActivation(row, input)) return false;
      this.ctx.storage.sql.exec(
        `UPDATE reservations
         SET state = 'CANCELLED', gateway_terminal = 1
         WHERE reservation_id = ? AND token_generation = ?`,
        input.reservationId,
        input.tokenGeneration,
      );
      return true;
    });
  }

  ownsGateway(accountId: string, gatewayId: string): boolean {
    return this.getActiveGateway(accountId, gatewayId) !== null;
  }

  getActiveGateway(accountId: string, gatewayId: string): GatewayAccess | null {
    this.admitAccount(accountId);
    const gatewayControl = this.gatewayOperation(gatewayId);
    const observedControl = gatewayControl.inspect();
    if (observedControl.state === "UNKNOWN") throw new OperationUnavailableError();
    if (observedControl.control !== null) gatewayControl.admission();
    if (this.terminalOperation() !== null) return null;
    const meta = this.meta();
    if (meta === null || meta.state !== "ACTIVE" || meta.account_id !== accountId) {
      return null;
    }
    const row = this.ctx.storage.sql
      .exec<{ gateway_id: string; gateway_generation: string }>(
        `SELECT gateway_id, gateway_generation FROM reservations
         WHERE state = 'ACTIVE_GATEWAY' AND gateway_id = ?`,
        gatewayId,
      )
      .toArray()[0];
    return row === undefined
      ? null
      : {
          accountId,
          accountGeneration: meta.generation,
          gatewayId: row.gateway_id,
          gatewayGeneration: row.gateway_generation,
        };
  }

  getGatewayForDeletion(accountId: string, gatewayId: string): ActivationFence | null {
    if (this.terminalOperation() !== null) return null;
    const meta = this.meta();
    if (meta === null || meta.account_id !== accountId) return null;
    const row = this.ctx.storage.sql
      .exec<ReservationRow>(
        `SELECT reservation_id, token_do_id, token_generation, state,
                expires_at, activation_id, gateway_id, gateway_generation,
                token_terminal, gateway_terminal, terminal_token_verified,
                terminal_gateway_verified, terminal_token_proof_json,
                terminal_directory_proof_json, terminal_gateway_proof_json,
                media_proof_required,media_admission_epoch,
                media_qualification_id,
                  prepared_activation_id,prepared_gateway_id,prepared_gateway_generation,
                cleanup_attempts, cleanup_next_at,
                created_at
         FROM reservations WHERE gateway_id = ?`,
        gatewayId,
      )
      .toArray()[0];
    if (
      row === undefined ||
      row.activation_id === null ||
      row.gateway_id === null ||
      row.gateway_generation === null
    ) {
      return null;
    }
    return this.activationFence(meta, row);
  }

  listGateways(accountId: string): Array<GatewayAccess & { createdAt: number }> {
    this.admitAccount(accountId);
    if (this.terminalOperation() !== null) return [];
    const meta = this.meta();
    if (meta === null || meta.state !== "ACTIVE" || meta.account_id !== accountId) {
      return [];
    }
    return this.ctx.storage.sql
      .exec<{
        gateway_id: string;
        gateway_generation: string;
        created_at: number;
      }>(
        `SELECT gateway_id, gateway_generation, created_at FROM reservations
         WHERE state = 'ACTIVE_GATEWAY' ORDER BY created_at, gateway_id`,
      )
      .toArray()
      .filter((row) => {
        const scoped = this.gatewayOperation(row.gateway_id);
        const inspection = scoped.inspect();
        if (inspection.state === "UNKNOWN") throw new OperationUnavailableError();
        if (inspection.control?.mode === "retired") return false;
        if (inspection.control !== null) scoped.admission();
        return true;
      })
      .map((row) => ({
        accountId,
        accountGeneration: meta.generation,
        gatewayId: row.gateway_id,
        gatewayGeneration: row.gateway_generation,
        createdAt: row.created_at,
      }));
  }

  consumeAppRate(input: {
    accountId: string;
    kind: "read" | "write";
  }): AccountRateResult {
    this.assertOperationMutable();
    const terminal = this.terminalOperation();
    if (terminal !== null && terminal.account_id === input.accountId) {
      return { allowed: false, retryAfter: 1, deleting: false, terminal: true };
    }
    const meta = this.meta();
    if (meta === null || meta.account_id !== input.accountId) {
      return { allowed: true, retryAfter: 0, deleting: false, terminal: false };
    }
    if (meta.state !== "ACTIVE") {
      return { allowed: false, retryAfter: 1, deleting: true, terminal: false };
    }
    const now = Date.now();
    const result = this.ctx.storage.transactionSync(() =>
      this.consumeWindow(
        input.kind === "read" ? "app_read" : "app_write",
        now,
        APP_RATE_WINDOW_MS,
        input.kind === "read" ? APP_READ_RATE_LIMIT : APP_WRITE_RATE_LIMIT,
      ),
    );
    return { ...result, deleting: false, terminal: false };
  }

  beginDeletion(
    accountId: string,
    expectedGeneration: string,
  ): AccountDeletionWork {
    this.assertOperationMutable();
    if (!isUuid(accountId)) throw new Error("invalid_account_id");
    if (!isUuid(expectedGeneration)) throw new Error("invalid_account_generation");
    return this.ctx.storage.transactionSync(() => {
    const terminal = this.terminalOperation();
    if (terminal !== null) {
      if (terminal.account_id !== accountId) throw new Error("account_access_denied");
      return {
        exists: false,
        state: "DELETED",
        accountGeneration: terminal.account_generation ?? undefined,
        tokens: [],
        gateways: [],
      };
    }
    if (this.erased) {
      if (this.deletedGeneration !== expectedGeneration) {
        return {
          exists: false,
          state: "PRECONDITION_FAILED",
          accountGeneration: this.deletedGeneration ?? undefined,
          tokens: [],
          gateways: [],
        };
      }
      return {
        exists: false,
        state: "DELETED",
        accountGeneration: this.deletedGeneration ?? undefined,
        tokens: [],
        gateways: [],
      };
    }
    const meta = this.meta();
    if (meta === null) {
      return { exists: false, state: "ABSENT", tokens: [], gateways: [] };
    }
    if (meta.account_id !== accountId) throw new Error("account_access_denied");
    if (meta.generation !== expectedGeneration) {
      return {
        exists: true,
        state: "PRECONDITION_FAILED",
        accountGeneration: meta.generation,
        tokens: [],
        gateways: [],
      };
    }
    if (meta.state === "ACTIVE") {
      this.ctx.storage.sql.exec(
        "UPDATE account_meta SET state = 'DELETING' WHERE singleton = 1 AND generation = ?",
        meta.generation,
      );
      meta.state = "DELETING";
    }
    const rows = this.reservations();
    return {
      exists: true,
      state: "DELETING",
      accountGeneration: meta.generation,
      tokens: rows
        .filter((row) => row.token_terminal === 0)
        .map((row) => this.reservationFence(meta, row)),
      gateways: rows.flatMap((row) =>
        (row.state === "ACTIVATING" || row.state === "ACTIVE_GATEWAY") &&
        row.activation_id !== null &&
        row.gateway_id !== null &&
        row.gateway_generation !== null
          ? [this.activationFence(meta, row)]
          : [],
      ),
    };
    });
  }

  async finishDeletion(input: {
    accountId: string;
    accountGeneration: string;
  }): Promise<boolean> {
    return this.withOperationMaintenance(() => this.finishDeletionMaintenance(input));
  }

  private async finishDeletionMaintenance(input: {
    accountId: string;
    accountGeneration: string;
  }): Promise<boolean> {
    this.assertOperationMutable();
    if (this.terminalOperation() !== null) return false;
    if (this.erased) return this.deletedGeneration === input.accountGeneration;
    const meta = this.meta();
    if (
      meta === null ||
      meta.account_id !== input.accountId ||
      meta.generation !== input.accountGeneration ||
      meta.state !== "DELETING"
    ) {
      return false;
    }
    if (this.inventoryQualification()?.state !== "COMPLETE" ||
        this.reservations().some((row) => !this.neverMediaReservation(row))) return false;
    const incomplete = this.ctx.storage.sql
      .exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM reservations
         WHERE token_terminal = 0
            OR state IN ('PENDING', 'ACTIVATING', 'ACTIVE_GATEWAY')
            OR (gateway_id IS NOT NULL AND gateway_terminal = 0)`,
      )
      .one().count;
    if (incomplete !== 0) throw new Error("account_deletion_incomplete");
    const deletedAt = Date.now();
    this.ctx.storage.transactionSync(() => {
      if (this.terminalOperation() !== null) {
        throw new Error("account_terminally_deleted");
      }
      const current = this.meta();
      if (
        current === null ||
        current.account_id !== input.accountId ||
        current.generation !== input.accountGeneration ||
        current.state !== "DELETING"
      ) {
        throw new Error("account_deletion_lifecycle_changed");
      }
      if (this.inventoryQualification()?.state !== "COMPLETE" ||
          this.reservations().some((row) => !this.neverMediaReservation(row))) {
        throw new Error("ordinary_inventory_unqualified");
      }
      const remaining = this.ctx.storage.sql
        .exec<{ count: number }>(
          `SELECT COUNT(*) AS count FROM reservations
           WHERE token_terminal = 0
              OR state IN ('PENDING', 'ACTIVATING', 'ACTIVE_GATEWAY')
              OR (gateway_id IS NOT NULL AND gateway_terminal = 0)`,
        )
        .one().count;
      if (remaining !== 0) throw new Error("account_deletion_incomplete");
      this.ctx.storage.sql.exec("DELETE FROM rate_windows");
      this.ctx.storage.sql.exec("DELETE FROM reservations");
      this.ctx.storage.sql.exec("DELETE FROM account_meta");
      this.ctx.storage.sql.exec(
        `INSERT INTO account_tombstones (singleton, generation, deleted_at)
         VALUES (1, ?, ?) ON CONFLICT(singleton) DO UPDATE SET
           generation = excluded.generation, deleted_at = excluded.deleted_at`,
        meta.generation,
        deletedAt,
      );
    });
    await this.ctx.storage.deleteAlarm();
    this.erased = true;
    this.deletedGeneration = meta.generation;
    return true;
  }

  async alarm(): Promise<void> {
    return this.withOperationMaintenance(() => this.alarmMaintenance());
  }

  private async alarmMaintenance(): Promise<void> {
    this.assertOperationMutable();
    if (!this.schemaReady) this.migrate();
    const now = Date.now();
    await this.cleanupExpiredReservations(now);
    const operationId = this.claimAutomaticTerminalRound(now);
    if (operationId !== null) await this.runTerminalRound(operationId);
    await this.scheduleCombinedAlarm(Date.now());
  }

  inspect(accountId: string): {
    gateways: number;
    pending: number;
    deleting: boolean;
  } {
    if (this.terminalOperation()?.account_id === accountId) {
      return { gateways: 0, pending: 0, deleting: false };
    }
    if (this.erased) return { gateways: 0, pending: 0, deleting: false };
    const meta = this.meta();
    if (meta === null || meta.account_id !== accountId) {
      return { gateways: 0, pending: 0, deleting: false };
    }
    return {
      gateways: this.countActiveGateways(),
      pending: this.countPending(Date.now()),
      deleting: meta.state === "DELETING",
    };
  }

  private async runTerminalRound(
    operationId: string,
  ): Promise<TerminalPurgeStatus> {
    const active = this.activeTerminalRound;
    if (active !== null) {
      if (active.operationId !== operationId) {
        throw new Error("terminal_operation_mismatch");
      }
      return active.response;
    }
    let holder: NonNullable<RelayAccount["activeTerminalRound"]> | null = null;
    let pendingRpc: Promise<void> | null = null;
    const response = (async () => {
      try {
        const store: TerminalPurgeStore = {
          loadWork: (expectedOperationId) =>
            this.loadTerminalWork(expectedOperationId),
          markTokenVerified: (expectedOperationId, expected, proof) =>
            this.markTerminalTokenVerified(expectedOperationId, expected, proof),
          markGatewayVerified: (
            expectedOperationId,
            expected,
            directoryProof,
            gatewayProof,
          ) => this.markTerminalGatewayVerified(
            expectedOperationId,
            expected,
            directoryProof,
            gatewayProof,
          ),
          markInventoryUnqualified: (expectedOperationId) =>
            this.markTerminalInventoryUnqualified(expectedOperationId),
          finishOrPause: (expectedOperationId, transientFailure) =>
            this.finishOrPauseTerminal(expectedOperationId, transientFailure),
        };
        const result = await runTerminalPurgeRound(this.env, store, operationId);
        pendingRpc = result.pendingRpc;
        if (pendingRpc !== null) {
          const drain = pendingRpc.finally(async () => {
            if (holder !== null && this.activeTerminalRound === holder) {
              this.activeTerminalRound = null;
            }
            await this.scheduleCombinedAlarm(Date.now());
          });
          this.ctx.waitUntil(drain);
        }
        const status = result.status ??
          this.finishOrPauseTerminal(operationId, true);
        if (pendingRpc === null && holder !== null &&
            this.activeTerminalRound === holder) {
          this.activeTerminalRound = null;
        }
        await this.scheduleCombinedAlarm(Date.now(), true);
        return status;
      } catch (error) {
        if (pendingRpc === null && holder !== null &&
            this.activeTerminalRound === holder) {
          this.activeTerminalRound = null;
        }
        throw error;
      }
    })();
    holder = { operationId, response };
    this.activeTerminalRound = holder;
    return response;
  }

  private loadTerminalWork(operationId: string): TerminalWorkSnapshot | null {
    const operation = this.terminalOperation();
    if (operation === null || operation.operation_id !== operationId ||
        operation.state !== "PURGING") {
      return null;
    }
    const rows = this.reservations();
    if (operation.account_generation === null) {
      if (rows.length !== 0) this.markTerminalInventoryUnqualified(operationId);
      return {
        accountId: operation.account_id,
        operationId,
        tokens: [],
        gateways: [],
      };
    }
    const validRows = rows.filter((row) => {
      const valid = validTerminalReservation(row);
      if (!valid) this.markTerminalInventoryUnqualified(operationId);
      return valid;
    });
    return {
      accountId: operation.account_id,
      operationId,
      tokens: validRows.map((row) => {
        const proofSnapshot = parseTerminalTokenProof(
          row.terminal_token_proof_json,
        );
        return {
          accountId: operation.account_id,
          accountGeneration: operation.account_generation!,
          reservationId: row.reservation_id,
          tokenDoId: row.token_do_id,
          tokenGeneration: row.token_generation,
          // "Verified" has to mean verified FOR THIS OPERATION. A proof
          // recorded by something else — a single-gateway revoke, whose
          // proofs carry the ACTIVATION id — would otherwise make the round
          // skip the child while `terminalChildSnapshots` rejects the stored
          // proof over its operation id, and the operation could never finish.
          verified: row.terminal_token_verified !== 0 &&
            proofSnapshot !== null &&
            proofSnapshot.currentOperationId === operationId,
          proofSnapshot,
          expectedMedia: reservationMediaExpectation(row),
        };
      }),
      gateways: validRows.flatMap((row) => {
        if (row.activation_id === null || row.gateway_id === null ||
            row.gateway_generation === null) return [];
        const directoryProofSnapshot = parseTerminalDirectoryProof(
          row.terminal_directory_proof_json,
        );
        const gatewayProofSnapshot = parseTerminalGatewayProof(
          row.terminal_gateway_proof_json,
        );
        return [{
          accountId: operation.account_id,
          accountGeneration: operation.account_generation!,
          reservationId: row.reservation_id,
          tokenDoId: row.token_do_id,
          tokenGeneration: row.token_generation,
          activationId: row.activation_id,
          gatewayId: row.gateway_id,
          gatewayGeneration: row.gateway_generation,
          // Both proofs, because `terminalChildSnapshots` demands both carry
          // this operation id; a snapshot this round cannot rebuild must be
          // re-earned, not skipped.
          verified: row.terminal_gateway_verified !== 0 &&
            directoryProofSnapshot !== null && gatewayProofSnapshot !== null &&
            directoryProofSnapshot.currentOperationId === operationId &&
            gatewayProofSnapshot.currentOperationId === operationId,
          directoryProofSnapshot,
          gatewayProofSnapshot,
          expectedMedia: reservationMediaExpectation(row),
        }];
      }),
    };
  }

  private markTerminalTokenVerified(
    operationId: string,
    expected: TerminalTokenWork,
    proof: TerminalTokenProof,
  ): boolean {
    if (!sameTerminalTokenProof(expected, proof, operationId)) return false;
    if (this.terminalCheckpointFailure === "token") {
      this.terminalCheckpointFailure = null;
      return false;
    }
    return this.ctx.storage.transactionSync(() => {
      const operation = this.terminalOperation();
      if (operation?.operation_id !== operationId ||
          operation.state !== "PURGING") return false;
      const row = this.exactReservation(expected);
      if (row === null || !tokenProofMatchesPrepared(row, proof)) return false;
      this.ctx.storage.sql.exec(
        `UPDATE reservations SET terminal_token_verified = 1,
             terminal_token_proof_json = ?
         WHERE reservation_id = ? AND token_do_id = ? AND token_generation = ?`,
        JSON.stringify(proof),
        expected.reservationId,
        expected.tokenDoId,
        expected.tokenGeneration,
      );
      return true;
    });
  }

  private markTerminalGatewayVerified(
    operationId: string,
    expected: TerminalGatewayWork,
    directoryProof: TerminalDirectoryProof,
    gatewayProof: TerminalGatewayProof,
  ): boolean {
    if (!sameTerminalDirectoryProof(expected, directoryProof, operationId) ||
        !sameTerminalGatewayProof(expected, gatewayProof, operationId)) {
      return false;
    }
    if (this.terminalCheckpointFailure === "gateway") {
      this.terminalCheckpointFailure = null;
      return false;
    }
    return this.ctx.storage.transactionSync(() => {
      const operation = this.terminalOperation();
      if (operation?.operation_id !== operationId ||
          operation.state !== "PURGING") return false;
      const row = this.exactReservation(expected);
      if (row === null || !this.sameActivation(row, expected)) return false;
      if (row.media_proof_required === 1 &&
          (gatewayProof.mediaAbsence?.mediaAdmissionEpoch !==
              row.media_admission_epoch ||
            gatewayProof.mediaAbsence.qualificationId !==
              row.media_qualification_id)) {
        return false;
      }
      this.ctx.storage.sql.exec(
        `UPDATE reservations SET terminal_gateway_verified = 1,
             terminal_directory_proof_json = ?, terminal_gateway_proof_json = ?
         WHERE reservation_id = ? AND token_do_id = ? AND token_generation = ?
           AND activation_id = ? AND gateway_id = ? AND gateway_generation = ?`,
        JSON.stringify(directoryProof),
        JSON.stringify(gatewayProof),
        expected.reservationId,
        expected.tokenDoId,
        expected.tokenGeneration,
        expected.activationId,
        expected.gatewayId,
        expected.gatewayGeneration,
      );
      return true;
    });
  }

  private markTerminalInventoryUnqualified(operationId: string): void {
    this.ctx.storage.sql.exec(
      `UPDATE terminal_account_deletions SET proof_unqualified = 1
       WHERE singleton = 1 AND operation_id = ? AND state = 'PURGING'`,
      operationId,
    );
  }

  private finishOrPauseTerminal(
    operationId: string,
    transientFailure: boolean,
  ): TerminalPurgeStatus {
    if (this.terminalFinishFailure) {
      this.terminalFinishFailure = false;
      throw new Error("test_injected_terminal_finish_failure");
    }
    return this.ctx.storage.transactionSync(() => {
      let operation = this.terminalOperation();
      if (operation === null || operation.operation_id !== operationId) {
        throw new Error("terminal_operation_missing");
      }
      if (operation.state === "COMPLETED") return this.terminalStatus(operation);
      const actualTokens = this.ctx.storage.sql
        .exec<{ count: number }>("SELECT COUNT(*) AS count FROM reservations")
        .one().count;
      const actualGateways = this.ctx.storage.sql
        .exec<{ count: number }>(
          `SELECT COUNT(*) AS count FROM reservations
           WHERE gateway_id IS NOT NULL`,
        )
        .one().count;
      const unverifiedTokens = this.ctx.storage.sql
        .exec<{ count: number }>(
          `SELECT COUNT(*) AS count FROM reservations
           WHERE terminal_token_verified = 0`,
        )
        .one().count;
      const unverifiedGateways = this.ctx.storage.sql
        .exec<{ count: number }>(
          `SELECT COUNT(*) AS count FROM reservations
           WHERE gateway_id IS NOT NULL AND terminal_gateway_verified = 0`,
        )
        .one().count;
      const qualification = this.inventoryQualification();
      const countsMatch = actualTokens === operation.expected_token_count &&
        actualGateways === operation.expected_gateway_count;
      if (!countsMatch) {
        this.markTerminalInventoryUnqualified(operationId);
        operation = this.terminalOperation() ?? operation;
      }
      const allKnownVerified = unverifiedTokens === 0 && unverifiedGateways === 0;
      const childSnapshots = allKnownVerified
        ? this.terminalChildSnapshots(operationId)
        : null;
      if (allKnownVerified && countsMatch && operation.proof_unqualified === 0 &&
          qualification?.state === "COMPLETE" &&
          operation.inventory_baseline_id !== null && childSnapshots !== null) {
        const verifiedAt = Date.now();
        this.ctx.storage.sql.exec("DELETE FROM rate_windows");
        this.ctx.storage.sql.exec("DELETE FROM account_meta");
        this.ctx.storage.sql.exec(
          `UPDATE terminal_account_deletions
           SET state = 'COMPLETED', verified_at = ?, next_retry_at = NULL,
               pending_reason = 'cleanup_pending', child_snapshots_json = ?
           WHERE singleton = 1 AND operation_id = ? AND state = 'PURGING'`,
          verifiedAt,
          JSON.stringify(childSnapshots),
          operationId,
        );
      } else if (transientFailure &&
          operation.automatic_attempts >= TERMINAL_MAX_AUTOMATIC_ROUNDS) {
        this.ctx.storage.sql.exec(
          `UPDATE terminal_account_deletions
           SET pending_reason = 'automatic_retries_exhausted', next_retry_at = NULL
           WHERE singleton = 1 AND operation_id = ? AND state = 'PURGING'`,
          operationId,
        );
      } else if (transientFailure) {
        const nextRetryAt = Date.now() + terminalRetryDelayMs(
          operation.automatic_attempts + 1,
        );
        this.ctx.storage.sql.exec(
          `UPDATE terminal_account_deletions
           SET pending_reason = 'cleanup_retry', next_retry_at = ?
           WHERE singleton = 1 AND operation_id = ? AND state = 'PURGING'`,
          nextRetryAt,
          operationId,
        );
      } else if (operation.proof_unqualified !== 0 ||
          qualification?.state !== "COMPLETE" || !countsMatch) {
        this.ctx.storage.sql.exec(
          `UPDATE terminal_account_deletions
           SET pending_reason = 'inventory_unqualified', next_retry_at = NULL
           WHERE singleton = 1 AND operation_id = ? AND state = 'PURGING'`,
          operationId,
        );
      } else if (operation.automatic_attempts >= TERMINAL_MAX_AUTOMATIC_ROUNDS) {
        this.ctx.storage.sql.exec(
          `UPDATE terminal_account_deletions
           SET pending_reason = 'automatic_retries_exhausted', next_retry_at = NULL
           WHERE singleton = 1 AND operation_id = ? AND state = 'PURGING'`,
          operationId,
        );
      } else {
        const nextRetryAt = Date.now() + terminalRetryDelayMs(
          operation.automatic_attempts + 1,
        );
        this.ctx.storage.sql.exec(
          `UPDATE terminal_account_deletions
           SET pending_reason = 'cleanup_pending', next_retry_at = ?
           WHERE singleton = 1 AND operation_id = ? AND state = 'PURGING'`,
          nextRetryAt,
          operationId,
        );
      }
      operation = this.terminalOperation() ?? operation;
      return this.terminalStatus(operation);
    });
  }

  private terminalChildSnapshots(
    operationId: string,
  ): TerminalAccountChildSnapshot[] | null {
    const operation = this.terminalOperation();
    if (operation === null || operation.operation_id !== operationId) return null;
    const snapshots: TerminalAccountChildSnapshot[] = [];
    for (const row of this.reservations()) {
      const token = parseTerminalTokenProof(row.terminal_token_proof_json);
      if (token === null || !tokenProofMatchesPrepared(row, token) || !sameTerminalTokenProof({
        accountId: operation.account_id,
        accountGeneration: operation.account_generation ?? "",
        reservationId: row.reservation_id,
        tokenDoId: row.token_do_id,
        tokenGeneration: row.token_generation,
        verified: true,
        proofSnapshot: token,
      }, token, operationId)) return null;
      snapshots.push({ type: "token", proof: token });
      if (row.gateway_id !== null && row.activation_id !== null &&
          row.gateway_generation !== null) {
        const directory = parseTerminalDirectoryProof(
          row.terminal_directory_proof_json,
        );
        const gateway = parseTerminalGatewayProof(
          row.terminal_gateway_proof_json,
        );
        const expected: TerminalGatewayWork = {
          accountId: operation.account_id,
          accountGeneration: operation.account_generation ?? "",
          reservationId: row.reservation_id,
          tokenDoId: row.token_do_id,
          tokenGeneration: row.token_generation,
          activationId: row.activation_id,
          gatewayId: row.gateway_id,
          gatewayGeneration: row.gateway_generation,
          verified: true,
          directoryProofSnapshot: directory,
          gatewayProofSnapshot: gateway,
          expectedMedia: reservationMediaExpectation(row),
        };
        if (directory === null || gateway === null ||
            !sameTerminalDirectoryProof(expected, directory, operationId) ||
            !sameTerminalGatewayProof(expected, gateway, operationId) ||
            (row.media_proof_required === 1 &&
              (gateway.mediaAbsence?.mediaAdmissionEpoch !==
                  row.media_admission_epoch ||
                gateway.mediaAbsence.qualificationId !==
                  row.media_qualification_id))) return null;
        snapshots.push({
          type: "gateway",
          activationId: row.activation_id,
          directoryProof: directory,
          gatewayProof: gateway,
        });
      }
    }
    return parseTerminalAccountSnapshots(JSON.stringify(snapshots), operation);
  }

  private claimAutomaticTerminalRound(now: number): string | null {
    if (this.activeTerminalRound !== null) return null;
    return this.ctx.storage.transactionSync(() => {
      const operation = this.terminalOperation();
      if (operation === null || operation.state !== "PURGING" ||
          operation.next_retry_at === null || operation.next_retry_at > now ||
          operation.pending_reason === "inventory_unqualified" ||
          operation.pending_reason === "automatic_retries_exhausted") {
        return null;
      }
      if (operation.automatic_attempts >= TERMINAL_MAX_AUTOMATIC_ROUNDS) {
        this.ctx.storage.sql.exec(
          `UPDATE terminal_account_deletions
           SET pending_reason = 'automatic_retries_exhausted', next_retry_at = NULL
           WHERE singleton = 1 AND operation_id = ?`,
          operation.operation_id,
        );
        return null;
      }
      const attempt = operation.automatic_attempts + 1;
      this.ctx.storage.sql.exec(
        `UPDATE terminal_account_deletions
         SET automatic_attempts = ?, pending_reason = 'cleanup_retry',
             next_retry_at = ?
         WHERE singleton = 1 AND operation_id = ? AND state = 'PURGING'`,
        attempt,
        now + terminalRetryDelayMs(attempt + 1),
        operation.operation_id,
      );
      return operation.operation_id;
    });
  }

  private async cleanupExpiredReservations(now: number): Promise<void> {
    if (this.terminalOperation() !== null) return;
    this.ctx.storage.transactionSync(() => {
      this.ctx.storage.sql.exec(
        `UPDATE reservations SET state = 'EXPIRED', cleanup_next_at = ?
         WHERE state = 'PENDING' AND expires_at <= ?`,
        now,
        now,
      );
    });
    const due = this.reservations()
      .filter((row) => row.state === "EXPIRED" &&
        row.cleanup_next_at !== null && row.cleanup_next_at <= now &&
        !this.activeExpiredCleanups.has(row.reservation_id))
      .slice(0, MAX_PENDING_ENROLLMENTS);
    for (const row of due) {
      const meta = this.meta();
      if (meta === null || this.terminalOperation() !== null) break;
      let tokenId: DurableObjectId;
      try {
        tokenId = this.env.ENROLLMENT_TOKEN.idFromString(row.token_do_id);
      } catch (error) {
        void error;
        this.pauseExpiredReservation(row, null);
        continue;
      }
      const cleanupKey = row.reservation_id;
      this.activeExpiredCleanups.add(cleanupKey);
      try {
        const fence = this.reservationFence(meta, row);
        const deadlineAt = Date.now() + TERMINAL_CHILD_RPC_BUDGET_MS;
        const result = await runBoundedCleanupRpc(
          this.env.ENROLLMENT_TOKEN.get(tokenId).cleanupExpired({
            ...fence,
            deadlineAt,
            // This account holds the row, so it can attest the latch the
            // gateway's terminal cleanup is allowed to adopt. Read FRESH, not
            // from the `due` snapshot: an earlier iteration's await reopened
            // the input gate, so the snapshot may be stale.
            //
            // A stale "no latch" here would be the dangerous case — the
            // gateway would mint an epoch this account had meanwhile latched
            // to a different one. It cannot happen: this path only ever
            // visits `state='EXPIRED'` rows, and an EXPIRED row always has
            // `expires_at <= now` (the only transitions into EXPIRED require
            // `state='PENDING' AND expires_at <= ?`). `recordMediaAdmission`
            // refuses such a row twice over — in its candidate filter and
            // again inside its own transaction — so no latch can land here.
            // The fresh read keeps the attestation honest regardless, and a
            // row that vanished across the await attests nothing: `undefined`
            // makes the gateway fail closed instead of trusting a stale row.
            expectedMedia: ((fresh) =>
              fresh === null ? undefined : reservationMediaExpectation(fresh))(
              this.exactReservation(fence),
            ),
          }),
          deadlineAt,
        );
        if (result.kind === "timeout") {
          this.pauseExpiredReservation(row, now);
          const drain = result.pending.finally(async () => {
            this.activeExpiredCleanups.delete(cleanupKey);
            if (this.terminalOperation() === null) {
              await this.scheduleCombinedAlarm(Date.now());
            }
          });
          this.ctx.waitUntil(drain);
          continue;
        }
        this.activeExpiredCleanups.delete(cleanupKey);
        if (result.kind === "error") {
          this.pauseExpiredReservation(row, now);
          continue;
        }
        const proof = result.value;
        if (this.terminalOperation() !== null) break;
        if (sameTerminalTokenProof(
          { ...fence, verified: false, proofSnapshot: null },
          proof,
          row.reservation_id,
        )) {
          this.ctx.storage.transactionSync(() => {
            if (this.terminalOperation() !== null) return;
            this.removeCleanedExpiredReservation(fence, proof);
          });
        } else if (proof.outcome === "UNQUALIFIED" ||
            proof.outcome === "MISMATCH") {
          this.pauseExpiredReservation(row, null);
        } else {
          this.pauseExpiredReservation(row, now);
        }
      } catch (error) {
        void error;
        this.activeExpiredCleanups.delete(cleanupKey);
        this.pauseExpiredReservation(row, now);
      }
    }
  }

  /** Disposes of an expired reservation whose token cleanup is verified.
   *
   * A row that never named a gateway goes away outright, as before. A row that
   * DOES name one used to end CANCELLED and stay resident for ever:
   * nothing revisits a CANCELLED row, so the account could
   * never certify `operationCoverageComplete` again. It can be removed exactly
   * when the token's proof carries the nested prepared-gateway proof for that
   * activation — that proof is the gateway's own committed tombstone. Without
   * it the gateway is a separate frozen child that still owes its own proof
   * (`tokenProofMatchesPrepared`), and the row must stay.
   *
   * Runs inside the caller's transaction. */
  private removeCleanedExpiredReservation(
    fence: ReservationFence,
    proof: TerminalTokenProof,
  ): void {
    if (this.exactReservation(fence) === null) return;
    this.ctx.storage.sql.exec(
      `UPDATE reservations SET state = 'CANCELLED', token_terminal = 1,
           cleanup_next_at = NULL
       WHERE reservation_id = ? AND token_do_id = ?
         AND token_generation = ? AND state = 'EXPIRED'`,
      fence.reservationId,
      fence.tokenDoId,
      fence.tokenGeneration,
    );
    const cancelled = this.exactReservation(fence);
    if (cancelled === null || cancelled.state !== "CANCELLED") return;
    if (cancelled.gateway_id === null) {
      this.ctx.storage.sql.exec(
        `DELETE FROM reservations
         WHERE reservation_id = ? AND token_do_id = ?
           AND token_generation = ? AND state = 'CANCELLED'
           AND gateway_id IS NULL AND token_terminal = 1`,
        fence.reservationId,
        fence.tokenDoId,
        fence.tokenGeneration,
      );
      return;
    }
    const prepared = proof.preparedGateway;
    if (prepared === undefined) return;
    // A latched row is deletable only under the escape
    // `account_blocks_weak_media_reservation_delete` encodes; recording the
    // gateway's own proof first is what satisfies it. Mirrors
    // `markTerminalGatewayVerified` field for field.
    if (cancelled.media_proof_required === 1 &&
        !this.recordCleanedExpiredGatewayProof(cancelled, prepared)) return;
    const current = this.exactReservation(fence);
    if (current === null) return;
    this.removeOrdinaryPreparedReservation(current, prepared);
  }

  /** Records the nested prepared-gateway proof of an expired reservation's
   * token cleanup on the row itself. Refuses on exactly the grounds
   * `markTerminalGatewayVerified` refuses, so no weaker evidence can ever
   * unlock the media-latched delete. */
  private recordCleanedExpiredGatewayProof(
    row: ReservationRow,
    prepared: TerminalPreparedGatewayProof,
  ): boolean {
    const expected: TerminalGatewayWork = {
      ...prepared,
      reservationId: row.reservation_id,
      tokenDoId: row.token_do_id,
      tokenGeneration: row.token_generation,
      verified: false,
      directoryProofSnapshot: null,
      gatewayProofSnapshot: null,
      expectedMedia: reservationMediaExpectation(row),
    };
    if (row.gateway_id !== prepared.gatewayId ||
        row.gateway_generation !== prepared.gatewayGeneration ||
        row.activation_id !== prepared.activationId ||
        !sameTerminalDirectoryProof(expected, prepared.directoryProof,
          prepared.directoryProof.currentOperationId) ||
        !sameTerminalGatewayProof(expected, prepared.gatewayProof,
          prepared.gatewayProof.currentOperationId) ||
        prepared.gatewayProof.mediaAbsence?.mediaAdmissionEpoch !==
          row.media_admission_epoch ||
        prepared.gatewayProof.mediaAbsence.qualificationId !==
          row.media_qualification_id) {
      return false;
    }
    const changed = this.ctx.storage.sql.exec(
      `UPDATE reservations SET terminal_gateway_verified = 1,
           terminal_directory_proof_json = ?, terminal_gateway_proof_json = ?
       WHERE reservation_id = ? AND token_do_id = ? AND token_generation = ?
         AND activation_id = ? AND gateway_id = ? AND gateway_generation = ?`,
      JSON.stringify(prepared.directoryProof),
      JSON.stringify(prepared.gatewayProof),
      row.reservation_id,
      row.token_do_id,
      row.token_generation,
      prepared.activationId,
      prepared.gatewayId,
      prepared.gatewayGeneration,
    );
    changed.toArray();
    return changed.rowsWritten > 0;
  }

  private pauseExpiredReservation(
    row: ReservationRow,
    retryFrom: number | null,
  ): void {
    const attempts = Math.min(row.cleanup_attempts + 1, 31);
    const next = retryFrom === null
      ? null
      : retryFrom + Math.min(300_000, 1_000 * 2 ** Math.min(attempts - 1, 8));
    this.ctx.storage.transactionSync(() => {
      if (this.terminalOperation() !== null) return;
      this.ctx.storage.sql.exec(
        `UPDATE reservations SET cleanup_attempts = ?, cleanup_next_at = ?
         WHERE reservation_id = ? AND token_do_id = ? AND token_generation = ?
           AND state = 'EXPIRED'`,
        attempts,
        next,
        row.reservation_id,
        row.token_do_id,
        row.token_generation,
      );
    });
  }

  private assertTestMode(): void {
    if (Reflect.get(this.env, "RELAY_TEST_MODE") !== "true") {
      throw new Error("test_rpc_unavailable");
    }
  }

  private startFreshLifecycle(accountId: string): void {
    if (this.terminalOperation() !== null) {
      throw new Error("account_terminally_deleted");
    }
    const createdAt = Date.now();
    const generation = crypto.randomUUID();
    this.ctx.storage.transactionSync(() => {
      this.applySchema(true);
      this.ctx.storage.sql.exec(
        `INSERT INTO account_meta
         (singleton, account_id, generation, state, created_at)
         VALUES (1, ?, ?, 'ACTIVE', ?)`,
        accountId,
        generation,
        createdAt,
      );
    });
    this.schemaReady = true;
    this.erased = false;
    this.deletedGeneration = null;
  }

  private migrate(force = false): void {
    this.assertOperationMutable();
    this.applySchema(force);
    this.schemaReady = true;
  }

  private hasTable(name: string): boolean {
    if (this.knownTables.has(name)) return true;
    const present = tableExists(this.ctx.storage.sql, name);
    if (present) this.knownTables.add(name);
    return present;
  }

  private applySchema(force = false): void {
    this.assertOperationMutable();
    // Migration may drop and recreate tables, and a rolled-back transaction
    // may undo creations; forget everything seen before or during it.
    this.knownTables.clear();
    try {
      this.applySchemaStatements(force);
    } finally {
      this.knownTables.clear();
    }
  }

  private applySchemaStatements(force: boolean): void {
    const sql = this.ctx.storage.sql;
    const wasFresh = !tableExists(sql, "_sql_schema_migrations") &&
      !tableExists(sql, "account_meta") &&
      !tableExists(sql, "account_tombstones") &&
      !tableExists(sql, "reservations") &&
      !tableExists(sql, "terminal_account_deletions") &&
      !tableExists(sql, "inventory_qualification");
    sql.exec(`CREATE TABLE IF NOT EXISTS _sql_schema_migrations (
      version INTEGER PRIMARY KEY,
      applied_at INTEGER NOT NULL
    )`);
    const version = sql
      .exec<{ version: number }>(
        "SELECT COALESCE(MAX(version), 0) AS version FROM _sql_schema_migrations",
      )
      .one().version;
    if (version < 3) {
      for (const table of [
        "rate_windows",
        "gateways",
        "pending_enrollments",
        "reservations",
        "account_meta",
        "account_tombstones",
      ]) {
        sql.exec(`DROP TABLE IF EXISTS ${table}`);
      }
      sql.exec(`CREATE TABLE account_meta (
        singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
        account_id TEXT NOT NULL UNIQUE,
        generation TEXT NOT NULL,
        state TEXT NOT NULL CHECK (state IN ('ACTIVE', 'DELETING')),
        created_at INTEGER NOT NULL
      )`);
      sql.exec(`CREATE TABLE reservations (
        reservation_id TEXT PRIMARY KEY,
        token_do_id TEXT NOT NULL UNIQUE,
        token_generation TEXT NOT NULL UNIQUE,
        state TEXT NOT NULL CHECK (
          state IN ('PENDING', 'ACTIVATING', 'ACTIVE_GATEWAY', 'CANCELLED', 'EXPIRED')
        ),
        expires_at INTEGER NOT NULL,
        activation_id TEXT,
        gateway_id TEXT UNIQUE,
        gateway_generation TEXT UNIQUE,
        prepared_activation_id TEXT,
        prepared_gateway_id TEXT,
        prepared_gateway_generation TEXT,
        token_terminal INTEGER NOT NULL DEFAULT 0,
        gateway_terminal INTEGER NOT NULL DEFAULT 0,
        terminal_token_verified INTEGER NOT NULL DEFAULT 0,
        terminal_gateway_verified INTEGER NOT NULL DEFAULT 0,
        terminal_token_proof_json TEXT,
        terminal_directory_proof_json TEXT,
        terminal_gateway_proof_json TEXT,
        media_proof_required INTEGER NOT NULL DEFAULT 0
          CHECK (media_proof_required IN (0,1)),
        media_admission_epoch TEXT,
        media_qualification_id TEXT,
        cleanup_attempts INTEGER NOT NULL DEFAULT 0,
        cleanup_next_at INTEGER,
        created_at INTEGER NOT NULL
      )`);
      sql.exec(`CREATE TABLE rate_windows (
        scope TEXT PRIMARY KEY,
        window_start INTEGER NOT NULL,
        request_count INTEGER NOT NULL
      )`);
      sql.exec(`CREATE TABLE account_tombstones (
        singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
        generation TEXT NOT NULL,
        deleted_at INTEGER NOT NULL
      )`);
    } else {
      for (const [column, definition] of [
        ["prepared_activation_id", "TEXT"],
        ["prepared_gateway_id", "TEXT"],
        ["prepared_gateway_generation", "TEXT"],
        ["terminal_token_verified", "INTEGER NOT NULL DEFAULT 0"],
        ["terminal_gateway_verified", "INTEGER NOT NULL DEFAULT 0"],
        ["terminal_token_proof_json", "TEXT"],
        ["terminal_directory_proof_json", "TEXT"],
        ["terminal_gateway_proof_json", "TEXT"],
        ["media_proof_required", "INTEGER NOT NULL DEFAULT 0"],
        ["media_admission_epoch", "TEXT"],
        ["media_qualification_id", "TEXT"],
        ["cleanup_attempts", "INTEGER NOT NULL DEFAULT 0"],
        ["cleanup_next_at", "INTEGER"],
      ] as const) {
        if (!columnExists(sql, "reservations", column)) {
          sql.exec(`ALTER TABLE reservations ADD COLUMN ${column} ${definition}`);
        }
      }
      sql.exec(
        `UPDATE reservations SET cleanup_next_at = expires_at
         WHERE state = 'EXPIRED' AND token_terminal = 0
           AND cleanup_next_at IS NULL`,
      );
    }
    // The unmerged schema-5 successor preserves old NULLs and binds a tuple
    // atomically. Once it guards media debt, no reset/retry may replace it.
    for (const event of ["INSERT", "UPDATE"] as const) {
      sql.exec(`CREATE TRIGGER IF NOT EXISTS reservation_prepared_shape_${event.toLowerCase()}
        BEFORE ${event} ON reservations WHEN NOT (
          (NEW.prepared_activation_id IS NULL AND NEW.prepared_gateway_id IS NULL
           AND NEW.prepared_gateway_generation IS NULL) OR
          (NEW.prepared_activation_id IS NOT NULL AND NEW.prepared_gateway_id IS NOT NULL
           AND NEW.prepared_gateway_generation IS NOT NULL
           AND length(NEW.prepared_activation_id)=36
           AND length(NEW.prepared_gateway_generation)=36
           AND length(NEW.prepared_gateway_id) BETWEEN 4 AND 120)
        ) BEGIN SELECT RAISE(ABORT, 'invalid_prepared_identity'); END`);
    }
    sql.exec(`CREATE TRIGGER IF NOT EXISTS reservation_prepared_immutable
      BEFORE UPDATE ON reservations WHEN OLD.media_proof_required=1 AND (
        NEW.media_proof_required IS NOT 1 OR
        NEW.media_admission_epoch IS NOT OLD.media_admission_epoch OR
        NEW.media_qualification_id IS NOT OLD.media_qualification_id OR
        (OLD.prepared_activation_id IS NOT NULL AND (
          NEW.prepared_activation_id IS NOT OLD.prepared_activation_id OR
          NEW.prepared_gateway_id IS NOT OLD.prepared_gateway_id OR
          NEW.prepared_gateway_generation IS NOT OLD.prepared_gateway_generation)))
      BEGIN SELECT RAISE(ABORT, 'prepared_identity_conflict'); END`);
    sql.exec(`CREATE TABLE IF NOT EXISTS inventory_qualification (
      singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
      state TEXT NOT NULL CHECK (state IN ('UNKNOWN', 'COMPLETE')),
      baseline_id TEXT,
      initialized_at INTEGER NOT NULL
    )`);
    const configuredBaseline = inventoryBaselineId(this.env);
    sql.exec(
      `INSERT OR IGNORE INTO inventory_qualification
       (singleton, state, baseline_id, initialized_at) VALUES (1, ?, ?, ?)`,
      wasFresh && configuredBaseline !== null ? "COMPLETE" : "UNKNOWN",
      wasFresh ? configuredBaseline : null,
      Date.now(),
    );
    sql.exec(`CREATE TABLE IF NOT EXISTS terminal_account_deletions (
      singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
      account_id TEXT NOT NULL,
      operation_id TEXT NOT NULL,
      account_generation TEXT,
      state TEXT NOT NULL CHECK (state IN ('PURGING', 'COMPLETED')),
      inventory_version INTEGER NOT NULL,
      expected_token_count INTEGER NOT NULL,
      expected_gateway_count INTEGER NOT NULL,
      started_at INTEGER NOT NULL,
      verified_at INTEGER,
      automatic_attempts INTEGER NOT NULL DEFAULT 0,
      next_retry_at INTEGER,
      pending_reason TEXT NOT NULL CHECK (pending_reason IN (
        'cleanup_pending', 'cleanup_retry', 'inventory_unqualified',
        'automatic_retries_exhausted'
      )),
      inventory_baseline_id TEXT,
      proof_unqualified INTEGER NOT NULL DEFAULT 0,
      child_snapshots_json TEXT
    )`);
    if (version < 4) {
      sql.exec(
        "INSERT INTO _sql_schema_migrations (version, applied_at) VALUES (4, ?)",
        Date.now(),
      );
    }
    if (version > 5) throw new Error("unsupported_relay_account_schema");
    if (!columnExists(sql, "terminal_account_deletions", "child_snapshots_json")) {
      sql.exec(
        "ALTER TABLE terminal_account_deletions ADD COLUMN child_snapshots_json TEXT",
      );
    }
    if (version < 5) {
      sql.exec(
        "INSERT INTO _sql_schema_migrations (version, applied_at) VALUES (5, ?)",
        Date.now(),
      );
    }
    this.ctx.storage.transactionSync(() => {
      const unfinishedLegacy = sql.exec<{ present: number }>(
        `SELECT 1 AS present FROM terminal_account_deletions
         WHERE inventory_version=1 AND state='PURGING'`,
      ).toArray()[0];
      if (unfinishedLegacy === undefined) return;
      sql.exec(`UPDATE reservations SET terminal_token_verified=0,
        terminal_gateway_verified=0,terminal_token_proof_json=NULL,
        terminal_directory_proof_json=NULL,terminal_gateway_proof_json=NULL`);
      sql.exec(`UPDATE terminal_account_deletions SET inventory_version=2,
        child_snapshots_json=NULL,proof_unqualified=0,automatic_attempts=0,
        pending_reason='cleanup_retry',next_retry_at=?
        WHERE inventory_version=1 AND state='PURGING'`, Date.now());
    });
    sql.exec(`CREATE TRIGGER IF NOT EXISTS account_blocks_weak_v2_completion
      BEFORE UPDATE OF state ON terminal_account_deletions
      WHEN NEW.state='COMPLETED' AND NEW.inventory_version=2
        AND NEW.child_snapshots_json IS NULL
      BEGIN SELECT RAISE(ABORT, 'terminal_child_proof_required'); END`);
    sql.exec(`CREATE TRIGGER IF NOT EXISTS account_blocks_weak_media_gateway_proof
      BEFORE UPDATE OF terminal_gateway_verified ON reservations
      WHEN OLD.media_proof_required=1 AND NEW.terminal_gateway_verified=1
        AND NEW.terminal_gateway_proof_json IS NULL
      BEGIN SELECT RAISE(ABORT, 'terminal_child_proof_required'); END`);
    sql.exec("DROP TRIGGER IF EXISTS account_blocks_weak_media_reservation_delete");
    sql.exec(`CREATE TRIGGER IF NOT EXISTS account_blocks_weak_media_reservation_delete
      BEFORE DELETE ON reservations
      WHEN OLD.media_proof_required=1 AND (
        (OLD.gateway_id IS NOT NULL AND (OLD.terminal_gateway_verified!=1 OR
          OLD.terminal_gateway_proof_json IS NULL)) OR
        (OLD.gateway_id IS NULL AND (OLD.prepared_gateway_id IS NULL OR
          OLD.terminal_token_verified!=1 OR OLD.terminal_token_proof_json IS NULL))
      )
      BEGIN SELECT RAISE(ABORT, 'terminal_child_proof_required'); END`);
    if (force) {
      const terminalCount = sql
        .exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM terminal_account_deletions",
        )
        .one().count;
      if (terminalCount !== 0) throw new Error("account_terminally_deleted");
      sql.exec("DELETE FROM rate_windows");
      sql.exec("DELETE FROM reservations");
      sql.exec("DELETE FROM account_meta");
      sql.exec("DELETE FROM account_tombstones");
    }
  }

  private ensureInitialAccount(
    accountId: string,
    now: number,
    generation = crypto.randomUUID(),
  ): AccountMetaRow {
    if (!isUuid(accountId)) throw new Error("invalid_account_id");
    if (this.terminalOperation() !== null) {
      throw new Error("account_terminally_deleted");
    }
    const existing = this.meta();
    if (existing !== null) {
      if (existing.account_id !== accountId) throw new Error("account_access_denied");
      return existing;
    }
    this.ctx.storage.sql.exec(
      `INSERT INTO account_meta
       (singleton, account_id, generation, state, created_at)
       VALUES (1, ?, ?, 'ACTIVE', ?)`,
      accountId,
      generation,
      now,
    );
    return {
      account_id: accountId,
      generation,
      state: "ACTIVE",
      created_at: now,
    };
  }

  private exactActiveMeta(
    accountId: string,
    accountGeneration: string,
  ): AccountMetaRow | null {
    const meta = this.meta();
    return meta !== null &&
      meta.state === "ACTIVE" &&
      meta.account_id === accountId &&
      meta.generation === accountGeneration
      ? meta
      : null;
  }

  private meta(): AccountMetaRow | null {
    if (this.erased || !this.schemaReady) return null;
    return (
      this.ctx.storage.sql
        .exec<AccountMetaRow>(
          `SELECT account_id, generation, state, created_at
           FROM account_meta WHERE singleton = 1`,
        )
        .toArray()[0] ?? null
    );
  }

  private terminalOperation(): TerminalOperationRow | null {
    if (!this.schemaReady ||
        !this.hasTable("terminal_account_deletions")) {
      return null;
    }
    return this.ctx.storage.sql
      .exec<TerminalOperationRow>(
        `SELECT account_id, operation_id, account_generation, state,
                inventory_version, expected_token_count, expected_gateway_count,
                started_at, verified_at, automatic_attempts, next_retry_at,
                pending_reason, inventory_baseline_id, proof_unqualified
                , child_snapshots_json
         FROM terminal_account_deletions WHERE singleton = 1`,
      )
      .toArray()[0] ?? null;
  }

  private inventoryQualification(): InventoryQualificationRow | null {
    if (!this.schemaReady ||
        !this.hasTable("inventory_qualification")) {
      return null;
    }
    return this.ctx.storage.sql
      .exec<InventoryQualificationRow>(
        `SELECT state, baseline_id FROM inventory_qualification
         WHERE singleton = 1`,
      )
      .toArray()[0] ?? null;
  }

  private terminalStatus(row: TerminalOperationRow): TerminalPurgeStatus {
    if (!isUuid(row.account_id) || !isUuid(row.operation_id) ||
        (row.inventory_version !== TERMINAL_INVENTORY_VERSION &&
          !(row.inventory_version === 1 && row.state === "COMPLETED")) ||
        !Number.isSafeInteger(row.started_at) || row.started_at < 0) {
      throw new Error("invalid_terminal_proof");
    }
    if (row.state === "COMPLETED") {
      if (!Number.isSafeInteger(row.expected_token_count) ||
          row.expected_token_count < 0 ||
          !Number.isSafeInteger(row.expected_gateway_count) ||
          row.expected_gateway_count < 0 ||
          !Number.isSafeInteger(row.verified_at) || row.verified_at === null ||
          row.verified_at < row.started_at ||
          row.inventory_baseline_id === null ||
          row.inventory_baseline_id.length < 1) {
        throw new Error("invalid_terminal_proof");
      }
      if (row.inventory_version === 1) return {
        accountId: row.account_id, operationId: row.operation_id,
        state: "COMPLETED", verified: true, inventoryVersion: 1,
        expectedTokenCount: row.expected_token_count,
        expectedGatewayCount: row.expected_gateway_count,
        startedAt: row.started_at, verifiedAt: row.verified_at,
        inventoryBaselineId: row.inventory_baseline_id,
      };
      const childSnapshots = parseTerminalAccountSnapshots(row.child_snapshots_json, row);
      if (childSnapshots === null ||
          childSnapshots.filter((entry) => entry.type === "token").length !==
            row.expected_token_count ||
          childSnapshots.filter((entry) => entry.type === "gateway").length !==
            row.expected_gateway_count) throw new Error("invalid_terminal_proof");
      return {
        accountId: row.account_id,
        accountGeneration: row.account_generation,
        operationId: row.operation_id,
        state: "COMPLETED",
        verified: true,
        inventoryVersion: 2,
        expectedTokenCount: row.expected_token_count,
        expectedGatewayCount: row.expected_gateway_count,
        startedAt: row.started_at,
        verifiedAt: row.verified_at,
        inventoryBaselineId: row.inventory_baseline_id,
        childSnapshots,
      };
    }
    return {
      accountId: row.account_id,
      operationId: row.operation_id,
      state: "PURGING",
      verified: false,
      pendingReason: row.pending_reason,
      inventoryVersion: 2,
      startedAt: row.started_at,
    };
  }

  private reservationByToken(
    tokenDoId: string,
    tokenGeneration: string,
  ): ReservationRow | null {
    return (
      this.ctx.storage.sql
        .exec<ReservationRow>(
          `SELECT reservation_id, token_do_id, token_generation, state,
                  expires_at, activation_id, gateway_id, gateway_generation,
                  token_terminal, gateway_terminal, terminal_token_verified,
                  terminal_gateway_verified, terminal_token_proof_json,
                  terminal_directory_proof_json, terminal_gateway_proof_json,
                  media_proof_required,media_admission_epoch,
                  media_qualification_id,
                  prepared_activation_id,prepared_gateway_id,prepared_gateway_generation,
                  cleanup_attempts, cleanup_next_at,
                  created_at
           FROM reservations WHERE token_do_id = ? AND token_generation = ?`,
          tokenDoId,
          tokenGeneration,
        )
        .toArray()[0] ?? null
    );
  }

  private exactReservation(input: ReservationFence): ReservationRow | null {
    const row = this.reservationByToken(input.tokenDoId, input.tokenGeneration);
    return row?.reservation_id === input.reservationId ? row : null;
  }

  private reservations(): ReservationRow[] {
    return this.ctx.storage.sql
      .exec<ReservationRow>(
        `SELECT reservation_id, token_do_id, token_generation, state,
                expires_at, activation_id, gateway_id, gateway_generation,
                token_terminal, gateway_terminal, terminal_token_verified,
                terminal_gateway_verified, terminal_token_proof_json,
                terminal_directory_proof_json, terminal_gateway_proof_json,
                media_proof_required,media_admission_epoch,
                media_qualification_id,
                  prepared_activation_id,prepared_gateway_id,prepared_gateway_generation,
                cleanup_attempts, cleanup_next_at,
                created_at
         FROM reservations ORDER BY created_at, reservation_id`,
      )
      .toArray();
  }

  private validActivation(input: ActivationFence): boolean {
    return (
      isUuid(input.accountId) &&
      isUuid(input.accountGeneration) &&
      isUuid(input.reservationId) &&
      /^[0-9a-f]{64}$/.test(input.tokenDoId) &&
      isUuid(input.tokenGeneration) &&
      isUuid(input.activationId) &&
      isGatewayId(input.gatewayId) &&
      isUuid(input.gatewayGeneration)
    );
  }

  private sameActivation(row: ReservationRow, input: ActivationFence): boolean {
    return (
      row.activation_id === input.activationId &&
      row.gateway_id === input.gatewayId &&
      row.gateway_generation === input.gatewayGeneration
    );
  }

  private reservationFence(
    meta: AccountMetaRow,
    row: ReservationRow,
  ): ReservationFence {
    return {
      accountId: meta.account_id,
      accountGeneration: meta.generation,
      reservationId: row.reservation_id,
      tokenDoId: row.token_do_id,
      tokenGeneration: row.token_generation,
    };
  }

  private activationFence(meta: AccountMetaRow, row: ReservationRow): ActivationFence {
    if (
      row.activation_id === null ||
      row.gateway_id === null ||
      row.gateway_generation === null
    ) {
      throw new Error("invalid_activation_state");
    }
    return {
      ...this.reservationFence(meta, row),
      activationId: row.activation_id,
      gatewayId: row.gateway_id,
      gatewayGeneration: row.gateway_generation,
    };
  }

  private countPending(now: number): number {
    void now;
    return this.ctx.storage.sql
      .exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM reservations
         WHERE state IN ('PENDING', 'ACTIVATING', 'EXPIRED')
           AND token_terminal = 0`,
      )
      .one().count;
  }

  private countActiveGateways(): number {
    return this.ctx.storage.sql
      .exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM reservations WHERE state = 'ACTIVE_GATEWAY'",
      )
      .one().count;
  }

  private async scheduleCombinedAlarm(
    now: number,
    terminalRoundFinished = false,
  ): Promise<void> {
    if (terminalRoundFinished && this.terminalScheduleFailure) {
      this.terminalScheduleFailure = false;
      throw new Error("test_injected_terminal_schedule_failure");
    }
    const candidates: number[] = [];
    const terminal = this.terminalOperation();
    if (terminal === null) {
      const ordinaryDue = this.reservations().flatMap((row) => {
        if (row.state === "PENDING") return [row.expires_at];
        if (row.state === "EXPIRED" &&
            row.cleanup_next_at !== null &&
            !this.activeExpiredCleanups.has(row.reservation_id)) {
          return [row.cleanup_next_at];
        }
        return [];
      });
      if (ordinaryDue.length !== 0) {
        candidates.push(Math.max(now, Math.min(...ordinaryDue)));
      }
    }
    if (terminal?.state === "PURGING" && terminal.next_retry_at !== null &&
        terminal.pending_reason !== "inventory_unqualified" &&
        terminal.pending_reason !== "automatic_retries_exhausted") {
      const heldDelay = terminalRetryDelayMs(Math.max(
        terminal.automatic_attempts + 1,
        6,
      ));
      const due = this.activeTerminalRound === null
        ? terminal.next_retry_at
        : Math.max(terminal.next_retry_at, now + heldDelay);
      candidates.push(Math.max(now, due));
    }
    if (candidates.length === 0) {
      await this.ctx.storage.deleteAlarm();
      return;
    }
    await this.ctx.storage.setAlarm(Math.min(...candidates));
  }

  private consumeWindow(
    scope: string,
    now: number,
    windowMs: number,
    limit: number,
  ): { allowed: boolean; retryAfter: number } {
    const windowStart = Math.floor(now / windowMs) * windowMs;
    const row = this.ctx.storage.sql
      .exec<{ window_start: number; request_count: number }>(
        "SELECT window_start, request_count FROM rate_windows WHERE scope = ?",
        scope,
      )
      .toArray()[0];
    if (row === undefined || row.window_start !== windowStart) {
      this.ctx.storage.sql.exec(
        `INSERT INTO rate_windows (scope, window_start, request_count)
         VALUES (?, ?, 1)
         ON CONFLICT(scope) DO UPDATE SET window_start = excluded.window_start,
           request_count = excluded.request_count`,
        scope,
        windowStart,
      );
      return { allowed: true, retryAfter: 0 };
    }
    if (row.request_count >= limit) {
      return {
        allowed: false,
        retryAfter: Math.max(1, Math.ceil((windowStart + windowMs - now) / 1_000)),
      };
    }
    this.ctx.storage.sql.exec(
      "UPDATE rate_windows SET request_count = request_count + 1 WHERE scope = ?",
      scope,
    );
    return { allowed: true, retryAfter: 0 };
  }
}

function validObservedLifecycle(value: AccountIssuanceLifecycle): boolean {
  return value.state === "ABSENT" ||
    ((value.state === "ACTIVE" ||
      value.state === "DELETING" ||
      value.state === "DELETED") &&
      isUuid(value.accountGeneration));
}

function tableExists(sql: SqlStorage, name: string): boolean {
  return sql
    .exec<{ present: number }>(
      `SELECT 1 AS present FROM sqlite_master
       WHERE type = 'table' AND name = ? LIMIT 1`,
      name,
    )
    .toArray()[0] !== undefined;
}

function validHealthRange(
  count: number,
  oldest: number | null,
  newest: number | null,
  observedAt: number,
): boolean {
  return count === 0
    ? oldest === null && newest === null
    : isSaneHealthInteger(oldest) && isSaneHealthInteger(newest) &&
      oldest <= newest && newest <= observedAt;
}

function columnExists(sql: SqlStorage, table: string, column: string): boolean {
  if ((table !== "reservations" && table !== "terminal_account_deletions") ||
      !/^[a-z_]+$/.test(column)) return false;
  return sql
    .exec<{ name: string }>(`PRAGMA table_info(${table})`)
    .toArray()
    .some((entry) => entry.name === column);
}

/** Exported so the gateway's terminal media adoption reads the configured
 * baseline through this one parser instead of duplicating its shape. */
export function inventoryBaselineId(env: Env): string | null {
  const configured = Reflect.get(env, "RELAY_INVENTORY_BASELINE_ID");
  if (typeof configured !== "string") return null;
  const value = configured.trim();
  return value.length >= 1 && value.length <= 128 &&
      /^[A-Za-z0-9._:-]+$/.test(value)
    ? value
    : null;
}

function sameTerminalTokenProof(
  expected: TerminalTokenWork,
  proof: TerminalTokenProof,
  operationId: string,
): boolean {
  return parseTerminalTokenProof(JSON.stringify(proof)) !== null &&
    proof.childProofVersion === 1 && proof.outcome === "VERIFIED" &&
    proof.payloadAbsent && proof.currentOperationId === operationId &&
    isUuid(proof.originalCleanupOperationId) &&
    proof.accountId === expected.accountId &&
    proof.accountGeneration === expected.accountGeneration &&
    proof.reservationId === expected.reservationId &&
    proof.tokenDoId === expected.tokenDoId &&
    proof.tokenGeneration === expected.tokenGeneration;
}

/** The four-field access identity of an activation fence. */
function accessFromActivationFence(fence: ActivationFence): GatewayAccess {
  return {
    accountId: fence.accountId,
    accountGeneration: fence.accountGeneration,
    gatewayId: fence.gatewayId,
    gatewayGeneration: fence.gatewayGeneration,
  };
}

/** Whether a proof offered to the account is the one the gateway actually
 * committed to its tombstone. The operation-id fields are deliberately NOT
 * compared: a replay re-brands them for the asking operation, and
 * `sameTerminalGatewayProof` already pins them to this fence. Everything that
 * describes WHAT WAS ERASED must match exactly. */
function sameCommittedGatewayProof(
  committed: TerminalGatewayProof | null,
  offered: TerminalGatewayProof,
): boolean {
  return committed !== null &&
    committed.childProofVersion === offered.childProofVersion &&
    committed.proofKind === offered.proofKind &&
    committed.outcome === "VERIFIED" && offered.outcome === "VERIFIED" &&
    committed.payloadAbsent === true && offered.payloadAbsent === true &&
    committed.accountId === offered.accountId &&
    committed.accountGeneration === offered.accountGeneration &&
    committed.gatewayId === offered.gatewayId &&
    committed.gatewayGeneration === offered.gatewayGeneration &&
    committed.originalCleanupOperationId ===
      offered.originalCleanupOperationId &&
    committed.mediaAbsence !== null &&
    JSON.stringify(committed.mediaAbsence) ===
      JSON.stringify(offered.mediaAbsence);
}

/** The account's media expectation for a reservation row: the latched pair, or
 * `null` when this account holds no latch for it. The single authority behind
 * every `expectedMedia` the account hands a gateway — a half-written latch
 * (flag set, columns null) must read as "no attestation" rather than as
 * "no latch", so it is reported as a latch with no usable pair. */
function reservationMediaExpectation(
  row: ReservationRow,
): TerminalMediaExpectation | null | undefined {
  if (row.media_proof_required !== 1) return null;
  // A latch whose pair is missing attests nothing: `undefined` makes the
  // gateway fail closed rather than mint an epoch this account can never
  // accept (`reservation_prepared_immutable` can never clear the latch).
  return row.media_admission_epoch === null ||
      row.media_qualification_id === null
    ? undefined
    : {
        mediaAdmissionEpoch: row.media_admission_epoch,
        qualificationId: row.media_qualification_id,
      };
}

function sameTerminalDirectoryProof(
  expected: TerminalGatewayWork,
  proof: TerminalDirectoryProof,
  operationId: string,
): boolean {
  return parseTerminalDirectoryProof(JSON.stringify(proof)) !== null &&
    proof.childProofVersion === 1 &&
    proof.proofKind === "directory_tombstone" &&
    proof.outcome === "VERIFIED" && proof.directoryTombstoned &&
    proof.currentOperationId === operationId &&
    isUuid(proof.originalCleanupOperationId) &&
    proof.accountId === expected.accountId &&
    proof.accountGeneration === expected.accountGeneration &&
    proof.gatewayId === expected.gatewayId &&
    proof.gatewayGeneration === expected.gatewayGeneration;
}

function sameTerminalGatewayProof(
  expected: TerminalGatewayWork,
  proof: TerminalGatewayProof,
  operationId: string,
): boolean {
  return parseTerminalGatewayProof(JSON.stringify(proof)) !== null &&
    proof.childProofVersion === 1 && proof.proofKind === "gateway_payload" &&
    proof.outcome === "VERIFIED" && proof.payloadAbsent &&
    proof.mediaAbsence !== null && proof.currentOperationId === operationId &&
    isUuid(proof.originalCleanupOperationId) &&
    proof.accountId === expected.accountId &&
    proof.accountGeneration === expected.accountGeneration &&
    proof.gatewayId === expected.gatewayId &&
    proof.gatewayGeneration === expected.gatewayGeneration;
}

function parseTerminalTokenProof(value: string | null): TerminalTokenProof | null {
  if (value === null) return null;
  try {
    const proof = JSON.parse(value) as TerminalTokenProof;
    const keys = [
      "accountGeneration", "accountId", "childProofVersion",
      "currentOperationId", "operationId", "originalCleanupOperationId",
      "outcome", "payloadAbsent", "reservationId", "tokenDoId",
      "tokenGeneration",
      ...(proof.preparedGateway === undefined ? [] : ["preparedGateway"]),
    ];
    if (!exactRecordKeys(proof, keys) || proof.childProofVersion !== 1 ||
        proof.outcome !== "VERIFIED" || proof.payloadAbsent !== true ||
        !isUuid(proof.accountId) || !isUuid(proof.accountGeneration) ||
        !isUuid(proof.reservationId) || !/^[0-9a-f]{64}$/.test(proof.tokenDoId) ||
        !isUuid(proof.tokenGeneration) || !isUuid(proof.operationId) ||
        !isUuid(proof.currentOperationId) ||
        !isUuid(proof.originalCleanupOperationId)) return null;
    if (proof.preparedGateway !== undefined) {
      const nested = proof.preparedGateway;
      if (!validPreparedGatewayProof(nested) || nested.accountId !== proof.accountId ||
          nested.accountGeneration !== proof.accountGeneration ||
          nested.directoryProof.currentOperationId !== proof.currentOperationId ||
          nested.gatewayProof.currentOperationId !== proof.currentOperationId) return null;
    }
    return proof;
  } catch (error) {
    void error;
    return null;
  }
}

function parseTerminalDirectoryProof(
  value: string | null,
): TerminalDirectoryProof | null {
  if (value === null) return null;
  try {
    const proof = JSON.parse(value) as TerminalDirectoryProof;
    return exactRecordKeys(proof, [
      "accountGeneration", "accountId", "childProofVersion",
      "currentOperationId", "directoryTombstoned", "gatewayGeneration",
      "gatewayId", "operationId", "originalCleanupOperationId", "outcome",
      "proofKind",
    ]) && proof?.childProofVersion === 1 &&
        proof.proofKind === "directory_tombstone" &&
        proof.outcome === "VERIFIED" && proof.directoryTombstoned === true &&
        isUuid(proof.accountId) && isUuid(proof.accountGeneration) &&
        isGatewayId(proof.gatewayId) && isUuid(proof.gatewayGeneration) &&
        isUuid(proof.operationId) &&
        isUuid(proof.currentOperationId) && isUuid(proof.originalCleanupOperationId)
      ? proof
      : null;
  } catch (error) {
    void error;
    return null;
  }
}

function parseTerminalGatewayProof(
  value: string | null,
): TerminalGatewayProof | null {
  if (value === null) return null;
  try {
    const proof = JSON.parse(value) as TerminalGatewayProof;
    return exactRecordKeys(proof, [
      "accountGeneration", "accountId", "childProofVersion",
      "currentOperationId", "gatewayGeneration", "gatewayId",
      "mediaAbsence", "operationId", "originalCleanupOperationId", "outcome",
      "payloadAbsent", "proofKind",
    ]) && proof?.childProofVersion === 1 &&
        proof.proofKind === "gateway_payload" &&
        proof.outcome === "VERIFIED" && proof.payloadAbsent === true &&
        validMediaAbsenceAuthority(proof.mediaAbsence) &&
        isUuid(proof.accountId) && isUuid(proof.accountGeneration) &&
        isGatewayId(proof.gatewayId) && isUuid(proof.gatewayGeneration) &&
        isUuid(proof.operationId) &&
        isUuid(proof.currentOperationId) &&
        isUuid(proof.originalCleanupOperationId)
      ? proof
      : null;
  } catch (error) {
    void error;
    return null;
  }
}

function validPreparedGatewayProof(
  proof: TerminalPreparedGatewayProof,
): boolean {
  return exactRecordKeys(proof, [
    "accountGeneration", "accountId", "activationId", "directoryProof",
    "gatewayGeneration", "gatewayId", "gatewayProof",
  ]) && isUuid(proof.accountId) && isUuid(proof.accountGeneration) &&
    isUuid(proof.activationId) && isGatewayId(proof.gatewayId) &&
    isUuid(proof.gatewayGeneration) &&
    parseTerminalDirectoryProof(JSON.stringify(proof.directoryProof)) !== null &&
    parseTerminalGatewayProof(JSON.stringify(proof.gatewayProof)) !== null &&
    [proof.directoryProof, proof.gatewayProof].every((child) =>
      child.accountId === proof.accountId && child.accountGeneration === proof.accountGeneration &&
      child.gatewayId === proof.gatewayId && child.gatewayGeneration === proof.gatewayGeneration);
}

function exactRecordKeys(value: unknown, expected: readonly string[]): boolean {
  if (value === null || typeof value !== "object" || Array.isArray(value)) {
    return false;
  }
  const actual = Object.keys(value).sort();
  const sorted = [...expected].sort();
  return actual.length === sorted.length &&
    actual.every((key, index) => key === sorted[index]);
}

function parseTerminalAccountSnapshots(
  value: string | null,
  parent: TerminalOperationRow,
): TerminalAccountChildSnapshot[] | null {
  if (value === null) return null;
  try {
    const entries = JSON.parse(value) as unknown;
    if (!Array.isArray(entries)) return null;
    const snapshots: TerminalAccountChildSnapshot[] = [];
    const tokens = new Set<string>();
    const gateways = new Set<string>();
    const matchesParent = (proof: { accountId: string; accountGeneration: string;
      operationId: string; currentOperationId: string }) =>
      proof.accountId === parent.account_id && proof.accountGeneration === parent.account_generation &&
      proof.operationId === parent.operation_id && proof.currentOperationId === parent.operation_id;
    for (const entry of entries) {
      if (typeof entry !== "object" || entry === null) return null;
      const candidate = entry as Record<string, unknown>;
      if (candidate.type === "token") {
        if (!exactRecordKeys(candidate, ["type", "proof"])) return null;
        const proof = parseTerminalTokenProof(JSON.stringify(candidate.proof));
        if (proof === null || !matchesParent(proof) || tokens.has(proof.reservationId) ||
            tokens.has(proof.tokenDoId) || tokens.has(proof.tokenGeneration)) return null;
        tokens.add(proof.reservationId);
        tokens.add(proof.tokenDoId);
        tokens.add(proof.tokenGeneration);
        if (proof.preparedGateway !== undefined) {
          const prepared = proof.preparedGateway;
          if (prepared.accountId !== parent.account_id ||
              prepared.accountGeneration !== parent.account_generation ||
              !matchesParent(prepared.directoryProof) || !matchesParent(prepared.gatewayProof) ||
              prepared.gatewayId !== prepared.directoryProof.gatewayId ||
              prepared.gatewayId !== prepared.gatewayProof.gatewayId ||
              prepared.gatewayGeneration !== prepared.directoryProof.gatewayGeneration ||
              prepared.gatewayGeneration !== prepared.gatewayProof.gatewayGeneration) return null;
        }
        snapshots.push({ type: "token", proof });
      } else if (candidate.type === "gateway" &&
          typeof candidate.activationId === "string" &&
          isUuid(candidate.activationId)) {
        if (!exactRecordKeys(candidate, ["type", "activationId", "directoryProof", "gatewayProof"])) return null;
        const directoryProof = parseTerminalDirectoryProof(
          JSON.stringify(candidate.directoryProof),
        );
        const gatewayProof = parseTerminalGatewayProof(
          JSON.stringify(candidate.gatewayProof),
        );
        if (directoryProof === null || gatewayProof === null ||
            !matchesParent(directoryProof) || !matchesParent(gatewayProof) ||
            directoryProof.gatewayId !== gatewayProof.gatewayId ||
            directoryProof.gatewayGeneration !== gatewayProof.gatewayGeneration ||
            gateways.has(gatewayProof.gatewayId) || gateways.has(gatewayProof.gatewayGeneration)) return null;
        gateways.add(gatewayProof.gatewayId);
        gateways.add(gatewayProof.gatewayGeneration);
        snapshots.push({
          type: "gateway",
          activationId: candidate.activationId,
          directoryProof,
          gatewayProof,
        });
      } else return null;
    }
    if (parent.account_generation === null &&
        (snapshots.length !== 0 || parent.expected_token_count !== 0 ||
          parent.expected_gateway_count !== 0)) return null;
    if (parent.account_generation !== null && !isUuid(parent.account_generation)) return null;
    return snapshots;
  } catch (error) {
    void error;
    return null;
  }
}

function preparedTupleAgrees(row: ReservationRow, input: ActivationFence): boolean {
  return validPreparedTuple(row) && (row.prepared_activation_id === null ||
    (row.prepared_activation_id === input.activationId &&
      row.prepared_gateway_id === input.gatewayId &&
      row.prepared_gateway_generation === input.gatewayGeneration));
}

function validPreparedTuple(row: ReservationRow): boolean {
  const values = [row.prepared_activation_id, row.prepared_gateway_id,
    row.prepared_gateway_generation];
  return values.every((value) => value === null) ||
    (isUuid(row.prepared_activation_id ?? "") &&
      isGatewayId(row.prepared_gateway_id ?? "") &&
      isUuid(row.prepared_gateway_generation ?? ""));
}

function tokenProofMatchesPrepared(row: ReservationRow, proof: TerminalTokenProof): boolean {
  if (!validPreparedTuple(row)) return false;
  if (row.prepared_activation_id === null) return row.media_proof_required === 0 ||
    row.gateway_id !== null;
  const nested = proof.preparedGateway;
  // A claimed token can expire independently of its still-active gateway.
  // That gateway remains a separate frozen child and needs its own full proof.
  if (nested === undefined && row.gateway_id !== null) return true;
  return nested !== undefined && nested.activationId === row.prepared_activation_id &&
    nested.gatewayId === row.prepared_gateway_id &&
    nested.gatewayGeneration === row.prepared_gateway_generation &&
    nested.gatewayProof.mediaAbsence?.mediaAdmissionEpoch === row.media_admission_epoch &&
    nested.gatewayProof.mediaAbsence?.qualificationId === row.media_qualification_id;
}

function validTerminalReservation(row: ReservationRow): boolean {
  if (!validPreparedTuple(row)) return false;
  if (!isUuid(row.reservation_id) || !/^[0-9a-f]{64}$/.test(row.token_do_id) ||
      !isUuid(row.token_generation) ||
      (row.media_proof_required !== 0 && row.media_proof_required !== 1) ||
      (row.media_proof_required === 1 &&
        (!isUuid(row.media_admission_epoch) ||
          typeof row.media_qualification_id !== "string" ||
          !/^[A-Za-z0-9._:-]{1,200}$/.test(row.media_qualification_id))) ||
      (row.media_proof_required === 0 &&
        (row.media_admission_epoch !== null ||
          row.media_qualification_id !== null))) {
    return false;
  }
  const activationValues = [
    row.activation_id,
    row.gateway_id,
    row.gateway_generation,
  ];
  const present = activationValues.filter((value) => value !== null).length;
  if (present === 0) return true;
  return present === activationValues.length &&
    isUuid(row.activation_id) &&
    isGatewayId(row.gateway_id ?? "") &&
    isUuid(row.gateway_generation);
}
