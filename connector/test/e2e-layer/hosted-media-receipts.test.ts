// SPDX-License-Identifier: MIT
import { expect, test, spyOn, setDefaultTimeout } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { DeliveryStore } from "../../src/core/store";
import { Application } from "../../src/core/application";
import { MediaService } from "../../src/core/media";
import { processContent } from "../../src/core/content";
import { HermesActions } from "../../src/core/hermes-actions";
import { pendingOutbound } from "../../src/core/outbound-replay";
import { E2EStore } from "../../src/e2e/store";
import { E2EAppTransport } from "../../src/e2e/transport";
import { MailboxRejection, receiptFrameLog } from "../../src/e2e/mailbox-receipts";
import { WssMailboxClient } from "../../src/e2e/mailbox";
import { HostedE2ERuntime } from "../../src/e2e/hosted-runtime";
import { ActionLedger, type Checkpoint } from "../../src/e2e/ledger";
import { domain } from "../../src/e2e/wire";
import { createIdentity, PairingSessions, saveIdentity } from "../../src/e2e/pairing";
import { random, canonical, hex, publicKey, C, sha, cat, sign } from "../../src/e2e/crypto";
import { AppDevice } from "../support/app-device";
import { hostedMailbox } from "../support/hosted-mailbox";

// Pairing, receipts and explicit injected retry clocks drive these cases.
// This is only a safety bound for hung I/O, not a media latency assertion.
setDefaultTimeout(120_000);

async function fixture() {
  const host = hostedMailbox(), scratch = join(import.meta.dir, ".scratch"); mkdirSync(scratch, { recursive: true });
  const dir = mkdtempSync(join(scratch, "media-receipts-")), core = new DeliveryStore(dir);
  const binding = core.createBinding("fixture").binding.id, channel = core.binding(binding).root_id;
  const wrapping = random(32); writeFileSync(join(dir, "e2e-wrapping.key"), wrapping, { mode: 0o600 });
  const store = new E2EStore(core.db, wrapping), self = createIdentity(); core.encryptReceipts(store); saveIdentity(store, binding, self);
  const pairing = new PairingSessions(store, binding, self), qr = pairing.offer(host.url, true);
  host.box.provision({ binding, connector: self.device, expires: qr.expires });
  let pairSocket: any;
  let comparing!: () => void;
  const comparisonReady = new Promise<void>(resolve => { comparing = resolve; });
  host.pairing((socket, frame) => {
    pairSocket = socket;
    const envelope = pairing.receive(frame.pair_id, frame.envelope);
    if (pairing.status(qr.pair_id).state === "comparing") comparing();
    if (envelope) socket.send(canonical({ type: "pair", pair_id: frame.pair_id, envelope }));
  });
  const phone = await new AppDevice(host.url, host.cert, binding).init();
  await phone.pair(qr, async sas => {
    await comparisonReady;
    expect(pairing.sas(qr.pair_id)).toBe(sas);
    const envelope = pairing.confirmConsole(qr.pair_id, true);
    if (envelope) pairSocket.send(canonical({ type: "pair", pair_id: qr.pair_id, envelope }));
  });
  let client = await WssMailboxClient.connect(host.url, binding, self, undefined, host.cert, "hosted");
  await client.send({ type: "register", list: store.list(binding) }); await client.receive(); await client.close();
  client = await WssMailboxClient.connect(host.url, binding, self, undefined, host.cert, "hosted"); client.pinEpoch(1);
  await phone.connect();
  store.put(binding, "boot_pair", "current", { state: "paired", secret: null, setup: {} });
  store.put(binding, "boot_registered", "current", true);
  const runtime = await HostedE2ERuntime.start({ dataDir: dir, listen: { host: "127.0.0.1", port: 0 }, e2e: { hosted: { url: host.url, binding, profile: "fixture" } } }, core);
  clearInterval(Reflect.get(runtime, "timer"));
  const app = new Application(core, runtime, new MediaService(core), () => {}); Reflect.set(runtime, "port", app);
  await client.close();
  const realConnect = WssMailboxClient.connect;
  const connect = spyOn(WssMailboxClient, "connect").mockImplementation((url, id, identity, signal, ca, routing) => realConnect(url, id, identity, signal, host.cert, routing));
  try { await Reflect.get(runtime, "activate").call(runtime); } finally { connect.mockRestore(); }
  let transport = Reflect.get(runtime, "transport") as E2EAppTransport;
  const media = transport.services.media!;
  let now = 0; transport.services.clock = { id: "fixture", now: () => now };
  const witness = random(32); let checkpoint: Checkpoint;
  transport.services.ledger = new ActionLedger(store, binding, {
    async mirror(record, previous, hash) {
      const body = { v: 1 as const, binding, ledgerThrough: record.seq, ledgerHash: hash, list_hash: hex(sha(C(store.list(binding)))), epoch: 1 };
      return checkpoint = { body, signature: hex(sign(witness, cat(domain("ledger-checkpoint"), C(body)))) };
    }, async latest() { return checkpoint; },
  }, hex(publicKey("Ed25519", witness)));
  transport.enrollScope(phone.device.id);
  await transport.flush(); await phone.fetch();
  async function request(operation: string, body: any) {
    now += 16000;
    const sent = await phone.send(operation, body); await transport.poll(phone.device.id); await transport.flush(); await phone.fetch();
    return phone.messages.find(m => m.request_id === sent.request_id);
  }
  const delivered: any[] = [], deliveredFiles: Uint8Array[] = [];
  async function dispatch() {
    const row = core.firstQueued(binding); expect(row).not.toBeNull();
    expect(await runtime.dispatchSecure(binding, row!.buffer_id, () => { delivered.push(JSON.parse(row!.frame)); })).toBe(true);
    const frame = delivered.at(-1);
    if (frame.event.media_urls?.length) {
      const id = frame.event.media_urls[0].split("/").at(-1);
      deliveredFiles.push(new Uint8Array(await app.media.downloadStock(binding, id).arrayBuffer()));
    }
    await runtime.acknowledgeSecure(binding, row!.buffer_id);
    if (frame.event.media_urls?.length) {
      // Echo the admitted durable user event, including the original file ID.
      // The previous double only emitted an assistant text reply and missed this path.
      const event = core.message(binding, frame.event.message_id, channel);
      expect(event.direction).toBe("app_to_hermes");
      transport.publish(processContent({ op: "send", content: event.content }, event));
    }
    const reply = new HermesActions(core, app.media, runtime).handle(binding, crypto.randomUUID(), { op: "send", chat_id: channel, content: "engine reply", metadata: {} });
    expect(reply.result.success).toBe(true); transport.publish(reply.delivery!); await transport.flush(); await phone.fetch();
    expect(phone.messages.some(m => m.operation === "event" && m.body.eventId === reply.delivery!.event.eventId && m.body.content === "engine reply")).toBe(true);
  }
  return { host, core, store, binding, channel, phone, self, media, delivered, deliveredFiles, runtime, app,
    get codes() { return core.logs(1000).map(line => JSON.parse(line).code as string); }, request, dispatch,
    get transport() { return transport; },
    advance(ms = 60000) { now += ms; },
    async recreate() {
      const services = transport.services; await transport.close();
      const next = await realConnect(host.url, binding, self, undefined, host.cert, "hosted"); next.pinEpoch(1);
      transport = new E2EAppTransport(store, binding, self, next, code => core.log(code), services); transport.attach(app);
      Reflect.set(runtime, "transport", transport);
    },
    async text() { await request("actions", { type: "send_text", channelId: channel, conversationId: channel, clientMessageId: crypto.randomUUID(), text: "request" }); await dispatch(); },
    async close() { phone.close(); await runtime.close(); await host.close(); store.destroy(); core.close(); rmSync(dir, { recursive: true, force: true }); },
  };
}

async function appUpload(f: Awaited<ReturnType<typeof fixture>>) {
    const { bytes, manifest, sent } = await appSendMedia(f);
    expect(sent.operation).toBe("actions_result");
    return { bytes, manifest };
}

/** The phone's 6000-byte upload; its `send_media` admits the file (adoptVerified). */
async function appSendMedia(f: Awaited<ReturnType<typeof fixture>>) {
    const clientMessageId = crypto.randomUUID(), mediaActionId = hex(random(16));
    // AppDevice.upload uses the embedded reserve fence. Here consume the hosted
    // blob_reserved explicitly, matching HermesE2eGateway.reserveBlob.
    const { mediaSeal } = await import("../support/protocol");
    const { sha } = await import("../support/crypto");
    const bytes = new TextEncoder().encode("x".repeat(6000));
    const manifest = { v: 1 as const, binding: f.binding, epoch: 1, file_id: hex(random(16)), key: hex(random(32)), nonce_prefix: hex(random(8)), size: bytes.length, chunk_size: 65536 as const, chunks: 1, sha256: hex(await sha(bytes)), filename: "message.txt", mime: "text/plain" };
    const intent = { accountGeneration: f.phone.scope.deviceGeneration, gatewayGeneration: f.phone.scope.deviceGeneration, ...f.phone.scope, channelId: f.channel, conversationId: f.channel, clientMessageId, direction: "app_to_hermes", mediaKind: "document", mime: manifest.mime, filename: manifest.filename, size: bytes.length, declaredSha256: manifest.sha256 };
    delete intent.capabilityRevision;
    expect((await f.request("media_intent", { mediaActionId, intent, manifest })).body.state).toBe("in_progress");
    f.phone.socket.send({ type: "blob_reserve", file_id: manifest.file_id, chunks: 1, recipients: [f.self.device.id] }); expect(await f.phone.socket.next()).toEqual({ type: "blob_reserved" });
    await f.phone.blob("PUT", manifest, 0, await mediaSeal(manifest, 0, bytes));
    expect((await f.request("media_status", { mediaActionId })).body.state).toBe("ready");
    const sent = await f.request("actions", { type: "send_media", channelId: f.channel, conversationId: f.channel, clientMessageId, mediaActionId, mediaId: manifest.file_id, mediaKind: "document", caption: "" });
    return { bytes, manifest, sent };
}

test("hosted app text, file upload, engine delivery, then text all receive replies", async () => {
  const f = await fixture();
  try {
    await f.text();
    const { bytes, manifest } = await appUpload(f);
    await f.dispatch(); await f.text();
    expect(f.delivered).toHaveLength(3); expect(f.delivered[1].event.media[0].size).toBe(6000);
    expect(f.deliveredFiles).toEqual([bytes]);
    expect(f.host.frames.filter(r => r.endpoint === f.self.device.id && r.output.type === "error").map(r => ({ type: r.input.type, output: r.output }))).toEqual([
      { type: "wake_subscribe", output: { type: "error", code: "unknown_operation" } },
      { type: "add_code_subscribe", output: { type: "error", code: "unknown_operation" } },
    ]);
    expect(f.codes).toContain("mailbox_wake_unsupported");
    expect(f.codes).toContain("trusted_add_code_relay_disabled");
    expect(f.transport.trustedAddCodeEnabled).toBe(false);
    expect(f.phone.messages.some(m => m.operation === "media_manifest" && m.body.manifest.file_id === manifest.file_id)).toBe(true);
    expect(f.phone.messages.some(m => m.operation === "event" && m.body.direction === "app_to_hermes" && m.body.metadata.media?.mediaId === manifest.file_id)).toBe(true);
    expect(f.host.frames.filter(r => r.endpoint === f.self.device.id && r.input.type === "blob_reserve")).toHaveLength(0);
    expect(f.host.blobs.filter(r => r.endpoint === f.self.device.id && r.method === "PUT")).toHaveLength(0);
    expect(f.store.get(f.binding, "media_publication", manifest.file_id)).toBeNull();
    expect(f.codes).toContain("media_echo_inbound");
    expect(f.codes).not.toContain("mailbox_relay_idempotency_conflict");
    expect(f.codes).not.toContain("mailbox_receipt_mismatch");
  } finally { await f.close(); }
}, 15000);

test("inbound media origin is recovered from existing upload state after restart", async () => {
  const f = await fixture();
  try {
    const { manifest } = await appUpload(f);
    // Simulate a pre-fix store, which has media_upload but no origin marker.
    f.store.remove(f.binding, "media_origin", manifest.file_id);
    await f.recreate(); await f.dispatch(); await f.text();
    expect(f.phone.messages.some(m => m.operation === "media_manifest" && m.body.manifest.file_id === manifest.file_id)).toBe(true);
    expect(f.phone.messages.some(m => m.operation === "event" && m.body.direction === "app_to_hermes" && m.body.metadata.media?.mediaId === manifest.file_id)).toBe(true);
    expect(f.host.frames.filter(r => r.endpoint === f.self.device.id && r.input.type === "blob_reserve")).toHaveLength(0);
    expect(f.host.blobs.filter(r => r.endpoint === f.self.device.id && r.method === "PUT")).toHaveLength(0);
    expect(f.store.get(f.binding, "media_publication", manifest.file_id)).toBeNull();
    expect(f.codes).toContain("media_echo_inbound");
  } finally { await f.close(); }
});

async function agentMedia(f: Awaited<ReturnType<typeof fixture>>, body = "agent file bytes") {
  f.app.media.setOrigin("http://127.0.0.1");
  const response = await f.app.media.uploadStock(f.binding, new Request("http://127.0.0.1/relay/media", { method: "POST", headers: { "content-type": "text/plain", "x-media-filename": "reply.txt", "content-length": String(body.length) }, body }));
  const file = await response.json() as any;
  const reply = new HermesActions(f.core, f.app.media, f.runtime).handle(f.binding, crypto.randomUUID(), { op: "send_media", chat_id: f.channel, source_url: f.app.media.stockUrl(file.id), media_kind: "document", content: "file reply", metadata: {} });
  expect(reply.result.success).toBe(true); f.transport.publish(reply.delivery!);
  return reply.delivery!.event.metadata as any;
}

function stockUpload(f: Awaited<ReturnType<typeof fixture>>, body: string) {
  return f.app.media.uploadStock(f.binding, new Request("http://127.0.0.1/relay/media", { method: "POST", headers: { "content-type": "text/plain", "x-media-filename": "stock.txt", "content-length": String(body.length) }, body }));
}

const overflow = { code: "media_storage_overflow", status: 507 };

function mediaRows(f: Awaited<ReturnType<typeof fixture>>) {
  return f.core.db.query("SELECT COUNT(*) AS rows, COUNT(DISTINCT path) AS paths FROM media WHERE binding_id=?").get(f.binding);
}

test("an encrypted agent file counts as one media object", async () => {
  const f = await fixture();
  try {
    f.core.limits.maxMediaObjects = 2;
    await agentMedia(f);
    expect(mediaRows(f)).toEqual({ rows: 2, paths: 1 });
    expect((await stockUpload(f, "another stock body")).status).toBe(200);
    f.core.limits.maxMediaObjects = 3;
    await appUpload(f);
  } finally { await f.close(); }
});

test("an encrypted agent file counts its bytes once and an exact fit is admitted", async () => {
  const f = await fixture();
  try {
    f.core.limits.maxMediaBytes = 16 + 100;
    await agentMedia(f);
    expect((await stockUpload(f, "s".repeat(100))).status).toBe(200);
    f.core.limits.maxMediaBytes = 16 + 100 + 6000;
    await appUpload(f);
  } finally { await f.close(); }
});

test("the media object limit still refuses stock and phone uploads once full", async () => {
  const f = await fixture();
  try {
    f.core.limits.maxMediaObjects = 1;
    await agentMedia(f);
    await expect(stockUpload(f, "another stock body")).rejects.toMatchObject(overflow);
    const { sent } = await appSendMedia(f);
    expect(sent.operation).not.toBe("actions_result");
    expect(sent.body.code).toBe("media_storage_overflow");
  } finally { await f.close(); }
});

test("the media byte limit still refuses stock and phone uploads that do not fit", async () => {
  const f = await fixture();
  try {
    f.core.limits.maxMediaBytes = 16 + 6000 - 1;
    await agentMedia(f);
    await expect(stockUpload(f, "s".repeat(6000))).rejects.toMatchObject(overflow);
    const { sent } = await appSendMedia(f);
    expect(sent.operation).not.toBe("actions_result");
    expect(sent.body.code).toBe("media_storage_overflow");
  } finally { await f.close(); }
});

test("stock files with equal size and content but different paths count separately", async () => {
  const f = await fixture();
  try {
    const body = "agent file bytes";
    f.core.limits.maxMediaObjects = 2;
    expect((await stockUpload(f, body)).status).toBe(200);
    expect((await stockUpload(f, body)).status).toBe(200);
    await expect(stockUpload(f, body)).rejects.toMatchObject(overflow);
    f.core.limits.maxMediaObjects = 256;
    f.core.limits.maxMediaBytes = 3 * 16;
    expect((await stockUpload(f, body)).status).toBe(200);
    await expect(stockUpload(f, body)).rejects.toMatchObject(overflow);
    expect(mediaRows(f)).toEqual({ rows: 3, paths: 3 });
  } finally { await f.close(); }
});

test("hosted agent media publication and a subsequent text reply both arrive", async () => {
  const f = await fixture();
  try {
    const metadata = await agentMedia(f); await f.transport.flush(); await f.phone.fetch();
    const message = f.phone.messages.find(m => m.operation === "media_manifest" && m.body.manifest.file_id === metadata.media.mediaId);
    expect(message).toBeDefined();
    const { mediaOpen } = await import("../support/protocol");
    const sealed = await f.phone.blob("GET", message.body.manifest, 0);
    const plain = await mediaOpen(message.body.manifest, 0, sealed);
    expect(new TextDecoder().decode(plain)).toBe("agent file bytes");
    const reservations = f.host.frames.filter(r => r.endpoint === f.self.device.id && r.input.type === "blob_reserve" && r.input.file_id === metadata.media.mediaId);
    expect(reservations).toHaveLength(1);
    expect(reservations[0]!.output).toEqual({ type: "blob_reserved" });
    expect(f.host.blobs.filter(r => r.endpoint === f.self.device.id && r.method === "PUT" && r.file === metadata.media.mediaId)).toHaveLength(1);
    expect(f.store.get<any>(f.binding, "media_publication", metadata.media.mediaId).ready).toBe(true);
    expect(f.phone.messages.some(m => m.operation === "event" && m.body.metadata.media?.mediaId === metadata.media.mediaId)).toBe(true);
    expect(f.codes).toContain("mailbox_media_upload_ok");
    await f.text();
  } finally { await f.close(); }
});

test("agent media sent while the hosted transport is down is committed and delivered after activation", async () => {
  const f = await fixture();
  try {
    f.app.media.setOrigin("http://127.0.0.1");
    const response = await f.app.media.uploadStock(f.binding, new Request("http://127.0.0.1/relay/media", { method: "POST", headers: { "content-type": "text/plain", "x-media-filename": "offline.txt", "content-length": "13" }, body: "offline bytes" }));
    const file = await response.json() as any;
    // The pump's catch closes and drops the transport on a relay error.
    await f.transport.close(); Reflect.set(f.runtime, "transport", undefined);
    const reply = new HermesActions(f.core, f.app.media, f.runtime).handle(f.binding, crypto.randomUUID(), { op: "send_media", chat_id: f.channel, source_url: f.app.media.stockUrl(file.id), media_kind: "document", content: "offline file", metadata: {} });
    expect(reply.result.success).toBe(true);
    const mediaId = (reply.delivery!.event.metadata as any).media.mediaId;
    expect(pendingOutbound(f.core, f.binding, 0).some(row => JSON.parse(row.delivery).event.eventId === reply.delivery!.event.eventId)).toBe(true);
    const realConnect = WssMailboxClient.connect;
    const connect = spyOn(WssMailboxClient, "connect").mockImplementation((url, id, identity, signal, ca, routing) => realConnect(url, id, identity, signal, f.host.cert, routing));
    try { await Reflect.get(f.runtime, "activate").call(f.runtime); } finally { connect.mockRestore(); }
    const transport = Reflect.get(f.runtime, "transport") as E2EAppTransport;
    await transport.flush(); await f.phone.fetch();
    const message = f.phone.messages.find(m => m.operation === "media_manifest" && m.body.manifest.file_id === mediaId);
    expect(message).toBeDefined();
    const { mediaOpen } = await import("../support/protocol");
    const plain = await mediaOpen(message.body.manifest, 0, await f.phone.blob("GET", message.body.manifest, 0));
    expect(new TextDecoder().decode(plain)).toBe("offline bytes");
    expect(f.phone.messages.some(m => m.operation === "event" && m.body.metadata.media?.mediaId === mediaId)).toBe(true);
  } finally { await f.close(); }
});

test("a real relay publish quota rejection backs off without reconnect and later text flows", async () => {
  const f = await fixture();
  try {
    f.transport.transient(f.binding, { type: "fixture" });
    const original = f.store.outgoing(f.binding, f.self.device.id).at(-1)!;
    const usage = f.host.storage.get("usage"); f.host.storage.put("usage", { ...usage, bytes: 268435456 });
    await f.transport.flush();
    const attempts = () => f.host.frames.filter(r => r.input.type === "publish" && r.input.envelope.header.id === original.header.id);
    expect(attempts()).toHaveLength(1);
    expect(attempts()[0]!.output).toEqual({ type: "error", code: "quota_exceeded" });
    expect(f.codes).toContain("mailbox_relay_quota_exceeded"); expect(f.codes).toContain("mailbox_publish_backoff");
    expect(f.codes).not.toContain("mailbox_receipt_mismatch");
    await f.transport.flush(); expect(attempts()).toHaveLength(1);
    f.host.storage.put("usage", usage); f.advance(); await f.transport.flush();
    expect(attempts()).toHaveLength(2); expect(attempts()[1]!.input.envelope).toEqual(original);
    await f.text();
  } finally { await f.close(); }
});

test("a conflicting media reservation fails after five spaced retries without blocking text", async () => {
  const f = await fixture();
  try {
    const metadata = await agentMedia(f), id = metadata.media.mediaId;
    const connections = () => f.host.frames.filter(r => r.endpoint === f.self.device.id && r.input.type === "auth").length;
    const connected = connections();
    // Exercise the relay's real uploader/recipient ownership conflict.
    f.phone.socket.send({ type: "blob_reserve", file_id: id, chunks: 1, recipients: [f.self.device.id] });
    expect(await f.phone.socket.next()).toEqual({ type: "blob_reserved" });
    const attempts = () => f.host.frames.filter(r => r.endpoint === f.self.device.id && r.input.type === "blob_reserve" && r.input.file_id === id);
    const waits = [15000, 60000, 300000, 300000];
    for (let i = 1; i <= 5; i++) {
      if (i === 1) await f.text(); else await f.transport.flush();
      expect(attempts()).toHaveLength(i);
      expect(attempts().at(-1)!.output).toEqual({ type: "error", code: "idempotency_conflict" });
      expect(f.store.get<any>(f.binding, "media_publication", id).failures).toBe(i);
      await f.transport.flush(); expect(attempts()).toHaveLength(i);
      if (i < 5) {
        f.advance(waits[i - 1]! - 1); await f.transport.flush(); expect(attempts()).toHaveLength(i);
        f.advance(1);
      }
    }
    expect(connections()).toBe(connected);
    expect(f.store.get<any>(f.binding, "media_publication", id).failed).toBe(true);
    expect(f.codes).toContain("mailbox_media_failed");
    expect(f.codes).toContain("mailbox_relay_idempotency_conflict");
    // HEAD's immediate queueing order remains: manifest, media event, then text.
    const messages = f.phone.messages.filter(m => m.operation === "event");
    expect(messages[0].body.metadata.media.mediaId).toBe(id);
    expect(messages[1].body.content).toBe("engine reply");
    await f.recreate(); f.advance(300000); await f.text(); expect(attempts()).toHaveLength(5);
    expect(f.core.logs(1000).map(line => JSON.parse(line))).toContainEqual(expect.objectContaining({ code: "mailbox_retry_state_restored", count: 1 }));
    expect(f.codes).not.toContain("mailbox_receipt_mismatch");
  } finally { await f.close(); }
});

test("transient reservation rejection retries successfully while text flows in the same flush", async () => {
  const f = await fixture();
  try {
    const metadata = await agentMedia(f), id = metadata.media.mediaId;
    f.host.fault((endpoint, input) => endpoint === f.self.device.id && input.type === "blob_reserve" ? { type: "error", code: "temporarily_unavailable" } : undefined);
    await f.text();
    expect(f.store.get<any>(f.binding, "media_publication", id).failures).toBe(1);
    await f.recreate(); f.host.fault();
    await f.transport.flush(); expect(f.store.get<any>(f.binding, "media_publication", id).ready).toBe(false);
    f.advance(15000); await f.transport.flush();
    expect(f.store.get<any>(f.binding, "media_publication", id).ready).toBe(true);
    expect(f.codes).toContain("mailbox_relay_temporarily_unavailable");
    expect(f.codes).toContain("mailbox_media_upload_ok");
  } finally { await f.close(); }
});

test("a relay 429 on chunk N waits its Retry-After and resumes at N on the same reservation", async () => {
  const f = await fixture();
  try {
    const body = "agent file bytes ".repeat(8000), metadata = await agentMedia(f, body), id = metadata.media.mediaId;
    let refused = false;
    f.host.blobFault((endpoint, method, file, index) => {
      if (endpoint !== f.self.device.id || method !== "PUT" || file !== id || index !== 1 || refused) return undefined;
      refused = true; return new Response(null, { status: 429, headers: { "retry-after": "400" } });
    });
    await f.text();
    const puts = () => f.host.blobs.filter(r => r.endpoint === f.self.device.id && r.method === "PUT" && r.file === id).map(r => r.index);
    const reservations = () => f.host.frames.filter(r => r.endpoint === f.self.device.id && r.input.type === "blob_reserve" && r.input.file_id === id);
    expect(puts()).toEqual([0, 1]);
    expect(f.store.get<any>(f.binding, "media_publication", id)).toMatchObject({ failures: 1, retryAfterMs: 400000, retryAt: { remaining: 400000 } });
    expect(f.codes).toContain("mailbox_media_retry_after");
    // Text keeps flowing while the file waits past the 300 s backoff cap.
    f.advance(399999 - 16000); await f.text(); expect(puts()).toEqual([0, 1]);
    f.advance(1); await f.transport.flush();
    expect(puts()).toEqual([0, 1, 1, 2]);
    expect(reservations().map(r => r.output)).toEqual([{ type: "blob_reserved" }, { type: "blob_reserved" }]);
    expect(f.store.get<any>(f.binding, "media_publication", id).ready).toBe(true);
    expect(f.codes).toContain("mailbox_media_upload_resumed");
    await f.phone.fetch();
    const manifest = f.store.get<any>(f.binding, "media_manifest", id);
    const { mediaOpen } = await import("../support/protocol");
    const chunks: Uint8Array[] = [];
    for (let index = 0; index < manifest.chunks; index++) chunks.push(await mediaOpen(manifest, index, await f.phone.blob("GET", manifest, index)));
    expect(Buffer.concat(chunks).toString()).toBe(body);
    expect(f.phone.messages.filter(m => m.operation === "media_manifest" && m.body.manifest.file_id === id)).toHaveLength(1);
  } finally { await f.close(); }
});

test("a relay 429 on an incoming piece answers media_incomplete with its wait and resumes at that piece", async () => {
  const f = await fixture();
  try {
    const { mediaSeal } = await import("../support/protocol");
    const { sha } = await import("../support/crypto");
    const bytes = new TextEncoder().encode("y".repeat(65536 * 2 + 6000)), mediaActionId = hex(random(16));
    const manifest = { v: 1 as const, binding: f.binding, epoch: 1, file_id: hex(random(16)), key: hex(random(32)), nonce_prefix: hex(random(8)), size: bytes.length, chunk_size: 65536 as const, chunks: 3, sha256: hex(await sha(bytes)), filename: "large.txt", mime: "text/plain" };
    const intent = { accountGeneration: f.phone.scope.deviceGeneration, gatewayGeneration: f.phone.scope.deviceGeneration, ...f.phone.scope, channelId: f.channel, conversationId: f.channel, clientMessageId: crypto.randomUUID(), direction: "app_to_hermes", mediaKind: "document", mime: manifest.mime, filename: manifest.filename, size: bytes.length, declaredSha256: manifest.sha256 };
    delete intent.capabilityRevision;
    expect((await f.request("media_intent", { mediaActionId, intent, manifest })).body.state).toBe("in_progress");
    f.phone.socket.send({ type: "blob_reserve", file_id: manifest.file_id, chunks: 3, recipients: [f.self.device.id] }); expect(await f.phone.socket.next()).toEqual({ type: "blob_reserved" });
    for (let index = 0; index < 3; index++) await f.phone.blob("PUT", manifest, index, await mediaSeal(manifest, index, bytes.slice(index * 65536, Math.min(bytes.length, (index + 1) * 65536))));
    const gets = () => f.host.blobs.filter(r => r.endpoint === f.self.device.id && r.method === "GET" && r.file === manifest.file_id).map(r => r.index);
    let refusal: (() => Response) | undefined = () => new Response(null, { status: 429, headers: { "retry-after": "7" } });
    f.host.blobFault((endpoint, method, file, index) => endpoint === f.self.device.id && method === "GET" && file === manifest.file_id && index === 1 ? refusal?.() : undefined);
    const limited = await f.request("media_status", { mediaActionId });
    expect(limited.operation).toBe("error");
    expect(limited.body).toEqual({ code: "media_incomplete", retry_after_ms: 7000 });
    expect(f.codes).toContain("media_incomplete");
    expect(gets()).toEqual([0, 1]);
    expect(f.store.get(f.binding, "media_chunk", `${manifest.file_id}_0`)).not.toBeNull();
    expect(f.store.get(f.binding, "media_chunk", `${manifest.file_id}_1`)).toBeNull();
    // Other refusals of the same piece keep the final reply.
    for (const response of [() => new Response(null, { status: 503, headers: { "retry-after": "7" } }), () => new Response(null, { status: 429 })]) {
      refusal = response;
      expect((await f.request("media_status", { mediaActionId })).body).toEqual({ code: "blob_transport_refused", retry_after_ms: null });
    }
    expect(gets()).toEqual([0, 1, 1, 1]);
    refusal = undefined;
    const ready = await f.request("media_status", { mediaActionId });
    expect(ready.body).toMatchObject({ state: "ready", verifiedSha256: manifest.sha256 });
    expect(gets()).toEqual([0, 1, 1, 1, 1, 2]);
  } finally { await f.close(); }
});

test("a blob PUT refusal backs off without reconnect and succeeds when accepted", async () => {
  const f = await fixture();
  try {
    const metadata = await agentMedia(f), id = metadata.media.mediaId;
    const connections = f.host.frames.filter(r => r.endpoint === f.self.device.id && r.input.type === "auth").length;
    f.host.blobFault((endpoint, method) => endpoint === f.self.device.id && method === "PUT" ? 503 : undefined);
    await f.text();
    const puts = () => f.host.blobs.filter(r => r.endpoint === f.self.device.id && r.method === "PUT");
    expect(puts()).toHaveLength(1);
    expect(f.store.get<any>(f.binding, "media_publication", id).failures).toBe(1);
    expect(f.codes).toContain("blob_transport_refused"); expect(f.codes).toContain("mailbox_media_backoff");
    f.advance(14999); await f.transport.flush(); expect(puts()).toHaveLength(1);
    f.advance(1); await f.transport.flush(); expect(puts()).toHaveLength(2);
    expect(f.store.get<any>(f.binding, "media_publication", id).failures).toBe(2);
    f.host.blobFault(); f.advance(59999); await f.transport.flush(); expect(puts()).toHaveLength(2);
    f.advance(1); await f.transport.flush(); expect(puts()).toHaveLength(3);
    expect(f.store.get<any>(f.binding, "media_publication", id).ready).toBe(true);
    expect(f.codes).toContain("mailbox_media_upload_ok");
    expect(f.host.frames.filter(r => r.endpoint === f.self.device.id && r.input.type === "auth")).toHaveLength(connections);
    const manifest = f.store.get<any>(f.binding, "media_manifest", id);
    const { mediaOpen } = await import("../support/protocol");
    expect(new TextDecoder().decode(await mediaOpen(manifest, 0, await f.phone.blob("GET", manifest, 0)))).toBe("agent file bytes");
  } finally { await f.close(); }
});

test("missing media chunks fail after five attempts and never abort envelope publication", async () => {
  const f = await fixture();
  try {
    const metadata = await agentMedia(f), id = metadata.media.mediaId;
    f.store.remove(f.binding, "media_chunk", `${id}_0`);
    await f.text();
    for (const wait of [15000, 60000, 300000, 300000]) { f.advance(wait); await f.transport.flush(); }
    expect(f.store.get<any>(f.binding, "media_publication", id).failed).toBe(true);
    expect(f.store.get<any>(f.binding, "media_publication", id).failures).toBe(5);
    expect(f.codes).toContain("media_incomplete"); expect(f.codes).toContain("mailbox_media_failed");
    expect(f.codes).not.toContain("mailbox_receipt_mismatch");
  } finally { await f.close(); }
});

test("publish rejections preserve the cursor and persisted backoff across reconnects, then resume", async () => {
  const f = await fixture();
  try {
    f.transport.transient(f.binding, { type: "fixture" });
    const original = f.store.outgoing(f.binding, f.self.device.id).at(-1)!;
    f.transport.transient(f.binding, { type: "later" });
    const later = f.store.outgoing(f.binding, f.self.device.id).at(-1)!;
    const attempts = (id = original.header.id) => f.host.frames.filter(r => r.input.type === "publish" && r.input.envelope.header.id === id);
    const connections = () => f.host.frames.filter(r => r.endpoint === f.self.device.id && r.input.type === "auth").length;
    const connected = connections();
    f.host.fault((endpoint, input) => endpoint === f.self.device.id && input.type === "publish" && input.envelope.header.id === original.header.id ? { type: "error", code: "temporarily_unavailable" } : undefined);
    // Even more than five definitive rejections must remain recoverable.
    for (let i = 1; i <= 6; i++) {
      await f.transport.flush(); expect(attempts()).toHaveLength(i); expect(attempts(later.header.id)).toHaveLength(0);
      expect(connections()).toBe(connected + (i >= 2 ? 1 : 0));
      expect(f.store.get(f.binding, "publish_retry_at")).not.toBeNull();
      if (i === 1) await f.recreate();
      const count = f.host.frames.filter(r => r.input.type === "publish").length;
      // Reconnect replays unacknowledged earlier successes, resetting the delay.
      const wait = i <= 2 ? 15000 : i === 3 ? 60000 : 300000;
      f.advance(wait - 1); await f.transport.flush();
      expect(f.host.frames.filter(r => r.input.type === "publish")).toHaveLength(count);
      f.advance(1);
    }
    f.host.fault(); await f.transport.flush(); await f.phone.fetch();
    expect(attempts()).toHaveLength(7); expect(attempts(later.header.id)).toHaveLength(1);
    expect(attempts().every(row => canonical(row.input.envelope) === canonical(original))).toBe(true);
    expect(f.store.get(f.binding, "publish_retry_at")).toBeNull();
    await f.transport.flush(); expect(attempts()).toHaveLength(7); // Success advanced the cursor.
    expect(f.codes).toContain("mailbox_publish_backoff");
    expect(f.codes).toContain("mailbox_retry_state_restored");
    expect(f.codes).not.toContain("mailbox_receipt_mismatch");
    expect(f.codes.some(code => code.includes("quarantin"))).toBe(false);
    // Success also resets the failure count to the first 15-second delay.
    f.transport.transient(f.binding, { type: "reset" });
    f.host.fault((endpoint, input) => endpoint === f.self.device.id && input.type === "publish" ? { type: "error", code: "quota_exceeded" } : undefined);
    await f.transport.flush();
    expect(f.store.get<any>(f.binding, "publish_retry_at").failures).toBe(1);
    expect(f.store.get<any>(f.binding, "publish_retry_at").wait.remaining).toBe(15000);
    f.host.fault(); f.advance(15000); await f.transport.flush(); await f.text();
  } finally { await f.close(); }
});


test("restart reports persisted media and publish retry state once after ops rotation", async () => {
  const f = await fixture();
  try {
    await agentMedia(f);
    f.host.blobFault(() => 503);
    f.host.fault((endpoint, input) => endpoint === f.self.device.id && input.type === "publish" ? { type: "error", code: "quota_exceeded" } : undefined);
    await f.transport.flush();
    f.core.db.exec("DELETE FROM ops"); // Model the original failure having rotated out.
    await f.recreate(); f.transport.attach(f.app);
    const summary = f.core.logs(1000).map(line => JSON.parse(line)).filter(line => line.code === "mailbox_retry_state_restored");
    expect(summary).toHaveLength(1); expect(summary[0].count).toBe(2);
    expect(Object.keys(summary[0]).sort()).toEqual(["at", "code", "count"]);
  } finally { await f.close(); }
});

test("receipt diagnostics and rejection codes contain allowlisted tokens only", () => {
  const codes: string[] = [], log = (code: string) => codes.push(code);
  receiptFrameLog({ type: "error", code: "idempotency_conflict" }, log);
  receiptFrameLog({ type: "batch", payload: "private-content" }, log);
  receiptFrameLog({ type: "private-content" }, log);
  receiptFrameLog({ type: "error", code: "private-content" }, log);
  receiptFrameLog({ type: "__proto__" }, log);
  receiptFrameLog({ type: "error", code: "constructor" }, log);
  receiptFrameLog(null, log);
  expect(codes).toEqual(["mailbox_receipt_frame_error", "mailbox_relay_idempotency_conflict", "mailbox_receipt_frame_batch", "mailbox_receipt_frame_other", "mailbox_receipt_frame_error", "mailbox_relay_other", "mailbox_receipt_frame_other", "mailbox_receipt_frame_error", "mailbox_relay_other", "mailbox_receipt_frame_other"]);
  expect(MailboxRejection.read({ type: "error", code: "idempotency_conflict" })?.code).toBe("idempotency_conflict");
  expect(MailboxRejection.read({ type: "error", code: "private-content" })?.code).toBe("other");
  for (const frame of [null, [], { type: "error" }, { type: "error", code: 1 }, { type: "error", code: "forbidden", payload: "private-content" }]) expect(MailboxRejection.read(frame)).toBeUndefined();
  expect(codes.join()).not.toContain("private-content");
});

test.each([
  { type: "error", code: "private-content", extra: "private-content" },
  { type: "batch", envelopes: [] },
])("unexpected hosted receipt closes the socket and logs only its reviewed type: %j", async frame => {
  const f = await fixture();
  try {
    f.transport.transient(f.binding, { type: "fixture" });
    f.host.fault((endpoint, input) => endpoint === f.self.device.id && input.type === "publish" ? frame : undefined);
    await expect(f.transport.flush()).rejects.toThrow("mailbox_receipt_mismatch");
    expect(f.codes).toContain("mailbox_receipt_mismatch");
    expect(f.codes).toContain(frame.type === "error" ? "mailbox_receipt_frame_error" : "mailbox_receipt_frame_batch");
    if (frame.type === "error") expect(f.codes).toContain("mailbox_relay_other");
    expect(f.codes.join()).not.toContain("private-content");
    await expect(f.transport.flush()).rejects.toThrow("mailbox_closed");
  } finally { await f.close(); }
});


test("an unknown relay rejection is sanitized and does not block the next media row", async () => {
  const f = await fixture();
  try {
    const files = [(await agentMedia(f)).media.mediaId, (await agentMedia(f)).media.mediaId].sort();
    f.host.fault((endpoint, input) => endpoint === f.self.device.id && input.type === "blob_reserve" && input.file_id === files[0] ? { type: "error", code: "private-content" } : undefined);
    await f.text();
    expect(f.store.get<any>(f.binding, "media_publication", files[0]).failures).toBe(1);
    expect(f.store.get<any>(f.binding, "media_publication", files[1]).ready).toBe(true);
    expect(f.codes).toContain("mailbox_relay_other"); expect(f.codes).toContain("mailbox_media_backoff");
    expect(f.codes.join()).not.toContain("private-content");
    expect(f.codes).not.toContain("mailbox_receipt_mismatch");
    expect(f.host.frames.filter(r => r.endpoint === f.self.device.id && r.input.type === "blob_reserve").map(r => r.input.file_id)).toEqual(files);
  } finally { await f.close(); }
});
