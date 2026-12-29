// SPDX-License-Identifier: MIT
import { env } from "cloudflare:test";
import { expect, it } from "vitest";
import { createRelayWorker } from "../src/index";

it("keeps both preview endpoints unavailable without signing keys", async () => {
  const worker = createRelayWorker();
  for (const [method, endpoint] of [["POST", "preview-credential"], ["GET", "notification-preview"]]) {
    const response = await worker.fetch(new Request(
      `https://relay.test/v1/relay/gateways/gw-test/devices/11111111-1111-4111-8111-111111111111/${endpoint}`,
      { method },
    ), env);
    expect(response.status).toBe(503);
    expect(response.headers.get("x-hermes-preview-reason")).toBe("keys_unavailable");
    expect(await response.json()).toEqual({ error: "preview_unavailable" });
  }
});

it.each(["", "{}", "null", "[]", "{", '{"active":"k1","keys":{}}',
  '{"active":"k1","keys":{"k1":"bad"}}',
  JSON.stringify({ active: "k1", keys: { k1: btoa("x".repeat(31)) } }),
  JSON.stringify({ active: "k1", keys: { k1: btoa("x".repeat(32)) }, extra: true }),
])("fails closed for malformed keys: %s", async (raw) => {
  const worker = createRelayWorker();
  for (const [method, endpoint] of [["POST", "preview-credential"], ["GET", "notification-preview"]]) {
    const response = await worker.fetch(new Request(
      `https://relay.test/v1/relay/gateways/gw-test/devices/11111111-1111-4111-8111-111111111111/${endpoint}`,
      { method },
    ), { ...env, RELAY_PREVIEW_KEYS: raw });
    expect(response.status).toBe(503);
    expect(response.headers.get("x-hermes-preview-reason")).toBe("keys_unavailable");
    expect(await response.json()).toEqual({ error: "preview_unavailable" });
    expect(response.headers.get("cache-control")).toBe("no-store");
  }
});
