// SPDX-License-Identifier: MIT
import { DurableObject } from "cloudflare:workers";
import { OperationControl, OperationUnavailableError, isOperationQuarantine, operationDeploymentMode, sameOperationIdentity, validOperationIdentity, type OperationIdentity, type OperationInspection, type OperationPermit, type OperationHold, type OperationChangeInput, type OperationChangeResult } from "./operation-control";
import { isUuid } from "./auth";
import {
  constantTimeEqual,
  openOperationalJson,
  randomSecret,
  sealOperationalJson,
  sha256,
  signSelectedEnrollmentToken,
  selectEnrollmentKeys,
  deriveAssignedGatewayId,
  validEnrollmentKeySelection,
  type EnrollmentKeySelection,
  validOperationalKeyTag,
  type OperationalKeyUsage,
  type OperationalIdentity,
} from "./crypto";
import { ENROLLMENT_CLAIM_GRACE_MS, MAX_ENROLLMENT_TTL_SECONDS } from "./limits";
import { isGatewayId } from "./protocol";
import type { ActivationFence, ReservationFence } from "./relay-account";
import type {
  OrdinaryTokenCleanup,
  TerminalCleanupInput,
  TerminalMediaExpectation,
  TerminalDirectoryProof,
  TerminalGatewayProof,
  TerminalPreparedGatewayProof,
  TerminalTokenProof,
} from "./terminal-account-purge";
import type {
  EnrollmentIssueInput,
  EnrollmentIssueResult,
  EnrollmentResult,
  GatewayAccess,
  GatewayInitialization,
} from "./types";

type TokenState =
  | "ISSUED"
  | "PREPARED"
  | "CLAIMED"
  | "INVALIDATED"
  | "EXPIRED";

interface TokenRow extends Record<string, SqlStorageValue> {
  state: TokenState;
  digest: string;
  token_secret_nonce: ArrayBuffer | null;
  token_secret_ciphertext: ArrayBuffer | null;
  token_secret_format_version: 1 | 2;
  token_secret_key_version: number;
  token_do_id: string;
  token_generation: string;
  account_id: string;
  account_generation: string;
  reservation_id: string;
  expires_at: number;
  activation_id: string | null;
  gateway_id: string | null;
  gateway_generation: string | null;
  credential_nonce: ArrayBuffer | null;
  credential_ciphertext: ArrayBuffer | null;
  credential_format_version: 1 | 2;
  credential_key_version: number;
  credential_revision: number;
  claimed_gateway: number;
  claimed_at: number | null;
  envelope_format_version: 1 | 2;
  enrollment_signing_key_version: number;
  gateway_id_key_version: number;
  assigned_gateway_id: string | null;
}

interface PreparedCredentials {
  gatewaySecret: string;
  deliveryKey: string;
  tenant: string;
  ownerId: string;
}

interface TokenTombstone {
  state: "INVALIDATED" | "EXPIRED";
  tokenGeneration: string;
  tokenDoId: string | null;
  accountId: string | null;
  accountGeneration: string | null;
  reservationId: string | null;
  operationId: string | null;
  activationId: string | null;
  gatewayId: string | null;
  gatewayGeneration: string | null;
  preparedGatewayVerified: boolean;
  preparedGatewayProof: TerminalPreparedGatewayProof | null;
  ordinaryCleanup: OrdinaryTokenCleanup | null;
}

interface EnrollmentRedeemInput {
  secret: string;
  gatewayId: string;
  envelope: EnrollmentKeySelection;
  testFailureAfter?: EnrollmentFailureStep;
}

type PreparedGatewayCleanupProof = TerminalPreparedGatewayProof |
  Exclude<TerminalTokenProof["outcome"], "VERIFIED">;

export type EnrollmentFailureStep =
  | "reserve_account"
  | "issue_token"
  | "begin_activation"
  | "initialize_gateway"
  | "commit_account"
  | "activate_gateway"
  | "register_directory";

type CleanupFailureStep = "account" | "directory" | "gateway";

class EnrollmentCodeUsedError extends Error {
  constructor() { super("enrollment_code_used"); }
}

type ClaimRecoveryStatus = "COMMITTED" | "NOT_COMMITTED" | "UNKNOWN";
type PreparedCleanupResult = "CLEANED" | "RETRY" | "PAUSED";

interface TestBarrier {
  entered: Promise<void>;
  release: Promise<void>;
  markEntered: () => void;
  releaseNow: () => void;
}

export class EnrollmentToken extends DurableObject<Env> {
  private readonly operation: OperationControl;
  private activationTail: Promise<void> = Promise.resolve();
  private recoveryTail: Promise<void> = Promise.resolve();
  private readonly recoveryRegistrations = new Map<string, OperationHold>();
  private tombstone: TokenTombstone | null = null;
  private cleanupFailure: CleanupFailureStep | null = null;
  private credentialBarrier: TestBarrier | null = null;
  private postDirectoryBarrier: TestBarrier | null = null;
  private terminalPurgeBarrier: TestBarrier | null = null;
  private expiredCleanupBarrier: TestBarrier | null = null;
  private terminalPurgeCalls = 0;
  private failRecoveryStatusOnce = false;
  private failExpiredCleanupAfterBarrier = false;
  private failOrdinaryAccountResponseOnce = false;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    this.operation = new OperationControl(ctx.storage, env, () => this.operationIdentity(), undefined, () => this.operationCoverageComplete());
    ctx.blockConcurrencyWhile(async () => {
      if (isOperationQuarantine(env) || (operationDeploymentMode(env) === "paused" && !tableExistsForOperation(ctx.storage.sql,"enrollment_token"))) return;
      this.migrate();
      const tombstone = ctx.storage.sql
        .exec<{
          state: "INVALIDATED" | "EXPIRED";
          token_generation: string;
          token_do_id: string | null;
          account_id: string | null;
          account_generation: string | null;
          reservation_id: string | null;
          operation_id: string | null;
          activation_id: string | null;
          gateway_id: string | null;
          gateway_generation: string | null;
          prepared_gateway_verified: number;
          prepared_gateway_proof_json: string | null;
        }>(
          `SELECT state, token_generation, token_do_id, account_id,
                  account_generation, reservation_id, operation_id,
                  activation_id, gateway_id, gateway_generation,
                  prepared_gateway_verified, prepared_gateway_proof_json
           FROM token_tombstones WHERE singleton = 1`,
        )
        .toArray()[0];
      if (tombstone !== undefined) {
        this.tombstone = {
          state: tombstone.state,
          tokenGeneration: tombstone.token_generation,
          tokenDoId: tombstone.token_do_id,
          accountId: tombstone.account_id,
          accountGeneration: tombstone.account_generation,
          reservationId: tombstone.reservation_id,
          operationId: tombstone.operation_id,
          activationId: tombstone.activation_id,
          gatewayId: tombstone.gateway_id,
          gatewayGeneration: tombstone.gateway_generation,
          preparedGatewayVerified: tombstone.prepared_gateway_verified !== 0,
          ordinaryCleanup: parseOrdinaryTokenCleanup(tombstone.prepared_gateway_proof_json),
          preparedGatewayProof: parsePreparedGatewayProof(
            tombstone.prepared_gateway_proof_json,
          ),
        };
      }
    });
  }


  inspectOperation(identity: OperationIdentity) {
    const operation = this.operation.inspect();
    const matches = operation.identity !== null && sameOperationIdentity(operation.identity,identity);
    const sql = this.ctx.storage.sql;
    const version = tableExistsForOperation(sql,"_sql_schema_migrations") ? sql.exec<{version:number}>("SELECT COALESCE(MAX(version),0) AS version FROM _sql_schema_migrations").one().version : null;
    const supportedSchema = version === 9 || version === 10;
    const enrollmentKeys = supportedSchema ? this.enrollmentKeyInventory() : null;
    const base = {operation, enrollmentKeysKnown:enrollmentKeys !== null, enrollmentKeys, schemaVersion:version, schemaStatus:supportedSchema ? "SUPPORTED" : version === null ? "ABSENT" : "UNSUPPORTED", matches, inventoryQualified:false as const};
    if (!matches || !supportedSchema || enrollmentKeys === null) return {...base, state:"UNKNOWN", retainedGateway:null, operationalKeysKnown:false, keyPurposes:null, cleanupDebt:null};
    const keyPurposes = this.operationalKeyInventory();
    if (keyPurposes === null) return {...base, state:"UNKNOWN", retainedGateway:null, operationalKeysKnown:false, keyPurposes:null, cleanupDebt:null};
    const row = sql.exec<{state:string;gateway_id:string|null;gateway_generation:string|null;activation_id:string|null}>(
      `SELECT state,gateway_id,gateway_generation,activation_id
       FROM enrollment_token WHERE singleton=1`,
    ).toArray()[0];
    const tombstone = sql.exec<CleanupDebtTombstoneRow>(
      `SELECT state,gateway_id,gateway_generation,activation_id,prepared_gateway_verified,
              prepared_gateway_proof_json,account_id,account_generation,reservation_id,
              token_generation,token_do_id
       FROM token_tombstones WHERE singleton=1`,
    ).toArray()[0];
    const retained = this.ctx.storage.kv.get<OperationIdentity>("operation-token-retired-gateway:v1");
    const saved = row ?? tombstone;
    return {...base, state:saved?.state ?? "UNKNOWN", retainedGateway:saved?.gateway_id ? {gatewayId:saved.gateway_id,gatewayGeneration:saved.gateway_generation,activationId:saved.activation_id} : retained && sameOperationIdentity(retained,retained) ? retained : null,
      operationalKeysKnown:true, keyPurposes,
      cleanupDebt: tokenCleanupDebt(row, tombstone)};
  }

  drainOperation(identity: OperationIdentity) {
    const inspection = this.inspectOperation(identity);
    const drain = this.operation.drainStatus();
    return { ...drain, state:inspection.matches && inspection.schemaStatus === "SUPPORTED" && inspection.operationalKeysKnown ? drain.state : "UNKNOWN", cleanupDebt:inspection.cleanupDebt };
  }

  changeOperation(input: OperationChangeInput): OperationChangeResult {
    if (input.identity.kind !== "token" || input.action === "retire") return {ok:false,code:"invalid_input"};
    return this.operation.change(input);
  }

  /** Retiring a token must name the exact gateway it actually prepared. */
  changeGatewayOperation(input: OperationChangeInput & {gateway: GatewayAccess}): OperationChangeResult {
    if (input.identity.kind !== "token" || input.action !== "retire") return {ok:false,code:"invalid_input"};
    const gatewayIdentity: OperationIdentity = {kind:"gateway",...input.gateway};
    const retained = this.ctx.storage.kv.get<OperationIdentity>("operation-token-retired-gateway:v1");
    const sql = this.ctx.storage.sql;
    const table = tableExistsForOperation(sql,"enrollment_token") && sql.exec("SELECT 1 FROM enrollment_token LIMIT 1").toArray().length ? "enrollment_token" : "token_tombstones";
    let actual: OperationIdentity | null = retained ?? null;
    if (tableExistsForOperation(sql,table)) {
      const row = sql.exec<{account_id:string;account_generation:string;gateway_id:string|null;gateway_generation:string|null}>(
        `SELECT account_id,account_generation,gateway_id,gateway_generation FROM ${table} WHERE singleton=1`,
      ).toArray()[0];
      if (row?.gateway_id !== null && row?.gateway_id !== undefined) actual = {kind:"gateway",accountId:row.account_id,accountGeneration:row.account_generation,gatewayId:row.gateway_id,gatewayGeneration:row.gateway_generation!};
    }
    if (actual === null || !sameOperationIdentity(actual,gatewayIdentity) || (retained !== undefined && !sameOperationIdentity(retained,gatewayIdentity))) return {ok:false,code:"identity_mismatch"};
    return this.ctx.storage.transactionSync(() => {
      const result = this.operation.change(input);
      if (result.ok) this.ctx.storage.kv.put("operation-token-retired-gateway:v1",gatewayIdentity);
      return result;
    });
  }

  private operationCoverageComplete(): boolean {
    const sql = this.ctx.storage.sql;
    try {
      if (!tableExistsForOperation(sql,"_sql_schema_migrations")) return false;
      const version = sql.exec<{version:number}>("SELECT MAX(version) AS version FROM _sql_schema_migrations").one().version;
      if (version !== 9 && version !== 10) return false;
      const row = sql.exec<CleanupDebtLiveRow>("SELECT state FROM enrollment_token WHERE singleton=1").toArray()[0];
      const tombstone = sql.exec<CleanupDebtTombstoneRow>(
        `SELECT state,gateway_id,gateway_generation,activation_id,prepared_gateway_verified,
                prepared_gateway_proof_json,account_id,account_generation,reservation_id,
                token_generation,token_do_id
         FROM token_tombstones WHERE singleton=1`,
      ).toArray()[0];
      // A tombstoned token has no live row, can never accept new activity and
      // never opens another hold, so a settled tombstone certifies coverage just
      // as a live ISSUED/CLAIMED row does. Anything still owing cleanup does not.
      return tokenCleanupDebt(row, tombstone) === 0 && this.operationalKeyInventory() !== null && this.enrollmentKeyInventory() !== null;
    } catch { return false; } // Unsupported/malformed inventories never certify coverage.
  }

  private enrollmentKeyInventory(): Array<EnrollmentKeySelection & { recordCount: number; state: TokenState; expiresAt: number }> | null {
    try {
      const row = this.row();
      if (row === null) {
        // Only a retained terminal record proves there is no live envelope.
        return this.ctx.storage.sql.exec("SELECT 1 FROM token_tombstones WHERE singleton=1 AND state IN ('INVALIDATED','EXPIRED')").toArray().length === 1 ? [] : null;
      }
      if (!validStoredEnvelope(row) || !Number.isSafeInteger(row.expires_at) || row.expires_at <= 0) return null;
      return [{ ...storedEnvelope(row), recordCount:1, state:row.state, expiresAt:row.expires_at }];
    } catch { return null; } // Missing/partial schema never proves zero dependencies.
  }

  private operationalKeyInventory(): OperationalKeyUsage[] | null {
    const usage: OperationalKeyUsage[] = [];
    try {
      for (const [prefix, purpose] of [["token_secret", "enrollment_token"], ["credential", "prepared_gateway"]] as const) {
        const row = this.ctx.storage.sql.exec<{
          format_version: 1 | 2; key_version: number;
          nonce_type: string; ciphertext_type: string;
          nonce_bytes: number | null; ciphertext_bytes: number | null;
        }>(`SELECT ${prefix}_format_version AS format_version,
          ${prefix}_key_version AS key_version, typeof(${prefix}_nonce) AS nonce_type,
          typeof(${prefix}_ciphertext) AS ciphertext_type,
          length(${prefix}_nonce) AS nonce_bytes, length(${prefix}_ciphertext) AS ciphertext_bytes
          FROM enrollment_token WHERE singleton=1 LIMIT 1`).toArray()[0];
        if (row === undefined) continue;
        if (!validOperationalKeyTag(row.format_version, row.key_version)) return null;
        if (row.nonce_type === "null" && row.ciphertext_type === "null") continue;
        if (row.nonce_type !== "blob" || row.ciphertext_type !== "blob" || row.nonce_bytes !== 12 ||
            row.ciphertext_bytes === null || !Number.isSafeInteger(row.ciphertext_bytes) || row.ciphertext_bytes < 16 ||
            !Number.isSafeInteger(row.nonce_bytes + row.ciphertext_bytes)) return null;
        usage.push({family:"operational", purpose, formatVersion:row.format_version,
          keyVersion:row.key_version, recordCount:1, byteCount:row.nonce_bytes + row.ciphertext_bytes});
      }
      return usage;
    } catch { return null; } // Missing columns or malformed schema cannot certify key inventory.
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

  private operationIdentity(): OperationIdentity | null {
    const sql = this.ctx.storage.sql;
    for (const table of ["enrollment_token","token_tombstones"]) {
      if (!tableExistsForOperation(sql,table)) continue;
      const row = sql.exec<{account_id:string;account_generation:string;token_do_id:string;token_generation:string;reservation_id:string}>(
        `SELECT account_id,account_generation,token_do_id,token_generation,reservation_id FROM ${table} WHERE singleton=1`,
      ).toArray()[0];
      if (row) return {kind:"token",accountId:row.account_id,accountGeneration:row.account_generation,tokenDoId:row.token_do_id,tokenGeneration:row.token_generation,reservationId:row.reservation_id};
    }
    return this.ctx.storage.kv.get<OperationIdentity>("operation-token-identity:v1") ?? null;
  }

  async issue(input: EnrollmentIssueInput): Promise<EnrollmentIssueResult> {
    if (!this.validIssue(input) || input.tokenDoId !== this.ctx.id.toString()) throw new Error("invalid_enrollment_issue");
    const identity: OperationIdentity = {kind:"token",accountId:input.accountId,accountGeneration:input.accountGeneration,tokenDoId:input.tokenDoId,tokenGeneration:input.tokenGeneration,reservationId:input.reservationId};
    this.operation.admission(identity);
    // Retain exact admitted identity before crypto yields, even before payload exists.
    if (this.operationIdentity() === null) this.ctx.storage.kv.put("operation-token-identity:v1",identity);
    const hold = this.operation.beginIo("enrollment", identity);
    try {
      const result = await this.issueAdmitted(input, hold);
      this.operation.recheck(hold);
      this.operation.settleIo(hold);
      return result;
    } catch (error) {
      if (error instanceof OperationUnavailableError) this.operation.settleIo(hold);
      else this.operation.abandonIo(hold);
      throw error;
    }
  }

  private async issueAdmitted(input: EnrollmentIssueInput, permit: OperationPermit): Promise<EnrollmentIssueResult> {
    if (!this.validIssue(input) || input.tokenDoId !== this.ctx.id.toString()) {
      throw new Error("invalid_enrollment_issue");
    }
    if (this.tombstone !== null) throw new Error("enrollment_token_terminal");
    if (input.serviceGrant) this.ctx.storage.kv.put("cloud:enrollment-grant:v1", input.serviceGrant);
    let row = this.row();
    if (row === null) {
      // Capture writer versions before any issuance crypto yields.
      const envelope = selectEnrollmentKeys(this.env);
      const secret = randomSecret();
      const digest = await sha256(secret);
      this.operation.recheck(permit);
      const assignedGatewayId = await deriveAssignedGatewayId(input.tokenDoId, envelope, this.env);
      this.operation.recheck(permit);
      const sealedSecret = await sealOperationalJson(
        { secret },
        tokenOperationalIdentity(input, 1),
        this.env,
      );
      await this.waitAtCredentialBarrier();
      this.operation.recheck(permit);
      row = this.row();
      if (this.tombstone !== null) throw new Error("enrollment_token_terminal");
      if (row === null) {
        const expiresAt = Date.now() + input.expiresInSeconds * 1_000;
        this.ctx.storage.sql.exec(
          `INSERT INTO enrollment_token
           (singleton, state, digest, token_do_id, token_generation,
            account_id, account_generation, reservation_id, expires_at,
            token_secret_nonce, token_secret_ciphertext, token_secret_format_version,
            token_secret_key_version, credential_revision, envelope_format_version,
            enrollment_signing_key_version, gateway_id_key_version, assigned_gateway_id)
           VALUES (1, 'ISSUED', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?, ?, ?)`,
          digest,
          input.tokenDoId,
          input.tokenGeneration,
          input.accountId,
          input.accountGeneration,
          input.reservationId,
          expiresAt,
          sealedSecret.nonce,
          sealedSecret.ciphertext,
          sealedSecret.formatVersion,
          sealedSecret.keyVersion,
          envelope.formatVersion,
          envelope.signingKeyVersion,
          envelope.routingKeyVersion,
          assignedGatewayId,
        );
        await this.ctx.storage.setAlarm(expiresAt);
        row = this.row();
      }
    }
    if (row === null || !this.sameIssue(row, input) || isTerminal(row.state) || !validStoredEnvelope(row)) {
      throw new Error("enrollment_token_already_issued");
    }
    if (row.expires_at <= Date.now()) {
      await this.expire(row);
      throw new Error("enrollment_token_terminal");
    }
    const confirmed = await this.env.RELAY_ACCOUNT.getByName(
      row.account_id,
    ).confirmTokenIssued(this.reservationFence(row));
    this.operation.recheck(permit);
    if (!confirmed) {
      await this.terminalize(row, "INVALIDATED");
      throw new Error("enrollment_issue_invalidated");
    }
    const tokenSecret = await this.tokenSecret(row);
    this.operation.recheck(permit);
    const enrollmentToken = await signSelectedEnrollmentToken(
      row.token_do_id,
      tokenSecret,
      storedEnvelope(row),
      this.env,
    );
    this.operation.recheck(permit);
    const latest = this.row();
    if (
      latest === null ||
      isTerminal(latest.state) ||
      !this.sameIssue(latest, input) ||
      !sameStoredEnvelope(latest, row) ||
      latest.expires_at <= Date.now()
    ) {
      throw new Error("enrollment_token_terminal");
    }
    if (!(await this.env.RELAY_ACCOUNT.getByName(latest.account_id).confirmTokenIssued(this.reservationFence(latest)))) throw new Error("enrollment_issue_invalidated");
    this.operation.recheck(permit);
    const completed = this.row();
    if (completed === null || completed.state !== latest.state ||
        !sameStoredEnvelope(completed, latest) || !this.sameIssue(completed, input) ||
        completed.expires_at !== latest.expires_at || completed.expires_at <= Date.now()) throw new Error("enrollment_token_lifecycle_changed");
    return {
      enrollmentToken,
      expiresAt: Math.floor(latest.expires_at / 1_000),
    };
  }

  async redeem(input: EnrollmentRedeemInput): Promise<EnrollmentResult | null> {
    // An older ingress cannot supply the exact envelope binding. It must retry
    // through a compatible ingress before this object admits any work.
    if (!Object.hasOwn(input, "envelope")) throw new OperationUnavailableError();
    if (this.operation.inspect().state === "ABSENT" && operationDeploymentMode(this.env) === "serving") return null;
    const hold = this.operation.beginIo("enrollment");
    try {
      const result = await this.redeemAdmitted(input, hold);
      this.operation.recheck(hold);
      this.operation.settleIo(hold);
      return result;
    } catch (error) {
      if (error instanceof OperationUnavailableError || error instanceof EnrollmentCodeUsedError) this.operation.settleIo(hold);
      else this.operation.abandonIo(hold);
      throw error;
    }
  }

  private async redeemAdmitted(input: EnrollmentRedeemInput, permit: OperationPermit): Promise<EnrollmentResult | null> {
    if (
      this.tombstone !== null ||
      !validEnrollmentKeySelection(input.envelope) ||
      !isGatewayId(input.gatewayId) ||
      !/^[A-Za-z0-9_-]{43}$/.test(input.secret)
    ) {
      return null;
    }
    let row = this.row();
    if (row === null || isTerminal(row.state) || !validStoredEnvelope(row) ||
        !sameEnvelopeSelection(storedEnvelope(row), input.envelope)) return null;
    const admitted = row;
    if (row.expires_at <= Date.now()) {
      await this.expire(row);
      return null;
    }
    const suppliedDigest = await sha256(input.secret);
    this.operation.recheck(permit);
    row = this.row();
    if (
      row === null ||
      isTerminal(row.state) ||
      !sameStoredEnvelope(row, admitted) ||
      !this.sameFence(row, this.reservationFence(admitted)) ||
      row.expires_at <= Date.now() ||
      !constantTimeEqual(suppliedDigest, row.digest)
    ) {
      return null;
    }
    if (row.assigned_gateway_id === null) {
      // A legacy prepared gateway is authoritative. An unprepared legacy token
      // derives once with its legacy routing key, never the active v2 key.
      const beforeAssignment = row;
      const assigned = row.gateway_id ?? await deriveAssignedGatewayId(row.token_do_id, storedEnvelope(row), this.env);
      this.operation.recheck(permit);
      row = this.row();
      if (row === null || isTerminal(row.state) || !sameStoredEnvelope(row, beforeAssignment) ||
          row.state !== beforeAssignment.state || row.expires_at !== beforeAssignment.expires_at || row.expires_at <= Date.now() ||
          !this.sameFence(row, this.reservationFence(beforeAssignment)) ||
          assigned !== input.gatewayId) return null;
      this.ctx.storage.sql.exec("UPDATE enrollment_token SET assigned_gateway_id=? WHERE singleton=1 AND assigned_gateway_id IS NULL", assigned);
      row = this.row();
    }
    if (row === null || row.assigned_gateway_id !== input.gatewayId ||
        !sameEnvelopeSelection(storedEnvelope(row), input.envelope)) return null;
    const assignedRow = row;
    if (row.state === "CLAIMED") {
      return row.gateway_id === input.gatewayId
        ? await this.resultFromRow(row, permit)
        : null;
    }
    if (row.gateway_id !== null && row.gateway_id !== input.gatewayId) return null;
    if (row.state === "ISSUED") {
      const activationId = crypto.randomUUID();
      const gatewayGeneration = crypto.randomUUID();
      const credentials: PreparedCredentials = {
        gatewaySecret: randomSecret(),
        deliveryKey: randomSecret(),
        tenant: randomSecret(16),
        ownerId: crypto.randomUUID(),
      };
      const sealed = await sealOperationalJson(
        credentials,
        preparedOperationalIdentity(
          this.reservationFence(row),
          input.gatewayId,
          gatewayGeneration,
          1,
        ),
        this.env,
      );
      row = this.ctx.storage.transactionSync(() => {
        this.operation.recheck(permit);
        const latest = this.row();
        if (latest === null || isTerminal(latest.state) ||
            !sameStoredEnvelope(latest, assignedRow) ||
            !this.sameFence(latest, this.reservationFence(assignedRow)) ||
            latest.assigned_gateway_id !== input.gatewayId ||
            latest.expires_at !== assignedRow.expires_at || latest.expires_at <= Date.now()) return null;
        // Encryption yields. A twin may already have saved the one credential
        // set; adopt that row instead of refusing it or overwriting its secrets.
        if (latest.state !== "ISSUED") {
          return latest.gateway_id === input.gatewayId ? latest : null;
        }
        const prepared = this.ctx.storage.sql.exec(
          `UPDATE enrollment_token
           SET state = 'PREPARED', activation_id = ?, gateway_id = ?,
               gateway_generation = ?, credential_nonce = ?,
               credential_ciphertext = ?, credential_format_version = ?,
               credential_key_version = ?, credential_revision = 1
           WHERE singleton = 1 AND state = 'ISSUED' AND gateway_id IS NULL`,
          activationId,
          input.gatewayId,
          gatewayGeneration,
          sealed.nonce,
          sealed.ciphertext,
          sealed.formatVersion,
          sealed.keyVersion,
        );
        prepared.toArray();
        return prepared.rowsWritten < 1 ? null : this.row();
      });
      if (row?.state === "CLAIMED") return this.resultFromRow(row, permit);
    }
    if (row === null || row.state !== "PREPARED" || row.gateway_id !== input.gatewayId) {
      return null;
    }
    const activation = this.activationFence(row);
    // Child setup spans RPCs and is not safe to run twice at once. Queue only
    // activation work; lifecycle fencing and cleanup must remain able to run.
    const previous = this.activationTail;
    let release!: () => void;
    this.activationTail = new Promise<void>((resolve) => { release = resolve; });
    try {
      await previous;
      this.operation.recheck(permit);
      const latest = this.row();
      if (latest === null || !this.stillRedeemable(activation, permit, row)) return null;
      if (latest.state === "CLAIMED") return await this.resultFromRow(latest, permit);
      row = latest;
      const initialization = await this.initialization(row);
      this.operation.recheck(permit);
      if (!this.stillRedeemable(activation, permit, row)) return null;
      const account = this.env.RELAY_ACCOUNT.getByName(row.account_id);
      if (!(await account.beginActivation(activation, initialization.serviceGrant ?? undefined))) {
        return null;
      }
      this.failAfter(input.testFailureAfter, "begin_activation");
      if (!this.stillRedeemable(activation, permit, row)) {
        return null;
      }

      const gateway = this.env.GATEWAY_RELAY.getByName(activation.gatewayId);
      if (!(await gateway.initializeEnrollment(initialization))) {
        if (await account.rejectActivation(activation) &&
            this.stillRedeemable(activation, permit, row)) {
          this.ctx.storage.sql.exec(
            `UPDATE enrollment_token SET state='ISSUED',activation_id=NULL,
                 gateway_id=NULL,gateway_generation=NULL,credential_nonce=NULL,
                 credential_ciphertext=NULL,credential_revision=1
             WHERE singleton=1 AND state='PREPARED' AND activation_id=?
               AND gateway_id=? AND gateway_generation=?`,
            activation.activationId,
            activation.gatewayId,
            activation.gatewayGeneration,
          );
        }
        return null;
      }
      this.failAfter(input.testFailureAfter, "initialize_gateway");
      if (!this.stillRedeemable(activation, permit, row)) return null;

      if (!(await account.commitActivation(activation))) {
        return null;
      }
      this.failAfter(input.testFailureAfter, "commit_account");
      if (!this.stillRedeemable(activation, permit, row)) return null;

      if (!(await gateway.activateEnrollment(activation))) {
        return null;
      }
      this.failAfter(input.testFailureAfter, "activate_gateway");
      if (!this.stillRedeemable(activation, permit, row)) return null;

      const access = accessFromActivation(activation);
      if (!(await this.env.GATEWAY_DIRECTORY.getByName(activation.gatewayId).register(access))) {
        return null;
      }
      if (this.postDirectoryBarrier !== null) {
        await this.waitAtPostDirectoryBarrier();
      }
      this.failAfter(input.testFailureAfter, "register_directory");
      if (!this.stillRedeemable(activation, permit, row)) return null;

      if (!(await account.confirmTokenIssued(activation))) return null;
      this.operation.recheck(permit);
      if (!this.stillRedeemable(activation,permit,row)) return null;
      const claimed = this.ctx.storage.sql.exec(
        `UPDATE enrollment_token SET state = 'CLAIMED', claimed_gateway = 1, claimed_at = COALESCE(claimed_at, ?)
         WHERE singleton = 1 AND state = 'PREPARED' AND activation_id = ?
           AND gateway_id = ? AND gateway_generation = ?`,
        Date.now(),
        activation.activationId,
        activation.gatewayId,
        activation.gatewayGeneration,
      );
      claimed.toArray();
      if (claimed.rowsWritten < 1) {
        const replay = this.row();
        return replay !== null &&
          replay.state === "CLAIMED" &&
          this.sameActivation(replay, activation)
          ? await this.resultFromRow(replay, permit)
          : null;
      }
      const claimedRow = this.row();
      return claimedRow === null ? null : this.resultFromRow(claimedRow, permit);
    } finally {
      release();
    }
  }

  readPreparedIdentity(input: ReservationFence): (ActivationFence & {
    state: Exclude<TokenState, "ISSUED">;
  }) | null {
    if (!this.validFence(input) || input.tokenDoId !== this.ctx.id.toString() ||
        this.tombstone !== null) return null;
    const row = this.row();
    if (row === null || !this.sameFence(row, input) ||
        row.state === "ISSUED" ||
        !isUuid(row.activation_id ?? "") || !isGatewayId(row.gateway_id ?? "") ||
        !isUuid(row.gateway_generation ?? "")) return null;
    return { ...this.activationFence(row), state: row.state };
  }

  async invalidate(input: ReservationFence): Promise<boolean> {
    return this.withOperationMaintenance(() => this.invalidateMaintenance(input));
  }

  private async invalidateMaintenance(input: ReservationFence): Promise<boolean> {
    this.assertOperationMutable();
    if (!tableExistsForOperation(this.ctx.storage.sql,"enrollment_token")) this.migrate();
    if (!this.validFence(input)) return false;
    if (this.tombstone !== null) {
      return tokenTombstoneMatches(this.tombstone, input) &&
        await this.resumeOrdinaryAccountCleanup();
    }
    let row = this.row();
    if (row === null) {
      this.ctx.storage.sql.exec(
        `INSERT INTO enrollment_token
         (singleton, state, digest, token_do_id, token_generation,
          account_id, account_generation, reservation_id, expires_at,
          token_secret_nonce, token_secret_ciphertext, credential_revision)
         VALUES (1, 'INVALIDATED', '', ?, ?, ?, ?, ?, 0, NULL, NULL, 1)`,
        input.tokenDoId,
        input.tokenGeneration,
        input.accountId,
        input.accountGeneration,
        input.reservationId,
      );
      row = this.row();
    }
    if (row === null || !this.sameFence(row, input)) return false;
    return this.terminalize(row, "INVALIDATED");
  }

  async purgeTerminal(
    input: ReservationFence & TerminalCleanupInput & {
      expectedMedia?: TerminalMediaExpectation | null;
    },
  ): Promise<TerminalTokenProof> {
    return this.withOperationMaintenance(() => this.purgeTerminalMaintenance(input));
  }

  private async purgeTerminalMaintenance(
    input: ReservationFence & TerminalCleanupInput & {
      expectedMedia?: TerminalMediaExpectation | null;
    },
  ): Promise<TerminalTokenProof> {
    this.assertOperationMutable();
    if (!tableExistsForOperation(this.ctx.storage.sql,"enrollment_token")) this.migrate();
    this.terminalPurgeCalls += 1;
    await this.waitAtTerminalPurgeBarrier();
    return this.purgeForProof(input);
  }

  async cleanupExpired(
    input: ReservationFence & { deadlineAt: number } & {
      expectedMedia?: TerminalMediaExpectation | null;
    },
  ): Promise<TerminalTokenProof> {
    return this.withOperationMaintenance(() => this.cleanupExpiredMaintenance(input));
  }

  private async cleanupExpiredMaintenance(
    input: ReservationFence & { deadlineAt: number } & {
      expectedMedia?: TerminalMediaExpectation | null;
    },
  ): Promise<TerminalTokenProof> {
    this.assertOperationMutable();
    if (!tableExistsForOperation(this.ctx.storage.sql,"enrollment_token")) this.migrate();
    await this.waitAtExpiredCleanupBarrier();
    if (this.failExpiredCleanupAfterBarrier) {
      this.failExpiredCleanupAfterBarrier = false;
      throw new Error("test_injected_expired_cleanup_failure");
    }
    return this.purgeForProof({
      ...input,
      operationId: input.reservationId,
    });
  }

  private async purgeForProof(
    input: ReservationFence & TerminalCleanupInput & {
      expectedMedia?: TerminalMediaExpectation | null;
    },
  ): Promise<TerminalTokenProof> {
    this.assertOperationMutable();
    if (!tableExistsForOperation(this.ctx.storage.sql,"enrollment_token")) this.migrate();
    if (!this.validFence(input) || input.tokenDoId !== this.ctx.id.toString() ||
        !isUuid(input.operationId) || !Number.isInteger(input.deadlineAt)) {
      throw new Error("invalid_terminal_token_cleanup");
    }
    assertTerminalDeadline(input.deadlineAt);
    if (this.cleanupFailure === "account") {
      this.cleanupFailure = null;
      return tokenTerminalProof(input, "RETRY", false);
    }
    if (this.tombstone !== null) {
      const outcome = tokenTombstoneOutcome(
        this.tombstone,
        input,
        input.operationId,
      );
      if (strongTokenTombstone(this.tombstone) &&
          tokenTombstoneMatches(this.tombstone, input)) {
        this.removeSavedGrant(this.tombstone.tokenGeneration);
      }
      const payloadAbsent = this.tokenPayloadAbsent();
      return tokenTerminalProof(
        input,
        outcome === "VERIFIED" && !payloadAbsent ? "RETRY" : outcome,
        payloadAbsent,
        preparedGatewayProof(this.tombstone),
        this.tombstone.operationId,
      );
    }

    let row = this.row();
    if (row === null) {
      this.ctx.storage.sql.exec(
        `INSERT INTO enrollment_token
         (singleton, state, digest, token_do_id, token_generation,
          account_id, account_generation, reservation_id, expires_at,
          token_secret_nonce, token_secret_ciphertext, credential_revision)
         VALUES (1, 'INVALIDATED', '', ?, ?, ?, ?, ?, 0, NULL, NULL, 1)`,
        input.tokenDoId,
        input.tokenGeneration,
        input.accountId,
        input.accountGeneration,
        input.reservationId,
      );
      row = this.row();
    }
    if (row === null || !this.sameFence(row, input)) {
      return tokenTerminalProof(input, "MISMATCH", false);
    }

    let preparedProof: TerminalPreparedGatewayProof | null = null;
    if (row.activation_id !== null) {
      const nested = await this.cleanupPreparedForProof(row, input);
      assertTerminalDeadline(input.deadlineAt);
      if (typeof nested === "string") {
        return tokenTerminalProof(input, nested, false);
      }
      preparedProof = nested;
    }

    await this.compact(
      row,
      "INVALIDATED",
      input.operationId,
      preparedProof,
    );
    assertTerminalDeadline(input.deadlineAt);
    const outcome = this.tombstone === null
      ? "MISMATCH"
      : tokenTombstoneOutcome(this.tombstone, input, input.operationId);
    const payloadAbsent = this.tokenPayloadAbsent();
    return tokenTerminalProof(
      input,
      payloadAbsent ? outcome : "MISMATCH",
      payloadAbsent,
      this.tombstone === null
        ? undefined
        : preparedGatewayProof(this.tombstone),
    );
  }

  private async cleanupPreparedForProof(
    row: TokenRow,
    input: ReservationFence & TerminalCleanupInput & {
      expectedMedia?: TerminalMediaExpectation | null;
    },
  ): Promise<PreparedGatewayCleanupProof> {
    const activation = this.activationFence(row);
    const access = accessFromActivation(activation);
    if (this.cleanupFailure === "directory") {
      this.cleanupFailure = null;
      return "RETRY";
    }
    const directoryProof = await this.env.GATEWAY_DIRECTORY.getByName(
      access.gatewayId,
    ).purgeTerminal({ ...access, ...terminalChildInput(input) });
    assertTerminalDeadline(input.deadlineAt);
    if (this.cleanupFailure === "gateway") {
      this.cleanupFailure = null;
      return "RETRY";
    }
    // This prepared cleanup reaches the gateway BEFORE the round's own
    // gateway loop does, so the account's media expectation has to travel
    // with it; without it the gateway fails closed and the round parks on
    // `inventory_unqualified`. The token never interprets it.
    const gatewayProof = await this.env.GATEWAY_RELAY.getByName(
      access.gatewayId,
    ).purgeTerminal({
      ...access,
      ...terminalChildInput(input),
      expectedMedia: input.expectedMedia,
    });
    assertTerminalDeadline(input.deadlineAt);
    const outcome = combinedGatewayOutcome(
      access,
      input.operationId,
      directoryProof,
      gatewayProof,
    );
    if (outcome !== "VERIFIED") return outcome;
    return {
      ...access,
      activationId: activation.activationId,
      directoryProof,
      gatewayProof,
    };
  }

  private tokenPayloadAbsent(): boolean {
    return this.ctx.storage.kv.get("cloud:enrollment-grant:v1") === undefined &&
      this.ctx.storage.sql
      .exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM enrollment_token",
      )
      .one().count === 0;
  }

  testFailNextCleanup(step: CleanupFailureStep): void {
    this.assertTestMode();
    this.cleanupFailure = step;
  }

  testArmCredentialBarrier(): void {
    this.assertTestMode();
    let markEntered: () => void = () => undefined;
    let releaseNow: () => void = () => undefined;
    const entered = new Promise<void>((resolve) => {
      markEntered = resolve;
    });
    const release = new Promise<void>((resolve) => {
      releaseNow = resolve;
    });
    this.credentialBarrier = { entered, release, markEntered, releaseNow };
  }

  async testWaitForCredentialBarrier(): Promise<void> {
    this.assertTestMode();
    const barrier = this.credentialBarrier;
    if (barrier === null) throw new Error("test_barrier_not_armed");
    await barrier.entered;
  }

  testReleaseCredentialBarrier(): void {
    this.assertTestMode();
    this.credentialBarrier?.releaseNow();
  }

  testFailNextRecoveryStatus(): void {
    this.assertTestMode();
    this.failRecoveryStatusOnce = true;
  }

  testArmPostDirectoryBarrier(): void {
    this.assertTestMode();
    let markEntered: () => void = () => undefined;
    let releaseNow: () => void = () => undefined;
    const entered = new Promise<void>((resolve) => {
      markEntered = resolve;
    });
    const release = new Promise<void>((resolve) => {
      releaseNow = resolve;
    });
    this.postDirectoryBarrier = { entered, release, markEntered, releaseNow };
  }

  async testWaitForPostDirectoryBarrier(): Promise<void> {
    this.assertTestMode();
    const barrier = this.postDirectoryBarrier;
    if (barrier === null) throw new Error("test_barrier_not_armed");
    await barrier.entered;
  }

  testReleasePostDirectoryBarrier(): void {
    this.assertTestMode();
    this.postDirectoryBarrier?.releaseNow();
  }

  testArmTerminalPurgeBarrier(): void {
    this.assertTestMode();
    let markEntered: () => void = () => undefined;
    let releaseNow: () => void = () => undefined;
    const entered = new Promise<void>((resolve) => {
      markEntered = resolve;
    });
    const release = new Promise<void>((resolve) => {
      releaseNow = resolve;
    });
    this.terminalPurgeBarrier = { entered, release, markEntered, releaseNow };
  }

  async testWaitForTerminalPurgeBarrier(): Promise<void> {
    this.assertTestMode();
    const barrier = this.terminalPurgeBarrier;
    if (barrier === null) throw new Error("test_barrier_not_armed");
    await barrier.entered;
  }

  testReleaseTerminalPurgeBarrier(): void {
    this.assertTestMode();
    this.terminalPurgeBarrier?.releaseNow();
  }

  testTerminalPurgeCallCount(): number {
    this.assertTestMode();
    return this.terminalPurgeCalls;
  }

  testArmExpiredCleanupBarrier(): void {
    this.assertTestMode();
    let markEntered: () => void = () => undefined;
    let releaseNow: () => void = () => undefined;
    const entered = new Promise<void>((resolve) => {
      markEntered = resolve;
    });
    const release = new Promise<void>((resolve) => {
      releaseNow = resolve;
    });
    this.expiredCleanupBarrier = { entered, release, markEntered, releaseNow };
  }

  async testWaitForExpiredCleanupBarrier(): Promise<void> {
    this.assertTestMode();
    const barrier = this.expiredCleanupBarrier;
    if (barrier === null) throw new Error("test_barrier_not_armed");
    await barrier.entered;
  }

  testReleaseExpiredCleanupBarrierWithFailure(): void {
    this.assertTestMode();
    this.failExpiredCleanupAfterBarrier = true;
    this.expiredCleanupBarrier?.releaseNow();
  }

  testFailNextOrdinaryAccountResponse(): void {
    this.assertTestMode();
    this.failOrdinaryAccountResponseOnce = true;
  }

  async alarm(): Promise<void> {
    return this.withOperationMaintenance(() => this.alarmMaintenance());
  }

  private async alarmMaintenance(): Promise<void> {
    this.assertOperationMutable();
    if (this.tombstone !== null) {
      await this.resumeOrdinaryAccountCleanup();
      return;
    }
    const row = this.row();
    if (row === null) return;
    if (isTerminal(row.state)) {
      await this.terminalize(row, row.state);
      return;
    }
    if (row.expires_at > Date.now()) {
      await this.ctx.storage.setAlarm(row.expires_at);
      return;
    }
    await this.expire(row);
  }

  inspect(): {
    state: TokenState | "EMPTY";
    tokenGeneration?: string;
  } {
    if (this.tombstone !== null) {
      return {
        state: this.tombstone.state,
        tokenGeneration: this.tombstone.tokenGeneration,
      };
    }
    const row = this.row();
    return row === null
      ? { state: "EMPTY" }
      : {
          state: row.state,
          tokenGeneration: row.token_generation,
        };
  }

  private async expire(row: TokenRow): Promise<void> {
    if (row.state === "PREPARED") {
      const recovery = await this.recoverCommittedClaim(row);
      const latest = this.row();
      if (latest === null) return;
      if (isTerminal(latest.state)) {
        await this.terminalize(latest, latest.state);
        return;
      }
      if (!this.sameActivation(latest, this.activationFence(row))) return;
      if (latest.state === "CLAIMED") {
        await this.terminalize(latest, "EXPIRED");
        return;
      }
      if (latest.state !== "PREPARED") return;
      if (recovery === "UNKNOWN") {
        await this.ctx.storage.setAlarm(Date.now() + 1_000);
        return;
      }
      if (recovery === "COMMITTED") {
        this.markRecoveredClaim(row);
      }
    }
    await this.terminalize(this.row() ?? row, "EXPIRED");
  }

  private async recoverCommittedClaim(
    row: TokenRow,
  ): Promise<ClaimRecoveryStatus> {
    // Share one registration attempt across concurrent expiry/redemption work.
    // Lifecycle maintenance remains free to invalidate the token while we wait.
    const previous = this.recoveryTail;
    let release!: () => void;
    this.recoveryTail = new Promise<void>((resolve) => { release = resolve; });
    await previous;
    const startedAt = Date.now();
    console.log(JSON.stringify({ code: "enrollment.recovery.started", operationId: row.reservation_id }));
    let hold: OperationHold | undefined;
    try {
      hold = this.operation.beginIo("enrollment");
      const result = await this.recoverCommittedClaimAdmitted(row, hold);
      this.operation.recheck(hold);
      console.log(JSON.stringify({ code: "enrollment.recovery.ok", operationId: row.reservation_id,
        state: result, durationMs: Date.now() - startedAt }));
      return result;
    } catch (error) {
      console.warn(JSON.stringify({ code: "enrollment.recovery.degraded", operationId: row.reservation_id,
        errorCode: error instanceof OperationUnavailableError ? "operation_paused" : "enrollment_recovery_unknown",
        errorType: error instanceof Error ? "Error" : "unknown", durationMs: Date.now() - startedAt }));
      return "UNKNOWN";
    } finally {
      // The wrapper covers reads only. A rejected read has settled and cannot
      // leave a remote mutation behind. Registration owns a separate hold.
      try {
        if (hold !== undefined) this.operation.settleIo(hold);
      } finally {
        release();
      }
    }
  }

  private async recoverCommittedClaimAdmitted(
    row: TokenRow,
    permit: OperationPermit,
  ): Promise<ClaimRecoveryStatus> {
    if (
      row.activation_id === null ||
      row.gateway_id === null ||
      row.gateway_generation === null
    ) return "NOT_COMMITTED";
    const activation = this.activationFence(row);
    const access = accessFromActivation(activation);
    const recheck = () => {
      this.operation.recheck(permit);
      const latest = this.row();
      if (latest === null || latest.state !== "PREPARED" ||
          !this.sameActivation(latest, activation)) throw new OperationUnavailableError();
    };
    recheck();
    const attemptKey = `recovery:${activation.activationId}`;
    let registration = this.recoveryRegistrations.get(attemptKey);
    if (registration === undefined) {
      const orphan = this.operation.orphanedEnrollmentRecovery(permit, activation.activationId);
      if (orphan !== null) return this.recoverOrphanedRegistration(row, permit, activation, orphan, recheck);
    }
    if (!await this.accountAndGatewayActive(activation, recheck)) return "NOT_COMMITTED";
    recheck();
    const directory = this.env.GATEWAY_DIRECTORY.getByName(activation.gatewayId);
    if (registration !== undefined) {
      const registered = await directory.lookup(activation.gatewayId);
      recheck();
      if (registered !== null && sameAccess(registered, access)) {
        this.operation.settleIo(registration);
        this.recoveryRegistrations.delete(attemptKey);
        return "COMMITTED";
      }
    } else {
      registration = this.operation.beginCorrelatedIo("enrollment", attemptKey);
      this.recoveryRegistrations.set(attemptKey, registration);
    }
    let registered: boolean;
    try {
      // register is idempotent for this exact access and cannot revive a
      // directory tombstone. A live owner can reconcile the same attempt.
      registered = await directory.register(access);
    } catch (error) {
      this.operation.markIoUncertain(registration);
      throw error; // recoverCommittedClaim owns the content-free diagnostic.
    }
    this.operation.settleIo(registration);
    this.recoveryRegistrations.delete(attemptKey);
    recheck();
    return registered ? "COMMITTED" : "NOT_COMMITTED";
  }

  private async accountAndGatewayActive(activation: ActivationFence, recheck: () => void): Promise<boolean> {
    const { accountId, gatewayId } = activation;
    const owned = await this.env.RELAY_ACCOUNT.getByName(accountId).getActiveGateway(accountId, gatewayId);
    recheck();
    if (owned === null || !sameAccess(owned, accessFromActivation(activation))) return false;
    if (this.failRecoveryStatusOnce) {
      this.failRecoveryStatusOnce = false;
      throw new Error("test_injected_recovery_status_failure");
    }
    const gatewayState = await this.env.GATEWAY_RELAY.getByName(gatewayId).enrollmentState(activation);
    recheck();
    return gatewayState === "ACTIVE";
  }

  private async recoverOrphanedRegistration(
    row: TokenRow,
    permit: OperationPermit,
    activation: ActivationFence,
    orphan: OperationHold,
    recheck: () => void,
  ): Promise<ClaimRecoveryStatus> {
    const identity = { kind: "directory", ...accessFromActivation(activation) } as const;
    if (activation.tokenDoId !== this.ctx.id.toString() || !validOperationIdentity(identity)) {
      throw new Error("enrollment_recovery_unsettled");
    }
    // A strong directory tombstone closes the registration attempt even if
    // ordinary cleanup has already removed account or gateway activation.
    const directory = this.env.GATEWAY_DIRECTORY.getByName(activation.gatewayId);
    const inspection = await directory.inspectOperation();
    recheck();
    if (inspection?.version !== 1 || inspection.objectKind !== "directory" ||
        (inspection.directoryState !== "ABSENT" && inspection.directoryState !== "ACTIVE" &&
          inspection.directoryState !== "TOMBSTONED")) {
      throw new Error("enrollment_recovery_unsettled");
    }
    if (inspection.directoryState === "TOMBSTONED") {
      if (!isExactDirectoryTombstone(inspection, identity)) {
        throw new Error("enrollment_recovery_unsettled");
      }
      this.settleRecoveredRegistration(row, permit, orphan, false);
      return "NOT_COMMITTED";
    }
    if (!await this.accountAndGatewayActive(activation, recheck)) {
      throw new Error("enrollment_recovery_unsettled");
    }
    recheck();
    const registered = await directory.lookup(activation.gatewayId);
    if (registered === null || !sameOperationIdentity({ ...registered, kind: "directory" }, identity)) {
      throw new Error("enrollment_recovery_unsettled");
    }
    this.settleRecoveredRegistration(row, permit, orphan, true);
    return "COMMITTED";
  }

  private settleRecoveredRegistration(
    row: TokenRow,
    permit: OperationPermit,
    orphan: OperationHold,
    committed: boolean,
  ): void {
    const activation = this.activationFence(row);
    this.ctx.storage.transactionSync(() => {
      const latest = this.row();
      if (latest === null || latest.state !== "PREPARED" || latest.claimed_gateway !== 0 ||
          latest.expires_at !== row.expires_at || latest.expires_at > Date.now() ||
          !this.sameActivation(latest, activation)) throw new OperationUnavailableError();
      this.operation.settleOrphanedEnrollmentRecovery(permit, activation.activationId, orphan);
      // Persist the disposition with settlement so another eviction resumes
      // expiration or ordinary cleanup without trying to register again.
      if (committed) this.markRecoveredClaim(latest);
      else this.markTerminal(latest, "EXPIRED");
    });
  }

  private markRecoveredClaim(row: TokenRow): void {
    this.ctx.storage.sql.exec(
      `UPDATE enrollment_token SET state = 'CLAIMED', claimed_gateway = 1, claimed_at = COALESCE(claimed_at, ?)
       WHERE singleton = 1 AND state = 'PREPARED' AND activation_id = ?
         AND gateway_id = ? AND gateway_generation = ?`,
      Date.now(),
      row.activation_id,
      row.gateway_id,
      row.gateway_generation,
    );
  }

  private markTerminal(row: TokenRow, terminalState: "INVALIDATED" | "EXPIRED"): void {
    this.ctx.storage.sql.exec(
      `UPDATE enrollment_token SET state = ?, digest = '',
           token_secret_nonce = NULL, token_secret_ciphertext = NULL,
           credential_nonce = NULL, credential_ciphertext = NULL
       WHERE singleton = 1 AND token_generation = ?`,
      terminalState,
      row.token_generation,
    );
  }

  private async terminalize(
    row: TokenRow,
    terminalState: "INVALIDATED" | "EXPIRED",
  ): Promise<boolean> {
    if (!isTerminal(row.state)) {
      this.markTerminal(row, terminalState);
    }
    const latest = this.row();
    if (latest === null) return true;
    if (latest.activation_id === null) {
      await this.compact(latest, terminalState, null, null);
      return this.resumeOrdinaryAccountCleanup();
    }
    if (terminalState === "EXPIRED" && latest.claimed_gateway === 1) {
      const cleaned = await this.attemptCleanup("account", () =>
        this.env.RELAY_ACCOUNT.getByName(latest.account_id).markTokenTerminal(
          this.reservationFence(latest),
        ),
      );
      if (cleaned) {
        await this.compact(latest, terminalState, latest.reservation_id, null);
        return true;
      }
    } else if (terminalState === "INVALIDATED") {
      const cleanup = await this.cleanupPrepared(latest, terminalState);
      if (cleanup === "CLEANED") return true;
      if (cleanup === "PAUSED") {
        await this.ctx.storage.deleteAlarm();
        return false;
      }
    } else {
      const cleanup = await this.cleanupPrepared(latest, terminalState);
      if (cleanup === "CLEANED") return true;
      if (cleanup === "PAUSED") {
        await this.ctx.storage.deleteAlarm();
        return false;
      }
    }
    await this.ctx.storage.setAlarm(Date.now() + 1_000);
    return false;
  }

  private async resumeOrdinaryAccountCleanup(): Promise<boolean> {
    const tombstone = this.tombstone;
    if (tombstone !== null && strongTokenTombstone(tombstone)) {
      this.removeSavedGrant(tombstone.tokenGeneration);
    }
    if (tombstone === null || tombstone.operationId !== null ||
        !strongTokenTombstone(tombstone)) {
      return true;
    }
    if (this.cleanupFailure === "account") {
      this.cleanupFailure = null;
      await this.ctx.storage.setAlarm(Date.now() + 1_000);
      return false;
    }
    const proof = ordinaryTokenProof(tombstone, this.tokenPayloadAbsent());
    try {
      const account = this.env.RELAY_ACCOUNT.getByName(tombstone.accountId);
      const result = tombstone.ordinaryCleanup !== null
        ? await account.recordOrdinaryTokenCleanup(tombstone.ordinaryCleanup)
        : await account.recordOrdinaryTokenProof(proof);
      if (this.failOrdinaryAccountResponseOnce) {
        this.failOrdinaryAccountResponseOnce = false;
        await this.ctx.storage.setAlarm(Date.now() + 1_000);
        return false;
      }
      return result === "RECORDED" || result === "ALREADY_GONE" ||
        result === "TERMINAL_FENCED";
    } catch (error) {
      void error;
      await this.ctx.storage.setAlarm(Date.now() + 1_000);
      return false;
    }
  }

  private async cleanupPrepared(
    row: TokenRow,
    terminalState: "INVALIDATED" | "EXPIRED",
  ): Promise<PreparedCleanupResult> {
    const activation = this.activationFence(row);
    const access = accessFromActivation(activation);
    try {
      const directoryOutcome = await this.attemptCleanup("directory", () =>
        this.env.GATEWAY_DIRECTORY.getByName(access.gatewayId).tombstoneForEnrollmentCleanup(access));
      if (directoryOutcome !== "EXACT" && directoryOutcome !== "UNQUALIFIED") return "RETRY";
      if (!await this.attemptCleanup("gateway", () =>
        this.env.GATEWAY_RELAY.getByName(access.gatewayId).purge(access))) return "RETRY";
      const latest = this.row();
      // Another cleanup may have compacted and still need its account retry.
      if (latest === null) return "RETRY";
      if (!isTerminal(latest.state) || latest.state !== row.state ||
          latest.expires_at !== row.expires_at || latest.claimed_gateway !== row.claimed_gateway ||
          !this.sameActivation(latest, activation)) return "PAUSED";
      // The directory outcome already belongs to this fence. Settle the
      // orphan and compact without yielding between the two local steps.
      this.settleTerminalRecovery(latest, activation, directoryOutcome === "EXACT");
      await this.compact(latest, terminalState, null, null, {
        ...this.reservationFence(latest), purpose: "ordinary_reset", payloadAbsent: true,
        preparedGateway: { ...access, activationId: activation.activationId },
      });
      return await this.resumeOrdinaryAccountCleanup() ? "CLEANED" : "RETRY";
    } catch (error) {
      void error;
      return "RETRY";
    }
  }

  private settleTerminalRecovery(row: TokenRow, activation: ActivationFence, exactTombstone: boolean): void {
    const startedAt = Date.now();
    try {
      const permit = this.operation.admission();
      const identity = { kind: "directory", ...accessFromActivation(activation) } as const;
      if (activation.tokenDoId !== this.ctx.id.toString() || !validOperationIdentity(identity)) return;
      const orphan = this.operation.orphanedEnrollmentRecovery(permit, activation.activationId);
      if (orphan === null) return;

      if (!exactTombstone) throw new Error("enrollment_recovery_unsettled");
      this.operation.settleOrphanedEnrollmentRecovery(permit, activation.activationId, orphan);
    } catch (error) {
      // Ordinary cleanup can finish with the hold still outstanding.
      if (error instanceof OperationUnavailableError) return;
      console.warn(JSON.stringify({ code: "enrollment.recovery.degraded", operationId: row.reservation_id,
        errorCode: "enrollment_recovery_unknown", errorType: error instanceof Error ? "Error" : "unknown",
        durationMs: Date.now() - startedAt }));
    }
  }

  private async attemptCleanup<T>(
    step: CleanupFailureStep,
    operation: () => Promise<T>,
  ): Promise<T | false> {
    if (this.cleanupFailure === step) {
      this.cleanupFailure = null;
      return false;
    }
    try {
      return await operation();
    } catch (error) {
      void error;
      return false;
    }
  }

  private async compact(
    row: TokenRow,
    state: "INVALIDATED" | "EXPIRED",
    operationId: string | null,
    preparedGatewayProofValue: TerminalPreparedGatewayProof | null,
    ordinaryCleanup: OrdinaryTokenCleanup | null = null,
  ): Promise<void> {
    if (operationId === null && ordinaryCleanup === null) {
      ordinaryCleanup = { ...this.reservationFence(row), purpose: "ordinary_reset", payloadAbsent: true };
    }
    const activation = preparedGatewayProofValue !== null || ordinaryCleanup?.preparedGateway !== undefined
      ? this.activationFence(row)
      : null;
    const tombstone: TokenTombstone = {
      state,
      tokenGeneration: row.token_generation,
      tokenDoId: row.token_do_id,
      accountId: row.account_id,
      accountGeneration: row.account_generation,
      reservationId: row.reservation_id,
      operationId,
      activationId: activation?.activationId ?? null,
      gatewayId: activation?.gatewayId ?? null,
      gatewayGeneration: activation?.gatewayGeneration ?? null,
      preparedGatewayVerified: preparedGatewayProofValue !== null,
      preparedGatewayProof: preparedGatewayProofValue,
      ordinaryCleanup,
    };
    const hadGrant = this.ctx.storage.kv.get("cloud:enrollment-grant:v1") !== undefined;
    this.ctx.storage.transactionSync(() => {
      this.ctx.storage.kv.delete("cloud:enrollment-grant:v1");
      this.ctx.storage.sql.exec(
        `INSERT INTO token_tombstones
         (singleton, state, token_generation, token_do_id, account_id,
          account_generation, reservation_id, operation_id, activation_id,
          gateway_id, gateway_generation, prepared_gateway_verified,
          prepared_gateway_proof_json, terminal_at)
         VALUES (1, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
         ON CONFLICT(singleton) DO UPDATE SET
           state = excluded.state,
           token_generation = excluded.token_generation,
           token_do_id = excluded.token_do_id,
           account_id = excluded.account_id,
           account_generation = excluded.account_generation,
           reservation_id = excluded.reservation_id,
           operation_id = excluded.operation_id,
           activation_id = excluded.activation_id,
           gateway_id = excluded.gateway_id,
           gateway_generation = excluded.gateway_generation,
           prepared_gateway_verified = excluded.prepared_gateway_verified,
           prepared_gateway_proof_json = excluded.prepared_gateway_proof_json,
           terminal_at = excluded.terminal_at`,
        state,
        row.token_generation,
        row.token_do_id,
        row.account_id,
        row.account_generation,
        row.reservation_id,
        operationId,
        activation?.activationId ?? null,
        activation?.gatewayId ?? null,
        activation?.gatewayGeneration ?? null,
        preparedGatewayProofValue === null ? 0 : 1,
        ordinaryCleanup !== null ? JSON.stringify(ordinaryCleanup) :
          preparedGatewayProofValue === null ? null : JSON.stringify(preparedGatewayProofValue),
        Date.now(),
      );
      this.ctx.storage.sql.exec(
        "DELETE FROM enrollment_token WHERE singleton = 1 AND token_generation = ?",
        row.token_generation,
      );
    });
    this.tombstone = tombstone;
    if (hadGrant) this.logGrantRemoval(tombstone.tokenGeneration);
  }

  private removeSavedGrant(tokenGeneration: string): void {
    if (this.ctx.storage.kv.delete("cloud:enrollment-grant:v1")) {
      this.logGrantRemoval(tokenGeneration);
    }
  }

  private logGrantRemoval(tokenGeneration: string): void {
    console.log(JSON.stringify({ code: "enrollment.grant_cleanup.ok", tokenGeneration, count: 1 }));
  }

  private stillRedeemable(input: ActivationFence, permit: OperationPermit, binding: TokenRow): boolean {
    this.operation.recheck(permit);
    const row = this.row();
    return row !== null &&
      (row.state === "PREPARED" || row.state === "CLAIMED") &&
      row.expires_at === binding.expires_at && row.expires_at > Date.now() &&
      sameStoredEnvelope(row, binding) && this.sameActivation(row, input);
  }

  private sameActivation(row: TokenRow, input: ActivationFence): boolean {
    return (
      this.sameFence(row, input) &&
      row.activation_id === input.activationId &&
      row.gateway_id === input.gatewayId &&
      row.gateway_generation === input.gatewayGeneration
    );
  }

  private failAfter(
    requested: EnrollmentFailureStep | undefined,
    completed: EnrollmentFailureStep,
  ): void {
    if (requested === completed) throw new Error("test_injected_lost_response");
  }

  private migrate(): void {
    this.assertOperationMutable();
    this.ctx.storage.transactionSync(() => {
      const sql = this.ctx.storage.sql;
      sql.exec(`CREATE TABLE IF NOT EXISTS _sql_schema_migrations (
        version INTEGER PRIMARY KEY,
        applied_at INTEGER NOT NULL
      )`);
      let version = sql
        .exec<{ version: number }>(
          "SELECT COALESCE(MAX(version), 0) AS version FROM _sql_schema_migrations",
        )
        .one().version;
      if (!Number.isSafeInteger(version) || version > 10) throw new Error("unsupported_enrollment_token_schema");
      if (version < 5) {
        if (version < 3) {
          sql.exec("DROP TABLE IF EXISTS enrollment_token");
          sql.exec("DROP TABLE IF EXISTS token_tombstones");
          sql.exec(`CREATE TABLE enrollment_token (
          singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
          state TEXT NOT NULL CHECK (
            state IN ('ISSUED', 'PREPARED', 'CLAIMED', 'INVALIDATED', 'EXPIRED')
          ),
          digest TEXT NOT NULL,
          token_secret_nonce BLOB,
          token_secret_ciphertext BLOB,
          token_do_id TEXT NOT NULL,
          token_generation TEXT NOT NULL,
          account_id TEXT NOT NULL,
          account_generation TEXT NOT NULL,
          reservation_id TEXT NOT NULL,
          expires_at INTEGER NOT NULL,
          activation_id TEXT,
          gateway_id TEXT,
          gateway_generation TEXT,
          credential_nonce BLOB,
          credential_ciphertext BLOB,
          credential_revision INTEGER NOT NULL DEFAULT 1,
          claimed_gateway INTEGER NOT NULL DEFAULT 0
          )`);
          sql.exec(`CREATE TABLE token_tombstones (
          singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
          state TEXT NOT NULL CHECK (state IN ('INVALIDATED', 'EXPIRED')),
          token_generation TEXT NOT NULL,
          token_do_id TEXT,
          account_id TEXT,
          account_generation TEXT,
          reservation_id TEXT,
          operation_id TEXT,
          activation_id TEXT,
          gateway_id TEXT,
          gateway_generation TEXT,
          prepared_gateway_verified INTEGER NOT NULL DEFAULT 0,
          prepared_gateway_proof_json TEXT,
          terminal_at INTEGER NOT NULL
          )`);
        } else if (columnExists(sql, "enrollment_token", "token_secret")) {
          sql.exec("ALTER TABLE enrollment_token DROP COLUMN token_secret");
        }
        for (const column of [
          "token_do_id",
          "account_id",
          "account_generation",
          "reservation_id",
          "operation_id",
        ] as const) {
          if (!columnExists(sql, "token_tombstones", column)) {
            sql.exec(`ALTER TABLE token_tombstones ADD COLUMN ${column} TEXT`);
          }
        }
        sql.exec("DELETE FROM _sql_schema_migrations");
        sql.exec(
          "INSERT INTO _sql_schema_migrations (version, applied_at) VALUES (5, ?)",
          Date.now(),
        );
        version = 5;
      }
      for (const [column, definition] of [
        ["activation_id", "TEXT"],
        ["gateway_id", "TEXT"],
        ["gateway_generation", "TEXT"],
        ["prepared_gateway_verified", "INTEGER NOT NULL DEFAULT 0"],
      ] as const) {
        if (!columnExists(sql, "token_tombstones", column)) {
          sql.exec(
            `ALTER TABLE token_tombstones ADD COLUMN ${column} ${definition}`,
          );
        }
      }
      if (version < 6) {
        sql.exec(
          "INSERT INTO _sql_schema_migrations (version, applied_at) VALUES (6, ?)",
          Date.now(),
        );
        version = 6;
      }
      if (!columnExists(sql, "token_tombstones", "prepared_gateway_proof_json")) {
        sql.exec(
          "ALTER TABLE token_tombstones ADD COLUMN prepared_gateway_proof_json TEXT",
        );
      }
      if (version < 7) {
        sql.exec(
          "INSERT INTO _sql_schema_migrations (version, applied_at) VALUES (7, ?)",
          Date.now(),
        );
      }
      if (version < 8) {
        for (const prefix of ["token_secret", "credential"] as const) {
          sql.exec(`ALTER TABLE enrollment_token ADD COLUMN ${prefix}_format_version INTEGER NOT NULL DEFAULT 1`);
          sql.exec(`ALTER TABLE enrollment_token ADD COLUMN ${prefix}_key_version INTEGER NOT NULL DEFAULT 0`);
        }
        sql.exec("INSERT INTO _sql_schema_migrations (version, applied_at) VALUES (8, ?)", Date.now());
      }
      if (version < 9) {
        for (const [column, definition] of [
          ["envelope_format_version", "INTEGER NOT NULL DEFAULT 1"],
          ["enrollment_signing_key_version", "INTEGER NOT NULL DEFAULT 0"],
          ["gateway_id_key_version", "INTEGER NOT NULL DEFAULT 0"],
          ["assigned_gateway_id", "TEXT"],
        ]) {
          if (columnExists(sql, "enrollment_token", column!)) throw new Error("unsupported_enrollment_token_schema");
          sql.exec(`ALTER TABLE enrollment_token ADD COLUMN ${column} ${definition}`);
        }
        sql.exec("INSERT INTO _sql_schema_migrations(version, applied_at) VALUES (9, ?)", Date.now());
      }
      if (version < 10) {
        if (columnExists(sql, "enrollment_token", "claimed_at")) throw new Error("unsupported_enrollment_token_schema");
        sql.exec("ALTER TABLE enrollment_token ADD COLUMN claimed_at INTEGER");
        // A legacy claim has no trustworthy first-claim time. Leave it closed.
        sql.exec("INSERT INTO _sql_schema_migrations(version, applied_at) VALUES (10, ?)", Date.now());
      }
      sql.exec(`CREATE TRIGGER IF NOT EXISTS token_blocks_weak_prepared_compaction
        BEFORE INSERT ON token_tombstones
        WHEN NEW.prepared_gateway_verified=1
          AND NEW.prepared_gateway_proof_json IS NULL
        BEGIN SELECT RAISE(ABORT, 'terminal_child_proof_required'); END`);
      sql.exec(`CREATE TRIGGER IF NOT EXISTS token_blocks_weak_prepared_update
        BEFORE UPDATE ON token_tombstones
        WHEN NEW.prepared_gateway_verified=1
          AND NEW.prepared_gateway_proof_json IS NULL
        BEGIN SELECT RAISE(ABORT, 'terminal_child_proof_required'); END`);
    });
  }

  private row(): TokenRow | null {
    if (this.tombstone !== null) return null;
    return (
      this.ctx.storage.sql
        .exec<TokenRow>(
          `SELECT state, digest, token_do_id, token_generation,
                  account_id, account_generation, reservation_id, expires_at,
                  activation_id, gateway_id, gateway_generation,
                  token_secret_nonce, token_secret_ciphertext,
                  token_secret_format_version, token_secret_key_version,
                  credential_nonce, credential_ciphertext,
                  credential_format_version, credential_key_version,
                  credential_revision, claimed_gateway, claimed_at, envelope_format_version,
                  enrollment_signing_key_version, gateway_id_key_version, assigned_gateway_id
           FROM enrollment_token WHERE singleton = 1`,
        )
        .toArray()[0] ?? null
    );
  }

  private validIssue(input: EnrollmentIssueInput): boolean {
    return (
      isUuid(input.accountId) &&
      isUuid(input.accountGeneration) &&
      isUuid(input.reservationId) &&
      /^[0-9a-f]{64}$/.test(input.tokenDoId) &&
      isUuid(input.tokenGeneration) &&
      Number.isInteger(input.expiresInSeconds) &&
      input.expiresInSeconds >= 1 &&
      input.expiresInSeconds <= MAX_ENROLLMENT_TTL_SECONDS
    );
  }

  private validFence(input: ReservationFence): boolean {
    return (
      isUuid(input.accountId) &&
      isUuid(input.accountGeneration) &&
      isUuid(input.reservationId) &&
      /^[0-9a-f]{64}$/.test(input.tokenDoId) &&
      isUuid(input.tokenGeneration)
    );
  }

  private sameIssue(row: TokenRow, input: EnrollmentIssueInput): boolean {
    return (
      this.sameFence(row, input) &&
      row.expires_at > 0 &&
      input.expiresInSeconds >= 1
    );
  }

  private sameFence(row: TokenRow, input: ReservationFence): boolean {
    return (
      row.account_id === input.accountId &&
      row.account_generation === input.accountGeneration &&
      row.reservation_id === input.reservationId &&
      row.token_do_id === input.tokenDoId &&
      row.token_generation === input.tokenGeneration
    );
  }

  private reservationFence(row: TokenRow): ReservationFence {
    return {
      accountId: row.account_id,
      accountGeneration: row.account_generation,
      reservationId: row.reservation_id,
      tokenDoId: row.token_do_id,
      tokenGeneration: row.token_generation,
    };
  }

  private activationFence(row: TokenRow): ActivationFence {
    if (
      row.activation_id === null ||
      row.gateway_id === null ||
      row.gateway_generation === null
    ) {
      throw new Error("invalid_activation_state");
    }
    return {
      ...this.reservationFence(row),
      activationId: row.activation_id,
      gatewayId: row.gateway_id,
      gatewayGeneration: row.gateway_generation,
    };
  }

  private async initialization(row: TokenRow): Promise<GatewayInitialization> {
    const credentials = await this.preparedCredentials(row);
    const activation = this.activationFence(row);
    return {
      serviceGrant: this.ctx.storage.kv.get("cloud:enrollment-grant:v1"),
      ...accessFromActivation(activation),
      activationId: activation.activationId,
      secret: credentials.gatewaySecret,
      deliveryKey: credentials.deliveryKey,
      tenant: credentials.tenant,
      ownerId: credentials.ownerId,
    };
  }

  private async tokenSecret(row: TokenRow): Promise<string> {
    if (
      row.token_secret_nonce === null ||
      row.token_secret_ciphertext === null
    ) {
      throw new Error("invalid_enrollment_token_state");
    }
    const value = await openOperationalJson<{ secret: string }>(
      {
        formatVersion: row.token_secret_format_version,
        keyVersion: row.token_secret_key_version,
        nonce: row.token_secret_nonce,
        ciphertext: row.token_secret_ciphertext,
      },
      tokenOperationalIdentity(this.reservationFence(row), 1),
      this.env,
    );
    const latest = this.row();
    if (
      latest === null ||
      latest.state !== row.state ||
      !sameStoredEnvelope(latest, row) ||
      latest.expires_at !== row.expires_at ||
      latest.expires_at <= Date.now() ||
      !this.sameFence(latest, this.reservationFence(row)) ||
      latest.token_secret_format_version !== row.token_secret_format_version ||
      latest.token_secret_key_version !== row.token_secret_key_version ||
      !sameBytes(latest.token_secret_nonce, row.token_secret_nonce) ||
      !sameBytes(latest.token_secret_ciphertext, row.token_secret_ciphertext)
    ) {
      throw new Error("enrollment_token_lifecycle_changed");
    }
    if (typeof value.secret !== "string") {
      throw new Error("invalid_enrollment_token_state");
    }
    return value.secret;
  }

  private async preparedCredentials(row: TokenRow): Promise<PreparedCredentials> {
    if (
      row.gateway_id === null ||
      row.gateway_generation === null ||
      row.credential_nonce === null ||
      row.credential_ciphertext === null
    ) {
      throw new Error("invalid_activation_state");
    }
    const value = await openOperationalJson<PreparedCredentials>(
      { formatVersion:row.credential_format_version, keyVersion:row.credential_key_version,
        nonce: row.credential_nonce, ciphertext: row.credential_ciphertext },
      preparedOperationalIdentity(
        this.reservationFence(row),
        row.gateway_id,
        row.gateway_generation,
        row.credential_revision,
      ),
      this.env,
    );
    await this.waitAtCredentialBarrier();
    const latest = this.row();
    if (
      latest === null ||
      latest.state !== row.state ||
      !sameStoredEnvelope(latest, row) ||
      latest.expires_at !== row.expires_at ||
      latest.expires_at <= Date.now() ||
      latest.credential_revision !== row.credential_revision ||
      latest.credential_format_version !== row.credential_format_version ||
      latest.credential_key_version !== row.credential_key_version ||
      !this.sameActivation(latest, this.activationFence(row)) ||
      !sameBytes(latest.credential_nonce, row.credential_nonce) ||
      !sameBytes(latest.credential_ciphertext, row.credential_ciphertext)
    ) {
      throw new Error("enrollment_token_lifecycle_changed");
    }
    if (
      typeof value.gatewaySecret !== "string" ||
      typeof value.deliveryKey !== "string" ||
      typeof value.tenant !== "string" ||
      typeof value.ownerId !== "string"
    ) {
      throw new Error("invalid_activation_state");
    }
    return value;
  }

  private async waitAtCredentialBarrier(): Promise<void> {
    const barrier = this.credentialBarrier;
    if (barrier === null) return;
    barrier.markEntered();
    await barrier.release;
    if (this.credentialBarrier === barrier) this.credentialBarrier = null;
  }

  private async waitAtPostDirectoryBarrier(): Promise<void> {
    const barrier = this.postDirectoryBarrier;
    if (barrier === null) return;
    barrier.markEntered();
    await barrier.release;
    if (this.postDirectoryBarrier === barrier) this.postDirectoryBarrier = null;
  }

  private async waitAtTerminalPurgeBarrier(): Promise<void> {
    const barrier = this.terminalPurgeBarrier;
    if (barrier === null) return;
    barrier.markEntered();
    await barrier.release;
    if (this.terminalPurgeBarrier === barrier) this.terminalPurgeBarrier = null;
  }

  private async waitAtExpiredCleanupBarrier(): Promise<void> {
    const barrier = this.expiredCleanupBarrier;
    if (barrier === null) return;
    barrier.markEntered();
    await barrier.release;
    if (this.expiredCleanupBarrier === barrier) this.expiredCleanupBarrier = null;
  }

  private assertTestMode(): void {
    if (Reflect.get(this.env, "RELAY_TEST_MODE") !== "true") {
      throw new Error("test_rpc_unavailable");
    }
  }

  private assertClaimGrace(row: TokenRow): void {
    if (row.state === "CLAIMED" && row.expires_at > Date.now() &&
        (row.claimed_at === null || Date.now() >= row.claimed_at + ENROLLMENT_CLAIM_GRACE_MS)) {
      console.log(JSON.stringify({ code: "enrollment.claim.refused", errorCode: "enrollment_code_used" }));
      throw new EnrollmentCodeUsedError();
    }
  }

  private async resultFromRow(row: TokenRow, permit: OperationPermit): Promise<EnrollmentResult> {
    if (row.gateway_id === null) throw new Error("invalid_activation_state");
    this.assertClaimGrace(row);
    const credentials = await this.preparedCredentials(row);
    this.operation.recheck(permit);
    const latest = this.row();
    if (latest === null || latest.state !== row.state ||
        latest.expires_at !== row.expires_at || latest.expires_at <= Date.now() ||
        !sameStoredEnvelope(latest, row) || !this.sameActivation(latest, this.activationFence(row))) {
      throw new Error("enrollment_token_lifecycle_changed");
    }
    this.assertClaimGrace(latest);
    return {
      gatewayId: row.gateway_id,
      secret: credentials.gatewaySecret,
      deliveryKey: credentials.deliveryKey,
      tenant: credentials.tenant,
    };
  }
}

function accessFromActivation(input: ActivationFence): GatewayAccess {
  return {
    accountId: input.accountId,
    accountGeneration: input.accountGeneration,
    gatewayId: input.gatewayId,
    gatewayGeneration: input.gatewayGeneration,
  };
}

function sameAccess(left: GatewayAccess, right: GatewayAccess): boolean {
  return left.accountId === right.accountId &&
    left.accountGeneration === right.accountGeneration &&
    left.gatewayId === right.gatewayId &&
    left.gatewayGeneration === right.gatewayGeneration;
}

function tokenTombstoneMatches(
  tombstone: TokenTombstone,
  input: ReservationFence,
): boolean {
  if (tombstone.tokenGeneration !== input.tokenGeneration) return false;
  if (!strongTokenTombstone(tombstone)) return true;
  return tombstone.tokenDoId === input.tokenDoId &&
    tombstone.accountId === input.accountId &&
    tombstone.accountGeneration === input.accountGeneration &&
    tombstone.reservationId === input.reservationId;
}

function strongTokenTombstone(
  tombstone: TokenTombstone,
): tombstone is TokenTombstone & {
  tokenDoId: string;
  accountId: string;
  accountGeneration: string;
  reservationId: string;
} {
  return tombstone.tokenDoId !== null && tombstone.accountId !== null &&
    tombstone.accountGeneration !== null && tombstone.reservationId !== null;
}

function tokenTombstoneOutcome(
  tombstone: TokenTombstone,
  input: ReservationFence,
  operationId: string,
): TerminalTokenProof["outcome"] {
  if (!tokenTombstoneMatches(tombstone, input)) return "MISMATCH";
  if (tombstone.operationId === null || tombstone.ordinaryCleanup !== null || !strongTokenTombstone(tombstone) ||
      !validPreparedGatewayEvidence(tombstone)) {
    return "UNQUALIFIED";
  }
  void operationId;
  return "VERIFIED";
}

function tokenTerminalProof(
  input: ReservationFence & TerminalCleanupInput,
  outcome: TerminalTokenProof["outcome"],
  payloadAbsent: boolean,
  preparedGateway?: TerminalPreparedGatewayProof,
  originalCleanupOperationId?: string | null,
): TerminalTokenProof {
  return {
    childProofVersion: 1,
    accountId: input.accountId,
    accountGeneration: input.accountGeneration,
    reservationId: input.reservationId,
    tokenDoId: input.tokenDoId,
    tokenGeneration: input.tokenGeneration,
    operationId: input.operationId,
    currentOperationId: input.operationId,
    originalCleanupOperationId: isUuid(originalCleanupOperationId ?? "")
      ? originalCleanupOperationId!
      : input.operationId,
    outcome,
    payloadAbsent,
    ...(preparedGateway === undefined ? {} : { preparedGateway }),
  };
}

function ordinaryTokenProof(
  tombstone: TokenTombstone & {
    tokenDoId: string;
    accountId: string;
    accountGeneration: string;
    reservationId: string;
  },
  payloadAbsent: boolean,
): TerminalTokenProof {
  const preparedGateway = preparedGatewayProof(tombstone);
  const evidenceValid = validPreparedGatewayEvidence(tombstone);
  return {
    childProofVersion: 1,
    accountId: tombstone.accountId,
    accountGeneration: tombstone.accountGeneration,
    reservationId: tombstone.reservationId,
    tokenDoId: tombstone.tokenDoId,
    tokenGeneration: tombstone.tokenGeneration,
    operationId: tombstone.reservationId,
    currentOperationId: tombstone.reservationId,
    originalCleanupOperationId: isUuid(tombstone.operationId ?? "")
      ? tombstone.operationId!
      : tombstone.reservationId,
    outcome: !evidenceValid
      ? "UNQUALIFIED"
      : payloadAbsent
        ? "VERIFIED"
        : "RETRY",
    payloadAbsent,
    ...(preparedGateway === undefined ? {} : { preparedGateway }),
  };
}

function validPreparedGatewayEvidence(tombstone: TokenTombstone): boolean {
  const values = [
    tombstone.activationId,
    tombstone.gatewayId,
    tombstone.gatewayGeneration,
  ];
  const present = values.filter((value) => value !== null).length;
  if (!tombstone.preparedGatewayVerified) {
    return present === 0 && tombstone.preparedGatewayProof === null;
  }
  return present === values.length &&
    isUuid(tombstone.activationId ?? "") &&
    isGatewayId(tombstone.gatewayId ?? "") &&
    isUuid(tombstone.gatewayGeneration ?? "") &&
    tombstone.preparedGatewayProof !== null;
}

function preparedGatewayProof(
  tombstone: TokenTombstone,
): TerminalPreparedGatewayProof | undefined {
  if (!tombstone.preparedGatewayVerified ||
      !validPreparedGatewayEvidence(tombstone)) {
    return undefined;
  }
  return tombstone.preparedGatewayProof!;
}

function terminalChildInput(
  input: TerminalCleanupInput,
): TerminalCleanupInput {
  return {
    operationId: input.operationId,
    deadlineAt: input.deadlineAt,
  };
}

function combinedGatewayOutcome(
  access: GatewayAccess,
  operationId: string,
  directory: TerminalDirectoryProof,
  gateway: TerminalGatewayProof,
): TerminalTokenProof["outcome"] {
  for (const proof of [directory, gateway]) {
    if (!sameAccess(proof, access) || proof.currentOperationId !== operationId ||
        proof.childProofVersion !== 1) return "MISMATCH";
    if (proof.outcome === "MISMATCH") return "MISMATCH";
    if (proof.outcome === "UNQUALIFIED") return "UNQUALIFIED";
    if (proof.outcome === "RETRY") return "RETRY";
  }
  if (!directory.directoryTombstoned || !gateway.payloadAbsent ||
      gateway.mediaAbsence === null) return "MISMATCH";
  return "VERIFIED";
}

function parsePreparedGatewayProof(
  value: string | null,
): TerminalPreparedGatewayProof | null {
  if (value === null) return null;
  try {
    const proof = JSON.parse(value) as Partial<TerminalPreparedGatewayProof>;
    if (!isUuid(proof.activationId ?? "") ||
        !isUuid(proof.accountId ?? "") ||
        !isUuid(proof.accountGeneration ?? "") ||
        !isGatewayId(proof.gatewayId ?? "") ||
        !isUuid(proof.gatewayGeneration ?? "") ||
        proof.directoryProof?.childProofVersion !== 1 ||
        proof.directoryProof.proofKind !== "directory_tombstone" ||
        proof.directoryProof.outcome !== "VERIFIED" ||
        proof.directoryProof.directoryTombstoned !== true ||
        proof.gatewayProof?.childProofVersion !== 1 ||
        proof.gatewayProof.proofKind !== "gateway_payload" ||
        proof.gatewayProof.outcome !== "VERIFIED" ||
        proof.gatewayProof.payloadAbsent !== true ||
        proof.gatewayProof.mediaAbsence === null) return null;
    return proof as TerminalPreparedGatewayProof;
  } catch (error) {
    void error;
    return null;
  }
}

function assertTerminalDeadline(deadlineAt: number): void {
  if (Date.now() > deadlineAt) throw new Error("terminal_cleanup_timed_out");
}

function isExactDirectoryTombstone(
  inspection: OperationInspection & { objectKind: string; directoryState: string },
  identity: OperationIdentity,
): boolean {
  return inspection?.version === 1 && inspection.objectKind === "directory" &&
    inspection.directoryState === "TOMBSTONED" && inspection.state === "KNOWN" &&
    inspection.identity !== null && sameOperationIdentity(inspection.identity, identity);
}

function isTerminal(
  state: TokenState,
): state is "INVALIDATED" | "EXPIRED" {
  return state === "INVALIDATED" || state === "EXPIRED";
}

function sameBytes(
  left: ArrayBuffer | null,
  right: ArrayBuffer | null,
): boolean {
  if (left === null || right === null) return left === right;
  const leftBytes = new Uint8Array(left);
  const rightBytes = new Uint8Array(right);
  if (leftBytes.byteLength !== rightBytes.byteLength) return false;
  let difference = 0;
  for (let index = 0; index < leftBytes.byteLength; index += 1) {
    difference |= leftBytes[index]! ^ rightBytes[index]!;
  }
  return difference === 0;
}

function columnExists(sql: SqlStorage, table: string, column: string): boolean {
  if (!/^[a-z_]+$/.test(table)) throw new Error("invalid_schema_table");
  return sql
    .exec<{ name: string }>(`PRAGMA table_info(${table})`)
    .toArray()
    .some((entry) => entry.name === column);
}

function tokenOperationalIdentity(
  input: Pick<
    ReservationFence,
    "accountId" | "accountGeneration" | "tokenDoId" | "tokenGeneration"
  >,
  revision: number,
): OperationalIdentity {
  return {
    purpose: "enrollment_token",
    accountId: input.accountId,
    accountGeneration: input.accountGeneration,
    objectId: input.tokenDoId,
    generation: input.tokenGeneration,
    revision,
  };
}

function preparedOperationalIdentity(
  input: Pick<
    ReservationFence,
    "accountId" | "accountGeneration" | "tokenDoId" | "tokenGeneration"
  >,
  gatewayId: string,
  gatewayGeneration: string,
  revision: number,
): OperationalIdentity {
  return {
    purpose: "prepared_gateway",
    accountId: input.accountId,
    accountGeneration: input.accountGeneration,
    objectId: `${input.tokenDoId}:${gatewayId}`,
    generation: `${input.tokenGeneration}:${gatewayGeneration}`,
    revision,
  };
}

function parseOrdinaryTokenCleanup(value: string | null): OrdinaryTokenCleanup | null {
  if (value === null) return null;
  try {
    const data = JSON.parse(value) as OrdinaryTokenCleanup;
    if (data.purpose !== "ordinary_reset" || data.payloadAbsent !== true ||
        !isUuid(data.accountId) || !isUuid(data.accountGeneration) ||
        !isUuid(data.reservationId) || !isUuid(data.tokenGeneration) ||
        !/^[0-9a-f]{64}$/.test(data.tokenDoId)) return null;
    const prepared = data.preparedGateway;
    if (prepared !== undefined && (prepared.accountId !== data.accountId ||
        prepared.accountGeneration !== data.accountGeneration ||
        !isUuid(prepared.activationId) || !isGatewayId(prepared.gatewayId) ||
        !isUuid(prepared.gatewayGeneration))) return null;
    return data;
  } catch (error) {
    void error;
    return null;
  }
}

interface CleanupDebtLiveRow extends Record<string, SqlStorageValue> { state: string }

interface CleanupDebtTombstoneRow extends Record<string, SqlStorageValue> {
  state: string; gateway_id: string | null; gateway_generation: string | null;
  activation_id: string | null; prepared_gateway_verified: number;
  prepared_gateway_proof_json: string | null; account_id: string | null;
  account_generation: string | null; reservation_id: string | null;
  token_generation: string; token_do_id: string | null;
}

/**
 * A prepared gateway is settled either by a verified terminal proof or by the
 * ordinary-reset cleanup blob `cleanupPrepared()` retains once the directory
 * tombstone, the gateway purge and the account leg have all succeeded. That
 * blob is written with `prepared_gateway_verified = 0`, so the column alone
 * would keep an abandoned-but-fully-cleaned enrollment in debt forever. The
 * blob only counts when it parses and names this exact tombstone's fence and
 * prepared gateway — a missing or mismatched one is not evidence of anything.
 */
function preparedGatewaySettled(tombstone: CleanupDebtTombstoneRow): boolean {
  if (tombstone.gateway_id === null) return true;
  if (tombstone.prepared_gateway_verified === 1) return true;
  const cleanup = parseOrdinaryTokenCleanup(tombstone.prepared_gateway_proof_json);
  const prepared = cleanup?.preparedGateway;
  return cleanup !== null && prepared !== undefined &&
    cleanup.accountId === tombstone.account_id &&
    cleanup.accountGeneration === tombstone.account_generation &&
    cleanup.reservationId === tombstone.reservation_id &&
    cleanup.tokenGeneration === tombstone.token_generation &&
    cleanup.tokenDoId === tombstone.token_do_id &&
    prepared.accountId === tombstone.account_id &&
    prepared.accountGeneration === tombstone.account_generation &&
    prepared.gatewayId === tombstone.gateway_id &&
    prepared.gatewayGeneration === tombstone.gateway_generation &&
    prepared.activationId === tombstone.activation_id;
}

/**
 * Cleanup debt a token still owes: `null` when no record of the token exists at
 * all, `1` while some record can still require remote cleanup, `0` when nothing
 * is owed. Zero debt is exactly the condition under which the object can never
 * admit new activity or open another hold, so drain coverage is certified by
 * this same predicate — `inspectOperation` and `operationCoverageComplete` must
 * not be allowed to disagree about which records are settled.
 */
function tokenCleanupDebt(
  row: CleanupDebtLiveRow | undefined,
  tombstone: CleanupDebtTombstoneRow | undefined,
): 0 | 1 | null {
  if (row === undefined && tombstone === undefined) return null;
  // A live row outside ISSUED/CLAIMED is mid-flight work somebody must finish.
  if (row !== undefined && row.state !== "ISSUED" && row.state !== "CLAIMED") return 1;
  if (tombstone !== undefined) {
    if (tombstone.state !== "INVALIDATED" && tombstone.state !== "EXPIRED") return 1;
    // A prepared gateway that was never proven cleaned is still outstanding.
    if (!preparedGatewaySettled(tombstone)) return 1;
  }
  return 0;
}

function tableExistsForOperation(sql: SqlStorage, table: string): boolean {
  return sql.exec("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",table).toArray().length === 1;
}

function storedEnvelope(row: TokenRow): EnrollmentKeySelection {
  return { formatVersion:row.envelope_format_version, signingKeyVersion:row.enrollment_signing_key_version, routingKeyVersion:row.gateway_id_key_version };
}

function sameEnvelopeSelection(left: EnrollmentKeySelection, right: EnrollmentKeySelection): boolean {
  return left.formatVersion === right.formatVersion && left.signingKeyVersion === right.signingKeyVersion && left.routingKeyVersion === right.routingKeyVersion;
}

function sameStoredEnvelope(left: TokenRow, right: TokenRow): boolean {
  return validStoredEnvelope(left) && sameEnvelopeSelection(storedEnvelope(left), storedEnvelope(right)) && left.assigned_gateway_id === right.assigned_gateway_id;
}

function validStoredEnvelope(row: TokenRow): boolean {
  return validEnrollmentKeySelection(storedEnvelope(row)) &&
    (row.assigned_gateway_id === null ? row.envelope_format_version === 1 : isGatewayId(row.assigned_gateway_id)) &&
    (row.gateway_id === null || row.assigned_gateway_id === null || row.gateway_id === row.assigned_gateway_id);
}
