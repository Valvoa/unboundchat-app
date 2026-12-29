// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { Database } from "bun:sqlite";
import { E2EStore } from "../../src/e2e/store";
import { E2EAppTransport } from "../../src/e2e/transport";
import { EncryptedMedia } from "../../src/e2e/media";
import { createIdentity } from "../../src/e2e/pairing";
import { openEnvelope, signList, type Envelope } from "../../src/e2e/wire";
import { hex, publicKey, random } from "../../src/e2e/crypto";
import { processContent } from "../../src/core/content";
import { BlobTransportRefused, type MailboxClient } from "../../src/e2e/mailbox";

test.each([true, false])("media publication releases chunks only after every PUT succeeds; succeeds=%s", async succeeds => {
  const db = new Database(":memory:"), store = new E2EStore(db, random(32));
  const self = createIdentity(), phone = createIdentity(true), binding = "gw-media-publication";
  const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: phone.device.sign_key, connector: self.device, devices: [phone.device] }, "owner", phone.signing);
  store.install(list, list.body.owner_key);
  const media = new EncryptedMedia(store, binding), codes: string[] = [], puts: number[] = [];
  const mailbox: MailboxClient = {
    send: async () => {}, receive: async () => null, close: async () => {},
    blob: async (method, _file, index) => {
      expect(method).toBe("PUT");
      puts.push(index);
      if (!succeeds && index === 1) throw Error("blob_transport_refused");
      return null;
    },
  };
  const transport = new E2EAppTransport(store, binding, self, mailbox, code => codes.push(code), { media });
  try {
    const { manifest } = media.prepare(new Uint8Array(70000), "file.bin", "application/octet-stream");
    const staged = store.entries(binding, "media_chunk").map(row => row.id);
    expect(staged).toHaveLength(2);
    store.put(binding, "media_publication", manifest.file_id, { manifest, ready: false });

    await transport.flushBootstrapSnapshot();

    expect(puts).toEqual([0, 1]);
    expect(store.get(binding, "media_publication", manifest.file_id)).toMatchObject({ manifest, ready: succeeds });
    expect(store.get(binding, "media_manifest", manifest.file_id)).toEqual(manifest);
    expect(codes).toContain(succeeds ? "mailbox_media_upload_ok" : "mailbox_media_backoff");
    expect(store.entries(binding, "media_chunk").map(row => row.id)).toEqual(succeeds ? [] : staged);
  } finally { await transport.close(); store.destroy(); db.close(); }
});

test.each([true, false])("media versions preserve file publication state across transport recreation; inbound=%s", async inbound => {
  const db = new Database(":memory:"), store = new E2EStore(db, random(32));
  const self = createIdentity(), phone = createIdentity(true), binding = "gw-media-versions";
  const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: phone.device.sign_key, connector: self.device, devices: [phone.device] }, "owner", phone.signing);
  store.install(list, list.body.owner_key);
  const media = new EncryptedMedia(store, binding), codes: string[] = [];
  const mailbox = { send: async () => {}, receive: async () => null, close: async () => {} };
  let transport = new E2EAppTransport(store, binding, self, mailbox, code => codes.push(code), { media });
  const manifest = media.prepare(new TextEncoder().encode("private-file-canary"), "file.txt", "text/plain").manifest;
  if (inbound) store.put(binding, "media_origin", manifest.file_id, "app_upload");
  const event: any = { eventId: "created", messageId: "message", gatewayId: binding, channelId: "channel", conversationId: "channel", sequence: 1, createdAt: 1, type: "message_created", direction: inbound ? "app_to_hermes" : "hermes_to_app", content: "", metadata: { version: 2, contentKind: "media", media: { mediaId: manifest.file_id } } };
  const publish = () => transport.publish(processContent({ op: "send", content: event.content }, event));
  try {
    publish();
    const uploaded = { manifest, ready: true, failures: 2, retryAt: null };
    if (!inbound) store.put(binding, "media_publication", manifest.file_id, uploaded);
    for (const id of ["queued", "delivered"]) {
      await transport.close();
      transport = new E2EAppTransport(store, binding, self, mailbox, code => codes.push(code), { media });
      event.eventId = id; event.sequence++; event.type = "message_edited";
      publish(); publish();
    }
    expect(codes.filter(code => code === "media_echo_inbound")).toHaveLength(inbound ? 1 : 0);
    expect(store.get(binding, "media_publication", manifest.file_id)).toEqual(inbound ? null : uploaded);
    const payloads = store.outgoing(binding, self.device.id).map(e => openEnvelope(e, phone.device.id, phone.encryption, list));
    expect(payloads.filter(p => p.operation === "event").map(p => p.body.eventId)).toEqual(["created", "queued", "delivered"]);
    // The frozen client indexes manifests by eventId. Every new event still
    // needs its association, even when its file has already been published.
    expect(payloads.filter(p => p.operation === "media_manifest").map(p => p.body.eventId)).toEqual(["created", "queued", "delivered"]);
    expect(codes.join()).not.toContain("private-file-canary");
  } finally { await transport.close(); store.destroy(); db.close(); }
});

function refusalFixture(binding: string) {
  const db = new Database(":memory:"), store = new E2EStore(db, random(32));
  const self = createIdentity(), phone = createIdentity(true);
  const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: phone.device.sign_key, connector: self.device, devices: [phone.device] }, "owner", phone.signing);
  store.install(list, list.body.owner_key);
  const media = new EncryptedMedia(store, binding), codes: string[] = [], puts: number[] = [], frames: string[] = [];
  const refusals: { index: number; hint: number | null }[] = [];
  const mailbox: MailboxClient = {
    send: async frame => { frames.push(frame.type as string); }, receive: async () => null, close: async () => {},
    blob: async (method, _file, index) => {
      expect(method).toBe("PUT");
      puts.push(index);
      const refusal = refusals[0]?.index === index ? refusals.shift() : undefined;
      if (refusal) throw new BlobTransportRefused(refusal.hint);
      return null;
    },
  };
  let now = 0;
  const clock = { id: "fixture", now: () => now };
  const open = () => new E2EAppTransport(store, binding, self, mailbox, code => codes.push(code), { media, clock });
  // Three sealed chunks, so a refusal on chunk 1 has accepted and later chunks.
  const { manifest } = media.prepare(new Uint8Array(140000), "file.bin", "application/octet-stream");
  expect(manifest.chunks).toBe(3);
  store.put(binding, "media_publication", manifest.file_id, { manifest, ready: false });
  const row = () => store.get<any>(binding, "media_publication", manifest.file_id);
  return { db, store, self, media, codes, puts, frames, refusals, manifest, row, open, advance(ms: number) { now += ms; },
    close() { store.destroy(); db.close(); } };
}

test("a relay 429 on chunk N waits its Retry-After and resumes at N on the same connection", async () => {
  const binding = "gw-media-retry-after", f = refusalFixture(binding), transport = f.open();
  try {
    f.refusals.push({ index: 1, hint: 400000 });
    await transport.flushBootstrapSnapshot();
    expect(f.puts).toEqual([0, 1]);
    expect(f.row()).toMatchObject({ ready: false, failures: 1, retryAfterMs: 400000, retryAt: { remaining: 400000 } });
    expect(f.codes).toContain("mailbox_media_retry_after");
    expect(f.codes).toContain("mailbox_media_backoff");

    // Neither the 15 s backoff nor the 300 s rebase cap shortens the wait.
    // Unrelated publications keep flowing while the file waits.
    const event: any = { eventId: "text", messageId: "message", gatewayId: binding, channelId: "channel", conversationId: "channel", sequence: 1, createdAt: 1, type: "message_created", direction: "hermes_to_app", content: "hello", conversation: {}, metadata: {} };
    f.advance(300000);
    transport.publish(processContent({ op: "send", content: event.content }, event));
    await transport.flushBootstrapSnapshot();
    expect(f.frames.filter(type => type === "publish")).toHaveLength(1);
    f.advance(99999); await transport.flushBootstrapSnapshot();
    expect(f.puts).toEqual([0, 1]);
    expect(f.frames.filter(type => type === "blob_reserve")).toHaveLength(1);

    f.advance(1); await transport.flushBootstrapSnapshot();
    // The same reservation is confirmed again, then upload continues at chunk 1.
    expect(f.frames.filter(type => type === "blob_reserve")).toHaveLength(2);
    expect(f.puts).toEqual([0, 1, 1, 2]);
    expect(f.row()).toMatchObject({ ready: true, failures: 0, retryAt: null, retryAfterMs: null });
    expect(f.codes).toContain("mailbox_media_upload_resumed");
    expect(f.codes.filter(code => code === "mailbox_media_upload_ok")).toHaveLength(1);
    expect(f.store.entries(binding, "media_chunk")).toEqual([]);

    // A ready file is not reserved or uploaded again.
    f.advance(400000); await transport.flushBootstrapSnapshot();
    expect(f.frames.filter(type => type === "blob_reserve")).toHaveLength(2);
    expect(f.puts).toEqual([0, 1, 1, 2]);
  } finally { await transport.close(); f.close(); }
});

test.each([
  ["absent", null, 15000],
  ["shorter than the backoff", 1000, 15000],
])("a refusal with a %s Retry-After keeps the existing backoff", async (_name, hint, wait) => {
  const f = refusalFixture("gw-media-retry-fallback"), transport = f.open();
  try {
    f.refusals.push({ index: 1, hint });
    await transport.flushBootstrapSnapshot();
    expect(f.row()).toMatchObject({ failures: 1, retryAfterMs: hint, retryAt: { remaining: wait } });
    expect(f.codes).toContain("blob_transport_refused");
    expect(f.codes.includes("mailbox_media_retry_after")).toBe(hint !== null);
    f.advance(wait - 1); await transport.flushBootstrapSnapshot();
    expect(f.puts).toEqual([0, 1]);
    f.advance(1); await transport.flushBootstrapSnapshot();
    expect(f.puts).toEqual([0, 1, 1, 2]);
    expect(f.row().ready).toBe(true);
  } finally { await transport.close(); f.close(); }
});

test("a new connection does not reuse upload progress and keeps an unconfirmed chunk", async () => {
  const f = refusalFixture("gw-media-retry-reconnect");
  let transport = f.open();
  try {
    f.refusals.push({ index: 1, hint: 400000 });
    await transport.flushBootstrapSnapshot();
    expect(f.puts).toEqual([0, 1]);
    // Its session no longer proves which relay reservation holds chunk 0.
    await transport.close(); transport = f.open();
    f.refusals.push({ index: 2, hint: null });
    f.advance(400000); await transport.flushBootstrapSnapshot();
    expect(f.puts).toEqual([0, 1, 0, 1, 2]);
    expect(f.codes).not.toContain("mailbox_media_upload_resumed");
    // Chunk 2 was refused: the retry starts there, never after it.
    f.advance(60000); await transport.flushBootstrapSnapshot();
    expect(f.puts).toEqual([0, 1, 0, 1, 2, 2]);
    expect(f.codes.filter(code => code === "mailbox_media_upload_resumed")).toHaveLength(1);
    expect(f.row().ready).toBe(true);
  } finally { await transport.close(); f.close(); }
});

// A publication that can never upload is finished: its row is failed and only
// its own pieces are released. The hosted reservation reply is read once per
// blob_reserve; `conflict` makes it the relay's idempotency_conflict refusal.
function finishFixture(binding: string, quota?: number) {
  const db = new Database(":memory:"), store = new E2EStore(db, random(32), quota);
  const self = createIdentity(), phone = createIdentity(true);
  const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: phone.device.sign_key, connector: self.device, devices: [phone.device] }, "owner", phone.signing);
  store.install(list, list.body.owner_key);
  const media = new EncryptedMedia(store, binding), codes: string[] = [], counts: [string, number][] = [];
  const reserves: string[] = [], puts: string[] = [], published: Envelope[] = [];
  const state = { conflict: false };
  const mailbox: MailboxClient = {
    blobReservationReceipts: true,
    send: async frame => {
      if (frame.type === "blob_reserve") reserves.push(frame.file_id as string);
      if (frame.type === "publish") published.push(frame.envelope as Envelope);
    },
    receive: async () => state.conflict ? { type: "error", code: "idempotency_conflict" } : { type: "blob_reserved" },
    close: async () => {},
    blob: async (method, file, index) => { expect(method).toBe("PUT"); puts.push(`${file}_${index}`); return null; },
  };
  const clock = { id: "fixture", now: () => 0 };
  const open = () => new E2EAppTransport(store, binding, self, mailbox, (code, count) => {
    codes.push(code);
    if (count !== undefined) counts.push([code, count]);
  }, { media, clock });
  const publication = (extra: Record<string, unknown> = {}) => {
    // Two sealed pieces, with the row publish() writes for an agent file.
    const { manifest } = media.prepare(new Uint8Array(70000), "file.bin", "application/octet-stream");
    expect(manifest.chunks).toBe(2);
    store.put(binding, "media_publication", manifest.file_id, { manifest, ready: false, ...extra });
    return manifest;
  };
  const row = (file: string) => store.get<any>(binding, "media_publication", file);
  const pieces = (file: string) => store.entries(binding, "media_chunk").map(entry => entry.id).filter(id => id.startsWith(`${file}_`));
  const count = (code: string) => codes.filter(c => c === code).length;
  // A signed epoch-2 list with rotated keys, as a device-list change installs it.
  const rotate = () => {
    const previous = store.list(binding);
    const rotated = (identity: typeof self) => {
      const encryption = random(32);
      return { encryption, device: { ...identity.device, key_id: hex(random(16)), enc_key: hex(publicKey("X25519", encryption)) } };
    };
    const nextSelf = rotated(self), nextPhone = rotated(phone);
    const next = signList({ ...previous.body, epoch: 2, previous: store.fingerprint(previous), connector: nextSelf.device, devices: [nextPhone.device] }, "owner", phone.signing);
    store.install(next, next.body.owner_key);
    Object.assign(self, nextSelf);
    Object.assign(phone, nextPhone);
  };
  const outgoing = () => store.pendingOutgoing(binding, self.device.id);
  return { store, binding, media, codes, counts, reserves, puts, published, state, open, publication, row, pieces, count, rotate, outgoing,
    close() { store.destroy(); db.close(); } };
}

test("the fifth reservation refusal fails the file and releases its pieces", async () => {
  const f = finishFixture("gw-media-finish-refusal"), transport = f.open();
  try {
    const manifest = f.publication({ permanentFailures: 4 });
    f.state.conflict = true;
    await transport.flushBootstrapSnapshot();
    expect(f.row(manifest.file_id)).toMatchObject({ ready: false, failed: true, permanentFailures: 5 });
    expect(f.pieces(manifest.file_id)).toEqual([]);
    expect(f.codes).toContain("mailbox_media_failed");
    expect(f.counts).toEqual([["mailbox_media_chunks_released", 1]]);
  } finally { await transport.close(); f.close(); }
});

test("a refusal before the fifth keeps the file pending with its pieces", async () => {
  const f = finishFixture("gw-media-finish-not-final"), transport = f.open();
  try {
    const manifest = f.publication({ permanentFailures: 3 });
    f.state.conflict = true;
    await transport.flushBootstrapSnapshot();
    expect(f.row(manifest.file_id)).toMatchObject({ ready: false, failed: false, permanentFailures: 4 });
    expect(f.pieces(manifest.file_id)).toHaveLength(2);
    expect(f.codes).toContain("mailbox_media_backoff");
    expect(f.codes).not.toContain("mailbox_media_chunks_released");
  } finally { await transport.close(); f.close(); }
});

test("a fifth local media_incomplete with no piece left releases nothing", async () => {
  const f = finishFixture("gw-media-finish-incomplete"), transport = f.open();
  try {
    const manifest = f.publication({ permanentFailures: 4 });
    for (const id of f.pieces(manifest.file_id)) f.store.remove(f.binding, "media_chunk", id);
    await transport.flushBootstrapSnapshot();
    expect(f.row(manifest.file_id)).toMatchObject({ ready: false, failed: true, permanentFailures: 5 });
    expect(f.codes).toContain("media_incomplete");
    expect(f.codes).toContain("mailbox_media_failed");
    expect(f.codes).not.toContain("mailbox_media_chunks_released");
  } finally { await transport.close(); f.close(); }
});

test("an agent file sent offline before a device-list change fails once on reconnect", async () => {
  const f = finishFixture("gw-media-finish-stale-epoch");
  let transport = f.open();
  try {
    // Offline: the agent's file is staged at epoch 1 and never flushed.
    const a = f.publication();
    await transport.close();
    f.rotate();
    const b = f.publication();
    expect(b.epoch).toBe(2);

    transport = f.open();
    await transport.flushBootstrapSnapshot();
    expect(f.row(a.file_id)).toMatchObject({ ready: false, failed: true, retryAt: null, retryAfterMs: null });
    expect(f.reserves).toEqual([b.file_id]);
    expect(f.puts).toEqual([`${b.file_id}_0`, `${b.file_id}_1`]);
    expect(f.pieces(a.file_id)).toEqual([]);
    expect(f.count("mailbox_media_stale_epoch")).toBe(1);
    // The current publication is reserved, uploaded and released as before.
    expect(f.row(b.file_id)).toMatchObject({ ready: true });
    expect(f.pieces(b.file_id)).toEqual([]);
    expect(f.counts.filter(([code]) => code === "mailbox_media_chunks_released")).toEqual([["mailbox_media_chunks_released", 1]]);

    // Neither another flush nor a restart sends or reports the file again.
    await transport.flushBootstrapSnapshot();
    await transport.close();
    transport = f.open();
    await transport.flushBootstrapSnapshot();
    expect(f.reserves).toEqual([b.file_id]);
    expect(f.puts).toEqual([`${b.file_id}_0`, `${b.file_id}_1`]);
    expect(f.count("mailbox_media_stale_epoch")).toBe(1);
    expect(f.count("mailbox_media_chunks_released")).toBe(1);
    expect(f.row(a.file_id)).toMatchObject({ ready: false, failed: true });
    expect(f.count("mailbox_media_upload_ok")).toBe(1);
    expect(f.codes.join()).not.toContain(a.file_id);
  } finally { await transport.close(); f.close(); }
});

test.each([
  "releasable chunks",
  "media_upload",
  "media_origin",
  "no chunks",
] as const)("a stale file under quota pressure keeps queued text moving (%s)", async mode => {
  const f = finishFixture("gw-media-stale-quota", 500000), transport = f.open();
  try {
    const manifest = f.publication();
    const file = manifest.file_id;
    if (mode === "media_upload") f.store.put(f.binding, "media_upload", "phone-action", { input: { manifest }, state: "ready", verified: true });
    if (mode === "media_origin") f.store.put(f.binding, "media_origin", file, "app_upload");
    if (mode === "no chunks") EncryptedMedia.releaseChunks(f.store, f.binding, manifest);
    const pieces = f.pieces(file);
    f.rotate();
    const event = {
      eventId: "created", messageId: "message", gatewayId: f.binding, channelId: "channel",
      conversationId: "channel", sequence: 1, createdAt: 1, type: "message_created",
      direction: "hermes_to_app", content: "queued text",
      metadata: { version: 2, contentKind: "text", textFormat: "plain" },
      conversation: {
        channelId: "channel", conversationId: "channel", gatewayId: f.binding, threadId: null,
        legacyChannelId: null, parentConversationId: null, title: null, origin: "user", jobId: null,
        lifecycle: "active", createdAt: 1, updatedAt: 1, revision: 1,
      },
    } as const;
    transport.publish(processContent({ op: "send", content: event.content }, event));
    const outgoing = f.outgoing();
    expect(outgoing).toHaveLength(1);
    expect(outgoing[0]!.header.epoch).toBe(2);

    // Measure free capacity through the real quota check, including compaction.
    let admitted = 0, refused = f.store.quota + 1;
    while (refused - admitted > 1) {
      const probe = Math.floor((admitted + refused) / 2);
      try { f.store.admit(probe); admitted = probe; }
      catch (error) {
        if (!(error instanceof Error) || error.message !== "storage_overflow") throw error;
        refused = probe;
      }
    }
    f.store.reserve(f.binding, "pressure", admitted - 20);
    f.store.admit(20);
    expect(() => f.store.admit(21)).toThrow("storage_overflow");

    await transport.flushBootstrapSnapshot();
    expect(f.published).toEqual(outgoing);
    const released = mode === "releasable chunks";
    if (released) {
      expect(f.row(file)).toMatchObject({ failed: true });
      expect(f.pieces(file)).toEqual([]);
      expect(f.count("mailbox_media_stale_epoch_storage_overflow")).toBe(0);
    } else {
      expect(f.row(file)).toEqual({ manifest, ready: false });
      expect(f.pieces(file)).toEqual(pieces);
      expect(f.count("mailbox_media_stale_epoch")).toBe(0);
      expect(f.count("mailbox_media_stale_epoch_storage_overflow")).toBe(1);
      expect(f.counts).toEqual([]);
    }
    f.store.releaseReserve(f.binding, "pressure");
    await transport.flushBootstrapSnapshot();
    await transport.flushBootstrapSnapshot();
    expect(f.row(file)).toMatchObject({ ready: false, failed: true, retryAt: null, retryAfterMs: null });
    expect(f.pieces(file)).toEqual(released ? [] : pieces);
    expect(f.count("mailbox_media_stale_epoch")).toBe(1);
    expect(f.counts).toEqual(released ? [["mailbox_media_chunks_released", 1]] : []);
    expect(f.published).toEqual(outgoing);
    expect(f.reserves).toEqual([]);
    expect(f.puts).toEqual([]);
  } finally { await transport.close(); f.close(); }
});

test.each([
  ["earlier list", "media_upload"],
  ["earlier list", "media_origin"],
  ["fifth refusal", "media_upload"],
  ["fifth refusal", "media_origin"],
])("%s keeps the pieces of a file id shared with a phone upload (%s)", async (path, signal) => {
  const f = finishFixture("gw-media-finish-shared"), transport = f.open();
  try {
    const manifest = f.publication(path === "fifth refusal" ? { permanentFailures: 4 } : {});
    // Shape of a store from before 0.2.10: a ready upload row without media_origin.
    if (signal === "media_upload") f.store.put(f.binding, "media_upload", "phone-action", { input: { manifest }, state: "ready", verified: true });
    else f.store.put(f.binding, "media_origin", manifest.file_id, "app_upload");
    if (path === "earlier list") f.rotate();
    else f.state.conflict = true;
    await transport.flushBootstrapSnapshot();
    expect(f.row(manifest.file_id)).toMatchObject({ ready: false, failed: true });
    expect(f.pieces(manifest.file_id)).toHaveLength(2);
    expect(f.codes).not.toContain("mailbox_media_chunks_released");
    expect(f.codes).toContain(path === "earlier list" ? "mailbox_media_stale_epoch" : "mailbox_media_failed");
  } finally { await transport.close(); f.close(); }
});

test("five relay 429 refusals never fail the file or release its pieces", async () => {
  const f = refusalFixture("gw-media-finish-429"), transport = f.open();
  try {
    for (let attempt = 0; attempt < 5; attempt++) {
      if (attempt > 0) f.advance(400000);
      f.refusals.push({ index: 1, hint: 400000 });
      await transport.flushBootstrapSnapshot();
      expect(f.row()).toMatchObject({ ready: false, failed: false, permanentFailures: 0 });
      expect(f.store.entries(f.manifest.binding, "media_chunk")).toHaveLength(3);
    }
    f.advance(400000); await transport.flushBootstrapSnapshot();
    expect(f.row()).toMatchObject({ ready: true });
    expect(f.store.entries(f.manifest.binding, "media_chunk")).toEqual([]);
    expect(f.codes).not.toContain("mailbox_media_chunks_released");
  } finally { await transport.close(); f.close(); }
});
