// SPDX-License-Identifier: MIT
import { env, evictDurableObject, runInDurableObject } from "cloudflare:test";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { DeviceKeyAuthProvider } from "../src/mailbox/auth";
import { Mailbox } from "../src/mailbox/mailbox";
import { MemoryMailboxStorage, SqlMailboxStorage, type MailboxStorage } from "../src/mailbox/storage";
import { C, canonical, digest, randomHex, RETENTION, type SignedList } from "../src/mailbox/wire";
import { fixture, identity, signature, transportSocket } from "./mailbox-fixture";
import { MailboxTransport } from "../src/mailbox/transport";
import { CloudBindingPlan } from "../src/grants/cloud-plan";
import type { CloudBudget } from "../src/grants/cloud-budget";
import manifest from "./retention-mailbox-manifest.json";

const zero = { bytes: 0, envelopes: 0, receipts: 0, reserved: 0, files: 0, fileReceipts: 0 };
const numberKey = (n: number) => String(n).padStart(16, "0");
const logs: Record<string, unknown>[] = [];
beforeEach(() => {
  logs.length = 0;
  vi.spyOn(console, "log").mockImplementation(line => logs.push(JSON.parse(String(line))));
});
afterEach(() => vi.restoreAllMocks());

async function setup(store: MailboxStorage = new MemoryMailboxStorage(), options: Parameters<typeof fixture>[0] = {}) {
  const f = await fixture(options), now = Date.now(), box = new Mailbox(store, () => now);
  const provider = new DeviceKeyAuthProvider(store, () => now);
  box.provision({ binding: f.binding, connector: f.connector.device, expires: now + 600000 });
  async function login(who = f.connector) {
    const challenge = await provider.challenge("https://relay.test", f.binding, who.device.id);
    return box.authenticate({ type: "auth", provider: "device-key", challenge, token: null,
      signature: await signature(who.signing, "transport-auth", challenge) }, randomHex(16), "https://relay.test", provider);
  }
  await box.register((await login()).id, f.list);
  async function nextList(devices = [f.b.device], previous = box.currentList()!) {
    const list = structuredClone(previous);
    list.body.epoch++; list.body.previous = await digest(C(previous));
    list.body.devices = structuredClone(devices).sort((a, b) => a.id.localeCompare(b.id));
    for (const d of [list.body.connector, ...list.body.devices]) { d.key_id = randomHex(16); d.enc_key = randomHex(32); }
    list.signature = await signature(f.owner.signing, "device-list", { body: list.body, signer: "owner" });
    return list;
  }
  return { ...f, box, store, login, nextList, now };
}

// Seed retained storage from a real publication, avoiding 4096 signature checks.
// Every envelope, delivery, receipt, stream and usage entry agrees with the ledger.
async function backlog(f: Awaited<ReturnType<typeof setup>>, count: number) {
  const session = await f.login(), envelope = await f.envelope();
  await f.box.publish(session.id, envelope);
  const key = `envelope:${envelope.header.sender}:${envelope.header.id}`;
  const record = f.store.get<{ envelope: typeof envelope; remaining: string[]; bytes: number; expires: number; created: number }>(key)!;
  const receipt = f.store.get<Record<string, unknown>>(`receipt:${envelope.header.sender}:${envelope.header.id}`)!;
  const deliveries = f.store.scan<{ envelope: string; seq: number; expires: number }>("delivery:", 32);
  f.store.transaction(() => {
    for (let seq = 2; seq <= count; seq++) {
      const id = seq.toString(16).padStart(32, "0"), nextKey = `envelope:${envelope.header.sender}:${id}`;
      f.store.put(nextKey, { ...record, envelope: { ...envelope, header: { ...envelope.header, id, seq } } }, record.expires);
      f.store.put(`receipt:${envelope.header.sender}:${id}`, { ...receipt, seq, stored: { ...receipt.stored as object, id } }, record.expires);
      for (const row of deliveries) f.store.put(row.key.slice(0, -16) + numberKey(seq), { ...row.value, seq, envelope: nextKey }, record.expires);
    }
    f.store.put(`stream:${numberKey(1)}:${envelope.header.sender}`, count);
    f.store.put("usage", { ...zero, bytes: record.bytes * count, envelopes: count, receipts: count });
  });
  return { envelope, record, session };
}

// Field state: earlier reserved connector replies that a device which never
// erases still pins, charged to the connector's drain counter as stored today.
function pinnedDrain(f: Awaited<ReturnType<typeof setup>>, base: Awaited<ReturnType<typeof backlog>>, from: number, count: number) {
  const { envelope, record } = base, sender = envelope.header.sender;
  const receipt = f.store.get<Record<string, unknown>>(`receipt:${sender}:${envelope.header.id}`)!;
  f.store.transaction(() => {
    for (let seq = from; seq < from + count; seq++) {
      const id = seq.toString(16).padStart(32, "0"), key = `envelope:${sender}:${id}`;
      f.store.put(key, { ...record, envelope: { ...envelope, header: { ...envelope.header, id, seq } }, drain: true }, record.expires);
      f.store.put(`receipt:${sender}:${id}`, { ...receipt, seq, stored: { ...receipt.stored as object, id }, drain: true }, record.expires);
      for (const device of record.remaining) f.store.put(`delivery:${device}:${numberKey(1)}:${sender}:${numberKey(seq)}`, { envelope: key, seq, expires: record.expires }, record.expires);
    }
    f.store.put(`stream:${numberKey(1)}:${sender}`, from + count - 1);
    f.store.put(`drain-usage:${sender}`, { envelopes: count, bytes: record.bytes * count, receipts: count });
  });
}

// Reproduce a list adopted by the old relay, without running the new cleanup.
async function legacyAdoption(f: Awaited<ReturnType<typeof setup>>, list: SignedList) {
  f.store.put("registry", { ...f.store.get<object>("registry"), list, hash: await digest(C(list)) });
  f.store.put(`list:${numberKey(list.body.epoch)}`, list);
  f.store.delete("membership-cleanup:v1");
}

function finish(box: Mailbox, now: number) {
  let steps = 0;
  do { box.sweep(); expect(++steps).toBeLessThan(100); } while (box.nextAlarm() === now + 1);
  return steps;
}

describe("mailbox removed-recipient cleanup", () => {
  it("releases the 4096-envelope cap after signed removal and admits a new publication", async () => {
    const stub = env.GATEWAY_RELAY.getByName(`gw-${randomHex(10)}`);
    await runInDurableObject(stub, async (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      const f = await setup(store), { session } = await backlog(f, 4096);
      f.box.erase((await f.login(f.b)).id, 1, f.connector.device.id, 4096);
      await expect(f.box.publish(session.id, await f.envelope(f.connector, 4097))).rejects.toThrow("quota_exceeded");
      expect(logs).toContainEqual(expect.objectContaining({ code: "cloud.mailbox_write.blocked", reason: "envelopes", count: 4096 }));
      const next = await f.nextList();
      await f.box.register(session.id, next);
      finish(f.box, f.now);
      expect(store.get("usage")).toEqual({ ...zero, receipts: 4096 });
      expect(store.scan("delivery:", 1)).toEqual([]);
      await expect(f.box.publish((await f.login()).id, await f.envelope(f.connector, 1, "answer", next))).resolves.toMatchObject({ type: "stored" });
      expect(store.get("usage")).toMatchObject({ envelopes: 1, receipts: 4097 });
    });
  }, 60000);

  it("T1: lets an admin revoke the device that pins a full pool (the 6.11 shape), then frees the pool", async () => {
    const stub = env.GATEWAY_RELAY.getByName(`gw-${randomHex(10)}`);
    await runInDurableObject(stub, async (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      const f = await setup(store, { admin: ["a"] }), base = await backlog(f, 4096), connector = base.session;
      const A = f.a.device.id, B = f.b.device.id, C0 = f.connector.device.id;
      pinnedDrain(f, base, 4097, 32);
      const phone = await f.login(f.a);
      f.box.erase(phone.id, 1, C0, 4128);
      // A is up to date; B never erases and pins the pool and the connector's reserve.
      expect(store.get("usage")).toMatchObject({ envelopes: 4096 });
      expect(store.scan(`delivery:${A}:`, 1)).toEqual([]);
      expect(store.scan(`delivery:${B}:`, 5000)).toHaveLength(4128);
      expect(store.get(`drain-usage:${C0}`)).toEqual({ envelopes: 32, bytes: 32 * base.record.bytes, receipts: 32 });
      const prepare = await f.envelope(f.a, 1, "silent");
      await expect(f.box.publish(phone.id, prepare)).resolves.toMatchObject({ type: "stored" });
      // A queued event goes ahead of the plan on the connector's ordered stream.
      const answer = await f.envelope(f.connector, 4129, "answer"), plan = await f.envelope(f.connector, 4130, "silent");
      await expect(f.box.publish(connector.id, answer)).resolves.toMatchObject({ type: "stored" });
      await expect(f.box.publish(connector.id, plan)).resolves.toMatchObject({ type: "stored" });
      expect(f.box.fetch(phone.id, 1, C0, 4128, 10).envelopes).toEqual([answer, plan]);
      f.box.erase(phone.id, 1, C0, 4130);
      const proposal = await f.envelope(f.a, 2, "silent"), commit = await f.envelope(f.a, 3, "silent"), replan = await f.envelope(f.connector, 4131, "silent");
      await expect(f.box.publish(phone.id, proposal)).resolves.toMatchObject({ type: "stored" });
      await expect(f.box.publish(phone.id, commit)).resolves.toMatchObject({ type: "stored" });
      await expect(f.box.publish(connector.id, replan)).resolves.toMatchObject({ type: "stored" });
      f.box.erase(phone.id, 1, C0, 4131);
      const sent = [prepare, proposal, commit].reduce((sum, e) => sum + C(e).length, 0);
      expect(store.get(`drain-usage:${A}`)).toEqual({ envelopes: 3, bytes: sent, receipts: 3 });
      f.box.erase(connector.id, 1, A, 3);
      expect(store.get(`drain-usage:${A}`)).toEqual({ envelopes: 0, bytes: 0, receipts: 3 });
      expect(store.get(`drain-usage:${C0}`)).toMatchObject({ envelopes: 35, receipts: 35 });
      const next = await f.nextList([f.a.device]);
      await f.box.register(connector.id, next);
      finish(f.box, f.now);
      const usage = store.get<typeof zero>("usage")!, pinned = store.get<{ envelopes: number; bytes: number; receipts: number }>(`drain-usage:${C0}`)!;
      expect(usage.envelopes).toBe(0);
      expect(usage.bytes).toBe(0);
      expect(pinned.envelopes).toBe(0);
      expect(pinned.bytes).toBe(0);
      expect(pinned.receipts).toBe(35);
      expect(store.get(`drain-usage:${A}`)).toEqual({ envelopes: 0, bytes: 0, receipts: 3 });
      expect(store.scan("delivery:", 1)).toEqual([]);
      // The new-epoch result needs no reserve once the reclaim has run.
      const result = await f.envelope(f.connector, 1, "answer", next);
      await expect(f.box.publish((await f.login()).id, result)).resolves.toMatchObject({ type: "stored" });
      expect(store.get("usage")).toMatchObject({ envelopes: 1, bytes: C(result).length });
      expect(store.get(`envelope:${C0}:${result.header.id}`)).not.toHaveProperty("drain");
      const drained = (route: string) => logs.filter(row => row.code === "cloud.mailbox_drain.ok" && row.route === route).length;
      expect([drained("admin_request"), drained("admin_reply")]).toEqual([3, 3]);
    });
  }, 60000);

  it("T1 through the transport: the account admits, the mailbox refuses, and the admin routes carry the revoke without the shared-pool fallback", async () => {
    const stub = env.GATEWAY_RELAY.getByName(`gw-${randomHex(10)}`);
    await runInDurableObject(stub, async (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      const f = await setup(store, { admin: ["a"] }), base = await backlog(f, 4096);
      const A = f.a.device.id, C0 = f.connector.device.id;
      pinnedDrain(f, base, 4097, 32);
      // An account budget that admits every write: grant admit → reserve → run.
      const budget = {
        reserve: vi.fn(async (_extra: number) => {}), run: vi.fn(async <T>(_extra: number, work: () => Promise<T>) => work()),
        assertGrowth: vi.fn(), devices: vi.fn(async () => {}), deviceMutation: vi.fn(async <T>(work: () => Promise<T>) => work()),
      };
      const transport = new MailboxTransport(store, {
        plan: new CloudBindingPlan(store, Date.now, "on"), budget: () => budget as unknown as CloudBudget,
        accept() {}, sockets: () => [], alarm: async () => {}, sendWake: async () => true,
      }, env);
      const commits = vi.spyOn(transport.box, "publishWithStatus"), fallback = vi.spyOn(transport.box, "drainEligible");
      const phone = transportSocket(transport, await f.login(f.a)), connector = transportSocket(transport, base.session);
      const stored = (e: { header: { id: string } }) => expect.objectContaining({ type: "stored", id: e.header.id });
      await phone.send({ type: "erase", epoch: 1, sender: C0, through: 4128 });
      expect(store.get("usage")).toMatchObject({ envelopes: 4096 });
      expect(store.get(`drain-usage:${C0}`)).toMatchObject({ envelopes: 32 });
      const prepare = await f.envelope(f.a, 1, "silent");
      const answer = await f.envelope(f.connector, 4129, "answer"), plan = await f.envelope(f.connector, 4130, "silent");
      await phone.publish(prepare);
      await connector.publish(answer);
      await connector.publish(plan);
      await phone.send({ type: "fetch", epoch: 1, sender: C0, after: 4128, limit: 10 });
      await phone.send({ type: "erase", epoch: 1, sender: C0, through: 4130 });
      const proposal = await f.envelope(f.a, 2, "silent"), commit = await f.envelope(f.a, 3, "silent"), replan = await f.envelope(f.connector, 4131, "silent");
      await phone.publish(proposal);
      await phone.publish(commit);
      await connector.publish(replan);
      await phone.send({ type: "erase", epoch: 1, sender: C0, through: 4131 });
      await connector.send({ type: "erase", epoch: 1, sender: A, through: 3 });
      expect(phone.sent.filter(r => r.type !== "erased")).toEqual([
        stored(prepare), { type: "batch", envelopes: [answer, plan], more: false }, stored(proposal), stored(commit),
      ]);
      expect(connector.sent).toEqual([stored(answer), stored(plan), stored(replan), { type: "erased" }]);
      const next = await f.nextList([f.a.device]);
      await connector.send({ type: "register", list: next });
      expect(f.box.currentList()!.body.epoch).toBe(2);
      finish(f.box, f.now);
      expect(store.get("usage")).toMatchObject({ envelopes: 0, bytes: 0 });
      expect(store.get(`drain-usage:${C0}`)).toMatchObject({ envelopes: 0, bytes: 0 });
      const result = await f.envelope(f.connector, 1, "answer", next), connector2 = transportSocket(transport, await f.login());
      await connector2.publish(result);
      expect(connector2.sent).toEqual([stored(result)]);
      // Every write was admitted by the budget and committed once, unforced:
      // the shared-pool fallback (`drainEligible`, then a forced retry) never ran.
      expect(fallback).not.toHaveBeenCalled();
      expect(commits.mock.calls.map(call => call[2] ?? false)).toEqual(Array(7).fill(false));
      expect([budget.reserve.mock.calls.length, budget.run.mock.calls.length]).toEqual([8, 8]);
      // prepare, answer, plan, proposal, commit, replan: all at the mailbox's own envelope cap.
      expect(logs.filter(row => row.code === "cloud.mailbox_drain.ok").map(row => `${row.route}:${row.reason}`)).toEqual(
        ["admin_request", "admin_reply", "admin_reply", "admin_request", "admin_request", "admin_reply"].map(route => `${route}:envelopes`));
      expect(logs.filter(row => row.code === "cloud.mailbox_write.blocked" || row.code === "cloud.mailbox.failed")).toEqual([]);
    });
  }, 60000);

  it("preserves current recipients, removed senders' incoming work, receipts and stream fences", async () => {
    const f = await setup(), connector = await f.login(), phone = await f.login(f.a);
    const e = await f.envelope(), upstream = await f.envelope(f.a, 1, "silent");
    await f.box.publish(connector.id, e);
    await f.box.publish(phone.id, upstream);
    const before = f.store.get<typeof zero>("usage")!;
    const currentDelivery = f.store.scan("delivery:" + f.b.device.id + ":", 10);
    const receipt = f.store.get(`receipt:${e.header.sender}:${e.header.id}`);
    const next = await f.nextList();
    await f.box.register(connector.id, next);
    finish(f.box, f.now);
    expect(f.store.scan("delivery:" + f.a.device.id + ":", 10)).toEqual([]);
    expect(f.store.scan("delivery:" + f.b.device.id + ":", 10)).toEqual(currentDelivery);
    expect(f.store.get("usage")).toEqual(before);
    expect(f.box.fetch((await f.login(f.b)).id, 1, f.connector.device.id, 0, 10).envelopes).toEqual([e]);
    const current = await f.login();
    expect(f.box.fetch(current.id, 1, f.a.device.id, 0, 10).envelopes).toEqual([upstream]);
    expect(() => f.box.fetch(phone.id, 1, f.connector.device.id, 0, 10)).toThrow("unauthenticated");
    expect(() => f.box.erase(phone.id, 1, f.connector.device.id, 1)).toThrow("unauthenticated");
    f.box.erase((await f.login(f.b)).id, 1, f.connector.device.id, 1);
    f.box.erase(current.id, 1, f.a.device.id, 1);
    finish(f.box, f.now);
    expect(f.store.get("usage")).toEqual({ ...zero, receipts: 2 });
    expect(f.store.get(`receipt:${e.header.sender}:${e.header.id}`)).toEqual(receipt);
    expect(f.store.get(`stream:${numberKey(1)}:${e.header.sender}`)).toBe(1);
    const reused = await f.envelope(f.connector, 1, "answer", next);
    reused.header.id = e.header.id;
    reused.signature = await signature(f.connector.signing, "envelope", { header: reused.header, wraps: reused.wraps, ciphertext: reused.ciphertext });
    await expect(f.box.publish(current.id, reused)).rejects.toThrow("idempotency_conflict");
    expect(logs).toContainEqual(expect.objectContaining({ code: "cloud.mailbox_membership_cleanup.ok", droppedDeliveries: 1, releasedEnvelopes: 0 }));
  });

  it("repairs legacy state in bounded SQL steps across actual DO eviction without gating writes", async () => {
    const stub = env.GATEWAY_RELAY.getByName(`gw-${randomHex(10)}`);
    let now = 0, remaining = 0;
    await runInDurableObject(stub, async (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      const f = await setup(store); now = f.now;
      const { session } = await backlog(f, 400);
      f.box.erase((await f.login(f.b)).id, 1, f.connector.device.id, 400);
      const next = await f.nextList();
      await legacyAdoption(f, next);
      expect(() => f.box.session(session.id)).toThrow("unauthenticated");
      expect(f.box.nextAlarm()).toBe(now + 1);
      const scan = vi.spyOn(store, "scan");
      expect(f.box.reclaimRemovedDeliveries()).toBe(manifest.membership_cleanup.delivery_rows_per_step);
      expect(scan.mock.calls.filter(([prefix]) => prefix === "delivery:").every(([, limit]) => limit <= 128)).toBe(true);
      expect(store.get("usage")).toMatchObject({ envelopes: 272, receipts: 400 });
      const after = store.get<{ after: string }>("membership-cleanup:v1")!.after;
      expect(after).not.toBe("");
      // A publication is admitted while the repair is incomplete, with no recount.
      await expect(f.box.publish((await f.login()).id, await f.envelope(f.connector, 1, "answer", next))).resolves.toMatchObject({ type: "stored" });
      expect(store.get("membership-cleanup:v1")).toMatchObject({ done: false });
      remaining = store.get<typeof zero>("usage")!.envelopes;
      expect(remaining).toBe(145);
    });
    await evictDurableObject(stub);
    await runInDurableObject(stub, (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      let steps = 0;
      do {
        const box = new Mailbox(store, () => now), before = store.get<typeof zero>("usage")!;
        expect(box.reclaimRemovedDeliveries()).toBeLessThanOrEqual(128);
        const after = store.get<typeof zero>("usage")!;
        expect(before.envelopes - after.envelopes).toBeLessThanOrEqual(128);
        expect(after.envelopes).toBeGreaterThanOrEqual(1);
        expect(++steps).toBeLessThan(5);
      } while (!store.get<{ done: boolean }>("membership-cleanup:v1")!.done);
      expect(remaining).toBeGreaterThan(1);
      expect(store.get("usage")).toMatchObject({ envelopes: 1, receipts: 401 });
      expect(store.scan("delivery:", 10)).toHaveLength(1);
      expect(new Mailbox(store, () => now).reclaimRemovedDeliveries()).toBe(0);
    });
    const progress = logs.filter(row => row.code === "cloud.mailbox_membership_cleanup.progress" || row.code === "cloud.mailbox_membership_cleanup.ok");
    expect(progress.reduce((sum, row) => sum + Number(row.releasedEnvelopes), 0)).toBe(400);
    for (const row of progress) expect(Object.keys(row).sort()).toEqual(["code", "count", "droppedDeliveries", "releasedEnvelopes"]);
  });

  it.each(["cleanup_first", "erase_first"])("releases exactly once with concurrent erase (%s), retries and expiry", async order => {
    const f = await setup(), old = await f.login(), e = await f.envelope();
    await f.box.publish(old.id, e);
    const next = await f.nextList();
    await legacyAdoption(f, next);
    const current = await f.login(), app = await f.login(f.b);
    if (order === "cleanup_first") f.box.reclaimRemovedDeliveries();
    const nextEnvelope = await f.envelope(f.connector, 1, "answer", next);
    // Verification yields; Erase and the publication's cleanup compete for the last copy.
    const publishing = f.box.publish(current.id, nextEnvelope);
    f.box.erase(app.id, 1, f.connector.device.id, 1);
    await publishing;
    f.box.erase(app.id, 1, f.connector.device.id, 1);
    finish(f.box, f.now);
    expect(f.store.get("usage")).toEqual({ ...zero, envelopes: 1, bytes: C(nextEnvelope).length, receipts: 2 });
    const receipt = await f.box.publish(current.id, nextEnvelope);
    expect(await f.box.publish(current.id, nextEnvelope)).toEqual(receipt);
    expect(f.store.get("usage")).toMatchObject({ envelopes: 1, receipts: 2 });
    const expired = new Mailbox(f.store, () => f.now + RETENTION);
    finish(expired, f.now + RETENTION);
    finish(expired, f.now + RETENTION);
    expect(f.store.get("usage")).toEqual(zero);
  });

  it("rolls a failed cleanup step back with its cursor and counters", async () => {
    const f = await setup(), { session } = await backlog(f, 5);
    f.box.erase((await f.login(f.b)).id, 1, f.connector.device.id, 5);
    await legacyAdoption(f, await f.nextList());
    const before = f.store.scan("", 1000), put = f.store.put.bind(f.store);
    const failure = vi.spyOn(f.store, "put").mockImplementation((key, value, expires) => {
      if (key === "membership-cleanup:v1") throw Error("synthetic_storage_failure");
      put(key, value, expires);
    });
    expect(() => f.box.reclaimRemovedDeliveries()).toThrow("synthetic_storage_failure");
    expect(f.store.scan("", 1000)).toEqual(before);
    failure.mockRestore();
    finish(f.box, f.now);
    expect(f.store.get("usage")).toEqual({ ...zero, receipts: 5 });
    expect(() => f.box.session(session.id)).toThrow("unauthenticated");
  });

  it("resets an unfinished cursor on another removal and rejects reuse of retired identities", async () => {
    const f = await setup(), { session } = await backlog(f, 270);
    const first = f.list.body.devices[0]!, other = await identity();
    const next = await f.nextList([first]);
    await f.box.register(session.id, next);
    expect(f.store.get("membership-cleanup:v1")).toMatchObject({ done: false });
    // This removal's keys precede the in-flight cursor, so continuing it would leak.
    const last = await f.nextList([other.device]);
    await f.box.register((await f.login()).id, last);
    const lastHash = await digest(C(last));
    expect(f.store.get("membership-cleanup:v1")).toMatchObject({ hash: lastHash, done: false });
    const retired = await f.nextList([other.device, first]);
    await expect(f.box.register((await f.login()).id, retired)).rejects.toThrow("untrusted_signer");
    finish(f.box, f.now);
    expect(f.store.get("usage")).toEqual({ ...zero, receipts: 270 });
    expect(f.store.scan("delivery:", 1)).toEqual([]);
    expect(f.store.get("membership-cleanup:v1")).toMatchObject({ hash: lastHash, done: true });
    const fresh = await f.login();
    await expect(f.box.publish(fresh.id, await f.envelope(f.connector, 1, "answer", last))).resolves.toMatchObject({ type: "stored" });
    expect(f.store.scan("delivery:" + other.device.id + ":", 2)).toHaveLength(1);
    expect(f.store.scan("delivery:" + first.id + ":", 1)).toEqual([]);
  });

  it("reclaims drain envelopes for removed recipients without touching their receipt reserve", async () => {
    const f = await setup(), connector = await f.login(), phone = await f.login(f.a);
    await f.box.publish(connector.id, await f.envelope());
    await f.box.publish(phone.id, await f.envelope(f.a, 1, "silent"));
    const e = await f.envelope(f.connector, 2, "silent");
    await f.box.publishWithStatus(connector.id, e, true);
    const drainKey = `drain-usage:${f.connector.device.id}`;
    f.box.erase((await f.login(f.b)).id, 1, f.connector.device.id, 2);
    await f.box.register(connector.id, await f.nextList());
    finish(f.box, f.now);
    expect(f.store.get(drainKey)).toEqual({ bytes: 0, envelopes: 0, receipts: 1 });
    expect(f.store.get("usage")).toMatchObject({ envelopes: 1, receipts: 2 });
    // The surviving connector still owns the removed sender's upstream message.
    f.box.erase((await f.login()).id, 1, f.a.device.id, 1);
    finish(new Mailbox(f.store, () => f.now + RETENTION), f.now + RETENTION);
    expect(f.store.get(drainKey)).toEqual({ bytes: 0, envelopes: 0, receipts: 0 });
    expect(f.store.get("usage")).toEqual(zero);
  });

  it("serves reads before repair work and continues bounded cleanup through alarms", async () => {
    const f = await setup();
    await backlog(f, 400);
    const retained = f.list.body.devices[1]!;
    await legacyAdoption(f, await f.nextList([retained]));
    const who = retained.id === f.a.device.id ? f.a : f.b, app = await f.login(who);
    const currentRows = f.store.scan("delivery:" + who.device.id + ":", 1000);
    for (const row of f.store.scan("wake:", 32)) f.store.delete(row.key);
    vi.spyOn(Date, "now").mockReturnValue(f.now);
    const sent: Record<string, unknown>[] = [], alarm = vi.fn(async (_at: number | null) => {});
    const transport = new MailboxTransport(f.store, { accept() {}, sockets: () => [], alarm, sendWake: async () => true }, env);
    const socket = {
      serializeAttachment() {},
      deserializeAttachment: () => ({ role: "mailbox", session: app.id, connection: app.connection, origin: app.origin }),
      send(wire: string) {
        expect(f.store.get("membership-cleanup:v1")).toBeUndefined();
        sent.push(JSON.parse(wire));
      },
    } as unknown as WebSocket;
    await transport.message(socket, canonical({ type: "fetch", epoch: 1, sender: f.connector.device.id, after: 0, limit: 10 }));
    expect(sent).toEqual([expect.objectContaining({ type: "batch", envelopes: expect.any(Array) })]);
    expect(sent[0]!.envelopes).toHaveLength(10);
    expect(f.store.get("membership-cleanup:v1")).toMatchObject({ done: false });
    expect(alarm).toHaveBeenLastCalledWith(f.now + 1);
    let steps = 0;
    while (!f.store.get<{ done: boolean }>("membership-cleanup:v1")!.done) {
      const before = f.store.scan("delivery:", 1000).length;
      await transport.alarm();
      expect(before - f.store.scan("delivery:", 1000).length).toBeLessThanOrEqual(256);
      expect(++steps).toBeLessThan(6);
    }
    expect(f.store.scan("delivery:" + who.device.id + ":", 1000)).toEqual(currentRows);
    expect(f.store.get("usage")).toMatchObject({ envelopes: 400, receipts: 400 });
    expect(alarm).toHaveBeenLastCalledWith(f.now + 60000);
  });

  it("commits repair progress and arms continuation even when a full mailbox refuses the write", async () => {
    const stub = env.GATEWAY_RELAY.getByName(`gw-${randomHex(10)}`);
    await runInDurableObject(stub, async (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      const f = await setup(store);
      await backlog(f, 4096);
      const replacement = await identity(), next = await f.nextList([replacement.device]);
      await legacyAdoption(f, next);
      const session = await f.login();
      vi.spyOn(Date, "now").mockReturnValue(f.now);
      const alarm = vi.fn(async (_at: number | null) => {}), sent: unknown[] = [];
      const transport = new MailboxTransport(store, { accept() {}, sockets: () => [], alarm, sendWake: async () => true }, env);
      const socket = {
        deserializeAttachment: () => ({ role: "mailbox", session: session.id, connection: session.connection, origin: session.origin }),
        send: (wire: string) => sent.push(JSON.parse(wire)),
      } as unknown as WebSocket;
      const e = await f.envelope(f.connector, 1, "answer", next);
      await transport.message(socket, canonical({ type: "publish", envelope: e }));
      expect(sent).toEqual([{ type: "error", code: "quota_exceeded" }]);
      // Both old recipients are removed, but the first page only drops one
      // recipient per envelope. No envelope can be released until both are gone.
      expect(store.scan("delivery:", 10000)).toHaveLength(8192 - 256);
      expect(store.get("usage")).toMatchObject({ envelopes: 4096, receipts: 4096 });
      expect(store.get("membership-cleanup:v1")).toMatchObject({ done: false });
      expect(alarm).toHaveBeenLastCalledWith(f.now + 1);
      expect(logs).toContainEqual({ code: "cloud.mailbox.failed", errorType: "MailboxError", errorCode: "quota_exceeded" });
      finish(f.box, f.now);
      await expect(f.box.publish(session.id, e)).resolves.toMatchObject({ type: "stored" });
      expect(store.get("usage")).toMatchObject({ envelopes: 1, receipts: 4097 });
    });
  }, 60000);

  it("rejects nonmember recipients and revoked sessions without allocating", async () => {
    const f = await setup(), session = await f.login();
    const next = await f.nextList(), oldEnvelope = await f.envelope();
    await f.box.register(session.id, next);
    await expect(f.box.publish(session.id, oldEnvelope)).rejects.toThrow("unauthenticated");
    const current = await f.login(), e = await f.envelope(f.connector, 1, "answer", next);
    e.header.recipients.push({ id: f.a.device.id, key_id: f.a.device.key_id });
    e.signature = await signature(f.connector.signing, "envelope", { header: e.header, wraps: e.wraps, ciphertext: e.ciphertext });
    await expect(f.box.publish(current.id, e)).rejects.toThrow("recipient_mismatch");
    expect(f.store.get("usage")).toBeUndefined();
    expect(f.store.scan("delivery:", 1)).toEqual([]);
  });

  it("starts legacy repair on an HTTP blob read without waiting for repair completion", async () => {
    const f = await setup();
    await backlog(f, 270);
    const next = await f.nextList();
    await legacyAdoption(f, next);
    const connector = await f.login(), app = await f.login(f.b), file = randomHex(16);
    f.box.reserve(connector.id, file, 1, next.body.devices.map(d => d.id));
    const bytes = new Uint8Array(65552).fill(17);
    const upload = { v: 1 as const, session: connector.id, origin: connector.origin, binding: f.binding,
      endpoint: f.connector.device.id, epoch: 2, method: "PUT" as const, file_id: file, index: 0,
      digest: await digest(bytes), nonce: randomHex(32), expires: f.now + 60000 };
    await f.box.blob({ body: upload, signature: await signature(f.connector.signing, "blob-auth", upload) }, "PUT", connector.origin, f.binding, file, 0, bytes);
    const body = { ...upload, session: app.id, endpoint: f.b.device.id, method: "GET", digest: "00".repeat(32), nonce: randomHex(32) };
    const proof = { body, signature: await signature(f.b.signing, "blob-auth", body) };
    const encoded = btoa(String.fromCharCode(...C(proof))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
    vi.spyOn(Date, "now").mockReturnValue(f.now);
    const alarm = vi.fn(async (_at: number | null) => {});
    const transport = new MailboxTransport(f.store, { accept() {}, sockets: () => [], alarm, sendWake: async () => true }, env);
    const response = await transport.fetch(new Request(`https://relay.test/e2e/v1/blobs/${f.binding}/${file}/0`, { headers: { authorization: `UnboundBlob ${encoded}` } }));
    expect(response.status).toBe(200);
    expect(new Uint8Array(await response.arrayBuffer())).toEqual(bytes);
    expect(f.store.get("membership-cleanup:v1")).toMatchObject({ done: false });
    expect(alarm).toHaveBeenLastCalledWith(f.now + 1);
    finish(f.box, f.now);
    expect(f.store.get("usage")).toMatchObject({ envelopes: 270, receipts: 270 });
  });

});
