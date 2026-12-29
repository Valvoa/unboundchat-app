// SPDX-License-Identifier: MIT
import { createExecutionContext, env, runInDurableObject } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import stockHarness, { StockMutationJournal } from "./stock-harness";

function journal(work: (journal: StockMutationJournal) => Promise<void>) {
  return runInDurableObject(env.GATEWAY_RELAY.getByName(crypto.randomUUID()), async (_object, state) => {
    await work(new StockMutationJournal(state.storage));
  });
}

describe("stock mutation durable transport witness", () => {
  it.each([undefined, "wrong-bearer"])("refuses receipt access with bearer %s", async bearer => {
    const response = await stockHarness.fetch(new Request(
      "http://stock.test/__stock/mutation-receipt?id=" + crypto.randomUUID(),
      { headers: bearer ? { authorization: `Bearer ${bearer}` } : {} },
    ), { ...env, STOCK_INSTANCE_ID: "a".repeat(64), RELAY_TEST_MODE: "true" } as Parameters<typeof stockHarness.fetch>[1], createExecutionContext());
    expect(response.status).toBe(401);
  });

  it("requires the explicit test runtime even with the fixture bearer", async () => {
    const response = await stockHarness.fetch(new Request(
      "http://stock.test/__stock/mutation-receipt?id=" + crypto.randomUUID(),
      { headers: { authorization: "Bearer stock-hermes-test-identity" } },
    ), { ...env, STOCK_INSTANCE_ID: "a".repeat(64), RELAY_TEST_MODE: "false" } as Parameters<typeof stockHarness.fetch>[1], createExecutionContext());
    expect(response.status).toBe(401);
  });

  it("fences absence before allowing replay under a fresh transport identity", async () => {
    await journal(async journal => {
      expect(await journal.observe("delayed-original")).toEqual({ state: "cancelled" });
      expect(await journal.claim("delayed-original")).toEqual({ state: "cancelled" });
      expect(await journal.claim("fresh-replay")).toBeNull();
    });
  });

  it("admits one writer and preserves incomplete execution as unknown", async () => {
    await journal(async journal => {
      const claims = await Promise.all([journal.claim("one"), journal.claim("one")]);
      expect(claims.filter(value => value === null)).toHaveLength(1);
      expect(await journal.observe("one")).toEqual({ state: "started" });
      expect(await journal.claim("one")).toEqual({ state: "started" });
    });
  });

  it.each([201, 204, 400, 409, 429, 503])("retains the exact real HTTP %s result", async status => {
    await journal(async journal => {
      const receipt = { state: "completed" as const, status,
        body: status === 204 ? "" : '{"synthetic":"private-content-sentinel"}',
        retryAfter: status === 429 ? "12" : null };
      expect(await journal.claim("one")).toBeNull();
      await journal.complete("one", receipt);
      expect(await journal.observe("one")).toEqual(receipt);
      expect(await journal.claim("one")).toEqual(receipt);
    });
  });
});
