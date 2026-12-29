// SPDX-License-Identifier: MIT
import { assertEquals, assertRejects } from "@std/assert";
import {
  type FreeTierRpcClient,
  type FreeTierRpcResponse,
  markDispatchStarted,
  reserveWithAmbiguousFailureCleanup,
  settleWithRetry,
  shouldConsumeQuota,
} from "./settlement.ts";

const REQUEST_ID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const DEVICE_ID = "11111111-1111-4111-8111-111111111111";
const CLIENT_HASH = "a".repeat(64);
const noDelay = () => Promise.resolve();

Deno.test("cancelled request after upstream dispatch consumes quota", () => {
  assertEquals(shouldConsumeQuota("dispatched"), true);
});

Deno.test("request never dispatched refunds quota", () => {
  assertEquals(shouldConsumeQuota("never_dispatched"), false);
});

class FakeRpcClient implements FreeTierRpcClient {
  readonly calls: Array<{
    functionName: string;
    parameters: Record<string, unknown>;
  }> = [];

  constructor(
    private readonly respond: (
      functionName: string,
      parameters: Record<string, unknown>,
      callNumber: number,
    ) => FreeTierRpcResponse | Promise<FreeTierRpcResponse>,
  ) {}

  async rpc(
    functionName: string,
    parameters: Record<string, unknown>,
  ): Promise<FreeTierRpcResponse> {
    this.calls.push({ functionName, parameters });
    return await this.respond(functionName, parameters, this.calls.length);
  }
}

Deno.test("settlement succeeds once without unnecessary retries", async () => {
  const client = new FakeRpcClient(() => ({
    data: { settled: true, code: "settled" },
    error: null,
  }));

  const result = await settleWithRetry(client, REQUEST_ID, true, 0.01, {
    sleep: noDelay,
  });

  assertEquals(result, { finalized: true, code: "settled" });
  assertEquals(client.calls.length, 1);
});

Deno.test("settlement retries transient failures until success", async () => {
  const client = new FakeRpcClient((_name, _parameters, callNumber) =>
    callNumber < 3
      ? { data: null, error: new Error("temporary") }
      : { data: { settled: true, code: "settled" }, error: null }
  );

  const result = await settleWithRetry(client, REQUEST_ID, true, 0.01, {
    sleep: noDelay,
  });

  assertEquals(result.finalized, true);
  assertEquals(client.calls.length, 3);
});

Deno.test("exhausted settlement retries leave finalization unsuccessful", async () => {
  const client = new FakeRpcClient(() => ({
    data: null,
    error: new Error("database unavailable"),
  }));

  await assertRejects(
    () =>
      settleWithRetry(client, REQUEST_ID, false, null, {
        maxAttempts: 3,
        sleep: noDelay,
      }),
    Error,
    "database unavailable",
  );
  assertEquals(client.calls.length, 3);
});

Deno.test("ambiguous committed reservation is refunded with its request ID", async () => {
  const reservationError = new Error("response lost after commit");
  let reservationPending = false;
  const client = new FakeRpcClient((functionName, parameters) => {
    if (functionName === "reserve_free_tier_request") {
      reservationPending = true;
      return { data: null, error: reservationError };
    }
    assertEquals(functionName, "settle_free_tier_request");
    assertEquals(parameters.p_request_id, REQUEST_ID);
    assertEquals(parameters.p_delivered, false);
    reservationPending = false;
    return { data: { settled: true, code: "refunded" }, error: null };
  });

  await assertRejects(
    () =>
      reserveWithAmbiguousFailureCleanup(
        client,
        REQUEST_ID,
        DEVICE_ID,
        CLIENT_HASH,
        2000,
        10,
        { sleep: noDelay },
      ),
    Error,
    reservationError.message,
  );

  assertEquals(reservationPending, false);
  assertEquals(
    client.calls.map((call) => call.functionName),
    ["reserve_free_tier_request", "settle_free_tier_request"],
  );
  assertEquals(client.calls[0].parameters, {
    p_request_id: REQUEST_ID,
    p_device_id: DEVICE_ID,
    p_client_hash: CLIENT_HASH,
    p_global_request_limit: 2000,
    p_global_cost_limit: 10,
  });
});

Deno.test("not-found cleanup preserves the original reservation failure", async () => {
  const reservationError = new Error("reservation RPC timed out");
  const client = new FakeRpcClient((functionName, parameters) => {
    if (functionName === "reserve_free_tier_request") {
      return { data: null, error: reservationError };
    }
    assertEquals(parameters.p_request_id, REQUEST_ID);
    return { data: { settled: false, code: "not_found" }, error: null };
  });

  await assertRejects(
    () =>
      reserveWithAmbiguousFailureCleanup(
        client,
        REQUEST_ID,
        DEVICE_ID,
        CLIENT_HASH,
        2000,
        10,
        { sleep: noDelay },
      ),
    Error,
    reservationError.message,
  );
  assertEquals(client.calls.length, 2);
});

Deno.test("naming reservations use the naming RPC with identical cleanup semantics", async () => {
  const reservationError = new Error("naming response lost after commit");
  const client = new FakeRpcClient((functionName, parameters) => {
    if (functionName === "reserve_free_tier_naming_request") {
      return { data: null, error: reservationError };
    }
    assertEquals(functionName, "settle_free_tier_request");
    assertEquals(parameters.p_request_id, REQUEST_ID);
    assertEquals(parameters.p_delivered, false);
    return { data: { settled: true, code: "refunded" }, error: null };
  });

  await assertRejects(
    () =>
      reserveWithAmbiguousFailureCleanup(
        client,
        REQUEST_ID,
        DEVICE_ID,
        CLIENT_HASH,
        2000,
        10,
        { kind: "naming", sleep: noDelay },
      ),
    Error,
    reservationError.message,
  );
  assertEquals(
    client.calls.map((call) => call.functionName),
    ["reserve_free_tier_naming_request", "settle_free_tier_request"],
  );
});

Deno.test("dispatch requires a positive durable response before caller may fetch", async () => {
  for (
    const response of [
      { data: null, error: new Error("offline") },
      { data: false, error: null },
      { data: "true", error: null },
    ]
  ) {
    const client = new FakeRpcClient(() => response);
    await assertRejects(
      () => markDispatchStarted(client, REQUEST_ID),
      Error,
      "reservation_dispatch_not_confirmed",
    );
    assertEquals(
      client.calls[0].functionName,
      "mark_free_tier_request_dispatched",
    );
  }
  const client = new FakeRpcClient(() => ({ data: true, error: null }));
  await markDispatchStarted(client, REQUEST_ID);
  assertEquals(client.calls[0].parameters, { p_request_id: REQUEST_ID });
});
