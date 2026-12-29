// SPDX-License-Identifier: MIT
import { env, SELF, runInDurableObject } from "cloudflare:test";
import { expect, test, vi } from "vitest";
import { Mailbox, IDLE_BINDING_REAP_MS } from "../src/mailbox/mailbox";
import { MemoryMailboxStorage, SqlMailboxStorage } from "../src/mailbox/storage";
import { DeviceKeyAuthProvider } from "../src/mailbox/auth";
import { BootAllocationGrants } from "../src/mailbox/boot-grants";
import { DAY, randomHex, type AuthFrame } from "../src/mailbox/wire";
import { fixture, signature } from "./mailbox-fixture";

async function setup() {
  const f = await fixture(), store = new MemoryMailboxStorage();
  let now = Date.now();
  const box = new Mailbox(store, () => now), provider = new DeviceKeyAuthProvider(store, () => now);
  box.provision({ binding: f.binding, connector: f.connector.device, expires: now + 600000 });
  async function login(who = f.connector) {
    const challenge = await provider.challenge("https://relay.test", f.binding, who.device.id);
    const frame: AuthFrame = { type: "auth", provider: "device-key", challenge, token: null, signature: await signature(who.signing, "transport-auth", challenge) };
    return box.authenticate(frame, randomHex(16), "https://relay.test", provider);
  }
  await box.register((await login()).id, f.list);
  return { ...f, store, box, login, now: () => now, advance: (ms: number) => { now += ms; } };
}

test("phone authentication resets idle clock, connector authentication does not; writes coalesce", async () => {
  const f = await setup(), initial = f.now();
  expect(f.store.get("last_phone_activity")).toBe(initial);
  f.advance(89 * DAY); await f.login();
  expect(f.store.get("last_phone_activity")).toBe(initial);
  expect(f.box.idleDue()).toBe(false);
  await f.login(f.a);
  expect(f.store.get("last_phone_activity")).toBe(f.now() + 3600000);
  f.advance(1000); await f.login(f.b);
  expect(f.store.get("last_phone_activity")).toBe(f.now() - 1000 + 3600000);
  f.advance(89 * DAY); expect(f.box.idleDue()).toBe(false);
  f.advance(DAY + 1); expect(f.box.idleDue()).toBe(false);
  f.advance(3600000); expect(f.box.idleDue()).toBe(true);
});

test("missing activity starts on first sight and never expires immediately", async () => {
  const f = await setup(); f.store.delete("last_phone_activity"); f.advance(100 * DAY);
  expect(f.box.idleDue()).toBe(false);
  expect(f.store.get("last_phone_activity")).toBe(f.now());
  f.advance(IDLE_BINDING_REAP_MS + 1); expect(f.box.idleDue()).toBe(true);
});

test("idle check uses owner deletion, retires slot, clears witness and preserves pins idempotently", async () => {
  const f = await setup(), stub = env.GATEWAY_RELAY.getByName(f.binding), account = crypto.randomUUID();
  const issuer = env.ABUSE_GUARD.getByName(`boot-account:${account}`);
  const scope = { account, binding: f.binding, setup_hash: randomHex(32), expires: Date.now() + 600000 };
  const grant = await issuer.mintBootGrant(scope); if (!grant.ok) throw Error("fixture_grant");
  await issuer.consumeBootGrant(scope, grant.grant);
  await stub.initializeMailbox({ binding: f.binding, connector: f.connector.device, expires: Date.now() + 600000 });
  await runInDurableObject(stub, (_instance, state) => {
    const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
    store.put("registry", f.store.get("registry")); store.put("last_phone_activity", Date.now() - IDLE_BINDING_REAP_MS - 1);
    store.put("witness:v1:head", { through: 1 }); store.put(`target:${f.a.device.id}`, { provider: "fcm", fid: "synthetic" });
    state.storage.kv.put("boot-allocation:v1", { account, binding: f.binding });
  });
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  try {
    await runInDurableObject(stub, async instance => {
      const deletion = vi.spyOn(instance, "deleteMailbox").mockRejectedValueOnce(Error("PRIVATE-DELETE-DETAIL"));
      try { await expect(instance.reapIdleMailbox()).rejects.toThrow("PRIVATE-DELETE-DETAIL"); }
      finally { deletion.mockRestore(); }
    });
    expect(await stub.reapIdleMailbox()).toBe(true);
    expect(await stub.reapIdleMailbox()).toBe(false);
    await runInDurableObject(stub, (instance, state) => {
      expect(instance.getBindingMode()).toBe("e2e_v1");
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      expect(store.get("deleted")).toBe(true); expect(store.scan("witness:", 10)).toEqual([]); expect(store.scan("target:", 10)).toEqual([]);
      expect(state.storage.kv.get("boot-allocation:v1")).toMatchObject({ retired: true });
    });
    expect(await issuer.retireBootAllocation(scope)).toEqual({ ok: true, outcome: "already_retired" });
    expect(JSON.stringify(log.mock.calls)).toContain("mailbox_idle_reaped");
    expect(JSON.stringify(log.mock.calls)).toContain("mailbox_idle_reap_failed");
    expect(JSON.stringify(log.mock.calls)).not.toContain("PRIVATE-DELETE-DETAIL");
    expect(JSON.stringify(log.mock.calls)).not.toContain(f.binding);
    const response = await SELF.fetch(`https://relay.test/e2e/v1?binding=${f.binding}&endpoint=${f.a.device.id}`, { headers: { upgrade: "websocket" } });
    expect(response.status).toBe(410);
    expect(await response.json()).toEqual({ error: "mailbox_deleted" });
    const probe = await SELF.fetch(`https://relay.test/e2e/v1?binding=${f.binding}&endpoint=${f.connector.device.id}`);
    expect(probe.status).toBe(410);
    expect(await probe.json()).toEqual({ error: "mailbox_deleted" });
  } finally { log.mockRestore(); }
});

test.each(["missing", "89-days"])("alarm keeps %s activity and arms its next check", async age => {
  const f = await setup(), stub = env.GATEWAY_RELAY.getByName(f.binding);
  await stub.initializeMailbox({ binding: f.binding, connector: f.connector.device, expires: Date.now() + 600000 });
  await runInDurableObject(stub, async (instance, state) => {
    const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
    store.put("registry", f.store.get("registry"));
    if (age === "89-days") store.put("last_phone_activity", Date.now() - 89 * DAY);
    await instance.alarm();
    expect(store.get("deleted")).toBeUndefined();
    expect(store.get<number>("last_phone_activity")).toBeGreaterThan(0);
    expect(await state.storage.getAlarm()).not.toBeNull();
  });
});

test.each([false, true])("principal RPC admits a ninth only after actual idle deletion (guest=%s)", async guest => {
  const account = crypto.randomUUID(), principal = { kind: "device" as const, key: randomHex(32) };
  const owner = guest ? { principal } : { account }, issuer = env.ABUSE_GUARD.getByName(guest ? `boot-device:${principal.key}` : `boot-account:${account}`);
  const f = await setup(), first = env.GATEWAY_RELAY.getByName(f.binding);
  for (let i = 0; i < 8; i++) {
    const scope = { ...owner, binding: i === 0 ? f.binding : `gw-${randomHex(10)}`, setup_hash: randomHex(32), expires: Date.now() + 600000 };
    const grant = await issuer.mintBootGrant(scope); if (!grant.ok) throw Error("fixture_grant");
    expect((await issuer.consumeBootGrant(scope, grant.grant)).ok).toBe(true);
  }
  const ninth = { ...owner, binding: `gw-${randomHex(10)}`, setup_hash: randomHex(32), expires: Date.now() + 600000 };
  expect(await issuer.mintBootGrant(ninth)).toMatchObject({ ok: false, code: guest ? "guest_quota_device" : "quota_exceeded" });
  await first.initializeMailbox({ binding: f.binding, connector: f.connector.device, expires: Date.now() + 600000 });
  await runInDurableObject(first, (_instance, state) => {
    const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
    store.put("registry", f.store.get("registry")); store.put("last_phone_activity", Date.now() - IDLE_BINDING_REAP_MS - 1);
    state.storage.kv.put("boot-allocation:v1", { ...owner, binding: f.binding });
  });
  if (guest) {
    expect(await issuer.prepareGuestPermit(ninth, randomHex(32), [{ name: `guest-network:${randomHex(32)}`, prefix: false }])).toMatchObject({ ok: true });
  }
  expect(await issuer.mintBootGrant(ninth)).toMatchObject({ ok: true });
  await runInDurableObject(first, (_instance, state) => {
    expect(state.storage.kv.get("boot-allocation:v1")).toMatchObject({ retired: true });
  });
});

test.each([false, true])("allocation pressure retries once only after an idle reap (idle=%s)", async idle => {
  let now = Date.now(); const store = new MemoryMailboxStorage(), grants = new BootAllocationGrants(store, () => now), account = crypto.randomUUID();
  const scope = () => ({ account, binding: `gw-${randomHex(10)}`, setup_hash: randomHex(32), expires: now + 600000 });
  for (let i = 0; i < 8; i++) { const s = scope(); await grants.consume(s, grants.mint(s).grant); }
  now += IDLE_BINDING_REAP_MS + 1;
  const oldest = grants.liveAllocations()[0]!.binding;
  const check = vi.fn(async (owner: { binding: string }) => idle && owner.binding === oldest && grants.retire({ account, binding: owner.binding }) === "retired");
  const next = scope(), issued = grants.withIdleReap(next, () => grants.mint(next), check);
  if (idle) await expect(issued).resolves.toHaveProperty("grant"); else await expect(issued).rejects.toThrow("quota_exceeded");
  expect(check).toHaveBeenCalledTimes(8);
});

test("unavailable idle checks preserve quota and emit only a fixed failure code", async () => {
  const store = new MemoryMailboxStorage(), grants = new BootAllocationGrants(store), account = crypto.randomUUID();
  const scope = () => ({ account, binding: `gw-${randomHex(10)}`, setup_hash: randomHex(32), expires: Date.now() + 600000 });
  for (let i = 0; i < 8; i++) { const s = scope(); await grants.consume(s, grants.mint(s).grant); }
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  try {
    const next = scope();
    await expect(grants.withIdleReap(next, () => grants.mint(next), async () => { throw Error("PRIVATE-RPC-DETAIL"); })).rejects.toThrow("quota_exceeded");
    expect(grants.liveAllocations()).toHaveLength(8);
    expect(JSON.stringify(log.mock.calls)).toContain("mailbox_idle_check_failed");
    expect(JSON.stringify(log.mock.calls)).not.toContain("PRIVATE-RPC-DETAIL");
  } finally { log.mockRestore(); }
});
