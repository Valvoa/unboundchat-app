// SPDX-License-Identifier: MIT
import { enrollPaidGateway, paidFixtureFetch } from "./paid-cloud-fixture";
import { env, runInDurableObject, SELF } from "cloudflare:test";
import { expect, it } from "vitest";
import { createRelayWorker } from "../src/index";
import { APP_WRITE_RATE_LIMIT } from "../src/limits";
import { deriveAbuseBucketNames, selectAbuseBucketKeys } from "../src/crypto";
import { enrollGateway } from "./helpers";
import { captureRelayClockOwner, pinRelayClock } from "./relay-clock";

it("starts deletion despite a full write bucket and bounds recovery retries", async (ctx) => {
  const owner = captureRelayClockOwner(ctx);
  const gateway = await enrollPaidGateway();
  expect((await paidFixtureFetch(gateway.accountId, "/v1/relay/enrollment-tokens", {
    method: "POST", headers: {
      authorization: `Bearer test-account:${gateway.accountId}`,
      "content-type": "application/json",
    }, body: "{}",
  })).status).toBe(201);
  const account = env.RELAY_ACCOUNT.getByName(gateway.accountId);
  await runInDurableObject(account, (instance) => {
    for (let n = 0; n < APP_WRITE_RATE_LIMIT; n++) {
      expect(instance.consumeAppRate({ accountId: gateway.accountId, kind: "write" }).allowed).toBe(true);
    }
  });
  const names = await deriveAbuseBucketNames(selectAbuseBucketKeys(env),
    "account_delete_recovery", gateway.accountId);
  const stubs = names.map((name) => env.ABUSE_GUARD.getByName(name));
  const minute = Math.ceil(Date.now() / 60_000) * 60_000;
  const clock = await pinRelayClock(owner, minute + 1_000, stubs);
  const failing = createRelayWorker(async () => ({
    ok: true, account: { accountId: gateway.accountId },
  }), { deletionFailureAfter: () => "invalidate_token" });
  const recovering = createRelayWorker(async () => ({
    ok: true, account: { accountId: gateway.accountId },
  }));
  const request = () => new Request("https://relay.test/v1/relay/account", {
    method: "DELETE", headers: {
      "if-match": `"${gateway.access.accountGeneration}"`,
      "cf-connecting-ip": "192.0.2.75",
    },
  });
  try {
    expect((await failing.fetch(request(), env)).status).toBe(503);
    expect((await failing.fetch(request(), env)).status).toBe(503);
    expect((await failing.fetch(request(), env)).status).toBe(429);
    await clock.set(minute + 60_001);
    expect((await recovering.fetch(request(), env)).status).toBe(204);
    expect((await recovering.fetch(request(), env)).status).toBe(204);
  } finally {
    await clock.restore();
  }
});
