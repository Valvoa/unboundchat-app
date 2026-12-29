// SPDX-License-Identifier: MIT
import { afterEach, expect, it, vi } from "vitest";
import { Mailbox } from "../src/mailbox/mailbox";
import { MemoryMailboxStorage } from "../src/mailbox/storage";
import { CloudBindingPlan } from "../src/grants/cloud-plan";
import { DeviceKeyAuthProvider } from "../src/mailbox/auth";
import { DAY, ZERO, digest, randomHex, type AuthFrame } from "../src/mailbox/wire";
import { fixture, signature } from "./mailbox-fixture";
import { paidCloudGrant } from "./cloud-grant-fixture";

afterEach(() => vi.restoreAllMocks());
async function setup() {
  const f = await fixture(), store = new MemoryMailboxStorage();
  let now = Date.now();
  const plan = new CloudBindingPlan(store, () => now, "on"), box = new Mailbox(store, () => now, plan);
  const provider = new DeviceKeyAuthProvider(store, () => now);
  box.provision({ binding: f.binding, connector: f.connector.device, expires: now + 600000 });
  async function login(who = f.connector) {
    const challenge = await provider.challenge("https://relay.test", f.binding, who.device.id);
    const frame: AuthFrame = { type: "auth", provider: "device-key", challenge, token: null, signature: await signature(who.signing, "transport-auth", challenge) };
    return box.authenticate(frame, randomHex(16), "https://relay.test", provider);
  }
  await box.register((await login()).id, f.list);
  async function blob(file: string, index = 0, method: "PUT" | "GET" = "PUT", who = f.connector) {
    const session = await login(who), bytes = method === "PUT" ? new Uint8Array(65552) : undefined;
    const body = { v: 1 as const, session: session.id, origin: session.origin, binding: f.binding, endpoint: who.device.id, epoch: 1, method, file_id: file, index, digest: bytes ? await digest(bytes) : ZERO, nonce: randomHex(32), expires: now + 30000 };
    try { return await box.blob({ body, signature: await signature(who.signing, "blob-auth", body) }, method, session.origin, f.binding, file, index, bytes); }
    finally { box.close(session.id); }
  }
  return { ...f, store, plan, box, login, blob, now: () => now, advance: (ms: number) => { now += ms; } };
}

it("keeps delivery indexes when expiry crosses between parent and child retention passes", async () => {
  const f = await setup(), session = await f.login(), e = await f.envelope();
  const stored = await f.box.publish(session.id, e);
  f.advance(7 * DAY - 1);
  f.plan.record(paidCloudGrant(Math.floor(f.now() / 1000)));
  f.box.sweep(); // Extend the envelope, but not its delivery indexes yet.
  f.advance(1); f.box.sweep();
  expect(await f.box.publish((await f.login()).id, e)).toEqual(stored);
  for (const who of [f.a, f.b]) {
    const reader = await f.login(who);
    expect(f.box.fetch(reader.id, 1, f.connector.device.id, 0, 32)).toMatchObject({ envelopes: [e], more: false });
  }
});

it("keeps blob chunks when expiry crosses after the reservation retention pass", async () => {
  const f = await setup(), session = await f.login(), file = randomHex(16);
  f.box.reserve(session.id, file, 1, f.list.body.devices.map(d => d.id));
  await f.blob(file);
  f.advance(7 * DAY - 1);
  f.plan.record(paidCloudGrant(Math.floor(f.now() / 1000)));
  f.box.sweep(); f.box.sweep(); // Envelope and reservation phases only.
  f.advance(1); f.box.sweep();
  expect(await f.blob(file, 0, "GET", f.a)).toEqual(new Uint8Array(65552));
});

it("never resurrects parents that expired before upgrade", async () => {
  const f = await setup(), session = await f.login(), e = await f.envelope(), file = randomHex(16);
  await f.box.publish(session.id, e); f.box.reserve(session.id, file, 1, f.list.body.devices.map(d => d.id)); await f.blob(file);
  f.advance(7 * DAY); f.plan.record(paidCloudGrant(Math.floor(f.now() / 1000)));
  for (let n = 0; n < 10; n++) f.box.sweep();
  const reader = await f.login(f.a);
  expect(f.box.fetch(reader.id, 1, f.connector.device.id, 0, 32).envelopes).toEqual([]);
  await expect(f.blob(file, 0, "GET", f.a)).rejects.toThrow("forbidden");
  expect(f.store.scan("blob:", 1)).toEqual([]);
});

it("prunes bounded expired prefixes so unchanged verified cursors eventually reach live deliveries", async () => {
  const f = await setup(), session = await f.login(), e = await f.envelope(f.connector, 321);
  f.store.put(`stream:${String(1).padStart(16, "0")}:${f.connector.device.id}`, 320);
  await f.box.publish(session.id, e);
  const record = f.store.scan<{ expires: number }>("envelope:", 1)[0]!;
  f.store.put(record.key, { ...record.value, expires: f.now() + 20 * DAY }, f.now() + 20 * DAY);
  const live = f.store.scan<{ envelope: string; seq: number; expires: number }>(`delivery:${f.a.device.id}:`, 1)[0]!;
  const prefix = live.key.slice(0, -16); f.store.delete(live.key);
  for (let seq = 1; seq <= 320; seq++) f.store.put(prefix + String(seq).padStart(16, "0"), { envelope: "envelope:missing", seq, expires: f.now() - 1 }, f.now() - 1);
  f.store.put(prefix + String(321).padStart(16, "0"), { ...live.value, seq: 321 });
  const reader = await f.login(f.a), scan = vi.spyOn(f.store, "scan"), logs = vi.spyOn(console, "log").mockImplementation(() => {});
  let reached = false;
  for (let page = 0; page < 12; page++) {
    const batch = f.box.fetch(reader.id, 1, f.connector.device.id, 0, 32);
    if (batch.envelopes.length) { expect(batch.envelopes).toEqual([e]); reached = true; break; }
    expect(batch.more).toBe(true);
  }
  expect(reached).toBe(true);
  expect(scan.mock.calls.every(([, limit]) => limit <= 128)).toBe(true);
  expect(JSON.stringify(logs.mock.calls)).toContain("cloud.mailbox_fetch_prune.ok");
});

it("admits paid attachment 129 after completed uploads while retaining charged bytes and receipts", async () => {
  const f = await setup(); f.plan.record(paidCloudGrant(Math.floor(f.now() / 1000)));
  const session = await f.login(), targets = f.list.body.devices.map(d => d.id), files: string[] = [];
  for (let n = 0; n < 129; n++) {
    const file = randomHex(16); files.push(file);
    f.box.reserve(session.id, file, 1, targets); await f.blob(file);
  }
  expect(f.store.get("usage")).toMatchObject({ files: 129, fileReceipts: 129, reserved: 129 * 65552 });
  expect(await f.blob(files[0]!, 0, "GET", f.a)).toEqual(new Uint8Array(65552));
  expect(() => f.box.reserve(session.id, files[0]!, 2, targets)).toThrow("idempotency_conflict");
}, 20000);

it("bounds simultaneous unfinished uploads separately from retained files and releases timed-out slots", async () => {
  const f = await setup(); f.plan.record(paidCloudGrant(Math.floor(f.now() / 1000)));
  const session = await f.login(), targets = f.list.body.devices.map(d => d.id), logs = vi.spyOn(console, "log").mockImplementation(() => {});
  for (let n = 0; n < 128; n++) f.box.reserve(session.id, randomHex(16), 1, targets);
  expect(() => f.box.reserve(session.id, randomHex(16), 1, targets)).toThrow("quota_exceeded");
  expect(JSON.stringify(logs.mock.calls)).toContain("upload_slots");
  f.advance(DAY);
  f.plan.record(paidCloudGrant(Math.floor(f.now() / 1000)));
  f.box.reserve((await f.login()).id, randomHex(16), 1, targets);
  expect(f.store.get("usage")).toMatchObject({ files: 129, reserved: 129 * 65552 });
});

it("keeps immutable chunk retries from releasing unfinished slots and supports legacy chunk counts", async () => {
  const f = await setup(); f.plan.record(paidCloudGrant(Math.floor(f.now() / 1000)));
  const session = await f.login(), file = randomHex(16);
  f.box.reserve(session.id, file, 2, f.list.body.devices.map(d => d.id));
  await f.blob(file, 0); await f.blob(file, 0);
  expect(f.store.get(`reservation:${file}`)).toMatchObject({ uploaded: 1 });
  expect(f.store.get(`upload:${file}`)).toBeDefined();
  const old = f.store.get<Record<string, unknown>>(`reservation:${file}`)!;
  delete old.uploaded; f.store.put(`reservation:${file}`, old, old.expires as number);
  await f.blob(file, 1);
  expect(f.store.get(`reservation:${file}`)).toMatchObject({ uploaded: 2 });
  expect(f.store.get(`upload:${file}`)).toBeUndefined();
});

it("bounds the paid archive independently of byte availability and preserves download access", async () => {
  const f = await setup(); f.plan.record(paidCloudGrant(Math.floor(f.now() / 1000)));
  const session = await f.login(), targets = f.list.body.devices.map(d => d.id), file = randomHex(16);
  f.box.reserve(session.id, file, 1, targets); await f.blob(file);
  f.store.put("usage", { ...f.store.get<object>("usage"), files: 100000, fileReceipts: 100000 });
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  expect(() => f.box.reserve(session.id, randomHex(16), 1, targets)).toThrow("quota_exceeded");
  expect(JSON.stringify(logs.mock.calls)).toContain("archive_files");
  expect(await f.blob(file, 0, "GET", f.a)).toEqual(new Uint8Array(65552));
});

it("resumes bounded legacy upload-slot migration across restart without renewing old leases", async () => {
  const f = await setup(); f.plan.record(paidCloudGrant(Math.floor(f.now() / 1000)));
  const session = await f.login(), targets = f.list.body.devices.map(d => d.id);
  for (let n = 0; n < 128; n++) f.box.reserve(session.id, randomHex(16), 1, targets);
  f.store.delete("upload-slots:v1");
  for (const row of f.store.scan("upload:", 128)) f.store.delete(row.key);
  const logs = vi.spyOn(console, "log").mockImplementation(() => {}), scan = vi.spyOn(f.store, "scan");
  expect(() => f.box.reserve(session.id, randomHex(16), 1, targets)).toThrow("temporarily_unavailable");
  expect(scan.mock.calls.every(([, limit]) => limit <= 128)).toBe(true);
  expect(JSON.stringify(logs.mock.calls)).toContain("cloud.mailbox_upload_migration.blocked");
  const restarted = new Mailbox(f.store, f.now, f.plan);
  expect(() => restarted.reserve(session.id, randomHex(16), 1, targets)).toThrow("quota_exceeded");
  f.advance(DAY); f.plan.record(paidCloudGrant(Math.floor(f.now() / 1000)));
  expect(() => restarted.reserve((f.store.get<{ id: string }>(`session:${session.id}`))!.id, randomHex(16), 1, targets)).toThrow("unauthenticated");
  restarted.reserve((await f.login()).id, randomHex(16), 1, targets);
  expect(f.store.get("usage")).toMatchObject({ files: 129, reserved: 129 * 65552 });
});
