// SPDX-License-Identifier: MIT
import { assert, assertEquals } from "@std/assert";
import {
  type FreeTierRpcClient,
  type FreeTierRpcResponse,
  settleWithRetry,
} from "./settlement.ts";

const REQUEST_ID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";

// A short real guard makes the old infinite-wait bug fail deterministically.
async function guarded<T>(work: Promise<T>): Promise<T | "guard_expired"> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    return await Promise.race([
      work,
      new Promise<"guard_expired">((resolve) => {
        timer = setTimeout(() => resolve("guard_expired"), 500);
      }),
    ]);
  } finally {
    if (timer !== undefined) clearTimeout(timer);
  }
}

Deno.test("p16iw: timed out settlement retries the same ID after a late commit", async () => {
  const signals: AbortSignal[] = [];
  const calls: Record<string, unknown>[] = [];
  let finishFirst!: (response: FreeTierRpcResponse) => void;
  let commits = 0;
  let committed = false;
  const client: FreeTierRpcClient = {
    rpc(
      _name: string,
      parameters: Record<string, unknown>,
      signal?: AbortSignal,
    ): Promise<FreeTierRpcResponse> {
      calls.push(parameters);
      if (signal) signals.push(signal);
      if (calls.length === 1) {
        // Simulate a transport that ignores abort while the DB still commits.
        return new Promise((resolve) => finishFirst = resolve);
      }
      if (!committed) {
        committed = true;
        commits++;
      }
      finishFirst({ data: { settled: true, code: "settled" }, error: null });
      return Promise.resolve({
        data: { settled: true, code: "already_settled" },
        error: null,
      });
    },
  };
  const options = {
    attemptTimeoutMs: 20,
    overallTimeoutMs: 200,
    retryDelayMs: 0,
  };
  const outcome = await guarded(
    settleWithRetry(client, REQUEST_ID, true, 0.012345, options),
  );
  assert(outcome !== "guard_expired", "first pending RPC prevented retries");
  assertEquals(outcome, { finalized: true, code: "already_settled" });
  assertEquals(signals.length, 2);
  assertEquals(signals[0].aborted, true);
  assertEquals(
    calls,
    Array(2).fill({
      p_request_id: REQUEST_ID,
      p_delivered: true,
      p_actual_cost_usd: 0.012345,
    }),
  );
  assertEquals(commits, 1);
});

Deno.test("p16iw: overall deadline caps attempts and leaves unknown mutation pending", async () => {
  const signals: AbortSignal[] = [];
  const client: FreeTierRpcClient = {
    rpc(
      _name: string,
      parameters: Record<string, unknown>,
      signal?: AbortSignal,
    ): Promise<FreeTierRpcResponse> {
      assertEquals(parameters.p_request_id, REQUEST_ID);
      assertEquals(parameters.p_delivered, true);
      assertEquals(parameters.p_actual_cost_usd, null);
      if (signal) signals.push(signal);
      return new Promise(() => {});
    },
  };
  const options = {
    maxAttempts: 100,
    attemptTimeoutMs: 20,
    overallTimeoutMs: 65,
    retryDelayMs: 0,
  };
  const outcome = await guarded(
    settleWithRetry(client, REQUEST_ID, true, null, options).then(
      () => "unexpected_success",
      (error) => error,
    ),
  );
  assert(
    outcome instanceof DOMException,
    "overall deadline failed to terminate settlement",
  );
  assertEquals(outcome.name, "TimeoutError");
  assertEquals(outcome.message, "free_tier_settlement_timeout");
  assert(signals.length >= 2 && signals.length <= 4);
  assert(signals.every((signal) => signal.aborted));
});

Deno.test("p16iw: overall deadline also bounds a stalled retry delay", async () => {
  const options = {
    overallTimeoutMs: 30,
    sleep: () => new Promise<void>(() => {}),
  };
  const outcome = await guarded(
    settleWithRetry(
      {
        rpc: () =>
          Promise.resolve({ data: null, error: new Error("retryable") }),
      },
      REQUEST_ID,
      false,
      null,
      options,
    ).then(() => "unexpected_success", (error) => error),
  );
  assert(outcome instanceof DOMException);
  assertEquals(outcome.name, "TimeoutError");
});
