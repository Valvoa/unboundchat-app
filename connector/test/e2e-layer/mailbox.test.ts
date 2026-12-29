// SPDX-License-Identifier: MIT
import { expect, setDefaultTimeout, test } from "bun:test";
import { Database } from "bun:sqlite";
import { mkdirSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { join } from "node:path";
import { C, canonical, cat, hex, publicKey, random, sha, sign } from "../../src/e2e/crypto";
import { LocalMailbox, transportProof, WssMailboxClient, type MailboxClient } from "../../src/e2e/mailbox";
import { createIdentity } from "../../src/e2e/pairing";
import { E2EStore } from "../../src/e2e/store";
import { E2EAppTransport } from "../../src/e2e/transport";
import { domain, signList, type Envelope, type Identity } from "../../src/e2e/wire";

// This bound is not the property under test because retirement, replay and persistence are outcomes, while expiry uses the injected mailbox clock.
setDefaultTimeout(120_000);

function setup(persistent = true) {
  const scratch = join(import.meta.dir, ".scratch");
  mkdirSync(scratch, { recursive: true, mode: 0o700 });
  const dir = mkdtempSync(join(scratch, "mailbox-")), path = join(dir, "mailbox.sqlite");
  // Only the no-restart retirement case uses memory; every reopen case keeps real disk commits.
  let db = new Database(persistent ? path : ":memory:"), now = 1700000000000;
  let mailbox = new LocalMailbox(db, "https://127.0.0.1", () => now);
  const endpointDb = new Database(":memory:"), store = new E2EStore(endpointDb, random(32));
  const connector = createIdentity(), owner = createIdentity(), devices = [createIdentity(), createIdentity()].sort((a, b) => a.device.id.localeCompare(b.device.id)), binding = "gw-mailbox-regression";
  const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: owner.device.sign_key, connector: connector.device, devices: devices.map(d => d.device) }, "owner", owner.signing);
  store.install(list, owner.device.sign_key);
  function login(who: Identity = connector) {
    const challenge = mailbox.challenge(binding, who.device.id);
    return mailbox.authenticate(transportProof(challenge, who, mailbox.origin, binding, now), challenge);
  }
  mailbox.provision({ binding, connector: connector.device, expires: now + 600000 });
  mailbox.frame(login(), { type: "register", list });
  return {
    get db() { return db; }, get mailbox() { return mailbox; }, devices, connector, list,
    rotate(before: typeof list, devices: typeof list.body.devices) {
      return signList({
        ...before.body, epoch: before.body.epoch + 1, previous: hex(sha(C(before))),
        connector: { ...before.body.connector, key_id: hex(random(16)), enc_key: hex(publicKey("X25519", random(32))) },
        devices: devices.map(d => ({ ...d, key_id: hex(random(16)), enc_key: hex(publicKey("X25519", random(32))) })).sort((a, b) => a.id.localeCompare(b.id)),
      }, "owner", owner.signing);
    },
    register(list: ReturnType<typeof signList>) { return mailbox.frame(login(), { type: "register", list }); },
    envelope() { return store.enqueue(binding, connector, { kind: "app_v3", operation: "live" }); },
    publish(envelope: Envelope) { return mailbox.frame(login(), { type: "publish", envelope }); },
    fetch(who = devices[0]!, after = 0, limit = 100) { return mailbox.frame(login(who), { type: "fetch", epoch: 1, sender: connector.device.id, after, limit }); },
    erase(who: Identity, through: number) { return mailbox.frame(login(who), { type: "erase", epoch: 1, sender: connector.device.id, through }); },
    restart() { db.close(); db = new Database(path); mailbox = new LocalMailbox(db, "https://127.0.0.1", () => now); },
    advance(ms: number, sweep = true) { now += ms; if (sweep) mailbox.sweep(); },
    close() { db.close(); store.destroy(); endpointDb.close(); rmSync(dir, { recursive: true, force: true }); },
  };
}

for (const restart of [false, true]) {
  test(`mailbox refuses a retired device ID${restart ? " after restart" : ""}`, () => {
    const f = setup(restart);
    try {
      const removed = f.devices[0]!.device, survivor = f.devices[1]!.device;
      const next = f.rotate(f.list, [survivor]);
      f.register(next);
      // Move past the removal epoch: the ban lasts for the whole binding.
      const later = f.rotate(next, next.body.devices);
      f.register(later);
      if (restart) f.restart();
      const reused = { ...createIdentity().device, id: removed.id };
      const revived = f.rotate(later, [...later.body.devices, reused]);
      expect(() => f.register(revived)).toThrow("untrusted_signer");
      expect(f.mailbox.list(f.list.body.binding)).toEqual(later);
      const allowed = f.rotate(later, [...later.body.devices, createIdentity().device]);
      expect(() => f.register(allowed)).not.toThrow();
    } finally { f.close(); }
  });
}

test("erase cursor hides only that device's copies across restart and pagination", () => {
  const f = setup();
  try {
    const envelopes = [f.envelope(), f.envelope(), f.envelope()];
    envelopes.forEach(e => f.publish(e));
    f.erase(f.devices[0]!, 2);
    f.restart();
    expect(f.fetch(f.devices[0]!, 0, 1)).toEqual({ type: "batch", envelopes: envelopes.slice(2), more: false });
    expect(f.fetch(f.devices[1]!, 0, 2)).toEqual({ type: "batch", envelopes: envelopes.slice(0, 2), more: true });
    f.erase(f.devices[1]!, 2);
    expect(f.db.query("SELECT COUNT(*) AS n FROM mb_envelopes").get()).toEqual({ n: 1 });
  } finally { f.close(); }
});

test("revoking a lagging device reclaims envelopes already erased by the survivor", () => {
  const f = setup(false);
  try {
    const survivor = f.devices[0]!;
    f.publish(f.envelope());
    f.erase(survivor, 1);
    expect(f.db.query("SELECT seq FROM mb_envelopes WHERE epoch=1").all()).toEqual([{ seq: 1 }]);

    f.register(f.rotate(f.list, [survivor.device]));
    expect(f.db.query("SELECT seq FROM mb_envelopes WHERE epoch=1").all()).toEqual([]);
  } finally { f.close(); }
});

test("revoking a device preserves envelopes until the survivor erases them", () => {
  const f = setup(false);
  try {
    const survivor = f.devices[0]!;
    const envelope = f.envelope();
    f.publish(envelope);
    f.register(f.rotate(f.list, [survivor.device]));
    expect(f.fetch(survivor).envelopes).toEqual([envelope]);

    f.erase(survivor, 1);
    expect(f.db.query("SELECT seq FROM mb_envelopes WHERE epoch=1").all()).toEqual([]);
  } finally { f.close(); }
});

test("replacing all original recipients reclaims their envelopes", () => {
  const f = setup(false);
  try {
    f.publish(f.envelope());
    f.register(f.rotate(f.list, [createIdentity().device]));
    expect(f.db.query("SELECT seq FROM mb_envelopes WHERE epoch=1").all()).toEqual([]);
  } finally { f.close(); }
});

test("erase rejects future and decreasing cursors without changing delivery", () => {
  const f = setup();
  try {
    expect(() => f.erase(f.devices[0]!, 1)).toThrow("replay_rejected");
    f.erase(f.devices[0]!, 0);
    const envelope = f.envelope(); f.publish(envelope);
    expect(() => f.erase(f.devices[0]!, 2)).toThrow("replay_rejected");
    expect(f.fetch().envelopes).toEqual([envelope]);
    f.erase(f.devices[0]!, 1);
    expect(() => f.erase(f.devices[0]!, 0)).toThrow("replay_rejected");
    f.erase(f.devices[1]!, 1);
    f.restart();
    expect(() => f.erase(f.devices[0]!, 1)).not.toThrow();
    expect(() => f.erase(f.devices[0]!, 2)).toThrow("replay_rejected");
  } finally { f.close(); }
});

test("all-device erase retains exact receipts and stream order after restart", () => {
  const f = setup();
  try {
    const envelope = f.envelope(), receipt = f.publish(envelope);
    f.devices.forEach(d => f.erase(d, 1));
    f.advance(1000); f.restart();
    expect(f.publish(envelope)).toEqual(receipt);
    expect(f.db.query("SELECT COUNT(*) AS n FROM mb_envelopes").get()).toEqual({ n: 0 });
    expect(f.fetch().envelopes).toEqual([]);
    const resign = (e: Envelope) => {
      const { signature, ...unsigned } = e;
      return { ...unsigned, signature: hex(sign(f.connector.signing, cat(domain("envelope"), C(unsigned)))) };
    };
    expect(() => f.publish(resign({ ...envelope, ciphertext: "ff".repeat(1040) }))).toThrow("idempotency_conflict");
    expect(() => f.publish(resign({ ...envelope, header: { ...envelope.header, id: hex(random(16)) } }))).toThrow("idempotency_conflict");
    const second = f.envelope();
    expect(() => f.publish(resign({ ...second, header: { ...second.header, seq: 3 } }))).toThrow("sequence_gap");
    expect(f.publish(second).type).toBe("stored");
    expect(f.fetch().envelopes).toEqual([second]);
  } finally { f.close(); }
});

test("retention removes bytes but preserves the original receipt", () => {
  const f = setup();
  try {
    const envelope = f.envelope(), receipt = f.publish(envelope);
    f.advance(28 * 86400000); f.restart();
    expect(f.publish(envelope)).toEqual(receipt);
    expect(f.db.query("SELECT COUNT(*) AS n FROM mb_envelopes").get()).toEqual({ n: 0 });
    expect(f.fetch().envelopes).toEqual([]);
    expect(f.publish(f.envelope()).type).toBe("stored");
  } finally { f.close(); }
});

test("upgrade backfills old envelope receipts before expiry cleanup", () => {
  const f = setup();
  try {
    const envelope = f.envelope(), receipt = f.publish(envelope);
    // Recreate the pre-upgrade layout, whose only receipts were envelope rows.
    f.db.exec("DROP TABLE mb_receipts");
    // Leave the expired row for the constructor's first sweep.
    f.advance(28 * 86400000, false);
    f.restart();
    expect(f.publish(envelope)).toEqual(receipt);
    expect(f.db.query("SELECT COUNT(*) AS n FROM mb_envelopes").get()).toEqual({ n: 0 });
    f.restart();
    expect(f.publish(envelope)).toEqual(receipt);
    expect(f.publish(f.envelope()).type).toBe("stored");
  } finally { f.close(); }
});

test("failed ciphertext write rolls back its receipt and stream cursor", () => {
  const f = setup();
  try {
    const envelope = f.envelope();
    f.db.exec("CREATE TRIGGER refuse_envelope BEFORE INSERT ON mb_envelopes BEGIN SELECT RAISE(ABORT,'test_write_refused'); END");
    expect(() => f.publish(envelope)).toThrow("test_write_refused");
    expect(f.db.query("SELECT COUNT(*) AS n FROM mb_receipts").get()).toEqual({ n: 0 });
    f.db.exec("DROP TRIGGER refuse_envelope");
    expect(f.publish(envelope).type).toBe("stored");
    expect(f.fetch().envelopes).toEqual([envelope]);
    f.mailbox.eraseBinding(f.list.body.binding);
    expect(f.db.query("SELECT COUNT(*) AS n FROM mb_receipts").get()).toEqual({ n: 0 });
  } finally { f.close(); }
});

// mailbox_publish_refusal_v1: the transport sees only a scripted relay socket.
function refusalFixture(negotiated: boolean, count = 3) {
  const db = new Database(":memory:"), store = new E2EStore(db, random(32));
  const self = createIdentity(), phone = createIdentity(true), owner = createIdentity(), binding = "gw-publish-refusal";
  store.install(signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: owner.device.sign_key, connector: self.device, devices: [phone.device] }, "owner", owner.signing), owner.device.sign_key);
  const envelopes = Array.from({ length: count }, () => store.enqueue(binding, self, { kind: "fixture" }));
  const logs: string[] = [], sent: Envelope[] = [], frames: any[] = [];
  let closes = 0, reply = (envelope: Envelope): any => stored(envelope);
  const stored = (envelope: Envelope) => ({ type: "stored", id: envelope.header.id, hash: store.fingerprint(envelope), expires: 9999999999999 });
  const refusal = (envelope: Envelope) => ({ type: "publish_refused", code: "idempotency_conflict", id: envelope.header.id, hash: store.fingerprint(envelope) });
  const socket = (publishRefusal: boolean): MailboxClient => ({
    publishReceipts: true, publishRefusal,
    async send(frame) { sent.push(frame.envelope as Envelope); frames.push(reply(frame.envelope as Envelope)); },
    async receive() { return frames.shift(); },
    async close() { closes++; frames.length = 0; },
  });
  const make = (publishRefusal = negotiated) => new E2EAppTransport(store, binding, self, socket(publishRefusal), code => logs.push(code), { clock: { id: "refusal-fixture", now: () => 0 }, maintenanceAllowed: () => false });
  const failure = (envelope: Envelope) => store.get<any>(binding, "mailbox_publish_failure", envelope.header.id);
  return {
    store, binding, envelopes, logs, sent, make, failure, stored, refusal,
    get closes() { return closes; }, get single() { return store.get(binding, "mailbox_publish_single"); },
    replies(next: (envelope: Envelope) => any) { reply = next; },
    close() { store.destroy(); db.close(); },
  };
}

test("a negotiated named refusal in a window of three fails only the named envelope", async () => {
  const f = refusalFixture(true);
  try {
    const [first, second, third] = f.envelopes as [Envelope, Envelope, Envelope];
    f.replies(envelope => envelope.header.id === second.header.id ? f.refusal(envelope) : f.stored(envelope));
    await expect(f.make().flushBootstrapSnapshot()).rejects.toMatchObject({ code: "idempotency_conflict" });
    expect(f.sent).toEqual(f.envelopes);
    expect(f.failure(second)).toEqual({ epoch: 1, seq: second.header.seq, code: "idempotency_conflict" });
    expect(f.failure(first)).toBeNull(); expect(f.failure(third)).toBeNull();
    expect(f.single).toBeNull(); expect(f.closes).toBe(0);
    expect(f.logs).toContain("mailbox_publish_idempotency_conflict");
    expect(f.logs).not.toContain("mailbox_publish_conflict_unattributed");
    // The refused seal is never republished, and its stored neighbours are not sent twice.
    await f.make().flushBootstrapSnapshot();
    expect(f.sent.filter(envelope => envelope.header.id === second.header.id)).toHaveLength(1);
    expect(f.store.outgoing(f.binding, second.header.sender)).toEqual(f.envelopes);
  } finally { f.close(); }
});

test("a negotiated named refusal of a single publication keeps the socket and fails that envelope", async () => {
  const f = refusalFixture(true, 1);
  try {
    f.replies(f.refusal);
    await expect(f.make().flush()).rejects.toMatchObject({ code: "idempotency_conflict" });
    expect(f.failure(f.envelopes[0]!)).toMatchObject({ code: "idempotency_conflict" });
    expect(f.closes).toBe(0);
  } finally { f.close(); }
});

test("an unnegotiated bare window conflict stays unattributed and isolates seals", async () => {
  const f = refusalFixture(false);
  try {
    f.replies(() => ({ type: "error", code: "idempotency_conflict" }));
    await expect(f.make().flushBootstrapSnapshot()).rejects.toMatchObject({ code: "idempotency_conflict" });
    expect(f.logs).toContain("mailbox_publish_conflict_unattributed");
    expect(f.single).toBe(true); expect(f.closes).toBe(1);
    for (const envelope of f.envelopes) expect(f.failure(envelope)).toBeNull();
  } finally { f.close(); }
});

for (const wrong of ["id", "hash", "code", "extra"] as const) {
  test(`a negotiated refusal with a mismatched ${wrong} names no envelope`, async () => {
    const f = refusalFixture(true);
    try {
      const second = f.envelopes[1]!;
      f.replies(envelope => envelope.header.id !== second.header.id ? f.stored(envelope) : {
        ...f.refusal(envelope),
        ...(wrong === "id" ? { id: hex(random(16)) } : wrong === "hash" ? { hash: hex(random(32)) } : wrong === "code" ? { code: "sequence_gap" } : { expires: 1 }),
      });
      await expect(f.make().flushBootstrapSnapshot()).rejects.toMatchObject({ code: "idempotency_conflict" });
      for (const envelope of f.envelopes) expect(f.failure(envelope)).toBeNull();
      expect(f.logs).toContain("mailbox_publish_conflict_unattributed");
      expect(f.logs).not.toContain("mailbox_publish_idempotency_conflict");
      expect(f.single).toBe(true); expect(f.closes).toBeGreaterThan(0);
      // Isolated on the next socket, a refusal for another seal is still no receipt.
      f.replies(() => f.refusal(second));
      await expect(f.make().flush()).rejects.toThrow("mailbox_receipt_mismatch");
      for (const envelope of f.envelopes) expect(f.failure(envelope)).toBeNull();
    } finally { f.close(); }
  });
}

test("a reconnected socket without a fresh acknowledgement does not accept refusal framing", async () => {
  const f = refusalFixture(true);
  try {
    const second = f.envelopes[1]!;
    f.replies(envelope => envelope.header.id === second.header.id ? f.refusal(envelope) : f.stored(envelope));
    // The earlier socket negotiated; this one was not acknowledged.
    await expect(f.make(false).flushBootstrapSnapshot()).rejects.toThrow("mailbox_receipt_mismatch");
    for (const envelope of f.envelopes) expect(f.failure(envelope)).toBeNull();
    expect(f.single).toBeNull(); expect(f.closes).toBeGreaterThan(0);
    expect(f.logs).not.toContain("mailbox_publish_idempotency_conflict");
  } finally { f.close(); }
});

test("publish refusal is offered per hosted socket and used only when acknowledged", async () => {
  const scratch = join(import.meta.dir, ".scratch");
  mkdirSync(scratch, { recursive: true, mode: 0o700 });
  const dir = mkdtempSync(join(scratch, "publish-refusal-")), keyPath = join(dir, "tls.key"), certPath = join(dir, "tls.crt");
  const generated = Bun.spawnSync(["openssl", "req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes", "-config", "/dev/null", "-keyout", keyPath, "-out", certPath, "-days", "1", "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1"], { stdout: "ignore", stderr: "ignore" });
  expect(generated.exitCode).toBe(0);
  const cert = readFileSync(certPath, "utf8"), identity = createIdentity(), binding = "gw-publish-refusal";
  const offers: (string | null)[] = [];
  let acknowledge: unknown;
  // Only the relay's upgrade and authentication frames are doubled here.
  const server = Bun.serve<{ offered: boolean }>({
    hostname: "127.0.0.1", port: 0, tls: { key: readFileSync(keyPath, "utf8"), cert },
    fetch(request, host) {
      offers.push(request.headers.get("Unbound-Publish-Refusal"));
      return host.upgrade(request, { data: { offered: request.headers.get("Unbound-Publish-Refusal") === "1" } }) ? undefined : new Response(null, { status: 400 });
    },
    websocket: {
      open(socket) {
        const issued = Date.now();
        socket.send(canonical({ type: "challenge", body: { v: 1, origin: `https://127.0.0.1:${server.port}`, binding, endpoint: identity.device.id, nonce: hex(random(32)), issued, expires: issued + 60000 } }));
      },
      message(socket) {
        socket.send(canonical({ type: "authenticated", session: hex(random(32)), expires: Date.now() + 600000, ...(acknowledge === undefined ? {} : { publish_refusal: acknowledge }) }));
      },
    },
  });
  const url = `wss://127.0.0.1:${server.port}/e2e/v1`;
  const connect = (offer?: boolean) => WssMailboxClient.connect(url, binding, identity, undefined, cert, "hosted", offer);
  try {
    acknowledge = 1;
    const negotiated = await connect(true);
    expect(negotiated.publishRefusal).toBe(true); await negotiated.close();
    // A reconnect starts from nothing: a relay that does not acknowledge keeps legacy framing.
    acknowledge = undefined;
    const legacy = await connect(true);
    expect(legacy.publishRefusal).toBe(false); await legacy.close();
    const unoffered = await connect();
    expect(unoffered.publishRefusal).toBe(false); await unoffered.close();
    expect(offers).toEqual(["1", "1", null]);
    // Neither an unoffered acknowledgement nor another value grants the framing.
    acknowledge = 1;
    await expect(connect()).rejects.toThrow("invalid_shape");
    acknowledge = 2;
    await expect(connect(true)).rejects.toThrow("invalid_shape");
  } finally { await server.stop(true); rmSync(dir, { recursive: true, force: true }); }
});

test("only a socket the peer ended without a local close records ended", async () => {
  // Socket handlers are driven directly: no Bun.serve, so no server-close hang.
  class FakeSocket {
    onmessage?: (event: { data: string }) => void; onerror?: () => void; onclose?: () => void;
    constructor() { sockets.push(this); }
    close() {} send() {}
  }
  const sockets: FakeSocket[] = [], original = globalThis.WebSocket;
  globalThis.WebSocket = FakeSocket as unknown as typeof WebSocket;
  try {
    const open = () => {
      const client = new (WssMailboxClient as any)("wss://relay.test/e2e/v1") as WssMailboxClient;
      return { client, socket: sockets.at(-1)! };
    };
    // The peer closes with no local close: the idle owner must see it.
    const peer = open();
    peer.socket.onclose!();
    expect(peer.client.ended?.message).toBe("mailbox_closed");
    await expect(peer.client.receive()).rejects.toThrow("mailbox_closed");
    // A local close, then the socket's own close event, is not a peer end.
    const local = open();
    await local.client.close();
    local.socket.onclose!();
    expect(local.client.ended).toBeUndefined();
    // An error then the close that follows it keeps the first reason.
    const errored = open();
    errored.socket.onerror!();
    errored.socket.onclose!();
    expect(errored.client.ended?.message).toBe("mailbox_unavailable");
  } finally { globalThis.WebSocket = original; }
});
