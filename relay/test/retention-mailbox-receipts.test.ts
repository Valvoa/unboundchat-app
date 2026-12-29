// SPDX-License-Identifier: MIT
import { env, evictDurableObject, runInDurableObject } from "cloudflare:test";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { DeviceKeyAuthProvider } from "../src/mailbox/auth";
import { Mailbox } from "../src/mailbox/mailbox";
import { MemoryMailboxStorage, SqlMailboxStorage, type MailboxStorage } from "../src/mailbox/storage";
import { DAY, RETENTION, randomHex, type AuthFrame } from "../src/mailbox/wire";
import { fixture, signature } from "./mailbox-fixture";
import manifest from "./retention-mailbox-manifest.json";
import grantFixture from "../../test/fixtures/cloud_grant_v1.json";
import { CloudBindingPlan } from "../src/grants/cloud-plan";
import type { ServiceGrant } from "../src/grants/service-grant";

const capturedLogs: unknown[][] = [];
beforeEach(() => {
  capturedLogs.length = 0;
  vi.spyOn(console, "log").mockImplementation((...args) => { capturedLogs.push(args); });
});
afterEach(() => vi.restoreAllMocks());

const zero = { bytes: 0, envelopes: 0, receipts: 0, reserved: 0, files: 0, fileReceipts: 0 };
async function setup(mode: "off" | "on" = "off", paid = false) {
  const f = await fixture(), store = new MemoryMailboxStorage();
  let now = Date.now();
  const plan = new CloudBindingPlan(store, () => now, mode);
  if (paid) {
    const grant = structuredClone(grantFixture.vectors.find(v => v.claims.plan === "family" && v.claims.phase === "active")!.claims) as ServiceGrant;
    grant.exp = Math.floor(now / 1000) + 400 * 86400;
    plan.record(grant);
  }
  const box = new Mailbox(store, () => now, plan), provider = new DeviceKeyAuthProvider(store, () => now);
  box.provision({ binding: f.binding, connector: f.connector.device, expires: now + 600000 });
  async function login(who = f.connector) {
    const challenge = await provider.challenge("https://relay.test", f.binding, who.device.id);
    const frame: AuthFrame = { type: "auth", provider: "device-key", challenge, token: null, signature: await signature(who.signing, "transport-auth", challenge) };
    return box.authenticate(frame, randomHex(16), "https://relay.test", provider);
  }
  await box.register((await login()).id, f.list);
  return { ...f, store, box, login, now: () => now, advance: (ms: number) => { now += ms; } };
}
function drain(box: Mailbox, store: MailboxStorage, now: number) {
  for (let page = 0; page < 10000; page++) {
    box.sweep();
    if (box.nextAlarm() !== now + 1 && store.expired(now, 1).length === 0) return;
  }
  throw Error("receipt_cleanup_did_not_converge");
}

describe("mailbox live receipt accounting", () => {
  it.each([
    ["legacy", "off", false], ["free", "on", false], ["paid", "on", true],
  ] as const)("pins the %s receipt deadlines to the retention manifest", async (tier, mode, paid) => {
    const f = await setup(mode, paid), session = await f.login();
    const stored = await f.box.publish(session.id, await f.envelope());
    const days = tier === "legacy" ? manifest.envelope_receipt.legacy_days : tier === "free" ? manifest.envelope_receipt.free_days : manifest.envelope_receipt.paid_days;
    expect(stored.expires).toBe(f.now() + days * DAY);
    expect(f.store.expired(stored.expires - 1, 100).filter(k => k.startsWith("receipt:"))).toEqual([]);
    expect(f.store.expired(stored.expires, 100).filter(k => k.startsWith("receipt:"))).toHaveLength(1);
    const file = randomHex(16);
    f.box.reserve(session.id, file, 1, f.list.body.devices.map(d => d.id));
    const fileDays = tier === "legacy" ? manifest.file_receipt.legacy_days : tier === "free" ? manifest.file_receipt.free_days : manifest.file_receipt.paid_days;
    expect(f.store.expired(f.now() + fileDays * DAY - 1, 100)).not.toContain(`file:${file}`);
    expect(f.store.expired(f.now() + fileDays * DAY, 100)).toContain(`file:${file}`);
  });

  it("bounds orphan legacy file fences to one day even on a paid plan", async () => {
    const f = await setup("on", true), file = randomHex(16);
    f.store.delete("receipt-retention:v1");
    f.store.put(`file:${file}`, true);
    f.store.put("usage", { ...zero, fileReceipts: 100000 });
    f.box.sweep();
    expect(f.store.get("usage")).toEqual({ ...zero, fileReceipts: 1 });
    expect(f.store.expired(f.now() + DAY, 100)).toContain(`file:${file}`);
    f.advance(DAY);
    drain(f.box, f.store, f.now());
    expect(f.store.get("usage")).toEqual(zero);
  });

  it("keeps a file fence until old chunks are physically gone", async () => {
    const f = await setup(), session = await f.login(), file = randomHex(16);
    f.box.reserve(session.id, file, 1, f.list.body.devices.map(d => d.id));
    // Reconciliation can shorten a reservation ahead of its blob pages.
    f.store.put(`blob:${file}:0000000000000000`, "11", f.now() + 2 * DAY);
    f.advance(DAY);
    const fresh = await f.login();
    expect(() => f.box.reserve(fresh.id, file, 1, f.list.body.devices.map(d => d.id))).toThrow("idempotency_conflict");
    drain(f.box, f.store, f.now());
    expect(f.store.get("usage")).toEqual({ ...zero, fileReceipts: 1 });
    expect(() => f.box.reserve(fresh.id, file, 1, f.list.body.devices.map(d => d.id))).toThrow("idempotency_conflict");
    f.advance(DAY);
    drain(f.box, f.store, f.now());
    expect(f.store.get("usage")).toEqual(zero);
  });

  it("commits request-driven migration despite refusal and releases counted rows during the recount", async () => {
    const f = await setup(), session = await f.login(), e = await f.envelope();
    const stored = await f.box.publish(session.id, e);
    f.store.delete("receipt-retention:v1");
    f.store.delete(`receipt:${e.header.sender}:${e.header.id}`);
    for (let n = 0; n < 300; n++) f.store.put(`receipt:${e.header.sender}:${String(n).padStart(32, "0")}`, {
      epoch: 1, seq: n + 1, hash: stored.hash, stored: { ...stored, expires: f.now() + 10 },
    });
    f.store.put("usage", { ...f.store.get<typeof zero>("usage")!, receipts: 99999 });
    const next = await f.envelope(f.connector, 2);
    await expect(f.box.publish(session.id, next)).rejects.toThrow(manifest.migration.new_allocations_until_complete);
    expect(f.store.get("receipt-retention:v1")).toMatchObject({ phase: 1 });
    expect(JSON.stringify(capturedLogs)).toContain("cloud.mailbox_receipt_migration.blocked");
    expect(f.store.get("usage")).toMatchObject({ receipts: manifest.migration.rows_per_step });
    f.advance(10);
    drain(f.box, f.store, f.now());
    expect(f.store.get("usage")).toMatchObject({ receipts: 0, envelopes: 1 });
    expect(f.store.scan("receipt:", 1)).toEqual([]);
    await expect(f.box.publish(session.id, next)).resolves.toMatchObject({ type: "stored" });
    expect(f.store.get("usage")).toMatchObject({ receipts: 1, envelopes: 2 });
  });

  it("releases receipts once at history expiry, independently of recipient erasure", async () => {
    const f = await setup(), session = await f.login(), e = await f.envelope();
    const stored = await f.box.publish(session.id, e);
    for (const who of [f.a, f.b]) f.box.erase((await f.login(who)).id, 1, f.connector.device.id, 1);
    expect(f.store.get("usage")).toEqual({ ...zero, receipts: 1 });
    expect(await f.box.publish(session.id, e)).toEqual(stored);
    f.advance(RETENTION);
    // Logical expiry must be respected even before its alarm page runs.
    const fresh = await f.login();
    await expect(f.box.publish(fresh.id, e)).rejects.toThrow("idempotency_conflict");
    drain(f.box, f.store, f.now());
    expect(f.store.scan("receipt:", 10)).toEqual([]);
    expect(f.store.get("usage")).toEqual(zero);
    drain(new Mailbox(f.store, f.now), f.store, f.now());
    expect(f.store.get("usage")).toEqual(zero);
    await expect(f.box.publish(fresh.id, e)).rejects.toThrow("idempotency_conflict");
    expect(f.store.scan("envelope:", 10)).toEqual([]);
    await expect(f.box.publish(fresh.id, await f.envelope(f.connector, 2))).resolves.toMatchObject({ type: "stored" });
  });

  it("admits lifetime envelope 100001 after 100000 old receipts expire in bounded SQL pages", async () => {
    const f = await setup(), session = await f.login(), e = await f.envelope();
    const receipt = await f.box.publish(session.id, e), stub = env.GATEWAY_RELAY.getByName(f.binding);
    const next = await f.envelope(f.connector, 100001);
    await runInDurableObject(stub, async (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      for (const row of f.store.scan<{ expires?: number }>("", 200)) store.put(row.key, row.value, row.value.expires);
      store.delete(`envelope:${e.header.sender}:${e.header.id}`);
      for (const row of store.scan("delivery:", 10)) store.delete(row.key);
      store.put("usage", { ...zero, receipts: 100000 });
      store.put(`stream:${String(1).padStart(16, "0")}:${e.header.sender}`, 100000);
      state.storage.sql.exec(`WITH RECURSIVE n(x) AS (SELECT 2 UNION ALL SELECT x+1 FROM n WHERE x<100000)
        INSERT INTO e2e_mailbox SELECT 'receipt:'||?||':'||printf('%032x',x),?,? FROM n`, e.header.sender,
        JSON.stringify({ epoch: 1, seq: 1, hash: receipt.hash, stored: receipt, counted: true }), receipt.expires);
      // Reproduce the production expiry index for the original receipt too.
      store.put(`receipt:${e.header.sender}:${e.header.id}`, { epoch: 1, seq: 1, hash: receipt.hash, stored: receipt, counted: true }, receipt.expires);
      const box = new Mailbox(store, () => receipt.expires);
      let pages = 0;
      while (store.expired(receipt.expires, 1).length) {
        expect(box.sweep()).toBeLessThanOrEqual(manifest.expiry_rows_per_step); pages++;
        expect(pages).toBeLessThan(800);
      }
      expect(store.get("usage")).toEqual(zero);
      // Session renewal is unrelated to the receipt quota under test.
      store.put(`session:${session.id}`, { ...session, expires: receipt.expires + DAY });
      await expect(box.publish(session.id, next)).resolves.toMatchObject({ type: "stored" });
      expect(store.get("usage")).toMatchObject({ receipts: 1, envelopes: 1 });
    });
  }, 60000);

  it("releases file IDs, reservations and reserved bytes without double release", async () => {
    const f = await setup(), session = await f.login(), file = randomHex(16);
    f.box.reserve(session.id, file, 2, f.list.body.devices.map(d => d.id));
    f.box.reserve(session.id, file, 2, f.list.body.devices.map(d => d.id));
    expect(f.store.get("usage")).toEqual({ ...zero, reserved: 2 * 65552, files: 1, fileReceipts: 1 });
    f.advance(DAY);
    drain(f.box, f.store, f.now());
    expect(f.store.scan("file:", 10)).toEqual([]);
    expect(f.store.get("usage")).toEqual(zero);
    drain(f.box, f.store, f.now());
    expect(f.store.get("usage")).toEqual(zero);
  });

  it("releases the sender's drain receipts after erasure and expiry", async () => {
    const f = await setup(), connector = await f.login(), phone = await f.login(f.a);
    await f.box.publish(connector.id, await f.envelope());
    // Shared-pool pressure can select reserve even with local headroom.
    await f.box.publishWithStatus(phone.id, await f.envelope(f.a, 1, "silent"), true);
    f.box.erase(connector.id, 1, f.a.device.id, 1);
    expect(f.store.get(`drain-usage:${f.a.device.id}`)).toEqual({ bytes: 0, envelopes: 0, receipts: 1 });
    f.advance(RETENTION);
    drain(f.box, f.store, f.now());
    expect(f.store.get(`drain-usage:${f.a.device.id}`)).toEqual({ bytes: 0, envelopes: 0, receipts: 0 });
  });

  it("resumes bounded migration across eviction, recomputes counters, and drains mailbox deletion", async () => {
    const f = await setup(), session = await f.login(), e = await f.envelope();
    const stored = await f.box.publish(session.id, e), stub = env.GATEWAY_RELAY.getByName(f.binding);
    const log = vi.spyOn(console, "log").mockImplementation(() => {});
    try {
      await runInDurableObject(stub, (_instance, state) => {
        const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
        for (const row of f.store.scan<{ expires?: number }>("", 200)) store.put(row.key, row.value, row.value.expires);
        store.delete("receipt-retention:v1");
        store.put("usage", { ...store.get<typeof zero>("usage")!, receipts: 99999, fileReceipts: 99999 });
        for (let n = 0; n < 300; n++) {
          store.put(`receipt:${f.connector.device.id}:${String(n).padStart(32, "0")}`, { epoch: 1, seq: n + 1, hash: stored.hash, stored: { ...stored, expires: n < 150 ? f.now() - 1 : stored.expires } });
          store.put(`file:${String(n).padStart(32, "0")}`, true);
        }
        // Strip the new metadata from the real, live legacy receipt too.
        store.put(`receipt:${e.header.sender}:${e.header.id}`, { epoch: 1, seq: 1, hash: stored.hash, stored });
        const scan = vi.spyOn(store, "scan");
        new Mailbox(store, f.now).sweep();
        expect(scan.mock.calls.every(([, limit]) => limit <= 128)).toBe(true);
      });
      await evictDurableObject(stub);
      await runInDurableObject(stub, (_instance, state) => {
        const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
        const box = new Mailbox(store, f.now);
        for (let page = 0; page < 30; page++) box.sweep();
        expect(store.get("usage")).toMatchObject({ receipts: 151, fileReceipts: 300 });
        expect(store.scan("receipt:", 1000)).toHaveLength(151);
        expect(store.expired(Number.MAX_SAFE_INTEGER, 1000).filter(k => k.startsWith("receipt:") || k.startsWith("file:"))).toHaveLength(451);
        for (let page = 0; page < 3; page++) new Mailbox(store, f.now).sweep();
        expect(store.get("usage")).toMatchObject({ receipts: 151, fileReceipts: 300 });
        // Unknown old file clocks receive one bounded window at migration start.
        const future = f.now() + RETENTION;
        const expired = new Mailbox(store, () => future);
        drain(expired, store, future);
        expect(store.get("usage")).toEqual(zero);
        box.deleteBinding();
        while (box.sweep() === 128) { /* Bounded deletion pages. */ }
        expect(store.scan("", 1000)).toEqual([{ key: "deleted", value: true }]);
      });
      expect(JSON.stringify(log.mock.calls)).toContain("cloud.mailbox_receipt_migration.ok");
    } finally { log.mockRestore(); }
  });
});
