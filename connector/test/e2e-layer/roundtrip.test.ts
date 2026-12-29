// SPDX-License-Identifier: MIT
import { test, expect } from "bun:test";
import { Database } from "bun:sqlite";
import { mkdirSync, mkdtempSync, rmSync, readFileSync } from "node:fs";
import { resolve, join } from "node:path";
import * as appCrypto from "../fixtures/protocol/reference/crypto";
import * as app from "../fixtures/protocol/reference/protocol";
import { C, hex, unhex, random, publicKey } from "../../src/e2e/crypto";
import { bootstrapEnvelope, type Identity, type DeviceList, type Envelope } from "../../src/e2e/wire";
import { createIdentity, PairingSessions } from "../../src/e2e/pairing";
import { E2EStore } from "../../src/e2e/store";
import { LocalMailbox } from "../../src/e2e/mailbox";
import { BootstrapMailbox } from "../../src/e2e/bootstrap-mailbox";
import { E2EAppTransport, type SecureAppPort } from "../../src/e2e/transport";
const scratch = resolve(import.meta.dir, ".scratch");
mkdirSync(scratch, { recursive: true, mode: 0o700 });
function fixture() {
  const dir = mkdtempSync(join(scratch, "flow-")), key = random(32), connector = createIdentity(), device = createIdentity(), binding = "gw-loopback";
  let db = new Database(join(dir, "connector.sqlite"));
  let store = new E2EStore(db, key);
  const mailboxDb = new Database(join(dir, "mailbox.sqlite"));
  const mailbox = new LocalMailbox(mailboxDb);
  const owner = random(32), ownerKey = hex(publicKey("Ed25519", owner));
  return { dir, key, connector, device, binding, owner, ownerKey, mailbox, mailboxDb, get store() { return store; }, restart() { db.close(); db = new Database(join(dir, "connector.sqlite")); store = new E2EStore(db, key); }, close() { store.destroy(); db.close(); mailboxDb.close(); rmSync(dir, { recursive: true, force: true }); } };
}
async function pair(f: ReturnType<typeof fixture>): Promise<DeviceList> {
  const session = new PairingSessions(f.store, f.binding, f.connector), qr = session.offer("https://127.0.0.1/e2e/v1");
  f.mailbox.provision({ binding: f.binding, connector: f.connector.device, expires: qr.expires });
  const router = new BootstrapMailbox(f.mailboxDb);
  router.provision({ binding: f.binding, pair_id: qr.pair_id, connector: f.connector.device, expires: qr.expires });
  const receive = (envelope: Envelope) => {
    router.publish({ type: "pair", pair_id: qr.pair_id, envelope });
    const response = session.receive(qr.pair_id, envelope);
    if (response)
      router.publish({ type: "pair", pair_id: qr.pair_id, envelope: response });
    return response;
  };
  const packet = (operation: string, body: unknown) => bootstrapEnvelope(f.binding, { kind: "pair", operation, body }, f.device, f.connector.device);
  const hello = packet("hello", { device: f.device.device, device_nonce: hex(random(32)), owner_key: f.ownerKey });
  const challengeEnvelope = receive(hello)!;
  // The app opens all connector bytes with the frozen reference implementation.
  const bootstrapList: any = { body: { v: 1, binding: f.binding, epoch: 1, connector: f.connector.device, devices: [f.device.device] } };
  const challenge = await app.openEnvelope(challengeEnvelope, f.device.device.id, f.device.encryption, bootstrapList);
  const transcript = challenge.body.transcript, proof = await app.pairing(transcript, unhex(qr.secret), Date.now());
  expect(session.sas.bind(session, qr.pair_id)).toThrow("pair_used");
  receive(packet("proof", { transcript, device_proof: proof.device_proof, connector_proof: challenge.body.connector_proof, device_signature: appCrypto.hex(await appCrypto.sign(f.device.signing, appCrypto.cat(app.domain("pair-transcript"), appCrypto.C(transcript)))), connector_signature: challenge.body.connector_signature }));
  expect(session.sas(qr.pair_id)).toBe(proof.sas);
  receive(packet("confirm", { pair_id: qr.pair_id, transcript_hash: proof.hash, confirmed: true }));
  const candidateEnvelope = session.confirmConsole(qr.pair_id, true)!;
  router.publish({ type: "pair", pair_id: qr.pair_id, envelope: candidateEnvelope });
  const candidate = await app.openEnvelope(candidateEnvelope, f.device.device.id, f.device.encryption, bootstrapList);
  const list = await app.signList(candidate.body.body, "owner", f.owner);
  const commit = packet("commit", { pair_id: qr.pair_id, transcript_hash: proof.hash, list });
  const resultEnvelope = receive(commit)!;
  expect((await app.openEnvelope(resultEnvelope, f.device.device.id, f.device.encryption, bootstrapList)).body).toEqual(list);
  expect(receive(commit)).toEqual(resultEnvelope);
  expect(f.store.get<any>(f.binding, "pair", qr.pair_id).secret).toBeNull();
  const provisional = await f.mailbox.connect(f.binding, f.connector);
  await provisional.send({ type: "register", list });
  await provisional.receive();
  await provisional.close();
  return list;
}
function mockPort(f: ReturnType<typeof fixture>) {
  let calls = 0;
  const deviceId = crypto.randomUUID(), generation = crypto.randomUUID();
  const port = {
    register: () => ({ protocolVersion: 3, deviceId, deviceGeneration: generation, createdAt: Date.now() }),
    profile: (_b: string, _d: string, _g: string, r: any) => ({ protocolVersion: 3, deviceId, deviceGeneration: generation, capabilityRevision: 1, capabilities: r.capabilities }),
    authorize: () => { },
    submitSecure: async (_b: string, _scope: any, action: any, acceptance: any) => f.store.transaction(() => {
      const key = action.answerId ?? action.clientMessageId, old = f.store.get<any>(f.binding, "mock_receipt", key), fingerprint = f.store.fingerprint(acceptance.operation);
      if (old) {
        if (old.fingerprint !== fingerprint)
          throw Error("idempotency_conflict");
        return old.result;
      }
      acceptance.beforeAccept();
      calls++;
      const result = { status: 202, value: { type: "prompt_answer_accepted", answerId: action.answerId } };
      f.store.put(f.binding, "mock_receipt", key, { fingerprint, result });
      return result;
    }),
  } as unknown as SecureAppPort;
  return { port, deviceId, get calls() { return calls; } };
}
// Pairing, durable writes, restart and app-side crypto share this budget; the
// test asserts their results rather than a runner-dependent latency target.
test("full loopback: pair, exchange, approve exact version, reject held stale version, restart, ciphertext-only mailbox", async () => {
  const f = fixture();
  try {
    const list = await pair(f), client = await f.mailbox.connect(f.binding, f.connector), appClient = await f.mailbox.connect(f.binding, f.device), core = mockPort(f), codes: string[] = [];
    let transport = new E2EAppTransport(f.store, f.binding, f.connector, client, c => codes.push(c));
    transport.attach(core.port);
    const scope = transport.enrollScope(f.device.device.id), channel = crypto.randomUUID(), conversation = crypto.randomUUID();
    const review = { binding: f.binding, channelId: channel, conversationId: conversation, promptMessageId: "prompt-message", promptId: "abcdef.12345678", action: { tool: "canary-secret-DO-NOT-STORE-IN-MAILBOX" }, options: [{ id: "yes", label: "Yes" }], owner: scope.deviceId, body: "canary-secret-DO-NOT-STORE-IN-MAILBOX" };
    const old = transport.reviewPrompt(review), version = transport.reviewPrompt({ ...review, body: "Changed review" });
    expect(old).not.toBe(version);
    transport.publish({ event: { eventId: crypto.randomUUID(), gatewayId: f.binding, channelId: channel, conversationId: conversation, content: "canary-secret-DO-NOT-STORE-IN-MAILBOX", metadata: { version: 2, contentKind: "text", textFormat: "plain" } } as any, notify_class: "final", preview: "canary-secret-DO-NOT-STORE-IN-MAILBOX", displayText: "canary-secret-DO-NOT-STORE-IN-MAILBOX", cron: null });
    await transport.flush();
    await appClient.send({ type: "fetch", epoch: 1, sender: f.connector.device.id, after: 0, limit: 100 });
    const initial = await appClient.receive();
    expect(initial.envelopes.length).toBeGreaterThan(0);
    expect((await app.openEnvelope(initial.envelopes[0], f.device.device.id, f.device.encryption, list)).operation).toBe("device_scope");
    let seq = 0;
    const send = async (promptVersion: string, answerId: string) => {
      const payload = { kind: "app_v3", operation: "actions", request_id: hex(random(16)), scope, body: { type: "answer_prompt", channelId: channel, conversationId: conversation, answerId, promptMessageId: review.promptMessageId, promptId: review.promptId, optionId: "yes", promptVersion }, preview: null };
      const header: any = { v: 1, mode: "e2e_v1", binding: f.binding, epoch: 1, sender: f.device.device.id, seq: ++seq, id: hex(random(16)), time: Date.now(), notify_class: "silent", bucket: 2048, nonce: hex(random(12)), recipients: [{ id: f.connector.device.id, key_id: f.connector.device.key_id }] };
      const envelope = await app.buildEnvelope(header, payload, list, f.device.signing);
      await appClient.send({ type: "publish", envelope });
      await appClient.receive();
      return envelope;
    };
    const stale = await send(old, crypto.randomUUID());
    await transport.receive(stale);
    expect(core.calls).toBe(0);
    expect(codes).toContain("prompt_outdated");
    const fresh = await send(version, crypto.randomUUID());
    await transport.receive(fresh);
    expect(core.calls).toBe(1);
    await transport.receive(fresh);
    expect(core.calls).toBe(1);
    f.restart();
    transport = new E2EAppTransport(f.store, f.binding, f.connector, client, c => codes.push(c));
    transport.attach(core.port);
    await transport.receive(fresh);
    expect(core.calls).toBe(1);
    const second = await send(version, crypto.randomUUID());
    await transport.receive(second);
    expect(core.calls).toBe(1);
    await transport.flush();
    await appClient.send({ type: "fetch", epoch: 1, sender: f.connector.device.id, after: 0, limit: 100 });
    const batch = await appClient.receive();
    let accepted = false, receivedCanary = false;
    for (const envelope of batch.envelopes) {
      const payload = await app.openEnvelope(envelope, f.device.device.id, f.device.encryption, list);
      if (payload.operation === "actions_result")
        accepted = true;
      if (payload.operation === "event" && payload.body.content === "canary-secret-DO-NOT-STORE-IN-MAILBOX")
        receivedCanary = true;
    }
    expect(accepted).toBe(true);
    expect(receivedCanary).toBe(true);
    f.mailboxDb.exec("PRAGMA wal_checkpoint(TRUNCATE)");
    expect(readFileSync(join(f.dir, "mailbox.sqlite")).includes(Buffer.from("canary-secret-DO-NOT-STORE-IN-MAILBOX"))).toBe(false);
    await transport.close();
    await appClient.close();
  }
  finally {
    f.close();
  }
}, 30000);
function flipFirstCiphertextByte(ciphertext: string): string {
  const bytes = unhex(ciphertext);
  bytes[0] = bytes[0]! ^ 0x01;
  return hex(bytes);
}

test("tampering changes ciphertext starting with ff", () => {
  expect(flipFirstCiphertextByte("ff1234")).toBe("fe1234");
});

test("mailbox substitution, replay, reorder/drop, rollback and injected device cannot advance stream", async () => {
  const f = fixture();
  try {
    const list = await pair(f), payload = { kind: "app_v3", operation: "protocol", request_id: hex(random(16)), scope: null, body: { maxVersion: 3, accept: [] }, preview: null };
    const envelope = (seq: number) => app.buildEnvelope({ v: 1, mode: "e2e_v1", binding: f.binding, epoch: 1, sender: f.device.device.id, seq, id: hex(random(16)), time: Date.now(), notify_class: "silent", bucket: 1024, nonce: hex(random(12)), recipients: [{ id: f.connector.device.id, key_id: f.connector.device.key_id }] }, payload, list, f.device.signing);
    const first = await envelope(1), second = await envelope(2);
    expect(() => f.store.receive(second, f.connector)).toThrow("sequence_gap");
    const changed = structuredClone(first);
    changed.ciphertext = flipFirstCiphertextByte(changed.ciphertext);
    expect(() => f.store.receive(changed, f.connector)).toThrow("invalid_signature");
    expect(f.store.receive(first, f.connector).duplicate).toBe(false);
    f.restart();
    expect(f.store.receive(first, f.connector).duplicate).toBe(true);
    expect(f.store.receive(second, f.connector).duplicate).toBe(false);
    const replayed=f.store.receive(first,f.connector);expect(replayed.ack.through).toBe(2);expect(replayed.ack.envelope_id).toBe(second.header.id);
    const reuse = await app.buildEnvelope({ ...second.header, seq: 3 }, payload, list, f.device.signing);
    expect(() => f.store.receive(reuse, f.connector)).toThrow("idempotency_conflict");
    const injected = structuredClone(list);
    injected.body.devices.push(createIdentity().device);
    expect(() => f.store.install(injected, f.ownerKey)).toThrow();
    const rollback = structuredClone(first);
    rollback.header.epoch = 0;
    expect(() => f.store.receive(rollback, f.connector)).toThrow();
    expect(f.store.through(f.binding, 1, f.device.device.id)).toBe(2);
  }
  finally {
    f.close();
  }
});
test("CLI private pairing channel returns a QR and erases its secret on expiry", async () => {
  const { startPairingControl, ControlPairingProvider } = await import("../../src/e2e/cli-provider");
  const f = fixture();
  let close: (() => Promise<void>) | undefined;
  try {
    let now = Date.now();
    const sessions = new PairingSessions(f.store, f.binding, f.connector, () => now);
    close = await startPairingControl({ dataDir: f.dir, sessions, url: "https://127.0.0.1/e2e/v1", emit: async () => { }, onError: () => { } });
    const provider = new ControlPairingProvider(), qr = await provider.payload(f.dir);
    expect(qr.mode).toBe("e2e_v1");
    expect((qr.expires as number) - (qr.issued as number)).toBeLessThanOrEqual(600000);
    now = (qr.expires as number) + 1;
    await expect(provider.finish(f.dir, async () => { throw Error("expired_pair_must_not_prompt"); })).rejects.toThrow("pair_cancelled");
    expect(f.store.get<any>(f.binding, "pair", qr.pair_id as string).secret).toBeNull();
  }
  finally {
    await close?.();
    f.close();
  }
});
