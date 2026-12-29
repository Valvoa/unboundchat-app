// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { Database } from "bun:sqlite";
import { mkdirSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { join } from "node:path";
import { DeliveryStore } from "../../src/core/store";
import { Application } from "../../src/core/application";
import { MediaService } from "../../src/core/media";
import { OpenClawBindings } from "../../src/core/engines";
import { LocalMailbox, WssMailboxClient } from "../../src/e2e/mailbox";
import { startLocalMailbox } from "../../src/e2e/local-server";
import { E2EAppTransport } from "../../src/e2e/transport";
import { E2EStore } from "../../src/e2e/store";
import { ActionLedger, type Checkpoint } from "../../src/e2e/ledger";
import { createIdentity } from "../../src/e2e/pairing";
import { C, cat, hex, publicKey, random, sha, sign } from "../../src/e2e/crypto";
import { domain, signList, type Envelope } from "../../src/e2e/wire";
import { FakeGateway } from "../openclaw/fake-gateway";
import { HostedE2ERuntime } from "../../src/e2e/hosted-runtime";
import { EncryptedMedia } from "../../src/e2e/media";
import { RecoveryManager, recoveryHint } from "../../src/e2e/contracts";

async function until(check: () => boolean) {
  const deadline = performance.now() + 5000;
  while (!check()) {
    if (performance.now() >= deadline) throw Error("fixture_timeout");
    await Bun.sleep(5);
  }
}

// Hang guard only: four minutes leaves ample headroom over the observed 16 s
// contended CI run, including TLS setup and >128 signed WSS publications.
const LONG_STREAM_HANG_GUARD_MS = 240_000;

async function fixture(openclaw = false, receiptTimeoutMs = 15000) {
  const scratch = join(import.meta.dir, ".scratch"); mkdirSync(scratch, { recursive: true });
  const directory = mkdtempSync(join(scratch, "wss-receipts-"));
  const keyPath = join(directory, "key.pem"), certPath = join(directory, "cert.pem");
  const generated = Bun.spawnSync(["openssl", "req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes", "-config", "/dev/null", "-keyout", keyPath, "-out", certPath, "-days", "1", "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1"], { stdout: "ignore", stderr: "ignore" });
  expect(generated.exitCode).toBe(0);
  const tls = { key: readFileSync(keyPath, "utf8"), cert: readFileSync(certPath, "utf8") };
  const core = new DeliveryStore(join(directory, "core")), gateway = openclaw ? new FakeGateway() : undefined;
  const binding = gateway ? core.createOpenClawBinding("fixture", gateway.url).id : core.createBinding("fixture").binding.id;
  const store = new E2EStore(core.db, random(32)), self = createIdentity(), phone = createIdentity(true), owner = random(32);
  const phoneDb = new Database(":memory:"), phoneStore = new E2EStore(phoneDb, random(32));
  const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: hex(publicKey("Ed25519", owner)), connector: self.device, devices: [phone.device] }, "owner", owner);
  store.install(list, list.body.owner_key); phoneStore.install(list, list.body.owner_key); core.encryptReceipts(store);
  const mailboxDb = new Database(":memory:");
  const options = { mailbox: new LocalMailbox(mailboxDb), port: 0, tls, route: (request: Request) => JSON.parse(Buffer.from(request.headers.get("unbound-route")!, "base64url").toString()) };
  const server = startLocalMailbox(options), url = `wss://127.0.0.1:${server.port}/e2e/v1`;
  const mailbox = options.mailbox = new LocalMailbox(mailboxDb, `https://127.0.0.1:${server.port}`);
  const publications: Envelope[] = [];
  let unsolicited: ((frame: any) => void) | undefined, injectedFrame: any;
  let injectedBefore = "publish";
  const subscribe = mailbox.subscribePairOffers.bind(mailbox);
  mailbox.subscribePairOffers = (session, receive) => {
    if (session.endpoint === self.device.id) unsolicited = receive;
    return subscribe(session, receive);
  };
  let hostedBlobReceipts = false;
  let wakeSupport = true;
  let receiptMode: "normal" | "drop" | "wrong_id" | "wrong_hash" | "invalid_shape" | "error" = "normal";
  const frame = mailbox.frame.bind(mailbox);
  mailbox.frame = (session, input) => {
    if (input.type === "wake_subscribe") return wakeSupport ? { extension: "mailbox_wake_v1", type: "wake_ready" } : { type: "error", code: "unknown_operation" };
    const result = frame(session, input);
    // Use the fixture's socket writer so both frames cross the real WSS client.
    if (session.endpoint === self.device.id && input.type === injectedBefore && injectedFrame) {
      unsolicited!(injectedFrame); injectedFrame = undefined;
    }
    if (input.type === "blob_reserve" && hostedBlobReceipts) return { type: "blob_reserved" };
    if (input.type !== "publish" || input.envelope.header.sender !== self.device.id) return result;
    publications.push(structuredClone(input.envelope));
    if (receiptMode === "drop") return null;
    if (receiptMode === "wrong_id") return { ...result, id: "00".repeat(16) };
    if (receiptMode === "wrong_hash") return { ...result, hash: "00".repeat(32) };
    if (receiptMode === "invalid_shape") return { ...result, expires: "invalid" };
    if (receiptMode === "error") return { type: "error", code: "storage_overflow" };
    return result;
  };
  mailbox.provision({ binding, connector: self.device, expires: Date.now() + 600000 });
  let connections = 0;
  const connect = (identity = self) => { connections++; return WssMailboxClient.connect(url, binding, identity, undefined, tls.cert); };
  const boot = await connect(); await boot.send({ type: "register", list }); await boot.receive(); await boot.close();
  const phoneClient = await connect(phone);
  let client = await connect();
  const witnessSeed = random(32);
  let checkpoint: Checkpoint;
  const ledger = new ActionLedger(store, binding, {
    async mirror(record, previous, hash) {
      const body = { v: 1 as const, binding, ledgerThrough: record.seq, ledgerHash: hash, list_hash: hex(sha(C(store.list(binding)))), epoch: 1 };
      checkpoint = { body, signature: hex(sign(witnessSeed, cat(domain("ledger-checkpoint"), C(body)))) }; return checkpoint;
    },
    async latest() { return checkpoint; },
  }, hex(publicKey("Ed25519", witnessSeed)));
  const recovery = new RecoveryManager(store, list, self);
  const makeTransport = () => {
    const transport = new E2EAppTransport(store, binding, self, client, code => core.log(code), { receiptTimeoutMs, recovery, ...(gateway ? { ledger, requireWitness: true } : {}) });
    Object.assign(transport, {
      async dispatchSecure(id: string, buffer: string, send: () => void) {
        const identity = store.get<any>(id, "dispatch", buffer)!;
        if (!await ledger.beginDispatch(identity)) { core.acknowledgeInbound(id, buffer); return false; }
        send(); return true;
      },
      async acknowledgeSecure(id: string, buffer: string) {
        const identity = store.get<any>(id, "dispatch", buffer)!;
        store.transaction(() => { ledger.transition(identity, "acknowledged"); core.acknowledgeInbound(id, buffer); }); await ledger.mirror();
      },
    });
    return transport;
  };
  let transport = makeTransport();
  const feedWaiters = new Set<() => void>();
  const publish = transport.publish.bind(transport);
  transport.publish = delivery => {
    publish(delivery);
    for (const notify of feedWaiters) notify();
  };
  const media = new MediaService(core), app = new Application(core, transport, media, () => {});
  const engines = gateway ? new OpenClawBindings(core, media, transport) : undefined;
  if (engines) app.engines = engines;
  transport.attach(app);
  const scope = transport.enrollScope(phone.device.id), root = core.binding(binding).root_id;
  if (engines) {
    // The connected diagnostic is emitted after the binding state changes.
    const log = core.log.bind(core);
    const connected = new Promise<void>(resolve => {
      core.log = (code, count) => {
        log(code, count);
        if (code === "openclaw_connected") resolve();
      };
    });
    engines.sync(); await connected;
    core.log = log;
  }
  return {
    core, store, phoneStore, self, phone, binding, list, publications, gateway, engines, recovery,
    waitForFeed(through: number) {
      return new Promise<void>(resolve => {
        const notify = () => {
          if (core.number(binding, "feed") < through) return;
          feedWaiters.delete(notify); resolve();
        };
        feedWaiters.add(notify); notify();
      });
    },
    async settleQueue() {
      // poll() joins inbox dispatch; drain() also covers accepted local work.
      await transport.drain();
      for (let row = core.firstQueued(binding); row; row = core.firstQueued(binding)) {
        await engines!.dispatchQueued(app, binding, row);
      }
    },
    get connections() { return connections; },
    inject(frame: any, before = "publish") { injectedFrame = frame; injectedBefore = before; },
    get transport() { return transport; },
    async wakes(receive: (sender: string) => void, supported = true) { wakeSupport = supported; return client.subscribeWakes(receive); },
    emit(value: any) { unsolicited!(value); },
    mode(value: typeof receiptMode) { receiptMode = value; },
    hostedBlobs() {
      // The existing embedded fixture reserves without replying; emulate the
      // hosted reply shape while retaining real WSS and signed HTTPS I/O.
      hostedBlobReceipts = true;
      Object.defineProperty(client, "blobReservationReceipts", { value: true });
      client.pinEpoch(list.body.epoch);
    },
    async recreate() { await transport.close(); client = await connect(); transport = makeTransport(); transport.attach(app); },
    async sendAction() {
      const action = { type: "send_text", channelId: root, conversationId: root, clientMessageId: crypto.randomUUID(), text: "fixture message" };
      const payload = { kind: "app_v3", operation: "actions", request_id: hex(random(16)), scope, body: action, preview: null };
      const envelope = phoneStore.enqueue(binding, phone, payload);
      await phoneClient.send({ type: "publish", envelope }); expect((await phoneClient.receive()).id).toBe(envelope.header.id);
      await transport.poll(phone.device.id);
      const row = core.firstQueued(binding);
      if (engines) {
        // The public OpenClaw response now joins its Gateway confirmation.
        expect(row).toBeNull();
        expect(ledger.state({ binding, root, namespace: "clientMessageId", id: action.clientMessageId })).toBe("acknowledged");
      } else {
        expect(row).not.toBeNull();
        core.acknowledgeInbound(binding, row!.buffer_id);
      }
      return envelope;
    },
    async prepublish() {
      for (const envelope of store.outgoing(binding, self.device.id)) {
        await client.send({ type: "publish", envelope }); await client.receive();
      }
    },
    async acknowledge(envelopes: Envelope[]) {
      let ack;
      for (const envelope of envelopes) ack = phoneStore.receive(envelope, phone).ack;
      const envelope = phoneStore.enqueue(binding, phone, ack);
      await phoneClient.send({ type: "publish", envelope }); await phoneClient.receive();
      await transport.poll(phone.device.id);
    },
    async close() {
      await engines?.close(); await transport.close(); await phoneClient.close(); await gateway?.close();
      await server.stop(true); store.destroy(); phoneStore.destroy(); phoneDb.close(); core.close(); mailboxDb.close();
      rmSync(directory, { recursive: true, force: true });
    },
  };
}

test.each([false, true])("WSS consumes >128 receipts and dispatches the next action, recreated=%s", async recreated => {
  const f = await fixture(true);
  try {
    for (let i = 0; i < 160; i++) f.transport.transient(f.binding, { type: "fixture" });
    const original = f.store.outgoing(f.binding, f.self.device.id);
    if (recreated) { await f.prepublish(); await f.recreate(); f.publications.length = 0; }
    await f.transport.flush();
    await until(() => f.publications.length >= original.length);
    await Bun.sleep(50); // Let queued native WSS frames reach the 128-frame guard on the base.
    await f.sendAction();
    expect(f.gateway!.requests.filter(r => r.method === "chat.send")).toHaveLength(1);
    expect(f.publications).toEqual(original);
    // Concurrent operations must not publish twice or steal a fetch response.
    await Promise.all([f.transport.flush(), f.transport.flush(), f.transport.poll(f.phone.device.id)]);
    expect(f.core.db.query("SELECT COUNT(*) AS n FROM queue").get()).toEqual({ n: 0 });
  } finally { await f.close(); }
}, 15000);

test("recreated WSS transport does not resend delivery-ACKed history", async () => {
  const f = await fixture();
  try {
    for (let i = 0; i < 160; i++) f.transport.transient(f.binding, { type: "fixture" });
    await f.transport.flush();
    const original = f.store.outgoing(f.binding, f.self.device.id);
    await f.acknowledge(original);
    await f.recreate(); await f.transport.flush();
    expect(f.publications).toEqual(original);
    f.transport.transient(f.binding, { type: "fixture" });
    await f.transport.flush();
    expect(f.publications.at(-1)).toEqual(f.store.outgoing(f.binding, f.self.device.id).at(-1));
    expect(f.publications).toHaveLength(original.length + 1);
    await f.sendAction();
  } finally { await f.close(); }
}, 15000);

test("OpenClaw long stream over WSS permits exactly one subsequent chat.send", async () => {
  const f = await fixture(true);
  try {
    await f.sendAction();
    const first = f.gateway!.requests.filter(r => r.method === "chat.send");
    expect(first).toHaveLength(1);
    const { sessionKey, idempotencyKey } = first[0]!.params;
    for (let i = 1; i <= 90; i++) f.gateway!.chat(sessionKey, `run-${idempotencyKey}`, "delta", i, { deltaText: "line\n" });
    f.gateway!.chat(sessionKey, `run-${idempotencyKey}`, "final", 91, { deltaText: "done" });
    await f.waitForFeed(92);
    const original = f.store.outgoing(f.binding, f.self.device.id);
    expect(original.length).toBeGreaterThan(128);
    // flush() joins the stored receipt for every signed publication, so all
    // preceding WSS frames have crossed the reader before checking the result.
    await f.transport.flush();
    await f.settleQueue();
    expect(f.publications.slice(0, original.length)).toEqual(original);
    const published = [...f.publications];
    await f.sendAction();
    expect(f.gateway!.requests.filter(r => r.method === "chat.send")).toHaveLength(2);
    // Re-delivery of an accepted action cannot dispatch a third RPC.
    await f.transport.poll(f.phone.device.id);
    await f.settleQueue();
    expect(f.core.firstQueued(f.binding)).toBeNull();
    expect(f.gateway!.requests.filter(r => r.method === "chat.send")).toHaveLength(2);
    expect(f.publications).toEqual(published);
  } finally { await f.close(); }
}, LONG_STREAM_HANG_GUARD_MS);

test("WSS receipt timeout is unknown and reconnect flush resends the identical envelope", async () => {
  const f = await fixture(false, 30);
  try {
    const original = f.store.outgoing(f.binding, f.self.device.id)[0]!;
    f.mode("drop");
    await expect(f.transport.flush()).rejects.toThrow("mailbox_receipt_timeout");
    expect(f.publications).toEqual([original]);
    expect(f.core.logs(100).map(line => JSON.parse(line).code)).toContain("mailbox_receipt_timeout");
    await expect(f.transport.flush()).rejects.toThrow("mailbox_closed");
    f.mode("normal"); await f.recreate(); await f.transport.flush();
    expect(f.publications).toEqual([original, original]);
  } finally { await f.close(); }
});

test.each(["publish", "blob_reserve", "fetch"])("WSS unsolicited recovery before %s reply is processed without reconnect", async before => {
  const f = await fixture();
  try {
    const connections = f.connections, original = f.store.outgoing(f.binding, f.self.device.id);
    const hint = recoveryHint({ v: 1, binding: f.binding, epoch: 1, list_hash: hex(sha(C(f.list))), sender: f.self.device.id, id: hex(random(16)), code: "stream_reset_required" }, f.self.signing);
    if (before === "blob_reserve") {
      f.hostedBlobs();
      const prepared = new EncryptedMedia(f.store, f.binding).prepare(new TextEncoder().encode("fixture media"), "fixture.txt", "text/plain");
      f.store.put(f.binding, "media_publication", prepared.manifest.file_id, { manifest: prepared.manifest, ready: false });
    }
    f.inject({ type: "recovery", hint }, before);
    if (before === "fetch") await f.transport.poll(f.phone.device.id);
    await f.transport.flush();
    // The real recovery manager durably records the hint; it cannot be lost.
    expect(f.recovery.hint(hint)).toBe("duplicate");
    expect(f.publications).toEqual(original);
    expect(f.core.logs(100).map(line => JSON.parse(line).code)).toContain("mailbox_recovery_ok");
    expect(f.core.logs(100).map(line => JSON.parse(line).code)).not.toContain("mailbox_receipt_mismatch");
    await f.sendAction();
    expect(f.connections).toBe(connections);
  } finally { await f.close(); }
});

test("WSS recovery with no stored receipt still times out and retains the identity", async () => {
  const f = await fixture(false, 50);
  try {
    const original = f.store.outgoing(f.binding, f.self.device.id)[0]!;
    const hint = recoveryHint({ v: 1, binding: f.binding, epoch: 1, list_hash: hex(sha(C(f.list))), sender: f.self.device.id, id: hex(random(16)), code: "stream_reset_required" }, f.self.signing);
    f.inject({ type: "recovery", hint }); f.mode("drop");
    await expect(f.transport.flush()).rejects.toThrow("mailbox_receipt_timeout");
    expect(f.recovery.hint(hint)).toBe("duplicate");
    expect(f.core.logs(100).map(line => JSON.parse(line).code)).toContain("mailbox_receipt_timeout");
    f.mode("normal"); await f.recreate(); await f.transport.flush();
    expect(f.publications).toEqual([original, original]);
  } finally { await f.close(); }
});

test("WSS invalid unsolicited recovery is diagnosed and cannot advance the cursor", async () => {
  const f = await fixture();
  try {
    const original = f.store.outgoing(f.binding, f.self.device.id)[0]!;
    const hint = recoveryHint({ v: 1, binding: f.binding, epoch: 1, list_hash: hex(sha(C(f.list))), sender: f.self.device.id, id: hex(random(16)), code: "stream_reset_required" }, random(32));
    f.inject({ type: "recovery", hint });
    await expect(f.transport.flush()).rejects.toThrow("invalid_signature");
    const codes = f.core.logs(100).map(line => JSON.parse(line).code);
    expect(codes).toContain("mailbox_recovery_failed");
    expect(codes).toContain("mailbox_receipt_failed");
    await expect(f.transport.flush()).rejects.toThrow("mailbox_closed");
    await f.recreate(); await f.transport.flush();
    expect(f.publications).toEqual([original, original]);
  } finally { await f.close(); }
});

test("WSS unknown frame between publish and stored reconnects and retries the same identity", async () => {
  const f = await fixture();
  try {
    const connections = f.connections, original = f.store.outgoing(f.binding, f.self.device.id)[0]!;
    f.inject({ type: "unknown_fixture_frame" });
    await expect(f.transport.flush()).rejects.toThrow("mailbox_receipt_mismatch");
    expect(f.core.logs(100).map(line => JSON.parse(line).code)).toContain("mailbox_receipt_mismatch");
    await expect(f.transport.flush()).rejects.toThrow("mailbox_closed");
    await f.recreate(); await f.transport.flush();
    expect(f.connections).toBe(connections + 1);
    expect(f.publications).toEqual([original, original]);
    await f.sendAction();
  } finally { await f.close(); }
});

test.each(["wrong_id", "wrong_hash", "invalid_shape"] as const)("WSS %s receipt cannot advance the cursor", async mode => {
  const f = await fixture();
  try {
    const original = f.store.outgoing(f.binding, f.self.device.id)[0]!;
    f.mode(mode);
    await expect(f.transport.flush()).rejects.toThrow("mailbox_receipt_mismatch");
    expect(f.core.logs(100).map(line => JSON.parse(line).code)).toContain("mailbox_receipt_mismatch");
    await expect(f.transport.flush()).rejects.toThrow("mailbox_closed");
    f.mode("normal"); await f.recreate(); await f.transport.flush();
    expect(f.publications).toEqual([original, original]);
  } finally { await f.close(); }
});

test("a closed WSS receipt reader logs its failure and retains the envelope", async () => {
  const f = await fixture();
  try {
    const original = f.store.outgoing(f.binding, f.self.device.id)[0]!;
    f.mode("drop");
    const outcome = f.transport.flush().then(() => "unexpected_success", error => error.message);
    await until(() => f.publications.length === 1);
    await f.transport.mailbox.close();
    expect(await outcome).toBe("mailbox_closed");
    expect(f.core.logs(100).map(line => JSON.parse(line).code)).toContain("mailbox_receipt_failed");
    f.mode("normal"); await f.recreate(); await f.transport.flush();
    expect(f.publications).toEqual([original, original]);
  } finally { await f.close(); }
});

test("hosted blob reservation receipt is consumed before upload and publication", async () => {
  const f = await fixture();
  try {
    f.hostedBlobs();
    const media = new EncryptedMedia(f.store, f.binding);
    const prepared = media.prepare(new TextEncoder().encode("fixture media"), "fixture.txt", "text/plain");
    f.store.put(f.binding, "media_publication", prepared.manifest.file_id, { manifest: prepared.manifest, ready: false });
    await f.transport.flush();
    expect(f.store.get<any>(f.binding, "media_publication", prepared.manifest.file_id).ready).toBe(true);
    await f.sendAction();
  } finally { await f.close(); }
});

test("hosted reconnect logs retain only reviewed operational reasons", async () => {
  const f = await fixture();
  try {
    const cases = [
      ["mailbox_receipt_timeout", "hosted_reconnect_receipt_timeout"],
      ["mailbox_receipt_mismatch", "hosted_reconnect_receipt_mismatch"],
      ["mailbox_timeout_unknown", "hosted_reconnect_mailbox_timeout"],
      ["mailbox_closed", "hosted_reconnect_mailbox_closed"],
      ["mailbox_unavailable", "hosted_reconnect_mailbox_unavailable"],
      ["limit_exceeded", "hosted_reconnect_limit_exceeded"],
      ["session_expired", "hosted_reconnect_session_expired"],
      ["PRIVATE native error details", "hosted_reconnect_transport_failed"],
    ];
    let closes = 0;
    for (const [error, code] of cases) {
      // Exercise the real scheduler's rejection handler without boot pairing
      // or external networking. Its fields are TypeScript-private, not #fields.
      const runtime = Object.assign(Object.create(HostedE2ERuntime.prototype), {
        core: f.core, chain: Promise.resolve(), stopped: false, queued: false,
        async pump() { throw Error(error); }, transport: {
          cancelMaintenance() {}, async close() { closes++; },
        } satisfies Pick<E2EAppTransport, "close" | "cancelMaintenance">,
      });
      runtime.schedule(); await runtime.chain;
      expect(f.core.logs(100).map(line => JSON.parse(line).code)).toContain(code);
    }
    expect(closes).toBe(cases.length);
    expect(f.core.logs(100).join()).not.toContain("PRIVATE");
  } finally { await f.close(); }
});

test("replay excludes only envelopes delivery-ACKed by every recipient", () => {
  const db = new Database(":memory:"), store = new E2EStore(db, random(32));
  const self = createIdentity(), a = createIdentity(), b = createIdentity(), owner = random(32), binding = "gw-ack-replay";
  const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: hex(publicKey("Ed25519", owner)), connector: self.device, devices: [a.device, b.device].sort((a, b) => a.id.localeCompare(b.id)) }, "owner", owner);
  try {
    store.install(list, list.body.owner_key);
    const envelopes = Array.from({ length: 160 }, () => store.enqueue(binding, self, { kind: "fixture" }));
    const ack = (index: number) => ({ kind: "delivery_ack" as const, epoch: 1, sender: self.device.id, through: index + 1, envelope_id: envelopes[index]!.header.id, envelope_hash: hex(sha(C(envelopes[index]))) });
    store.applyAck(binding, a.device.id, ack(159));
    expect(store.pendingOutgoing(binding, self.device.id)).toEqual(envelopes);
    store.applyAck(binding, b.device.id, ack(129));
    expect(store.pendingOutgoing(binding, self.device.id)).toEqual(envelopes.slice(130));
    expect(store.pendingOutgoing(binding, self.device.id, 150)).toEqual(envelopes.slice(150));
    // Fully delivered wires are reclaimed; lifetime identities and exact ACK
    // receipts still validate retransmissions without authorizing changed proof.
    expect(store.db.query("SELECT COUNT(*) AS n FROM e2e_envelopes").get()).toEqual({ n: 30 });
    expect(store.db.query("SELECT COUNT(*) AS n FROM e2e_ids").get()).toEqual({ n: 160 });
    store.applyAck(binding, b.device.id, ack(129));
    expect(() => store.applyAck(binding, b.device.id, { ...ack(129), envelope_hash: "00".repeat(32) })).toThrow("invalid_ack");
    store.applyAck(binding, b.device.id, ack(159));
    expect(store.pendingOutgoing(binding, self.device.id)).toEqual([]);
    expect(store.outgoing(binding, self.device.id)).toEqual([]);
    for (const device of [a, b]) store.applyAck(binding, device.device.id, ack(159));
    expect(store.through(binding, 1, self.device.id)).toBe(160);
  } finally { store.destroy(); db.close(); }
});

const wake = (sender: string) => ({ extension: "mailbox_wake_v1", sender, type: "wake" });

test.each(["publish", "blob_reserve", "fetch"])("negotiated wake before %s never steals its receipt", async before => {
  const f = await fixture();
  try {
    const received: string[] = [];
    expect(await f.wakes(sender => received.push(sender))).toBe(true);
    if (before === "blob_reserve") {
      f.hostedBlobs();
      const prepared = new EncryptedMedia(f.store, f.binding).prepare(new TextEncoder().encode("fixture"), "fixture.txt", "text/plain");
      f.store.put(f.binding, "media_publication", prepared.manifest.file_id, { manifest: prepared.manifest, ready: false });
    }
    f.inject(wake(f.phone.device.id), before);
    if (before === "fetch") await f.transport.poll(f.phone.device.id);
    await f.transport.flush();
    expect(received).toEqual([f.phone.device.id]);
    await f.sendAction();
  } finally { await f.close(); }
});

test("negotiated idle and repeated wakes bypass even the 128 frame queue", async () => {
  const f = await fixture();
  try {
    let received = 0;
    await f.wakes(() => received++);
    for (let i = 0; i < 160; i++) f.emit(wake(f.phone.device.id));
    await until(() => received === 160);
    await f.transport.flush(); await f.sendAction();
  } finally { await f.close(); }
});

test("wake traffic cannot extend a missing stored receipt deadline", async () => {
  const f = await fixture(false, 120);
  let timer: ReturnType<typeof setInterval> | undefined;
  try {
    let received = 0;
    await f.wakes(() => received++); f.mode("drop");
    timer = setInterval(() => f.emit(wake(f.phone.device.id)), 10);
    const start = performance.now();
    await expect(f.transport.flush()).rejects.toThrow("mailbox_receipt_timeout");
    expect(performance.now() - start).toBeLessThan(500);
    expect(received).toBeGreaterThan(2);
    expect(f.core.logs(100).map(line => JSON.parse(line).code)).toContain("mailbox_receipt_timeout");
  } finally { clearInterval(timer); await f.close(); }
});

test.each(["unnegotiated", "wrong_extension", "extra", "missing", "bad_sender"])("%s wake remains invalid_shape", async kind => {
  const f = await fixture();
  try {
    if (kind !== "unnegotiated") await f.wakes(() => {});
    const value: any = wake(f.phone.device.id);
    if (kind === "wrong_extension") value.extension = "other";
    if (kind === "extra") value.cursor = 1;
    if (kind === "missing") delete value.sender;
    if (kind === "bad_sender") value.sender = "invalid";
    f.inject(value);
    await expect(f.transport.flush()).rejects.toThrow("invalid_shape");
  } finally { await f.close(); }
});

test("old relay unknown_operation consumes only negotiation and keeps the socket", async () => {
  const f = await fixture();
  try {
    const connections = f.connections;
    expect(await f.wakes(() => {}, false)).toBe(false);
    await f.transport.flush(); await f.sendAction();
    expect(f.connections).toBe(connections);
    expect(f.core.logs(100).join()).not.toContain("mailbox_receipt_mismatch");
  } finally { await f.close(); }
});
