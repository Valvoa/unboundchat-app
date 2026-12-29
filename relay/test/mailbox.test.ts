// SPDX-License-Identifier: MIT
import { describe, expect, it, vi } from "vitest";
import { Mailbox } from "../src/mailbox/mailbox";
import { MemoryMailboxStorage } from "../src/mailbox/storage";
import { fixture, identity, signature } from "./mailbox-fixture";
import { checkProvisioning, DeviceKeyAuthProvider } from "../src/mailbox/auth";
import { C, DAY, digest, randomHex, type AuthFrame } from "../src/mailbox/wire";
async function setup(extraMembers = 0) {
  const f = await fixture(), store = new MemoryMailboxStorage();
  for (let i = 0; i < extraMembers; i++) f.list.body.devices.push((await identity()).device);
  if (extraMembers) {
    f.list.body.devices.sort((a, b) => a.id.localeCompare(b.id));
    f.list.signature = await signature(f.owner.signing, "device-list", { body: f.list.body, signer: "owner" });
  }
  let now = Date.now();
  const box = new Mailbox(store, () => now);
  box.provision({ binding: f.binding, connector: f.connector.device, expires: now + 600000 });
  const provider = new DeviceKeyAuthProvider(store, () => now);
  async function login(who = f.connector) {
    const challenge = await provider.challenge("https://relay.test", f.binding, who.device.id);
    const frame: AuthFrame = { type: "auth", provider: "device-key", challenge, token: null, signature: await signature(who.signing, "transport-auth", challenge) };
    return box.authenticate(frame, randomHex(16), "https://relay.test", provider);
  }
  const bootstrap = await login(); await box.register(bootstrap.id, f.list);
  const session = await login();
  return { ...f, store, box, provider, login, session, advance: (ms: number) => { now += ms; }, now: () => now };
}
describe("ciphertext mailbox", () => {
  it("uses device-key auth with no account or Supabase", async () => {
    const f = await setup(); expect(f.session.endpoint).toBe(f.connector.device.id);
    expect(f.session.provider).toBe("device-key");
    expect((await f.login(f.a)).endpoint).toBe(f.a.device.id);
  });
  it("refuses plaintext admission", async () => {
    const f = await setup();
    await expect(f.box.publish(f.session.id, { text: "private" })).rejects.toThrow();
    expect(f.store.scan("envelope:", 10)).toEqual([]);
  });
  it("rejects a mailbox-injected device list", async () => {
    const f = await setup(), bad = structuredClone(f.list);
    bad.body.epoch = 2; bad.body.devices[0]!.sign_key = randomHex(32);
    await expect(f.box.register(f.session.id, bad)).rejects.toThrow();
    expect(f.box.currentList()).toEqual(f.list);
  });
  it("forwards exact sealed bytes to each device and rejects changed retries", async () => {
    const f = await setup(), e = await f.envelope();
    const saved = await f.box.publish(f.session.id, e);
    expect(await f.box.publish(f.session.id, e)).toEqual(saved);
    for (const who of [f.a, f.b]) {
      const s = await f.login(who);
      expect(f.box.fetch(s.id, 1, f.connector.device.id, 0, 100).envelopes).toEqual([e]);
    }
    await expect(f.box.publish(f.session.id, await f.envelope(f.connector, 1))).rejects.toThrow("idempotency_conflict");
    await expect(f.box.publish(f.session.id, await f.envelope(f.connector, 3))).rejects.toThrow("sequence_gap");
    expect(saved.hash).toBe(await digest(C(e)));
  });
  it("keeps a separate erase cursor for each recipient", async () => {
    const f = await setup(), e = await f.envelope(); await f.box.publish(f.session.id, e);
    const a = await f.login(f.a), b = await f.login(f.b);
    f.box.erase(a.id, 1, f.connector.device.id, 1);
    expect(f.box.fetch(a.id, 1, f.connector.device.id, 0, 100).envelopes).toEqual([]);
    expect(f.box.fetch(b.id, 1, f.connector.device.id, 0, 100).envelopes).toEqual([e]);
    expect(() => f.box.erase(b.id, 1, f.connector.device.id, 2)).toThrow();
  });
  it("coalesces answer wakes, wakes attention now and never wakes silent", async () => {
    const f = await setup();
    await f.box.publish(f.session.id, await f.envelope(f.connector, 1, "silent"));
    expect(f.box.dueWakes()).toEqual([]);
    await f.box.publish(f.session.id, await f.envelope(f.connector, 2));
    await f.box.publish(f.session.id, await f.envelope(f.connector, 3));
    expect(f.box.dueWakes()).toEqual([]); f.advance(6000);
    expect(f.box.dueWakes()).toHaveLength(2);
    expect(f.box.dueWakes()[0]!.payload).toMatchObject({ v: 1, binding: f.binding, epoch: 1, cursor: 3 });
    await f.box.publish(f.session.id, await f.envelope(f.connector, 4, "attention"));
    expect(f.box.dueWakes()[0]!.payload.cursor).toBe(4);
  });
  it("expires envelopes, hints and receipts while retaining the stream fence", async () => {
    const f = await setup(), e = await f.envelope(); await f.box.publish(f.session.id, e);
    f.advance(29 * DAY); f.box.sweep();
    expect(f.store.scan("envelope:", 10)).toEqual([]);
    expect(f.store.scan("wake:", 10)).toEqual([]);
    expect(f.store.scan("receipt:", 10)).toEqual([]);
    const s = await f.login(); await expect(f.box.publish(s.id, e)).rejects.toThrow("idempotency_conflict");
  });
});

it("auth challenges are one-use and are bound to origin", async () => {
  const f = await setup(), challenge = await f.provider.challenge("https://relay.test", f.binding, f.a.device.id);
  const frame: AuthFrame = { type: "auth", provider: "device-key", challenge, token: null, signature: await signature(f.a.signing, "transport-auth", challenge) };
  await expect(f.box.authenticate(frame, randomHex(16), "https://other.test", f.provider)).rejects.toThrow("unauthenticated");
  await f.box.authenticate(frame, randomHex(16), "https://relay.test", f.provider);
  await expect(f.box.authenticate(frame, randomHex(16), "https://relay.test", f.provider)).rejects.toThrow("unauthenticated");
  const changed = await f.provider.challenge("https://relay.test", f.binding, f.a.device.id);
  await expect(f.provider.verify({ ...frame, challenge: changed }, f.now())).rejects.toThrow("invalid_envelope");
});

it("keeps strict future rejection for relay-issued challenges", async () => {
  const f = await setup(), challenge = await f.provider.challenge("https://relay.test", f.binding, f.a.device.id);
  const frame: AuthFrame = { type: "auth", provider: "device-key", challenge, token: null, signature: await signature(f.a.signing, "transport-auth", challenge) };
  await expect(f.provider.verify(frame, f.now() - 1)).rejects.toMatchObject({ reason: "challenge_expired" });
  await expect(f.provider.verify(frame, challenge.expires)).rejects.toMatchObject({ reason: "challenge_expired" });
});

it.each([600000, 1800000])("provisioning horizon %i allows bounded peer skew without expiry grace", async window => {
  const f = await fixture(), now = Date.now();
  const input = (expires: number) => ({ binding: f.binding, connector: f.connector.device, expires });
  for (const skew of [1, 59000, 60000]) {
    expect(() => checkProvisioning(input(now + window + skew), now, window)).not.toThrow();
  }
  for (const offset of [window + 60001, window + 61000, 0, -1]) {
    expect(() => checkProvisioning(input(now + offset), now, window)).toThrow("pair_expired");
  }
});

it("accepts an owner chain, fences sessions and never brings back a removed device", async () => {
  const f = await setup(), next = structuredClone(f.list);
  next.body.epoch = 2; next.body.previous = await digest(C(f.list));
  next.body.devices = [next.body.devices.find(d => d.id === f.a.device.id)!];
  for (const d of [next.body.connector, ...next.body.devices]) { d.key_id = randomHex(16); d.enc_key = randomHex(32); }
  next.signature = await signature(f.owner.signing, "device-list", { body: next.body, signer: "owner" });
  const old = await f.login(f.b); await f.box.register(f.session.id, next);
  expect(() => f.box.session(old.id)).toThrow("unauthenticated");
  await expect(f.login(f.b)).rejects.toThrow("unauthenticated");
  const fresh = await f.login();
  await expect(f.box.publish(fresh.id, await f.envelope())).rejects.toThrow("stale_epoch");
  expect(f.box.lists(fresh.id, 0, 32).lists).toEqual([f.list, next]);
  const third = structuredClone(next); third.body.epoch = 3; third.body.previous = await digest(C(next));
  third.body.devices.push(f.b.device); third.body.devices.sort((a, b) => a.id < b.id ? -1 : 1);
  for (const d of [third.body.connector, ...third.body.devices]) { d.key_id = randomHex(16); d.enc_key = randomHex(32); }
  third.signature = await signature(f.owner.signing, "device-list", { body: third.body, signer: "owner" });
  await expect(f.box.register(fresh.id, third)).rejects.toThrow("untrusted_signer");
  expect(f.box.currentList()).toEqual(next);
});

it("rejects forged recipients and signatures without storing data", async () => {
  const f = await setup(), wrong = await f.envelope();
  wrong.header.recipients.pop();
  await expect(f.box.publish(f.session.id, wrong)).rejects.toThrow("recipient_mismatch");
  const bad = await f.envelope(); bad.ciphertext = "00".repeat(1040);
  await expect(f.box.publish(f.session.id, bad)).rejects.toThrow("invalid_envelope");
  const upstream = await f.login(f.a);
  await expect(f.box.publish(upstream.id, await f.envelope(f.a, 1, "answer"))).rejects.toThrow();
  expect(f.store.scan("envelope:", 10)).toEqual([]);
});

it("authenticates blob bytes, exact reservations, recipients and one-use proofs", async () => {
  const f = await setup(), file = randomHex(16), bytes = new Uint8Array(65552).fill(42);
  f.box.reserve(f.session.id, file, 1, f.list.body.devices.map(d => d.id));
  expect(() => f.box.reserve(f.session.id, file, 2, f.list.body.devices.map(d => d.id))).toThrow("idempotency_conflict");
  const a = await f.login(f.a);
  async function proof(session = f.session, who = f.connector, method: "PUT" | "GET" = "PUT", file_id = file) {
    const body = { v: 1 as const, session: session.id, origin: "https://relay.test", binding: f.binding, endpoint: who.device.id, epoch: 1, method, file_id, index: 0, digest: method === "PUT" ? await digest(bytes) : "00".repeat(32), nonce: randomHex(32), expires: f.now() + 60000 };
    return { body, signature: await signature(who.signing, "blob-auth", body) };
  }
  const put = await proof();
  await expect(f.box.blob(put, "PUT", "https://relay.test", f.binding, file, 0, bytes.slice(1))).rejects.toThrow();
  expect(await f.box.blob(put, "PUT", "https://relay.test", f.binding, file, 0, bytes)).toBeNull();
  await expect(f.box.blob(put, "PUT", "https://relay.test", f.binding, file, 0, bytes)).rejects.toThrow("replay_rejected");
  const get = await proof(a, f.a, "GET");
  expect(await f.box.blob(get, "GET", "https://relay.test", f.binding, file, 0)).toEqual(bytes);
  await expect(f.box.blob(await proof(a, f.a, "GET", randomHex(16)), "GET", "https://relay.test", f.binding, randomHex(16), 0)).rejects.toThrow();
  await expect(f.box.blob(await proof(f.session, f.connector, "GET"), "GET", "https://relay.test", f.binding, file, 0)).rejects.toThrow("forbidden");
  f.advance(7 * DAY + 1); while (f.box.sweep() === 128) { /* Drain bounded pages. */ }
  expect(f.store.scan("blob:", 10)).toEqual([]); expect(f.store.scan("reservation:", 10)).toEqual([]);
});

it("blocks at quota without evicting replay protection", async () => {
  const f = await setup();
  f.store.put("usage", { bytes: 0, envelopes: 0, receipts: 100000, reserved: 0, files: 0, fileReceipts: 0 });
  await expect(f.box.publish(f.session.id, await f.envelope())).rejects.toThrow("quota_exceeded");
  expect(f.store.scan("envelope:", 10)).toEqual([]);
});

it("lets paired owner devices read app uploads without granting them write authority", async () => {
  const f = await setup(), phone = await f.login(f.a), desktop = await f.login(f.b);
  const file = randomHex(16), bytes = new Uint8Array(65552).fill(42);
  const targets = [f.connector.device.id];
  f.box.reserve(phone.id, file, 1, targets);
  async function blob(session: typeof phone, who: typeof f.a, method: "PUT" | "GET", file_id = file, index = 0) {
    const body = { v: 1 as const, session: session.id, origin: session.origin, binding: f.binding, endpoint: who.device.id, epoch: session.epoch, method, file_id, index, digest: method === "PUT" ? await digest(bytes) : "00".repeat(32), nonce: randomHex(32), expires: f.now() + 60000 };
    return f.box.blob({ body, signature: await signature(who.signing, "blob-auth", body) }, method, session.origin, f.binding, file_id, index, method === "PUT" ? bytes : undefined);
  }
  await blob(phone, f.a, "PUT");
  expect(await blob(f.session, f.connector, "GET")).toEqual(bytes);
  expect(await blob(desktop, f.b, "GET")).toEqual(bytes);
  expect(await blob(phone, f.a, "GET")).toEqual(bytes);
  // Reading a legacy connector-only reservation must not rewrite its tuple.
  expect(f.box.reserve(phone.id, file, 1, targets)).toEqual({ type: "blob_reserved" });
  expect(f.store.get<{ recipients: string[] }>(`reservation:${file}`)!.recipients).toEqual(targets);
  await expect(blob(desktop, f.b, "PUT")).rejects.toThrow("forbidden");
  await expect(blob(f.session, f.connector, "PUT")).rejects.toThrow("forbidden");
  await expect(blob(desktop, f.b, "GET", randomHex(16))).rejects.toThrow("forbidden");
  await expect(blob(desktop, f.b, "GET", file, 1)).rejects.toThrow("forbidden");
  const next = structuredClone(f.list);
  next.body.epoch = 2; next.body.previous = await digest(C(f.list));
  next.body.devices = [next.body.devices.find(d => d.id === f.a.device.id)!];
  for (const d of [next.body.connector, ...next.body.devices]) { d.key_id = randomHex(16); d.enc_key = randomHex(32); }
  next.signature = await signature(f.owner.signing, "device-list", { body: next.body, signer: "owner" });
  await f.box.register(f.session.id, next);
  await expect(blob(desktop, f.b, "GET")).rejects.toThrow("unauthenticated");
  await expect(blob(await f.login(f.a), f.a, "GET")).rejects.toThrow("forbidden");
});

async function mediaBlob(f: Awaited<ReturnType<typeof setup>>, session: typeof f.session, who: typeof f.a, method: "PUT" | "GET", file: string, bytes?: Uint8Array, target = f.box) {
  const body = { v: 1 as const, session: session.id, origin: session.origin, binding: target.currentList()!.body.binding, endpoint: who.device.id, epoch: session.epoch, method, file_id: file, index: 0, digest: method === "PUT" ? await digest(bytes!) : "00".repeat(32), nonce: randomHex(32), expires: f.now() + 60000 };
  return target.blob({ body, signature: await signature(who.signing, "blob-auth", body) }, method, session.origin, body.binding, file, 0, bytes);
}

it("denies app-upload media to a device authenticated under another binding and owner", async () => {
  const f = await setup(), other = await setup(), file = randomHex(16), bytes = new Uint8Array(65552).fill(31);
  expect(other.binding).not.toBe(f.binding);
  expect(other.list.body.owner_key).not.toBe(f.list.body.owner_key);
  const phone = await f.login(f.a), outsider = await other.login(other.a);
  f.box.reserve(phone.id, file, 1, [f.connector.device.id]);
  await mediaBlob(f, phone, f.a, "PUT", file, bytes);
  expect(await mediaBlob(f, await f.login(f.b), f.b, "GET", file)).toEqual(bytes);
  // A valid foreign proof grants neither access through its own route nor
  // access to the owner's route with an unknown session.
  await expect(mediaBlob(other, outsider, other.a, "GET", file)).rejects.toThrow("forbidden");
  await expect(mediaBlob(other, outsider, other.a, "GET", file, undefined, f.box)).rejects.toThrow("unauthenticated");
});

it("keeps app envelopes recipient-scoped when sibling devices can read uploaded media", async () => {
  const f = await setup(), phone = await f.login(f.a), desktop = await f.login(f.b);
  const upstream = await f.envelope(f.a, 1, "silent");
  await f.box.publish(phone.id, upstream);
  expect(f.box.fetch(desktop.id, 1, f.a.device.id, 0, 100).envelopes).toEqual([]);
  expect(f.box.fetch(phone.id, 1, f.a.device.id, 0, 100).envelopes).toEqual([]);
  expect(f.box.fetch(f.session.id, 1, f.a.device.id, 0, 100).envelopes).toEqual([upstream]);
  expect(() => f.box.erase(desktop.id, 1, f.a.device.id, 1)).toThrow("forbidden");
  expect(f.box.fetch(f.session.id, 1, f.a.device.id, 0, 100).envelopes).toEqual([upstream]);
});

it("does not grant a connector read access to its own device-addressed upload", async () => {
  const f = await setup(), file = randomHex(16), bytes = new Uint8Array(65552).fill(32);
  f.box.reserve(f.session.id, file, 1, f.list.body.devices.map(d => d.id));
  await mediaBlob(f, f.session, f.connector, "PUT", file, bytes);
  await expect(mediaBlob(f, f.session, f.connector, "GET", file)).rejects.toThrow("forbidden");
  for (const who of [f.a, f.b]) {
    const device = await f.login(who);
    expect(await mediaBlob(f, device, who, "GET", file)).toEqual(bytes);
    await expect(mediaBlob(f, device, who, "PUT", file, bytes)).rejects.toThrow("forbidden");
  }
});


it("keeps IDs across epochs and accepts a separate upstream stream", async () => {
  const f = await setup(), e = await f.envelope(); await f.box.publish(f.session.id, e);
  const a = await f.login(f.a), upstream = await f.envelope(f.a, 1, "silent");
  await f.box.publish(a.id, upstream);
  expect(f.box.fetch(f.session.id, 1, f.a.device.id, 0, 100).envelopes).toEqual([upstream]);
  const next = structuredClone(f.list); next.body.epoch = 2; next.body.previous = await digest(C(f.list));
  for (const d of [next.body.connector, ...next.body.devices]) { d.key_id = randomHex(16); d.enc_key = randomHex(32); }
  next.signature = await signature(f.owner.signing, "device-list", { body: next.body, signer: "owner" });
  await f.box.register(f.session.id, next); const current = await f.login();
  const reused = await f.envelope(f.connector, 1, "answer", next); reused.header.id = e.header.id;
  reused.signature = await signature(f.connector.signing, "envelope", { header: reused.header, wraps: reused.wraps, ciphertext: reused.ciphertext });
  await expect(f.box.publish(current.id, reused)).rejects.toThrow("idempotency_conflict");
});

it("routes only signed, current, content-free recovery hints without advancing a stream", async () => {
  const f = await setup();
  const body = { v: 1 as const, binding: f.binding, epoch: 1, list_hash: await digest(C(f.list)), sender: f.a.device.id, id: randomHex(16), code: "stream_reset_required" as const };
  const hint = { body, signature: await signature(f.connector.signing, "recovery", body) };
  expect(await f.box.recovery(f.session.id, hint)).toEqual(hint);
  await expect(f.box.recovery(f.session.id, { ...hint, body: { ...body, epoch: 2 } })).rejects.toThrow();
  expect(f.store.scan("stream:", 10)).toEqual([]);
});

it("erases all binding data in bounded pages and keeps the retired binding pin", async () => {
  const f = await setup(); await f.box.publish(f.session.id, await f.envelope());
  const a = await f.login(f.a); f.box.setPushTarget(a.id, { provider: "fcm", fid: "c" + "a".repeat(21) });
  f.box.deleteBinding(); expect(() => f.box.session(a.id)).toThrow("unauthenticated");
  while (f.box.sweep() === 128) { /* Bound each cleanup transaction. */ }
  expect(f.store.scan("", 10)).toEqual([{ key: "deleted", value: true }]);
  expect(() => f.box.provision({ binding: f.binding, connector: f.connector.device, expires: f.now() + 600000 })).toThrow("downgrade_refused");
});


it("reclaims old-epoch files in bounded restart-safe pages while retaining replay receipts", async () => {
  const f = await setup(), targets = f.list.body.devices.map(d => d.id);
  const files = Array.from({ length: 128 }, () => randomHex(16)).sort();
  for (const file of files) f.box.reserve(f.session.id, file, file === files[0] ? 140 : 1, targets);
  // More chunks than one maintenance page, including a partially uploaded file.
  for (let i = 0; i < 140; i++) f.store.put(`blob:${files[0]}:${String(i).padStart(16, "0")}`, "aa");
  const next = structuredClone(f.list);
  next.body.epoch = 2; next.body.previous = await digest(C(f.list));
  for (const d of [next.body.connector, ...next.body.devices]) { d.key_id = randomHex(16); d.enc_key = randomHex(32); }
  next.signature = await signature(f.owner.signing, "device-list", { body: next.body, signer: "owner" });
  await f.box.register(f.session.id, next);
  const fresh = await f.login();
  let box = new Mailbox(f.store, f.now);
  expect(box.reclaimOldFiles()).toBe(128);
  expect(f.store.scan("blob:", 200)).toHaveLength(12);
  // Credit stays charged until old ciphertext has actually left storage.
  expect(f.store.get("usage")).toMatchObject({ files: 128, reserved: 267 * 65552 });
  box = new Mailbox(f.store, f.now);
  const scan = vi.spyOn(f.store, "scan");
  for (let i = 0; i < 12; i++) { box.sweep(); box = new Mailbox(f.store, f.now); }
  expect(scan.mock.calls.filter(([prefix]) => prefix === "reservation:" || prefix === "blob:").every(([, limit]) => limit <= 128)).toBe(true);
  scan.mockRestore();
  expect(f.store.scan("reservation:", 200)).toEqual([]);
  expect(f.store.scan("blob:", 200)).toEqual([]);
  expect(f.store.get("usage")).toMatchObject({ files: 0, reserved: 0, fileReceipts: 128 });
  expect(() => box.reserve(fresh.id, files[0]!, 1, targets)).toThrow("idempotency_conflict");
  expect(box.reserve(fresh.id, randomHex(16), 1, targets)).toEqual({ type: "blob_reserved" });
  const third = structuredClone(next);
  third.body.epoch = 3; third.body.previous = await digest(C(next));
  for (const d of [third.body.connector, ...third.body.devices]) { d.key_id = randomHex(16); d.enc_key = randomHex(32); }
  third.signature = await signature(f.owner.signing, "device-list", { body: third.body, signer: "owner" });
  await box.register(fresh.id, third);
  box.reclaimOldFiles(); // Finish the empty chunk phase before testing rollback.
  const before = f.store.get("usage"), put = f.store.put.bind(f.store);
  const failure = vi.spyOn(f.store, "put").mockImplementation((key, value, expires) => {
    if (key === "file-cleanup:v1") throw Error("synthetic_storage_failure");
    put(key, value, expires);
  });
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  try {
    expect(() => box.sweep()).toThrow("synthetic_storage_failure");
    expect(logs.mock.calls).toContainEqual([JSON.stringify({ code: "cloud.mailbox_file_cleanup.failed", errorType: "StorageError", errorCode: "temporarily_unavailable" })]);
    expect(JSON.stringify(logs.mock.calls)).not.toContain("synthetic_storage_failure");
  } finally { failure.mockRestore(); logs.mockRestore(); }
  expect(f.store.get("usage")).toEqual(before);
  expect(f.store.scan("reservation:", 200)).toHaveLength(1);
  for (let i = 0; i < 4; i++) box.sweep();
  expect(f.store.get("usage")).toMatchObject({ files: 0, reserved: 0, fileReceipts: 129 });
  expect(box.nextAlarm()! - f.now()).toBeGreaterThan(1);
});


it("keeps legacy file clocks until receipt migration has copied them", async () => {
  const f = await setup(), file = randomHex(16), created = f.now();
  f.box.reserve(f.session.id, file, 1, f.list.body.devices.map(d => d.id));
  const next = structuredClone(f.list);
  next.body.epoch = 2; next.body.previous = await digest(C(f.list));
  for (const d of [next.body.connector, ...next.body.devices]) { d.key_id = randomHex(16); d.enc_key = randomHex(32); }
  next.signature = await signature(f.owner.signing, "device-list", { body: next.body, signer: "owner" });
  await f.box.register(f.session.id, next);
  f.advance(3600000);
  f.store.put(`file:${file}`, true);
  f.store.put("usage", { bytes: 0, envelopes: 0, receipts: 0, reserved: 65552, files: 1, fileReceipts: 0 });
  f.store.put("receipt-retention:v1", { phase: 1, after: "", started: f.now() });
  f.box.reclaimOldFiles(); // Chunk phase can finish while the recount is pending.
  expect(f.box.reclaimOldFiles()).toBe(0);
  expect(f.store.get(`reservation:${file}`)).toBeDefined();
  const box = new Mailbox(f.store, f.now); box.sweep();
  expect(f.store.get(`file:${file}`)).toEqual({ created, expires: created + DAY, counted: true });
  expect(f.store.get(`reservation:${file}`)).toBeUndefined();
  expect(f.store.get("usage")).toMatchObject({ reserved: 0, files: 0, fileReceipts: 1 });
});

it("bounds pending challenges per endpoint and binding without locking out a proved reconnect", async () => {
  const f = await setup(), logs = vi.spyOn(console, "log").mockImplementation(() => {});
  try {
    const first = await f.provider.challenge("https://relay.test", f.binding, f.connector.device.id);
    for (let i = 0; i < 63; i++) { f.advance(1); await f.provider.challenge("https://relay.test", f.binding, f.connector.device.id); }
    expect(f.store.scan("challenge:", 65)).toHaveLength(2);
    expect(f.store.get(`challenge:${first.nonce}`)).toBeUndefined();
    expect((await f.login()).endpoint).toBe(f.connector.device.id);
    expect(f.box.session(f.session.id).id).toBe(f.session.id);
    expect(logs.mock.calls.map(([line]) => JSON.parse(String(line)))).toContainEqual(
      expect.objectContaining({ code: "mailbox.auth.pending_retired", reason: "endpoint_limit" }));
  } finally { logs.mockRestore(); }
});

it("caps binding-wide pending challenges across endpoints and reclaims expired work", async () => {
  const f = await setup(8), logs = vi.spyOn(console, "log").mockImplementation(() => {});
  try {
    for (const device of [f.connector.device, ...f.list.body.devices]) {
      for (let i = 0; i < 2; i++) { f.advance(1); await f.provider.challenge("https://relay.test", f.binding, device.id); }
    }
    expect(f.store.scan("challenge:", 65)).toHaveLength(16);
    expect((await f.login(f.a)).endpoint).toBe(f.a.device.id);
    f.advance(60001);
    await f.provider.challenge("https://relay.test", f.binding, f.connector.device.id);
    expect(f.store.scan("challenge:", 65)).toHaveLength(1);
    for (const reason of ["binding_limit", "expired"]) expect(logs.mock.calls.map(([line]) => JSON.parse(String(line)))).toContainEqual(
      expect.objectContaining({ code: "mailbox.auth.pending_retired", reason }));
  } finally { logs.mockRestore(); }
});
