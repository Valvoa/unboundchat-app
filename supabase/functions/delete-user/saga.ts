// SPDX-License-Identifier: MIT
import { DeletionStepError, sanitizedErrorCode } from "./cleanup.ts";
import type {
  HermesCleanupRequestIntent,
  HermesTerminalPendingReason,
  HermesTerminalPurgeResult,
} from "./hermes_terminal_purge.ts";

export const DELETION_STATES = [
  "quiescing",
  "external_storage",
  "revenuecat",
  "relational",
  "hermes",
  "auth",
  "verifying",
  "completed",
] as const;

export type DeletionState = typeof DELETION_STATES[number];
export type CallerKind = "self" | "admin";

export type DeletionOperation = {
  operation_id: string;
  user_id: string;
  capability_hash: string;
  caller_kind: CallerKind;
  actor_user_id: string;
  status: DeletionState;
  quiesce_until: string;
  attempt_count: number;
  lease_token?: string | null;
  lease_expires_at?: string | null;
  revenuecat_customer_ids?: unknown;
  progress?: unknown;
  hermes_policy:
    | "required"
    | "pre_hermes_not_applicable"
    | "historical_unknown";
  hermes_target_origin: string | null;
  hermes_inventory_baseline_id: string | null;
  hermes_verified: boolean;
  hermes_inventory_version: number | null;
  hermes_expected_token_count: number | null;
  hermes_expected_gateway_count: number | null;
  hermes_started_at_ms: number | null;
  hermes_verified_at_ms: number | null;
  completed_at?: string | null;
};

export type StorageCleanupPhase = "initial" | "verification";

export type StorageCleanupResult = {
  complete: boolean;
  s3Deleted: number;
  legacyDeleted: number;
  legacyTraversal: readonly string[];
  budgetReached?: boolean;
};
export type RelationalCleanupResult = {
  complete: boolean;
  deleted: Readonly<Record<string, number>>;
};

export type VerificationResult = {
  relationalResiduals: Readonly<Record<string, number>>;
  s3Empty: boolean;
  legacyStorageEmpty: boolean;
  revenueCatAbsent: boolean;
  authAbsent: boolean;
  // An unfinished, read-only scan is unknown, not a confirmed residual.
  legacyTraversal?: readonly string[];
};

export type LeaseHeartbeat = () => Promise<void>;

const RELATIONAL_CUT_KEYS = {
  unallowlisted_auth_user_table:
    "relational_cut_unallowlisted_auth_user_table_retried",
  deletion_owner_column_missing:
    "relational_cut_deletion_owner_column_missing_retried",
} as const;

type RelationalCutSignature = keyof typeof RELATIONAL_CUT_KEYS;
type RelationalErrorCode =
  | "RELATIONAL_DELETE_FAILED"
  | "RELATIONAL_VERIFY_FAILED";

class RelationalCutError extends DeletionStepError {
  constructor(
    readonly stepCode: RelationalErrorCode,
    readonly signature: RelationalCutSignature,
  ) {
    super(stepCode);
  }
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

export function classifyRelationalRpcError(
  stepCode: RelationalErrorCode,
  error: unknown,
): DeletionStepError {
  // These two primary messages distinguish the migration guards' shared
  // SQLSTATE. Keep the comparison local to the relational RPC protocol.
  if (isRecord(error) && error.code === "P0001") {
    const signature = error.message;
    if (
      signature === "unallowlisted_auth_user_table" ||
      signature === "deletion_owner_column_missing"
    ) {
      return new RelationalCutError(stepCode, signature);
    }
  }
  return new DeletionStepError(stepCode);
}

type RelationalCutDecision =
  | {
    event: "account_deletion.relational_cut.degraded";
    decision: "retry_granted";
  }
  | {
    event: "account_deletion.relational_cut.failed";
    decision: "retry_exhausted";
  }
  | {
    event: "account_deletion.relational_cut.failed";
    decision: "retry_progress_unconfirmed";
    reason: "stale_fence" | "confirmation_unknown";
  };

type RelationalCutEvent =
  & {
    operation_id: string;
    stage: DeletionState;
    attempt_count: number;
    code: RelationalErrorCode;
    signature: RelationalCutSignature;
  }
  & (
    | { event: "account_deletion.relational_cut.started" }
    | (RelationalCutDecision & { elapsed_ms: number })
  );

export type SagaDependencies = {
  now(): Date;
  logRelationalCut?(event: RelationalCutEvent): void;
  acquireLease(
    operationId: string,
    leaseToken: string,
  ): Promise<DeletionOperation | null>;
  renewLease(operationId: string, leaseToken: string): Promise<boolean>;
  releaseLease(operationId: string, leaseToken: string): Promise<void>;
  checkpoint(
    operationId: string,
    leaseToken: string,
    expected: DeletionState,
    next: DeletionState,
    progress?: Readonly<Record<string, unknown>>,
  ): Promise<DeletionOperation>;
  persistProgress(
    operationId: string,
    leaseToken: string,
    progress: Readonly<Record<string, unknown>>,
  ): Promise<DeletionOperation>;
  persistRevenueCatSnapshot(
    operationId: string,
    leaseToken: string,
    customerIds: readonly string[],
  ): Promise<DeletionOperation>;
  recordFailure(
    operationId: string,
    leaseToken: string,
    code: string,
  ): Promise<void>;
  cleanupExternalStorage(
    operation: DeletionOperation,
    heartbeat: LeaseHeartbeat,
    phase: StorageCleanupPhase,
  ): Promise<StorageCleanupResult>;
  snapshotRevenueCatCustomers(
    userId: string,
    heartbeat: LeaseHeartbeat,
  ): Promise<readonly string[]>;
  deleteAndVerifyRevenueCatCustomers(
    customerIds: readonly string[],
    heartbeat: LeaseHeartbeat,
  ): Promise<boolean>;
  deleteRelationalData(
    operationId: string,
    leaseToken: string,
  ): Promise<RelationalCleanupResult>;
  runHermesTerminalPurge(
    operation: DeletionOperation,
    leaseToken: string,
    heartbeat: LeaseHeartbeat,
    requestIntent: HermesCleanupRequestIntent,
  ): Promise<HermesTerminalPurgeResult<DeletionOperation>>;
  deleteAuthUser(
    operation: DeletionOperation,
    leaseToken: string,
    heartbeat: LeaseHeartbeat,
  ): Promise<void>;
  verifyTerminalState(
    operation: DeletionOperation,
    heartbeat: LeaseHeartbeat,
  ): Promise<VerificationResult>;
};

export type SagaOutcome =
  | { kind: "completed"; operation: DeletionOperation }
  | {
    kind: "pending";
    operation: DeletionOperation;
    reason:
      | "quiescing"
      | "lease_busy"
      | "storage_remaining"
      | "relational_remaining"
      | "revenuecat_pending"
      | "verification_residual"
      | HermesTerminalPendingReason;
    retryable: boolean;
    retryAfterSeconds: number;
  }
  | {
    kind: "failed";
    operation: DeletionOperation;
    errorCode: string;
    retryable: boolean;
    retryAfterSeconds: number;
  };

const MAX_DELETION_ATTEMPTS = 25;
const MAX_VERIFICATION_SWEEPS = 5;
const NON_RETRYABLE_ERROR_CODES = new Set([
  "INVALID_OPERATION_ROW",
  "INVALID_QUIESCE_DEADLINE",
  "INVALID_REVENUECAT_CUSTOMER_ID",
  "INVALID_REVENUECAT_SNAPSHOT",
  "INVALID_STORAGE_TRAVERSAL",
  "MISSING_BLOB_STORE_CONFIG",
  "MISSING_REVENUECAT_CONFIG",
  "MISSING_REVENUECAT_SNAPSHOT",
  "MISSING_HERMES_PURGE_CONFIG",
  "INVALID_HERMES_PURGE_PROOF",
  "INVALID_HERMES_TARGET",
  "HERMES_TARGET_MISMATCH",
  "HERMES_OPERATION_MISMATCH",
  "HERMES_PURGE_AUTH_FAILED",
  "HERMES_AUTH_NOT_READY",
  "VERIFICATION_RESIDUAL_EXHAUSTED",
]);

function failureIsRetryable(
  errorCode: string,
  attemptCount: number,
): boolean {
  // A nominally transient dependency failure must not keep a client retrying
  // forever. Twenty-five leased attempts leave ample room for provider
  // recovery while still surfacing a durable failure for operator action.
  return attemptCount <= MAX_DELETION_ATTEMPTS &&
    !NON_RETRYABLE_ERROR_CODES.has(errorCode);
}

function emitRelationalCut(
  dependencies: SagaDependencies,
  event: RelationalCutEvent,
): void {
  try {
    dependencies.logRelationalCut?.(event);
  } catch {
    // Telemetry must not override the fenced failure outcome.
  }
}

async function reserveRelationalCutRetry(
  operation: DeletionOperation,
  leaseToken: string,
  error: RelationalCutError,
  dependencies: SagaDependencies,
): Promise<boolean> {
  const started = performance.now();
  const fields = {
    operation_id: operation.operation_id,
    stage: operation.status,
    attempt_count: operation.attempt_count,
    code: error.stepCode,
    signature: error.signature,
  };
  emitRelationalCut(dependencies, {
    ...fields,
    event: "account_deletion.relational_cut.started",
  });
  const key = RELATIONAL_CUT_KEYS[error.signature];
  let decision: RelationalCutDecision;
  try {
    if (isRecord(operation.progress) && operation.progress[key] === true) {
      decision = {
        event: "account_deletion.relational_cut.failed",
        decision: "retry_exhausted",
      };
    } else {
      const saved = await dependencies.persistProgress(
        operation.operation_id,
        leaseToken,
        { [key]: true },
      );
      decision = saved.operation_id === operation.operation_id &&
          saved.lease_token === leaseToken && isRecord(saved.progress) &&
          saved.progress[key] === true
        ? {
          event: "account_deletion.relational_cut.degraded",
          decision: "retry_granted",
        }
        : {
          event: "account_deletion.relational_cut.failed",
          decision: "retry_progress_unconfirmed",
          reason: "confirmation_unknown",
        };
    }
  } catch (error) {
    decision = {
      event: "account_deletion.relational_cut.failed",
      decision: "retry_progress_unconfirmed",
      reason: isRecord(error) && error.code === "PT409" &&
          error.message === "deletion_lease_lost"
        ? "stale_fence"
        : "confirmation_unknown",
    };
  }
  emitRelationalCut(dependencies, {
    ...fields,
    ...decision,
    elapsed_ms: Math.round(performance.now() - started),
  });
  return decision.decision === "retry_granted";
}

function verificationAttempts(progress: unknown): number {
  if (
    typeof progress !== "object" ||
    progress === null ||
    Array.isArray(progress)
  ) {
    return 0;
  }
  const value = (progress as Record<string, unknown>).verifying_attempts;
  return typeof value === "number" &&
      Number.isSafeInteger(value) &&
      value >= 0
    ? value
    : 0;
}

function verificationResidualSummary(result: VerificationResult): string {
  const relational = Object.entries(result.relationalResiduals)
    .filter(([, count]) => count > 0)
    .map(([table, count]) => `${table}:${count}`)
    .join(",");
  return [
    relational ? `relational=${relational}` : null,
    !result.s3Empty ? "s3" : null,
    !result.legacyStorageEmpty ? "legacy_storage" : null,
    !result.revenueCatAbsent ? "revenuecat" : null,
    !result.authAbsent ? "auth" : null,
  ].filter(Boolean).join(";");
}

export function revenueCatCustomerIdsFromOperation(
  operation: DeletionOperation,
): string[] | null {
  const persisted = operation.revenuecat_customer_ids;
  if (persisted == null) return null;
  if (
    !Array.isArray(persisted) ||
    persisted.length < 1 ||
    persisted.length > 64
  ) {
    throw new DeletionStepError("INVALID_REVENUECAT_SNAPSHOT");
  }
  const customerIds = persisted.map((value) =>
    typeof value === "string" ? value.trim() : ""
  );
  if (
    customerIds.some((value) => value.length === 0 || value.length > 512) ||
    !customerIds.includes(operation.user_id)
  ) {
    throw new DeletionStepError("INVALID_REVENUECAT_SNAPSHOT");
  }
  return [...new Set(customerIds)];
}

function terminalVerificationComplete(result: VerificationResult): boolean {
  return Object.values(result.relationalResiduals).every((count) =>
    count === 0
  ) &&
    result.s3Empty &&
    result.legacyStorageEmpty &&
    result.revenueCatAbsent &&
    result.authAbsent;
}

async function requireLease(
  dependencies: SagaDependencies,
  operationId: string,
  leaseToken: string,
): Promise<void> {
  if (!await dependencies.renewLease(operationId, leaseToken)) {
    throw new DeletionStepError("LEASE_LOST");
  }
}

export async function advanceDeletionSaga(
  initial: DeletionOperation,
  dependencies: SagaDependencies,
  requestIntent: HermesCleanupRequestIntent = {
    retryHermesCleanup: false,
  },
): Promise<SagaOutcome> {
  if (initial.status === "completed") {
    return { kind: "completed", operation: initial };
  }

  const now = dependencies.now();
  if (initial.status === "quiescing") {
    const quiesceUntil = Date.parse(initial.quiesce_until);
    if (!Number.isFinite(quiesceUntil)) {
      return {
        kind: "failed",
        operation: initial,
        errorCode: "INVALID_QUIESCE_DEADLINE",
        retryable: false,
        retryAfterSeconds: 5,
      };
    }
    if (quiesceUntil > now.getTime()) {
      return {
        kind: "pending",
        operation: initial,
        reason: "quiescing",
        retryable: true,
        retryAfterSeconds: Math.max(
          1,
          Math.ceil((quiesceUntil - now.getTime()) / 1000),
        ),
      };
    }
  }

  const leaseToken = crypto.randomUUID();
  let operation: DeletionOperation | null;
  try {
    operation = await dependencies.acquireLease(
      initial.operation_id,
      leaseToken,
    );
  } catch (error) {
    const errorCode = sanitizedErrorCode(error);
    return {
      kind: "failed",
      operation: initial,
      errorCode,
      retryable: failureIsRetryable(errorCode, initial.attempt_count),
      retryAfterSeconds: 5,
    };
  }
  if (operation === null) {
    return {
      kind: "pending",
      operation: initial,
      reason: "lease_busy",
      retryable: true,
      retryAfterSeconds: 5,
    };
  }
  const leasedOperationId = operation.operation_id;
  const heartbeat = () =>
    requireLease(dependencies, leasedOperationId, leaseToken);

  try {
    while (operation.status !== "completed") {
      await requireLease(dependencies, operation.operation_id, leaseToken);
      switch (operation.status) {
        case "quiescing":
          operation = await dependencies.checkpoint(
            operation.operation_id,
            leaseToken,
            "quiescing",
            "external_storage",
          );
          break;

        case "external_storage": {
          const result = await dependencies.cleanupExternalStorage(
            operation,
            heartbeat,
            "initial",
          );
          if (!result.complete) {
            operation = await dependencies.persistProgress(
              operation.operation_id,
              leaseToken,
              { legacy_storage_traversal: result.legacyTraversal },
            );
            await dependencies.releaseLease(operation.operation_id, leaseToken);
            return {
              kind: "pending",
              operation,
              reason: "storage_remaining",
              retryable: true,
              retryAfterSeconds: 2,
            };
          }
          operation = await dependencies.checkpoint(
            operation.operation_id,
            leaseToken,
            "external_storage",
            "revenuecat",
            {
              s3_objects_deleted: result.s3Deleted,
              legacy_storage_objects_deleted: result.legacyDeleted,
              legacy_storage_traversal: result.legacyTraversal,
            },
          );
          break;
        }

        case "revenuecat": {
          let customerIds = revenueCatCustomerIdsFromOperation(operation);
          if (customerIds === null) {
            const snapshot = await dependencies.snapshotRevenueCatCustomers(
              operation.user_id,
              heartbeat,
            );
            customerIds = [...new Set(snapshot.map((value) => value.trim()))]
              .filter(Boolean);
            if (!customerIds.includes(operation.user_id)) {
              customerIds.unshift(operation.user_id);
            }
            operation = await dependencies.persistRevenueCatSnapshot(
              operation.operation_id,
              leaseToken,
              customerIds,
            );
          }
          await requireLease(dependencies, operation.operation_id, leaseToken);
          const revenueCatComplete = await dependencies
            .deleteAndVerifyRevenueCatCustomers(
              customerIds,
              heartbeat,
            );
          if (!revenueCatComplete) {
            await dependencies.releaseLease(operation.operation_id, leaseToken);
            return {
              kind: "pending",
              operation,
              reason: "revenuecat_pending",
              retryable: true,
              retryAfterSeconds: 5,
            };
          }
          operation = await dependencies.checkpoint(
            operation.operation_id,
            leaseToken,
            "revenuecat",
            "relational",
            { revenuecat_customers_deleted: customerIds.length },
          );
          break;
        }

        case "relational": {
          const result = await dependencies.deleteRelationalData(
            operation.operation_id,
            leaseToken,
          );
          if (!result.complete) {
            await dependencies.releaseLease(operation.operation_id, leaseToken);
            return {
              kind: "pending",
              operation,
              reason: "relational_remaining",
              retryable: true,
              retryAfterSeconds: 2,
            };
          }
          operation = await dependencies.checkpoint(
            operation.operation_id,
            leaseToken,
            "relational",
            operation.hermes_policy === "pre_hermes_not_applicable"
              ? "auth"
              : "hermes",
            { relational_rows_deleted: result.deleted },
          );
          break;
        }

        case "hermes": {
          const result = await dependencies.runHermesTerminalPurge(
            operation,
            leaseToken,
            heartbeat,
            requestIntent,
          );
          operation = result.operation;
          if (result.kind === "pending") {
            await dependencies.releaseLease(operation.operation_id, leaseToken);
            return {
              kind: "pending",
              operation,
              reason: result.pending.reason,
              retryable: result.pending.retryable,
              retryAfterSeconds: result.pending.retryAfterSeconds,
            };
          }
          break;
        }

        case "auth":
          await dependencies.deleteAuthUser(
            operation,
            leaseToken,
            heartbeat,
          );
          operation = await dependencies.checkpoint(
            operation.operation_id,
            leaseToken,
            "auth",
            "verifying",
          );
          break;

        case "verifying": {
          const verification = await dependencies.verifyTerminalState(
            operation,
            heartbeat,
          );
          if (verification.legacyTraversal !== undefined) {
            console.log(JSON.stringify({
              event: "account_deletion.storage.progress",
              code: "STORAGE_VERIFICATION_BUDGET_REACHED",
              traversal_depth: verification.legacyTraversal.length,
            }));
            operation = await dependencies.persistProgress(
              operation.operation_id,
              leaseToken,
              { verification_storage_traversal: verification.legacyTraversal },
            );
            await dependencies.releaseLease(operation.operation_id, leaseToken);
            return {
              kind: "pending",
              operation,
              reason: "verification_residual",
              retryable: true,
              retryAfterSeconds: 5,
            };
          }
          if (!terminalVerificationComplete(verification)) {
            const attempts = verificationAttempts(operation.progress);
            if (attempts >= MAX_VERIFICATION_SWEEPS) {
              console.error(
                "Account deletion verification residuals exhausted",
                verificationResidualSummary(verification),
              );
              throw new DeletionStepError(
                "VERIFICATION_RESIDUAL_EXHAUSTED",
              );
            }

            let storageCleanup: StorageCleanupResult | undefined;
            if (!verification.s3Empty || !verification.legacyStorageEmpty) {
              storageCleanup = await dependencies.cleanupExternalStorage(
                operation,
                heartbeat,
                "verification",
              );
              if (storageCleanup.budgetReached) {
                // A bounded traversal batch is not a complete repair sweep.
                // Persist it before unrelated providers consume more runtime.
                operation = await dependencies.persistProgress(
                  operation.operation_id,
                  leaseToken,
                  {
                    verification_storage_traversal:
                      storageCleanup.legacyTraversal,
                  },
                );
                await dependencies.releaseLease(
                  operation.operation_id,
                  leaseToken,
                );
                return {
                  kind: "pending",
                  operation,
                  reason: "verification_residual",
                  retryable: true,
                  retryAfterSeconds: 5,
                };
              }
            }
            if (!verification.revenueCatAbsent) {
              let customerIds = revenueCatCustomerIdsFromOperation(operation);
              if (customerIds === null) {
                const snapshot = await dependencies
                  .snapshotRevenueCatCustomers(operation.user_id, heartbeat);
                customerIds = [
                  ...new Set(
                    [operation.user_id, ...snapshot].map((value) =>
                      value.trim()
                    ),
                  ),
                ].filter(Boolean);
                operation = await dependencies.persistRevenueCatSnapshot(
                  operation.operation_id,
                  leaseToken,
                  customerIds,
                );
              }
              await dependencies.deleteAndVerifyRevenueCatCustomers(
                customerIds,
                heartbeat,
              );
            }
            if (
              Object.values(verification.relationalResiduals).some((count) =>
                count > 0
              )
            ) {
              await dependencies.deleteRelationalData(
                operation.operation_id,
                leaseToken,
              );
            }
            if (!verification.authAbsent) {
              await dependencies.deleteAuthUser(
                operation,
                leaseToken,
                heartbeat,
              );
            }
            operation = await dependencies.persistProgress(
              operation.operation_id,
              leaseToken,
              {
                verifying_attempts: attempts + 1,
                ...(storageCleanup === undefined ? {} : {
                  verification_storage_traversal:
                    storageCleanup.legacyTraversal,
                }),
              },
            );
            await dependencies.releaseLease(
              operation.operation_id,
              leaseToken,
            );
            return {
              kind: "pending",
              operation,
              reason: "verification_residual",
              retryable: true,
              retryAfterSeconds: 5,
            };
          }
          operation = await dependencies.checkpoint(
            operation.operation_id,
            leaseToken,
            "verifying",
            "completed",
          );
          break;
        }
      }
    }
    return { kind: "completed", operation };
  } catch (error) {
    const errorCode = sanitizedErrorCode(error);
    let retryable = failureIsRetryable(errorCode, operation.attempt_count);
    if (
      operation.attempt_count > MAX_DELETION_ATTEMPTS &&
      error instanceof RelationalCutError
    ) {
      retryable = await reserveRelationalCutRetry(
        operation,
        leaseToken,
        error,
        dependencies,
      );
    }
    try {
      await dependencies.recordFailure(
        operation.operation_id,
        leaseToken,
        errorCode,
      );
    } catch {
      // A lost lease must not be followed by an unconditional saga write.
    }
    return {
      kind: "failed",
      operation,
      errorCode,
      retryable,
      retryAfterSeconds: 5,
    };
  }
}
