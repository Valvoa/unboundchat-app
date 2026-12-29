// SPDX-License-Identifier: MIT
import { env, runInDurableObject } from "cloudflare:test";
import { expect, it } from "vitest";
import { abuseBucketName } from "../src/crypto";
import { createRelayWorker } from "../src/index";
import { PRE_AUTH_RATE_LIMIT, PRE_AUTH_RATE_WINDOW_MS } from "../src/limits";
import { conversationFixture, conversationQuery } from "./conversation-fixture";
import { fixtureClientIp } from "./stock-fixture";

it("charges v3 topology and pages to the same real IP window without double charging a page", async () => {
  const setup = await conversationFixture();
  // Keep the real alarm in the future while the DO uses a fixed test window.
  const now = Date.now() + 2 * PRE_AUTH_RATE_WINDOW_MS;
  const ip = fixtureClientIp(setup.gateway.accountId);
  const name = await abuseBucketName(env.RELAY_ABUSE_KEY, "app_auth", ip);
  const bucket = env.ABUSE_GUARD.getByName(name);
  const windowStart = Math.floor(now / PRE_AUTH_RATE_WINDOW_MS) * PRE_AUTH_RATE_WINDOW_MS;
  await runInDurableObject(bucket, async (_instance, state) => {
    await state.storage.put("window", { windowStart, expiresAt: windowStart + PRE_AUTH_RATE_WINDOW_MS,
      requestCount: PRE_AUTH_RATE_LIMIT - 1 });
  });
  const environment = { ...env };
  // Freeze the actual abuse DO's clock, including a run across a minute edge.
  Object.defineProperty(environment, "ABUSE_GUARD", { value: {
    getByName: (id: string) => ({ consume: (input: { limit: number; windowMs: number }) =>
      env.ABUSE_GUARD.getByName(id).consume({ ...input, now }) }),
  } });
  let verifications = 0;
  const worker = createRelayWorker(async () => {
    verifications++;
    return { ok: true, account: { accountId: setup.gateway.accountId } };
  });
  const query = conversationQuery(setup.profile);
  query.set("after", "0");
  const request = (path: string) => worker.fetch(new Request(
    `https://relay.test/v1/relay/gateways/${setup.gateway.gatewayId}/${path}?${query}`,
    { headers: { "cf-connecting-ip": ip, authorization: "Bearer synthetic-stock-reader" } },
  ), environment);
  // A single read succeeds in the final slot. The old fixture added a topology
  // read first; that consumed this slot and made the page fail with HTTP 429.
  expect((await request("events")).status).toBe(200);
  const denied = await request("conversations");
  expect(denied.status).toBe(429);
  expect(await denied.json()).toEqual({ error: "rate_limited" });
  expect(Number(denied.headers.get("retry-after"))).toBeGreaterThan(0);
  expect(verifications).toBe(1);
  await runInDurableObject(bucket, async (_instance, state) => {
    expect(await state.storage.get("window")).toMatchObject({ requestCount: PRE_AUTH_RATE_LIMIT });
  });
});
