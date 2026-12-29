// SPDX-License-Identifier: MIT
export interface FreeTierRpcResponse {
  data: unknown;
  error: unknown;
}

export interface FreeTierRpcClient {
  rpc(
    functionName: string,
    parameters: Record<string, unknown>,
    signal?: AbortSignal,
  ): PromiseLike<FreeTierRpcResponse>;
}

export interface SettlementResult {
  finalized: boolean;
  code: string;
}

export interface SettlementRetryOptions {
  maxAttempts?: number;
  retryDelayMs?: number;
  attemptTimeoutMs?: number;
  overallTimeoutMs?: number;
  acceptNotFound?: boolean;
  sleep?: (delayMs: number) => Promise<void>;
}

export interface ReserveCleanupOptions extends SettlementRetryOptions {
  onCleanupFailure?: (error: unknown) => void;
  kind?: FreeTierRequestKind;
}

export type UpstreamRequestState = "never_dispatched" | "dispatched";
export type FreeTierRequestKind = "chat" | "naming";

export function shouldConsumeQuota(state: UpstreamRequestState): boolean {
  // Once dispatch starts, the upstream outcome may still be billable even if
  // the response fails or the downstream client cancels.
  return state === "dispatched";
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function delay(delayMs: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, delayMs));
}

// Aborting the transport cannot prove that the mutation did not commit. Every
// retry below retains the original request ID and accounting inputs.
async function settlementDeadline<T>(
  operation: (signal: AbortSignal) => PromiseLike<T>,
  timeoutMs: number,
): Promise<T> {
  const abort = new AbortController();
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    return await Promise.race([
      Promise.resolve().then(() => operation(abort.signal)),
      new Promise<never>((_resolve, reject) => {
        timer = setTimeout(() => {
          const error = new DOMException(
            "free_tier_settlement_timeout",
            "TimeoutError",
          );
          abort.abort(error);
          reject(error);
        }, Math.max(0, timeoutMs));
      }),
    ]);
  } finally {
    if (timer !== undefined) clearTimeout(timer);
  }
}

/** Fence provider dispatch against cleanup and persist its uncertainty first. */
export async function markDispatchStarted(
  client: FreeTierRpcClient,
  requestId: string,
): Promise<void> {
  const { data, error } = await client.rpc(
    "mark_free_tier_request_dispatched",
    {
      p_request_id: requestId,
    },
  );
  if (error || data !== true) {
    throw new Error("reservation_dispatch_not_confirmed");
  }
}

export async function settleWithRetry(
  client: FreeTierRpcClient,
  requestId: string,
  delivered: boolean,
  actualCostUsd: number | null,
  options: SettlementRetryOptions = {},
): Promise<SettlementResult> {
  const maxAttempts = Math.max(1, Math.floor(options.maxAttempts ?? 3));
  const retryDelayMs = Math.max(0, options.retryDelayMs ?? 50);
  const attemptTimeoutMs = options.attemptTimeoutMs ?? 2000;
  const deadline = Date.now() + (options.overallTimeoutMs ?? 7000);
  const sleep = options.sleep ?? delay;
  let lastError: unknown = new Error("invalid_settlement_response");

  for (let attempt = 1; attempt <= maxAttempts; attempt++) {
    try {
      const remaining = deadline - Date.now();
      if (remaining <= 0) {
        throw new DOMException("free_tier_settlement_timeout", "TimeoutError");
      }
      const { data, error } = await settlementDeadline(
        (signal) =>
          client.rpc("settle_free_tier_request", {
            p_request_id: requestId,
            p_delivered: delivered,
            p_actual_cost_usd: actualCostUsd,
          }, signal),
        Math.min(attemptTimeoutMs, remaining),
      );
      if (!error && isRecord(data)) {
        const code = typeof data.code === "string"
          ? data.code
          : "invalid_response";
        if (data.settled === true) {
          return { finalized: true, code };
        }
        if (options.acceptNotFound && code === "not_found") {
          return { finalized: false, code };
        }
      }
      lastError = error ?? new Error("invalid_settlement_response");
    } catch (error) {
      lastError = error;
    }

    if (Date.now() >= deadline) break;
    if (attempt < maxAttempts) {
      await settlementDeadline(
        () => sleep(Math.min(retryDelayMs, Math.max(0, deadline - Date.now()))),
        deadline - Date.now(),
      );
    }
  }

  throw lastError;
}

export async function reserveWithAmbiguousFailureCleanup(
  client: FreeTierRpcClient,
  requestId: string,
  deviceId: string,
  clientHash: string,
  globalRequestLimit: number,
  globalCostLimitUsd: number,
  options: ReserveCleanupOptions = {},
): Promise<Record<string, unknown>> {
  const reserveFunctionName = options.kind === "naming"
    ? "reserve_free_tier_naming_request"
    : "reserve_free_tier_request";
  let response: FreeTierRpcResponse;
  try {
    response = await client.rpc(reserveFunctionName, {
      p_request_id: requestId,
      p_device_id: deviceId,
      p_client_hash: clientHash,
      p_global_request_limit: globalRequestLimit,
      p_global_cost_limit: globalCostLimitUsd,
    });
  } catch (error) {
    response = { data: null, error };
  }
  const { data, error } = response;
  if (!error && isRecord(data)) return data;

  const reservationError = error ?? new Error("invalid_reservation_response");
  try {
    await settleWithRetry(
      client,
      requestId,
      shouldConsumeQuota("never_dispatched"),
      null,
      {
        maxAttempts: options.maxAttempts,
        retryDelayMs: options.retryDelayMs,
        attemptTimeoutMs: options.attemptTimeoutMs,
        overallTimeoutMs: options.overallTimeoutMs,
        acceptNotFound: true,
        sleep: options.sleep,
      },
    );
  } catch (cleanupError) {
    options.onCleanupFailure?.(cleanupError);
  }
  throw reservationError;
}
