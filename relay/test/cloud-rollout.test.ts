// SPDX-License-Identifier: MIT
import { env, runInDurableObject } from "cloudflare:test";
import { afterEach, expect, it, vi } from "vitest";
import { cloudPlanEnforcement, CloudBindingPlan, CLOUD_PLAN_KEY, CLOUD_PAID_BYTES } from "../src/grants/cloud-plan";
import { CloudBudget } from "../src/grants/cloud-budget";
import { CONTENT_RETENTION_MS, MAX_DEVICES_PER_GATEWAY, MAX_GATEWAYS_PER_ACCOUNT } from "../src/limits";
import { Mailbox } from "../src/mailbox/mailbox";
import { MemoryMailboxStorage } from "../src/mailbox/storage";
import { DeviceKeyAuthProvider } from "../src/mailbox/auth";
import { DAY, randomHex } from "../src/mailbox/wire";
import { fixture, identity, signature, type Identity } from "./mailbox-fixture";
import { enrollGateway, withControlledGatewayAlarms } from "./helpers";
import { setCloudMode } from "./cloud-mode-fixture";
import { fixtureRpcOutcome } from "./stock-fixture";
import { paidCloudGrant } from "./cloud-grant-fixture";
import { paidFixtureFetch } from "./paid-cloud-fixture";
import { captureRelayClockOwner, pinRelayClock } from "./relay-clock";

const survivalMode = "off";
afterEach(() => vi.restoreAllMocks());

async function mailbox(mode: "off" | "shadow" | "on" = "off", devices = 2) {
  const f = await fixture(), store = new MemoryMailboxStorage();
  let now = Date.now();
  if (devices !== 2) {
    const extra = await Promise.all(Array.from({ length: devices - 2 }, () => identity()));
    f.list.body.devices.push(...extra.map(d => d.device));
    f.list.body.devices.sort((a, b) => a.id.localeCompare(b.id));
    f.list.signature = await signature(f.owner.signing, "device-list", { body: f.list.body, signer: "owner" });
  }
  const plan = new CloudBindingPlan(store, () => now, mode), box = new Mailbox(store, () => now, plan);
  box.provision({ binding: f.binding, connector: f.connector.device, expires: now + 600000 });
  const auth = new DeviceKeyAuthProvider(store, () => now);
  async function login(who: Identity = f.connector) {
    const challenge = await auth.challenge("https://relay.test", f.binding, who.device.id);
    return box.authenticate({ type: "auth", provider: "device-key", challenge, token: null, signature: await signature(who.signing, "transport-auth", challenge) }, randomHex(16), "https://relay.test", auth);
  }
  await box.register((await login()).id, f.list);
  return { ...f, store, box, plan, login, now: () => now, at: (value: number) => { now = value; } };
}

it("missing and unknown settings mean off; unknown is logged once without its value", () => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  expect(cloudPlanEnforcement({})).toBe("off");
  const plan = new CloudBindingPlan(new MemoryMailboxStorage());
  expect(plan.historyExpiry(0)).toBe(CONTENT_RETENTION_MS);
  for (let i = 0; i < 3; i++) expect(cloudPlanEnforcement({ CLOUD_PLAN_ENFORCEMENT: "private-setting-canary" })).toBe("off");
  const events = logs.mock.calls.map(([line]) => JSON.parse(String(line)));
  expect(events.filter(e => e.errorCode === "cloud_plan_enforcement_unknown")).toHaveLength(1);
  expect(JSON.stringify(events)).not.toContain("private-setting-canary");
  expect(cloudPlanEnforcement({ CLOUD_PLAN_ENFORCEMENT: "shadow" })).toBe("shadow");
  expect(cloudPlanEnforcement({ CLOUD_PLAN_ENFORCEMENT: "on" })).toBe("on");
  expect(logs.mock.calls.map(([line]) => JSON.parse(String(line)))).toContainEqual({ code: "cloud.enforcement.observed", mode: "shadow" });
});

it("off: Simple old row survives day 8 through day 28", async (ctx) => {
  const owner = captureRelayClockOwner(ctx);
  const gateway = await enrollGateway();
  await setCloudMode(gateway.stub, survivalMode);
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Retention" });
  await gateway.stub.submitUserMessage({ ...gateway.access, channelId: channel.channelId, clientMessageId: "old", text: "retained fixture" });
  // Seed an actual predecessor expiry and preserve the ciphertext's AAD expiry.
  const created = await runInDurableObject(gateway.stub, (_instance, state) => {
    const row = state.storage.sql.exec<{ created_at: number; expires_at: number }>("SELECT created_at,expires_at FROM app_events").one();
    state.storage.sql.exec("UPDATE app_events SET aad_expires_at=expires_at,expires_at=?", row.created_at + CONTENT_RETENTION_MS);
    return row.created_at;
  });
  const clock = await pinRelayClock(owner, created, [gateway.stub]);
  try {
    await withControlledGatewayAlarms(gateway, async alarm => {
      for (const age of [8 * DAY, 14 * DAY, 28 * DAY - 1]) {
        await clock.set(created + age);
        await runInDurableObject(gateway.stub, async () => alarm());
        expect((await gateway.stub.readEvents({ ...gateway.access, afterCursor: 0 })).events).toMatchObject([{ content: "retained fixture" }]);
      }
      await clock.set(created + 28 * DAY);
      await runInDurableObject(gateway.stub, async () => alarm());
      expect((await gateway.stub.readEvents({ ...gateway.access, afterCursor: 0 })).events).toEqual([]);
    });
  } finally { await clock.restore(); }
});

it("off: Encrypted old row survives day 8 through day 28", async () => {
  const f = await mailbox(survivalMode), created = f.now(), e = await f.envelope();
  await f.box.publish((await f.login()).id, e);
  const key = `envelope:${e.header.sender}:${e.header.id}`, row = f.store.get<Record<string, unknown>>(key)!;
  f.store.put(key, { ...row, created, expires: created + CONTENT_RETENTION_MS }, created + CONTENT_RETENTION_MS);
  for (const age of [8 * DAY, 14 * DAY, 28 * DAY - 1]) {
    f.at(created + age); f.box.sweep();
    expect(f.box.fetch((await f.login(f.a)).id, 1, e.header.sender, 0, 100).envelopes).toEqual([e]);
  }
  f.at(created + 28 * DAY); f.box.sweep();
  expect(f.box.fetch((await f.login(f.a)).id, 1, e.header.sender, 0, 100).envelopes).toEqual([]);
});

it("off: old Simple device and binding limits keep their old errors", async () => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const gateway = await enrollGateway();
  for (let i = 0; i < MAX_DEVICES_PER_GATEWAY; i++) await gateway.stub.registerDevice({ ...gateway.access, deviceId: crypto.randomUUID() });
  expect(await fixtureRpcOutcome(gateway.stub.registerDevice({ ...gateway.access, deviceId: crypto.randomUUID() }))).toMatchObject({ error: { message: "device_quota_exceeded" } });
  for (let i = 1; i < MAX_GATEWAYS_PER_ACCOUNT; i++) await enrollGateway(gateway.accountId);
  const account = env.RELAY_ACCOUNT.getByName(gateway.accountId);
  const observedLifecycle = await account.getIssuanceLifecycle(gateway.accountId);
  const result = await account.reserveEnrollment({ accountId: gateway.accountId, tokenDoId: randomHex(32), tokenGeneration: crypto.randomUUID(), expiresInSeconds: 300, observedLifecycle });
  expect(result).toMatchObject({ ok: false, code: "gateway_quota_exceeded" });
  expect(JSON.stringify(result)).not.toContain("cloud_");
  const events = logs.mock.calls.map(([line]) => JSON.parse(String(line)));
  expect(events).toContainEqual({ code: "relay.quota.blocked", errorCode: "device_quota_exceeded", errorType: "Error", count: MAX_DEVICES_PER_GATEWAY });
  expect(events).toContainEqual({ code: "relay.quota.blocked", errorCode: "gateway_quota_exceeded", errorType: "Error", count: MAX_GATEWAYS_PER_ACCOUNT });
});

it("off: Encrypted keeps ten devices, the old byte error and one-day blob reservations", async () => {
  const f = await mailbox("off", 10), session = await f.login();
  const file = randomHex(16), targets = f.list.body.devices.map(d => d.id), start = f.now();
  f.box.reserve(session.id, file, 1, targets);
  expect(f.store.get<{ expires: number }>(`reservation:${file}`)?.expires).toBeGreaterThanOrEqual(start + DAY);
  expect(f.store.get<{ expires: number }>(`reservation:${file}`)?.expires).toBeLessThan(start + DAY + 1000);
  const usage = f.store.get<Record<string, number>>("usage")!;
  f.store.put("usage", { ...usage, bytes: 268435456 });
  expect(() => f.box.reserve(session.id, randomHex(16), 1, targets)).toThrow("quota_exceeded");
  await expect(f.box.publish(session.id, await f.envelope())).rejects.toThrow("quota_exceeded");
});

it("off: Cloud storage cannot refuse or change existing master caps, even with a paid grant", async () => {
  const gateway = await enrollGateway(), grant = paidCloudGrant();
  const before = await runInDurableObject(gateway.stub, (_instance, state) => state.storage.sql.exec("SELECT name,sql FROM sqlite_master WHERE type='trigger' ORDER BY name").toArray());
  await gateway.stub.applyCloudGrant(gateway.access, grant);
  await runInDurableObject(gateway.stub, (_instance, state) => {
    expect(state.storage.kv.get<{ grant: unknown }>(CLOUD_PLAN_KEY)?.grant).toEqual(grant);
    expect(state.storage.sql.exec("SELECT name,sql FROM sqlite_master WHERE type='trigger' ORDER BY name").toArray()).toEqual(before);
    expect(state.storage.kv.get("cloud:sql-capacity:v1")).toBeUndefined();
  });
  const budget = new CloudBudget(new MemoryMailboxStorage(), { ...env, CLOUD_PLAN_ENFORCEMENT: "off" }, "off-binding", "off-member", () => CLOUD_PAID_BYTES + 1);
  await budget.run(1, async () => budget.assertGrowth(0));
  await budget.devices(Array.from({ length: 20 }, (_, i) => `device-${i}`));
  expect(budget.snapshot()).toBeUndefined();
});

it("shadow logs the on decision but keeps devices and 28-day retention", async () => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const gateway = await enrollGateway(); await setCloudMode(gateway.stub, "shadow");
  await setCloudMode(env.RELAY_ACCOUNT.getByName(gateway.accountId), "shadow");
  await enrollGateway(gateway.accountId);
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Shadow" });
  await gateway.stub.submitUserMessage({ ...gateway.access, channelId: channel.channelId, clientMessageId: "shadow", text: "retained shadow fixture" });
  const original = await runInDurableObject(gateway.stub, (_instance, state) => state.storage.sql.exec("SELECT expires_at FROM app_events").one().expires_at);
  for (let i = 0; i < 8; i++) await gateway.stub.getStatus(gateway.access);
  await runInDurableObject(gateway.stub, (_instance, state) => {
    expect(state.storage.sql.exec("SELECT expires_at FROM app_events").one().expires_at).toBe(original);
    expect(state.storage.kv.get("cloud:history:v1")).toBeUndefined();
    expect(state.storage.kv.get("cloud:budget:v1")).toBeUndefined();
  });
  for (let i = 0; i < 3; i++) await gateway.stub.registerDevice({ ...gateway.access, deviceId: crypto.randomUUID() });
  const f = await mailbox("shadow", 3), created = f.now(), e = await f.envelope();
  expect((await f.box.publish((await f.login()).id, e)).expires).toBeGreaterThanOrEqual(created + 28 * DAY);
  f.at(created + 8 * DAY); f.box.sweep();
  expect(f.box.fetch((await f.login(f.a)).id, 1, e.header.sender, 0, 100).envelopes).toEqual([e]);
  const events = logs.mock.calls.map(([line]) => JSON.parse(String(line))).filter(e => e.code === "cloud.quota.shadow_blocked");
  expect(events.length).toBeGreaterThan(0);
  for (const event of events) expect(Object.keys(event).sort()).toEqual(["code", "count", "errorCode"]);
  expect(JSON.stringify(events)).not.toContain(gateway.gatewayId);
});

it("shadow keeps requests working when its quota ledger is unavailable and logs it", async () => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const owner = env.ABUSE_GUARD.getByName(`cloud-pool:member:${crypto.randomUUID()}`);
  const broken = vi.spyOn(owner, "cloudAllocate").mockRejectedValue(new Error("private-ledger-canary"));
  vi.spyOn(env.ABUSE_GUARD, "getByName").mockReturnValue(owner);
  const budget = new CloudBudget(new MemoryMailboxStorage(), { ...env, CLOUD_PLAN_ENFORCEMENT: "shadow" }, "binding", "member", () => 0);
  await expect(budget.run(10, async () => "written")).resolves.toBe("written");
  expect(JSON.stringify(logs.mock.calls)).toContain("cloud.quota.degraded");
  expect(JSON.stringify(logs.mock.calls)).not.toContain("private-ledger-canary");
  logs.mockClear();
  vi.spyOn(owner, "cloudDevices").mockRejectedValue(new Error("private-ledger-canary"));
  await expect(budget.devices(["device"])).resolves.toBeUndefined();
  expect(JSON.stringify(logs.mock.calls)).toContain("cloud.quota.degraded");
  logs.mockClear();
  vi.spyOn(owner, "cloudRemove").mockRejectedValue(new Error("private-ledger-canary"));
  await expect(budget.release({ binding: "binding", pool: "member:member", member: "member", bytes: 0 })).resolves.toBeUndefined();
  expect(JSON.stringify(logs.mock.calls)).toContain("cloud.quota.failed");
  expect(JSON.stringify(logs.mock.calls)).not.toContain("private-ledger-canary");
  broken.mockRestore();
});

it("off still verifies and records signed HTTP grants without changing retention", async () => {
  const gateway = await enrollGateway();
  const response = await paidFixtureFetch(gateway.accountId, `/v1/relay/gateways/${gateway.gatewayId}/devices`, {
    method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ deviceId: crypto.randomUUID() }),
  });
  expect(response.status).toBe(201);
  await runInDurableObject(gateway.stub, (_instance, state) => {
    const grant = state.storage.kv.get<{ grant: { limits: { paid_writes: boolean } } }>(CLOUD_PLAN_KEY)?.grant;
    expect(grant?.limits.paid_writes).toBe(true);
    expect(state.storage.kv.get("cloud:sql-capacity:v1")).toBeUndefined();
  });
  await gateway.stub.applyCloudGrant(gateway.access, null);
  await runInDurableObject(gateway.stub, (_instance, state) => {
    expect(new CloudBindingPlan(state.storage.kv).limits().paid).toBe(true);
    expect(new CloudBindingPlan(state.storage.kv).historyExpiry(0)).toBe(CONTENT_RETENTION_MS);
  });
});

it("off: concurrent activations cannot spend the last old binding slot twice and log the refusal", async () => {
  const accountId = crypto.randomUUID(), account = env.RELAY_ACCOUNT.getByName(accountId);
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  async function reserve() {
    const result = await account.reserveEnrollment({ accountId, tokenDoId: randomHex(32), tokenGeneration: crypto.randomUUID(), expiresInSeconds: 300, observedLifecycle: await account.getIssuanceLifecycle(accountId) });
    if (!result.ok) throw new Error(`fixture_reservation_${result.code}`);
    return { ...result, activationId: crypto.randomUUID(), gatewayId: `gw-${crypto.randomUUID()}`, gatewayGeneration: crypto.randomUUID() };
  }
  for (let i = 0; i < MAX_GATEWAYS_PER_ACCOUNT - 1; i++) {
    const fence = await reserve();
    expect(await account.beginActivation(fence)).toBe(true);
    expect(await account.commitActivation(fence)).toBe(true);
  }
  // Isolate binding admission from the separate hourly token-issue budget.
  await runInDurableObject(account, (_instance, state) => { state.storage.sql.exec("UPDATE rate_windows SET request_count=0"); });
  const first = await reserve(), second = await reserve();
  expect(await account.beginActivation(first)).toBe(true);
  expect(await fixtureRpcOutcome(account.beginActivation(second))).toMatchObject({ error: { message: "gateway_quota_exceeded" } });
  expect(logs.mock.calls.map(([line]) => JSON.parse(String(line)))).toContainEqual({ code: "relay.quota.blocked", errorCode: "gateway_quota_exceeded", errorType: "Error", count: MAX_GATEWAYS_PER_ACCOUNT });
  await runInDurableObject(account, (_instance, state) => expect(state.storage.sql.exec("SELECT state FROM reservations WHERE reservation_id=?", second.reservationId).one().state).toBe("PENDING"));
});
