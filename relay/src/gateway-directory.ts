// SPDX-License-Identifier: MIT
import { ServerAlertHealth } from "./server-alerts";
import { DurableObject } from "cloudflare:workers";
import { isUuid } from "./auth";
import { isGatewayId } from "./protocol";
import {
  type OperationChangeInput,
  type OperationChangeResult,
  OperationControl,
  operationDeploymentMode,
  type OperationInspection,
  OperationUnavailableError,
} from "./operation-control";
import type {
  TerminalCleanupInput,
  TerminalDirectoryProof,
} from "./terminal-account-purge";
import type { GatewayAccess } from "./types";

interface ActiveDirectoryRecord extends GatewayAccess {
  state: "ACTIVE";
}

interface TombstonedDirectoryRecord {
  state: "TOMBSTONED";
  gatewayId: string;
  gatewayGeneration: string;
  accountId?: string;
  accountGeneration?: string;
  operationId?: string | null;
}

type DirectoryRecord = ActiveDirectoryRecord | TombstonedDirectoryRecord;
type TombstoneOutcome = "EXACT" | "UNQUALIFIED" | "MISMATCH";

export class GatewayDirectory extends DurableObject<Env> {
  private readonly operation: OperationControl;
  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    // Directory has no migration/recovery constructor. A quarantine wake is read-only.
    this.operation = new OperationControl(
      ctx.storage,
      env,
      () => {
        const record = ctx.storage.kv.get<DirectoryRecord>("directory");
        return record && validAccess(record as GatewayAccess)
          ? {
            kind: "directory",
            accountId: record.accountId!,
            accountGeneration: record.accountGeneration!,
            gatewayId: record.gatewayId,
            gatewayGeneration: record.gatewayGeneration,
          }
          : null;
      },
      undefined,
      () => true,
    );
    // Both directory serving methods use synchronous KV only. No external I/O
    // or deferred serving work exists in this object, so its coverage is complete.
  }

  /** Internal relay RPC only; no public request can report a server drop. */
  serverAlertHealthy(binding: string, offline: boolean): boolean {
    if (operationDeploymentMode(this.env) !== "serving") return false;
    return this.ctx.storage.transactionSync(() =>
      new ServerAlertHealth(this.ctx.storage.kv).observe(binding, offline));
  }

  inspectOperation(): OperationInspection & {
    objectKind: "directory";
    directoryState: "ABSENT" | "ACTIVE" | "TOMBSTONED" | "UNKNOWN";
    cleanupVerified: false;
  } {
    const value = this.ctx.storage.kv.get<DirectoryRecord>("directory");
    const directoryState = value === undefined ? "ABSENT" : value &&
        (value.state === "ACTIVE" || value.state === "TOMBSTONED") &&
        validAccess(value as GatewayAccess)
      ? value.state
      : "UNKNOWN";
    return {
      ...this.operation.inspect(),
      objectKind: "directory",
      directoryState,
      cleanupVerified: false,
    };
  }

  changeOperation(input: OperationChangeInput): OperationChangeResult {
    if (input?.identity?.kind !== "directory") {
      return { ok: false, code: "invalid_input" };
    }
    return this.ctx.storage.transactionSync(() => {
      const result = this.operation.change(input);
      if (result.ok && result.applied && input.action === "retire") {
        const identity = input.identity;
        if (identity.kind !== "directory") {
          throw new OperationUnavailableError();
        }
        this.ctx.storage.kv.put(
          "directory",
          {
            state: "TOMBSTONED",
            accountId: identity.accountId,
            accountGeneration: identity.accountGeneration,
            gatewayId: identity.gatewayId,
            gatewayGeneration: identity.gatewayGeneration,
            operationId: input.operationId,
          } satisfies TombstonedDirectoryRecord,
        );
      }
      return result;
    });
  }

  /** Public routing metadata; this read never creates a payload gateway. */
  getBindingMode(gatewayId: string): "legacy" | "e2e_v1" {
    if (!isGatewayId(gatewayId)) throw new Error("invalid_gateway_id");
    const pin = this.ctx.storage.kv.get<{ gatewayId: string; mode: "e2e_v1" }>("binding-mode");
    return pin?.gatewayId === gatewayId && pin.mode === "e2e_v1" ? "e2e_v1" : "legacy";
  }

  /** Trusted provisioning only. Mode survives deletion, so IDs cannot downgrade. */
  pinMailboxMode(gatewayId: string): boolean {
    if (!isGatewayId(gatewayId) || operationDeploymentMode(this.env) !== "serving") return false;
    return this.ctx.storage.transactionSync(() => {
      if (this.ctx.storage.kv.get("directory") !== undefined) return false;
      const pin = this.ctx.storage.kv.get<{ gatewayId: string; mode: string }>("binding-mode");
      if (pin !== undefined) return pin.gatewayId === gatewayId && pin.mode === "e2e_v1";
      this.ctx.storage.kv.put("binding-mode", { gatewayId, mode: "e2e_v1" });
      return true;
    });
  }

  async lookup(gatewayId: string): Promise<GatewayAccess | null> {
    if (!isGatewayId(gatewayId)) return null;
    if (operationDeploymentMode(this.env) !== "serving") {
      throw new OperationUnavailableError();
    }
    const record = this.ctx.storage.kv.get<DirectoryRecord>("directory");
    if (
      record?.state !== "ACTIVE" || record.gatewayId !== gatewayId ||
      !validAccess(record)
    ) return null;
    this.operation.admission();
    return {
      accountId: record.accountId,
      accountGeneration: record.accountGeneration,
      gatewayId: record.gatewayId,
      gatewayGeneration: record.gatewayGeneration,
    };
  }

  async register(input: GatewayAccess): Promise<boolean> {
    if (!validAccess(input)) return false;
    return this.ctx.storage.transactionSync(() => {
      if (this.ctx.storage.kv.get("binding-mode") !== undefined) return false;
      const record = this.ctx.storage.kv.get<DirectoryRecord>("directory");
      if (record?.state === "TOMBSTONED") return false;
      this.operation.admission({ kind: "directory", ...input });
      if (record?.state === "ACTIVE") return sameAccess(record, input);
      if (record !== undefined) throw new OperationUnavailableError();
      this.ctx.storage.kv.put(
        "directory",
        { state: "ACTIVE", ...input } satisfies ActiveDirectoryRecord,
      );
      return true;
    });
  }

  async tombstone(input: GatewayAccess): Promise<boolean> {
    return await this.tombstoneForEnrollmentCleanup(input) !== "MISMATCH";
  }

  /** Return the strength of the persisted tombstone from the mutation transaction. */
  async tombstoneForEnrollmentCleanup(input: GatewayAccess): Promise<TombstoneOutcome> {
    if (!validAccess(input)) return "MISMATCH";
    if (operationDeploymentMode(this.env) === "quarantine") {
      throw new OperationUnavailableError();
    }
    return this.ctx.storage.transactionSync(() => {
      const store = this.ctx.storage.kv;
      const record = store.get<DirectoryRecord>("directory");
      if (record?.state === "TOMBSTONED") {
        if (!tombstoneMatchesLegacy(record, input)) return "MISMATCH";
        if (!strongTombstone(record)) return "UNQUALIFIED";
      } else {
        if (record?.state === "ACTIVE" && !sameAccess(record, input)) return "MISMATCH";
        store.put("directory", {
          state: "TOMBSTONED",
          accountId: input.accountId,
          accountGeneration: input.accountGeneration,
          gatewayId: input.gatewayId,
          gatewayGeneration: input.gatewayGeneration,
          operationId: null,
        } satisfies TombstonedDirectoryRecord);
      }
      // A matching tombstone permits cleanup even if its operation control
      // is inconsistent. Only a known directory identity can settle a hold.
      return this.operation.inspect().state === "KNOWN" ? "EXACT" : "UNQUALIFIED";
    });
  }

  async purgeTerminal(
    input: GatewayAccess & TerminalCleanupInput,
  ): Promise<TerminalDirectoryProof> {
    if (
      !validAccess(input) || !isUuid(input.operationId) ||
      !Number.isInteger(input.deadlineAt)
    ) {
      throw new Error("invalid_terminal_gateway_cleanup");
    }
    if (operationDeploymentMode(this.env) === "quarantine") {
      throw new OperationUnavailableError();
    }
    assertBeforeDeadline(input.deadlineAt);
    const outcome = await this.ctx.storage.transaction(async (transaction) => {
      const record = await transaction.get<DirectoryRecord>("directory");
      if (record?.state === "TOMBSTONED") {
        if (!tombstoneMatchesLegacy(record, input)) return "MISMATCH" as const;
        if (!strongTombstone(record)) return "UNQUALIFIED" as const;
        if (!sameAccess(record, input)) return "MISMATCH" as const;
        return "VERIFIED" as const;
      }
      if (record?.state === "ACTIVE" && !sameAccess(record, input)) {
        return "MISMATCH" as const;
      }
      await transaction.put(
        "directory",
        {
          state: "TOMBSTONED",
          accountId: input.accountId,
          accountGeneration: input.accountGeneration,
          gatewayId: input.gatewayId,
          gatewayGeneration: input.gatewayGeneration,
          operationId: input.operationId,
        } satisfies TombstonedDirectoryRecord,
      );
      return "VERIFIED" as const;
    });
    assertBeforeDeadline(input.deadlineAt);
    const record = await this.ctx.storage.get<DirectoryRecord>("directory");
    return terminalProof(
      input,
      outcome,
      outcome === "VERIFIED",
      record?.state === "TOMBSTONED" && isUuid(record.operationId ?? "")
        ? record.operationId!
        : input.operationId,
    );
  }

  async unregister(input: GatewayAccess): Promise<boolean> {
    return this.tombstone(input);
  }
}

function validAccess(input: GatewayAccess): boolean {
  return (
    isUuid(input.accountId) &&
    isUuid(input.accountGeneration) &&
    isGatewayId(input.gatewayId) &&
    isUuid(input.gatewayGeneration)
  );
}

function sameAccess(left: GatewayAccess, right: GatewayAccess): boolean {
  return (
    left.accountId === right.accountId &&
    left.accountGeneration === right.accountGeneration &&
    left.gatewayId === right.gatewayId &&
    left.gatewayGeneration === right.gatewayGeneration
  );
}

function strongTombstone(
  record: TombstonedDirectoryRecord,
): record is TombstonedDirectoryRecord & GatewayAccess {
  return isUuid(record.accountId) && isUuid(record.accountGeneration) &&
    isGatewayId(record.gatewayId) && isUuid(record.gatewayGeneration);
}

function tombstoneMatchesLegacy(
  record: TombstonedDirectoryRecord,
  input: GatewayAccess,
): boolean {
  if (
    record.gatewayId !== input.gatewayId ||
    record.gatewayGeneration !== input.gatewayGeneration
  ) {
    return false;
  }
  if (!strongTombstone(record)) return true;
  return sameAccess(record, input);
}

function terminalProof(
  input: GatewayAccess & TerminalCleanupInput,
  outcome: TerminalDirectoryProof["outcome"],
  directoryTombstoned: boolean,
  originalCleanupOperationId: string,
): TerminalDirectoryProof {
  return {
    childProofVersion: 1,
    proofKind: "directory_tombstone",
    accountId: input.accountId,
    accountGeneration: input.accountGeneration,
    gatewayId: input.gatewayId,
    gatewayGeneration: input.gatewayGeneration,
    operationId: input.operationId,
    currentOperationId: input.operationId,
    originalCleanupOperationId,
    outcome,
    directoryTombstoned,
  };
}

function assertBeforeDeadline(deadlineAt: number): void {
  if (Date.now() > deadlineAt) throw new Error("terminal_cleanup_timed_out");
}
