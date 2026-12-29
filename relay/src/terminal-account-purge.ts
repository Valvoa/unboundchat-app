// SPDX-License-Identifier: MIT
import type { ActivationFence, ReservationFence } from "./relay-account";
import type { GatewayAccess } from "./types";

export const TERMINAL_CHILD_PROOF_VERSION = 1;
export const TERMINAL_INVENTORY_VERSION = 2;
export const TERMINAL_CHILD_RPC_BUDGET_MS = 5_000;
export const TERMINAL_ROUND_BUDGET_MS = 20_000;
export const TERMINAL_MAX_AUTOMATIC_ROUNDS = 25;

export type TerminalPendingReason =
  | "cleanup_pending"
  | "cleanup_retry"
  | "inventory_unqualified"
  | "automatic_retries_exhausted";

export interface TerminalPurgePending {
  accountId: string;
  operationId: string;
  state: "PURGING";
  verified: false;
  pendingReason: TerminalPendingReason;
  inventoryVersion: 2;
  startedAt: number;
}

export interface TerminalPurgeCompleted {
  accountId: string;
  accountGeneration: string | null;
  operationId: string;
  state: "COMPLETED";
  verified: true;
  inventoryVersion: 2;
  expectedTokenCount: number;
  expectedGatewayCount: number;
  startedAt: number;
  verifiedAt: number;
  inventoryBaselineId: string;
  childSnapshots: TerminalAccountChildSnapshot[];
}

export interface TerminalPurgeLegacyCompleted extends Omit<
  TerminalPurgeCompleted, "inventoryVersion" | "childSnapshots" | "accountGeneration"
> {
  inventoryVersion: 1;
}

export type TerminalPurgeStatus =
  | TerminalPurgePending
  | TerminalPurgeCompleted
  | TerminalPurgeLegacyCompleted;

export type TerminalPurgeLookup =
  | TerminalPurgeStatus
  | { state: "MISMATCH" };

export type TerminalProofOutcome =
  | "VERIFIED"
  | "UNQUALIFIED"
  | "MISMATCH"
  | "RETRY";

export interface TerminalCleanupInput {
  operationId: string;
  deadlineAt: number;
}

/** The media admission pair the ACCOUNT holds for a gateway. */
export interface TerminalMediaExpectation {
  mediaAdmissionEpoch: string;
  qualificationId: string;
}

/** Gateway-side terminal cleanup input. `expectedMedia` is the account's
 * expectation passed DOWN, because the gateway must never call back into an
 * account DO that is awaiting this very RPC:
 *   - absent (`undefined`) — the caller made no attestation; the gateway must
 *     not adopt a qualification at all (fail closed).
 *   - `null` — the caller attests the account holds no media latch for this
 *     gateway, so a fresh epoch may be minted.
 *   - an object — the account's latched pair; only that epoch may be adopted. */
export interface TerminalGatewayCleanupInput extends TerminalCleanupInput {
  expectedMedia?: TerminalMediaExpectation | null;
}

export interface TerminalProofIdentity {
  childProofVersion: 1;
  currentOperationId: string;
  originalCleanupOperationId: string;
}

export type TerminalMediaAbsenceProof =
  | {
      type: "never_admitted";
      mediaAdmissionEpoch: string;
      qualificationId: string;
    }
  | {
      type: "qualified_inventory";
      mediaAdmissionEpoch: string;
      qualificationId: string;
      payloadObjectCount: 0;
      unresolvedWriterCount: 0;
      unresolvedControlCount: 0;
      retainedMarkerCount: number;
      matchedMarkerCount: number;
    };

export interface TerminalTokenProof extends ReservationFence {
  childProofVersion: 1;
  operationId: string;
  currentOperationId: string;
  originalCleanupOperationId: string;
  outcome: TerminalProofOutcome;
  payloadAbsent: boolean;
  preparedGateway?: TerminalPreparedGatewayProof;
}

export interface TerminalPreparedGatewayProof extends GatewayAccess {
  activationId: string;
  directoryProof: TerminalDirectoryProof;
  gatewayProof: TerminalGatewayProof;
}

export interface TerminalDirectoryProof extends GatewayAccess,
  TerminalProofIdentity {
  proofKind: "directory_tombstone";
  operationId: string;
  outcome: TerminalProofOutcome;
  directoryTombstoned: boolean;
}

export interface TerminalGatewayProof extends GatewayAccess,
  TerminalProofIdentity {
  proofKind: "gateway_payload";
  operationId: string;
  outcome: TerminalProofOutcome;
  payloadAbsent: boolean;
  mediaAbsence: TerminalMediaAbsenceProof | null;
}

export type TerminalAccountChildSnapshot =
  | { type: "token"; proof: TerminalTokenProof }
  | {
      type: "gateway";
      activationId: string;
      directoryProof: TerminalDirectoryProof;
      gatewayProof: TerminalGatewayProof;
    };

export interface TerminalTokenWork extends ReservationFence {
  verified: boolean;
  proofSnapshot: TerminalTokenProof | null;
  /** Forwarded to the gateway by the token's own prepared cleanup, which
   * reaches `GatewayRelay.purgeTerminal` before the round's gateway loop does.
   * Same three-valued meaning as `TerminalGatewayCleanupInput.expectedMedia`. */
  expectedMedia?: TerminalMediaExpectation | null;
}

export interface TerminalGatewayWork extends ActivationFence {
  verified: boolean;
  directoryProofSnapshot: TerminalDirectoryProof | null;
  gatewayProofSnapshot: TerminalGatewayProof | null;
  /** The account's latched media pair for this gateway, `null` when the
   * account holds no latch, and `undefined` when the account cannot attest
   * either way (a half-written latch). Read from the reservation row by
   * `loadTerminalWork` and forwarded to the gateway so it can never mint an
   * epoch the account would refuse for ever. */
  expectedMedia?: TerminalMediaExpectation | null;
}

export interface TerminalWorkSnapshot {
  accountId: string;
  operationId: string;
  tokens: TerminalTokenWork[];
  gateways: TerminalGatewayWork[];
}

export interface TerminalPurgeStore {
  loadWork(operationId: string): TerminalWorkSnapshot | null;
  markTokenVerified(
    operationId: string,
    expected: TerminalTokenWork,
    proof: TerminalTokenProof,
  ): boolean;
  markGatewayVerified(
    operationId: string,
    expected: TerminalGatewayWork,
    directoryProof: TerminalDirectoryProof,
    gatewayProof: TerminalGatewayProof,
  ): boolean;
  markInventoryUnqualified(operationId: string): void;
  finishOrPause(operationId: string, transientFailure: boolean): TerminalPurgeStatus;
}

export interface TerminalRoundResult {
  status: TerminalPurgeStatus | null;
  pendingRpc: Promise<void> | null;
}

export type BoundedCleanupRpcResult<T> =
  | { kind: "value"; value: T }
  | { kind: "error" }
  | { kind: "timeout"; pending: Promise<void> };

export async function runTerminalPurgeRound(
  env: Env,
  store: TerminalPurgeStore,
  operationId: string,
): Promise<TerminalRoundResult> {
  const snapshot = store.loadWork(operationId);
  if (snapshot === null) throw new Error("terminal_operation_missing");
  const roundDeadline = Date.now() + TERMINAL_ROUND_BUDGET_MS;
  let transientFailure = false;

  for (const token of snapshot.tokens) {
    if (token.verified) continue;
    const tokenId = tokenIdFromString(env, token.tokenDoId);
    if (tokenId === null) {
      store.markInventoryUnqualified(operationId);
      continue;
    }
    const deadlineAt = childDeadline(roundDeadline);
    if (deadlineAt === null) {
      transientFailure = true;
      break;
    }
    const result = await runBoundedCleanupRpc(
      env.ENROLLMENT_TOKEN.get(tokenId).purgeTerminal({
        ...token,
        operationId,
        deadlineAt,
      }),
      deadlineAt,
    );
    if (result.kind === "timeout") {
      return {
        status: null,
        pendingRpc: result.pending,
      };
    }
    if (result.kind === "error") {
      transientFailure = true;
      break;
    }
    if (result.value.outcome === "RETRY") {
      transientFailure = true;
      break;
    }
    if (result.value.outcome === "UNQUALIFIED" ||
        result.value.outcome === "MISMATCH") {
      store.markInventoryUnqualified(operationId);
      continue;
    }
    if (!store.markTokenVerified(operationId, token, result.value)) {
      transientFailure = true;
      break;
    }
  }

  if (!transientFailure) {
    for (const gateway of snapshot.gateways) {
      if (gateway.verified) continue;
      const access = gatewayAccess(gateway);
      const deadlineAt = childDeadline(roundDeadline);
      if (deadlineAt === null) {
        transientFailure = true;
        break;
      }
      const directoryResult = await runBoundedCleanupRpc(
        env.GATEWAY_DIRECTORY.getByName(gateway.gatewayId).purgeTerminal({
          ...access,
          operationId,
          deadlineAt,
        }),
        deadlineAt,
      );
      if (directoryResult.kind === "timeout") {
        return {
          status: null,
          pendingRpc: directoryResult.pending,
        };
      }
      if (directoryResult.kind === "error") {
        transientFailure = true;
        break;
      }

      const gatewayDeadline = childDeadline(roundDeadline);
      if (gatewayDeadline === null) {
        transientFailure = true;
        break;
      }
      const gatewayResult = await runBoundedCleanupRpc(
        env.GATEWAY_RELAY.getByName(gateway.gatewayId).purgeTerminal({
          ...access,
          operationId,
          deadlineAt: gatewayDeadline,
          // The account's expectation, passed down: the gateway must adopt
          // exactly this epoch or none at all.
          expectedMedia: gateway.expectedMedia,
        }),
        gatewayDeadline,
      );
      if (gatewayResult.kind === "timeout") {
        return {
          status: null,
          pendingRpc: gatewayResult.pending,
        };
      }
      if (gatewayResult.kind === "error") {
        transientFailure = true;
        break;
      }

      if (directoryResult.value.outcome === "RETRY" ||
          gatewayResult.value.outcome === "RETRY") {
        transientFailure = true;
        break;
      }
      if (
        directoryResult.value.outcome !== "VERIFIED" ||
        gatewayResult.value.outcome !== "VERIFIED"
      ) {
        store.markInventoryUnqualified(operationId);
        continue;
      }
      if (!store.markGatewayVerified(
        operationId,
        gateway,
        directoryResult.value,
        gatewayResult.value,
      )) {
        transientFailure = true;
        break;
      }
    }
  }

  return {
    status: store.finishOrPause(operationId, transientFailure),
    pendingRpc: null,
  };
}

export function terminalRetryDelayMs(automaticAttempt: number): number {
  const schedule = [1, 2, 4, 8, 16, 30, 60, 120, 300] as const;
  const seconds = schedule[Math.min(
    Math.max(automaticAttempt - 1, 0),
    schedule.length - 1,
  )]!;
  return seconds * 1_000;
}

function childDeadline(roundDeadline: number): number | null {
  const now = Date.now();
  if (now >= roundDeadline) return null;
  return Math.min(roundDeadline, now + TERMINAL_CHILD_RPC_BUDGET_MS);
}

export async function runBoundedCleanupRpc<T>(
  rpc: PromiseLike<T>,
  deadlineAt: number,
): Promise<BoundedCleanupRpcResult<T>> {
  const operation = Promise.resolve(rpc);
  const remaining = Math.max(0, deadlineAt - Date.now());
  let timeoutId: ReturnType<typeof setTimeout> | undefined;
  const timeout = new Promise<{ kind: "timeout" }>((resolve) => {
    timeoutId = setTimeout(() => resolve({ kind: "timeout" }), remaining);
  });
  const settled = operation.then(
    (value): BoundedCleanupRpcResult<T> => ({ kind: "value", value }),
    (): BoundedCleanupRpcResult<T> => ({ kind: "error" }),
  );
  const result = await Promise.race([settled, timeout]);
  if (result.kind !== "timeout") {
    if (timeoutId !== undefined) clearTimeout(timeoutId);
    return result;
  }
  return {
    kind: "timeout",
    pending: operation.then(
      () => undefined,
      () => undefined,
    ),
  };
}

function tokenIdFromString(env: Env, value: string): DurableObjectId | null {
  try {
    return env.ENROLLMENT_TOKEN.idFromString(value);
  } catch (error) {
    void error;
    return null;
  }
}

function gatewayAccess(input: ActivationFence): GatewayAccess {
  return {
    accountId: input.accountId,
    accountGeneration: input.accountGeneration,
    gatewayId: input.gatewayId,
    gatewayGeneration: input.gatewayGeneration,
  };
}

/** An ordinary reset receipt is deliberately not a terminal child proof. */
export interface OrdinaryTokenCleanup extends ReservationFence {
  purpose: "ordinary_reset";
  payloadAbsent: true;
  preparedGateway?: GatewayAccess & { activationId: string };
}
