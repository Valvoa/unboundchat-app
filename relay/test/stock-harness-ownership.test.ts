// SPDX-License-Identifier: MIT
import { createExecutionContext, env } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import stockHarness from "./stock-harness";

const identity = "a".repeat(64);

describe("stock harness health proof", () => {
  function probe(
    path = "/__stock/health",
    method = "GET",
    instance: unknown = identity,
  ) {
    return stockHarness.fetch(
      new Request(`http://stock.test${path}`, { method, headers: { "x-instance-id": "caller-value" } }),
      { ...env, STOCK_INSTANCE_ID: instance } as Parameters<typeof stockHarness.fetch>[1],
      createExecutionContext(),
    );
  }

  it("returns the binding identity, independent of caller headers", async () => {
    const response = await probe();
    expect(response.status).toBe(200);
    expect(response.headers.get("content-type")).toBe("application/json");
    expect(await response.json()).toEqual({ ready: true, instanceId: identity });
    const other = await probe(undefined, undefined, "b".repeat(64));
    expect(await other.json()).toEqual({ ready: true, instanceId: "b".repeat(64) });
  });

  it.each(["POST", "HEAD", "PUT"])("rejects method %s", async (method) => {
    expect((await probe(undefined, method)).status).toBe(400);
  });

  it.each([null, "", "caller-value", "a".repeat(63), identity + "\n", 123])("fails closed for invalid binding %s", async (instance) => {
    expect((await probe(undefined, undefined, instance)).status).toBe(503);
  });

  it("fails closed when the binding is absent", async () => {
    const response = await stockHarness.fetch(
      new Request("http://stock.test/__stock/health"),
      env as Parameters<typeof stockHarness.fetch>[1],
      createExecutionContext(),
    );
    expect(response.status).toBe(503);
  });

  it("rejects query nonces and inexact paths", async () => {
    expect((await probe("/__stock/health?instanceId=" + identity)).status).toBe(400);
    expect((await probe("/__stock/health/")).status).toBe(404);
    expect((await probe("/__stock/health-extra")).status).toBe(404);
  });
});
