// SPDX-License-Identifier: MIT
import { test, expect } from "bun:test";
import { Database } from "bun:sqlite";
import { C, hex, random, publicKey, sign, cat, sha } from "../../src/e2e/crypto";
import { E2EStore } from "../../src/e2e/store";
import { signList, domain, mediaFile } from "../../src/e2e/wire";
import { createIdentity, PairingSessions, loadIdentity } from "../../src/e2e/pairing";
import { MembershipManager } from "../../src/e2e/membership";
import { ActionLedger, type Checkpoint, type LedgerWitness } from "../../src/e2e/ledger";
import { EncryptedMedia } from "../../src/e2e/media";
import { LocalMailbox, transportProof, blobProof } from "../../src/e2e/mailbox";
function setup(binding = "gw-state", quota = 64 * 1024 * 1024) {
  const db = new Database(":memory:"), wrapping = random(32), store = new E2EStore(db, wrapping, quota), connector = createIdentity(), owner = random(32), devices = [createIdentity(true), createIdentity()].sort((a, b) => a.device.id < b.device.id ? -1 : 1);
  const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: hex(publicKey("Ed25519", owner)), connector: connector.device, devices: devices.map(d => d.device) }, "owner", owner);
  store.install(list, list.body.owner_key);
  return { db, store, wrapping, binding, connector, owner, devices, list, close() { store.destroy(); wrapping.fill(0); db.close(); } };
}
test("owner membership rotation, all survivor proposals, private key activation, exact retry and terminal cancel", () => {
  const f = setup();
  try {
    const pairs = new PairingSessions(f.store, f.binding, f.connector), manager = new MembershipManager(f.store, f.binding, f.connector, pairs), admin = f.devices.find(d => d.device.admin)!, remove = f.devices.find(d => !d.device.admin)!;
    const request = { clientActionId: hex(random(16)), expectedEpoch: 1, remove: [remove.device.id], pair_id: null };
    const plan = manager.prepare(admin.device.id, request);
    expect(manager.prepare(admin.device.id, request).plan_id).toBe(plan.plan_id);
    const connectorProposal = manager.stageConnector(plan.plan_id), enc = random(32), body = { plan_id: plan.plan_id, binding: f.binding, next_epoch: 2, previous: plan.previous, endpoint_id: admin.device.id, key_id: hex(random(16)), enc_key: hex(publicKey("X25519", enc)) };
    const proposal = { body, signature: hex(sign(admin.signing, cat(domain("key-proposal"), C(body)))) };
    manager.propose(admin.device.id, plan.plan_id, proposal);
    const list = signList({ ...f.list.body, epoch: 2, previous: plan.previous, connector: { ...f.connector.device, key_id: connectorProposal.body.key_id, enc_key: connectorProposal.body.enc_key }, devices: [{ ...admin.device, key_id: body.key_id, enc_key: body.enc_key }] }, "owner", f.owner);
    expect(manager.commit(plan.plan_id, list)).toEqual(list);
    expect(manager.commit(plan.plan_id, list)).toEqual(list);
    expect(loadIdentity(f.store, f.binding).device).toEqual(list.body.connector);
    const next = manager.prepare(admin.device.id, { ...request, clientActionId: hex(random(16)), expectedEpoch: 2, remove: [] });
    manager.cancel(admin.device.id, next.plan_id);
    expect(() => manager.commit(next.plan_id, list)).toThrow("revision_conflict");
    expect(f.store.get(f.binding, "staged_key", next.plan_id)).toBeNull();
  }
  finally {
    f.close();
  }
});
test("encrypted media resume refuses changed bytes, missing chunks and wrong full-file hash", () => {
  const f = setup();
  try {
    const media = new EncryptedMedia(f.store, f.binding), plain = new Uint8Array(70000).fill(7), prepared = media.prepare(plain, "private-name.txt", "text/plain");
    expect(media.complete(prepared.manifest.file_id)).toEqual(plain);
    expect(media.chunk(prepared.manifest.file_id, 0, prepared.chunks[0]!)).toBe("duplicate");
    expect(() => mediaFile({ ...prepared.manifest, sha256: "00".repeat(32) }, prepared.chunks)).toThrow("media_hash_mismatch");
    expect(() => mediaFile(prepared.manifest, prepared.chunks.slice(1))).toThrow("media_incomplete");
    const tampered = prepared.chunks[0]!.slice();
    tampered[0] = tampered[0]! ^ 1;
    expect(() => media.chunk(prepared.manifest.file_id, 0, tampered)).toThrow();
  }
  finally {
    f.close();
  }
});
test("witnessed action ledger: atomic acceptance, dedup, no second dispatch after uncertainty, restore stays fenced", async () => {
  const f = setup();
  try {
    const witnessSeed = random(32);
    let checkpoint: Checkpoint;
    const witness: LedgerWitness = { async mirror(record, _previous, hash) { const body = { v: 1 as const, binding: f.binding, ledgerThrough: record.seq, ledgerHash: hash, list_hash: hex(sha(C(f.list))), epoch: 1 }; checkpoint = { body, signature: hex(sign(witnessSeed, cat(domain("ledger-checkpoint"), C(body)))) }; return checkpoint; }, async latest() { return checkpoint; } };
    const ledger = new ActionLedger(f.store, f.binding, witness, hex(publicKey("Ed25519", witnessSeed))), identity = { binding: f.binding, root: "root", namespace: "answerId" as const, id: "answer" };
    let accepted = 0, sent = 0;
    expect(ledger.accept(identity, { command: "private" }, () => { accepted++; return { queued: true }; })).toEqual({ queued: true });
    ledger.accept(identity, { command: "private" }, () => { accepted++; return {}; });
    expect(accepted).toBe(1);
    expect(() => ledger.accept(identity, { command: "changed" }, () => ({}))).toThrow("idempotency_conflict");
    await expect(ledger.dispatch(identity, async () => { sent++; throw Error("timeout_unknown"); })).rejects.toThrow("timeout_unknown");
    await expect(ledger.dispatch(identity, async () => { sent++; })).rejects.toThrow("outcome_unknown");
    expect(sent).toBe(1);
    await ledger.verifyRestore();
    expect(f.store.get(f.binding, "restore_blocked")).toBe(true);
    f.store.remove(f.binding, "ledger_record", "2");
    await expect(ledger.verifyRestore()).rejects.toThrow("recovery_blocked");
  }
  finally {
    f.close();
  }
});
test("mailbox auth is connection-bound; blob grants enforce reserved chunk count and nonce replay", async () => {
  const f = setup(), db = new Database(":memory:");
  try {
    const mailbox = new LocalMailbox(db), now = Date.now();
    mailbox.provision({ binding: f.binding, connector: f.connector.device, expires: now + 600000 });
    const bootstrap = await mailbox.connect(f.binding, f.connector);
    await bootstrap.send({ type: "register", list: f.list });
    await bootstrap.receive();
    await bootstrap.close();
    const challenge = mailbox.challenge(f.binding, f.connector.device.id), auth = transportProof(challenge, f.connector, mailbox.origin, f.binding), session = mailbox.authenticate(auth, challenge);
    expect(() => mailbox.authenticate(auth, challenge)).toThrow("unauthenticated");
    expect(() => transportProof(challenge, f.connector, "https://different.invalid", f.binding)).toThrow("unauthenticated");
    const file = hex(random(16)), sealed = new Uint8Array(65552).fill(17);
    mailbox.frame(session, { type: "blob_reserve", file_id: file, chunks: 1, recipients: f.list.body.devices.map(d => d.id) });
    const body = { v: 1, session: session.id, origin: session.origin, binding: f.binding, endpoint: session.endpoint, epoch: 1, method: "PUT", file_id: file, index: 0, digest: hex(sha(sealed)), nonce: hex(random(32)), expires: Date.now() + 30000 };
    const proof = blobProof(body, f.connector.signing);
    expect(mailbox.blob(session, proof, "PUT", file, 0, sealed)).toBeNull();
    expect(() => mailbox.blob(session, proof, "PUT", file, 0, sealed)).toThrow("unauthenticated");
    const outside = blobProof({ ...body, index: 1, nonce: hex(random(32)) }, f.connector.signing);
    expect(() => mailbox.blob(session, outside, "PUT", file, 1, sealed)).toThrow("forbidden");
    mailbox.disconnect(session);
    expect(() => mailbox.frame(session, { type: "fetch", epoch: 1, sender: f.devices[0]!.device.id, after: 0, limit: 1 })).toThrow("unauthenticated");
  }
  finally {
    db.close();
    f.close();
  }
});

test("self-hosted paired devices can read and verify the phone's encrypted upload", async () => {
  const f = setup(), db = new Database(":memory:");
  const mailbox = new LocalMailbox(db, "https://127.0.0.1", () => 1700000000000);
  try {
    mailbox.provision({ binding: f.binding, connector: f.connector.device, expires: mailbox.now() + 600000 });
    const bootstrap = await mailbox.connect(f.binding, f.connector);
    await bootstrap.send({ type: "register", list: f.list }); await bootstrap.receive(); await bootstrap.close();
    const phone = await mailbox.connect(f.binding, f.devices[0]!), desktop = await mailbox.connect(f.binding, f.devices[1]!), connector = await mailbox.connect(f.binding, f.connector);
    const plain = new Uint8Array(70000).fill(23), prepared = new EncryptedMedia(f.store, f.binding).prepare(plain, "phone.bin", "application/octet-stream");
    const file = prepared.manifest.file_id;
    await phone.send({ type: "blob_reserve", file_id: file, chunks: prepared.manifest.chunks, recipients: [f.connector.device.id] });
    for (let i = 0; i < prepared.chunks.length; i++) await phone.blob!("PUT", file, i, prepared.chunks[i]);
    const downloaded: Uint8Array[] = [];
    for (let i = 0; i < prepared.chunks.length; i++) downloaded.push((await desktop.blob!("GET", file, i))!);
    expect(mediaFile(prepared.manifest, downloaded)).toEqual(plain);
    expect(await connector.blob!("GET", file, 0)).toEqual(prepared.chunks[0]!);
    expect(await phone.blob!("GET", file, 0)).toEqual(prepared.chunks[0]!);
    await expect(desktop.blob!("PUT", file, 0, prepared.chunks[0])).rejects.toThrow("forbidden");
    await expect(connector.blob!("PUT", file, 0, prepared.chunks[0])).rejects.toThrow("forbidden");
    await expect(desktop.blob!("GET", file, prepared.chunks.length)).rejects.toThrow("forbidden");
    await expect(desktop.blob!("GET", hex(random(16)), 0)).rejects.toThrow("forbidden");
    await phone.close(); await desktop.close(); await connector.close();
  } finally { db.close(); f.close(); }
});

async function registerMailbox(mailbox: LocalMailbox, f: ReturnType<typeof setup>) {
  mailbox.provision({ binding: f.binding, connector: f.connector.device, expires: mailbox.now() + 600000 });
  const bootstrap = await mailbox.connect(f.binding, f.connector);
  await bootstrap.send({ type: "register", list: f.list }); await bootstrap.receive(); await bootstrap.close();
}

test("self-hosted app-upload media rejects a device from another binding and owner", async () => {
  const f = setup(), other = setup("gw-other-owner"), db = new Database(":memory:"), mailbox = new LocalMailbox(db);
  try {
    await registerMailbox(mailbox, f); await registerMailbox(mailbox, other);
    expect(other.list.body.owner_key).not.toBe(f.list.body.owner_key);
    const phone = await mailbox.connect(f.binding, f.devices[0]!), desktop = await mailbox.connect(f.binding, f.devices[1]!), outsider = await mailbox.connect(other.binding, other.devices[0]!);
    const file = hex(random(16)), sealed = new Uint8Array(65552).fill(33);
    await phone.send({ type: "blob_reserve", file_id: file, chunks: 1, recipients: [f.connector.device.id] });
    await phone.blob!("PUT", file, 0, sealed);
    expect(await desktop.blob!("GET", file, 0)).toEqual(sealed);
    await expect(outsider.blob!("GET", file, 0)).rejects.toThrow("forbidden");
    await phone.close(); await desktop.close(); await outsider.close();
  } finally { db.close(); f.close(); other.close(); }
});

test("self-hosted revoked devices cannot fetch an app upload with their existing session", async () => {
  const f = setup(), db = new Database(":memory:"), mailbox = new LocalMailbox(db);
  try {
    await registerMailbox(mailbox, f);
    const phone = await mailbox.connect(f.binding, f.devices[0]!), desktop = await mailbox.connect(f.binding, f.devices[1]!), connector = await mailbox.connect(f.binding, f.connector);
    const file = hex(random(16)), sealed = new Uint8Array(65552).fill(34);
    await phone.send({ type: "blob_reserve", file_id: file, chunks: 1, recipients: [f.connector.device.id] });
    await phone.blob!("PUT", file, 0, sealed);
    expect(await desktop.blob!("GET", file, 0)).toEqual(sealed);
    const rotate = (device: typeof f.connector.device) => ({ ...device, key_id: hex(random(16)), enc_key: hex(publicKey("X25519", random(32))) });
    const next = signList({ ...f.list.body, epoch: 2, previous: hex(sha(C(f.list))), connector: rotate(f.connector.device), devices: [rotate(f.devices[0]!.device)] }, "owner", f.owner);
    await connector.send({ type: "register", list: next });
    await expect(desktop.blob!("GET", file, 0)).rejects.toThrow("unauthenticated");
    await expect(mailbox.connect(f.binding, f.devices[1]!)).rejects.toThrow("unauthenticated");
    await phone.close(); await desktop.close(); await connector.close();
  } finally { db.close(); f.close(); }
});

test("self-hosted epoch rotation blocks an old app upload even for a freshly authenticated survivor", async () => {
  const f = setup(), db = new Database(":memory:"), mailbox = new LocalMailbox(db);
  try {
    await registerMailbox(mailbox, f);
    const phone = await mailbox.connect(f.binding, f.devices[0]!), desktop = await mailbox.connect(f.binding, f.devices[1]!), connector = await mailbox.connect(f.binding, f.connector);
    const file = hex(random(16)), sealed = new Uint8Array(65552).fill(35);
    await phone.send({ type: "blob_reserve", file_id: file, chunks: 1, recipients: [f.connector.device.id] });
    await phone.blob!("PUT", file, 0, sealed);
    expect(await desktop.blob!("GET", file, 0)).toEqual(sealed);
    const rotate = (device: typeof f.connector.device) => ({ ...device, key_id: hex(random(16)), enc_key: hex(publicKey("X25519", random(32))) });
    const next = signList({ ...f.list.body, epoch: 2, previous: hex(sha(C(f.list))), connector: rotate(f.connector.device), devices: f.list.body.devices.map(rotate) }, "owner", f.owner);
    await connector.send({ type: "register", list: next });
    const fresh = await mailbox.connect(f.binding, f.devices[1]!);
    // Public list access proves this is a valid new-epoch session, not a
    // rejection caused only by the superseded connection.
    await fresh.send({ type: "lists", after_epoch: 1, limit: 1 });
    expect((await fresh.receive()).lists).toEqual([next]);
    await expect(fresh.blob!("GET", file, 0)).rejects.toThrow("forbidden");
    await phone.close(); await desktop.close(); await connector.close(); await fresh.close();
  } finally { db.close(); f.close(); }
});

test("self-hosted app envelopes remain recipient-scoped when sibling devices can read uploaded media", async () => {
  const f = setup(), db = new Database(":memory:"), mailbox = new LocalMailbox(db);
  try {
    await registerMailbox(mailbox, f);
    const phone = await mailbox.connect(f.binding, f.devices[0]!), desktop = await mailbox.connect(f.binding, f.devices[1]!), connector = await mailbox.connect(f.binding, f.connector);
    const upstream = f.store.enqueue(f.binding, f.devices[0]!, { kind: "app_v3", operation: "live" });
    await phone.send({ type: "publish", envelope: upstream });
    expect((await phone.receive()).type).toBe("stored");
    const fetch = { type: "fetch", epoch: 1, sender: f.devices[0]!.device.id, after: 0, limit: 100 };
    for (const device of [phone, desktop]) {
      await device.send(fetch); expect((await device.receive()).envelopes).toEqual([]);
    }
    await expect(desktop.send({ type: "erase", epoch: 1, sender: f.devices[0]!.device.id, through: 1 })).rejects.toThrow("forbidden");
    await connector.send(fetch); expect((await connector.receive()).envelopes).toEqual([upstream]);
    await phone.close(); await desktop.close(); await connector.close();
  } finally { db.close(); f.close(); }
});

test("self-hosted connector uploads remain device-addressed with uploader-only writes", async () => {
  const f = setup(), db = new Database(":memory:"), mailbox = new LocalMailbox(db);
  try {
    await registerMailbox(mailbox, f);
    const connector = await mailbox.connect(f.binding, f.connector), file = hex(random(16)), sealed = new Uint8Array(65552).fill(36);
    await connector.send({ type: "blob_reserve", file_id: file, chunks: 1, recipients: f.list.body.devices.map(d => d.id) });
    await connector.blob!("PUT", file, 0, sealed);
    await expect(connector.blob!("GET", file, 0)).rejects.toThrow("forbidden");
    for (const who of f.devices) {
      const device = await mailbox.connect(f.binding, who);
      expect(await device.blob!("GET", file, 0)).toEqual(sealed);
      await expect(device.blob!("PUT", file, 0, sealed)).rejects.toThrow("forbidden");
      await device.close();
    }
    await connector.close();
  } finally { db.close(); f.close(); }
});

test("settled ciphertext releases quota and repeat ACKs retain exact evidence", () => {
  const f = setup("gw-small-quota", 100000);
  try {
    for (let i = 0; i < 20; i++) {
      const e = f.store.enqueue(f.binding, f.connector, { text: "x".repeat(10000) });
      const ack = { kind: "delivery_ack" as const, epoch: 1, sender: f.connector.device.id, through: e.header.seq, envelope_id: e.header.id, envelope_hash: hex(sha(C(e))) };
      f.store.applyAck(f.binding, f.devices[0]!.device.id, ack);
      expect(f.store.outgoing(f.binding, f.connector.device.id)).toHaveLength(1);
      f.store.applyAck(f.binding, f.devices[1]!.device.id, ack);
      expect(f.store.outgoing(f.binding, f.connector.device.id)).toHaveLength(0);
      f.store.applyAck(f.binding, f.devices[1]!.device.id, ack);
      expect(() => f.store.applyAck(f.binding, f.devices[1]!.device.id, { ...ack, envelope_hash: "00".repeat(32) })).toThrow("invalid_ack");
    }
    expect(f.store.through(f.binding, 1, f.connector.device.id)).toBe(20);
  } finally { f.close(); }
});

test("live ledger verifies each suffix once while checking a fresh witness every time", async () => {
  const f = setup();
  try {
    const seed = random(32);
    let checkpoint: Checkpoint, checks = 0, reads = 0;
    const witness: LedgerWitness = {
      async mirror(record, _previous, hash) {
        const body = { v: 1 as const, binding: f.binding, ledgerThrough: record.seq, ledgerHash: hash, list_hash: hex(sha(C(f.list))), epoch: 1 };
        checkpoint = { body, signature: hex(sign(seed, cat(domain("ledger-checkpoint"), C(body)))) }; return checkpoint;
      },
      async latest() { checks++; return checkpoint; },
    };
    const ledger = new ActionLedger(f.store, f.binding, witness, hex(publicKey("Ed25519", seed)));
    const get = f.store.get.bind(f.store);
    f.store.get = ((binding: string, kind: string, id?: string) => {
      if (kind === "ledger_record") reads++;
      return get(binding, kind, id);
    }) as typeof f.store.get;
    for (let index = 0; index < 30; index++) {
      ledger.accept({ binding: f.binding, root: "root", namespace: "answerId", id: String(index) }, { index }, () => ({}));
      await ledger.mirror();
      await ledger.verifyLive();
    }
    expect(checks).toBe(30);
    expect(reads).toBeLessThanOrEqual(100);
    const row = get<any>(f.binding, "ledger_record", "1");
    f.store.put(f.binding, "ledger_record", "1", { ...row, hash: "00".repeat(32) });
    await expect(ledger.verifyLive()).rejects.toThrow("recovery_blocked");
    expect(f.store.get(f.binding, "restore_blocked")).toBe(true);
  } finally { f.close(); }
});


test("completed inboxes reclaim payloads without losing replay evidence or accepted work", () => {
  const f = setup(), db = new Database(":memory:"), key = random(32);
  let receiver = new E2EStore(db, key);
  try {
    receiver.install(f.list, f.list.body.owner_key);
    const pending = f.store.enqueue(f.binding, f.devices[0]!, { kind: "app_v3", body: "unresolved" });
    receiver.receive(pending, f.connector);
    for (let index = 0; index < 10; index++) {
      const envelope = f.store.enqueue(f.binding, f.devices[0]!, { kind: "app_v3", body: "x".repeat(10000) });
      receiver.receive(envelope, f.connector);
      const id = `${envelope.header.sender}_${envelope.header.id}`;
      const row = receiver.get<any>(f.binding, "inbox", id);
      receiver.put(f.binding, "inbox", id, { ...row, state: "complete" });
      expect(receiver.get<any>(f.binding, "inbox", id).payload).toEqual({ kind: "app_v3" });
      const duplicate = receiver.receive(envelope, f.connector);
      expect(duplicate.duplicate).toBe(true);
      expect(duplicate.payload.kind).toBe("app_v3");
      expect(duplicate.ack.envelope_id).toBe(envelope.header.id);
    }
    expect(db.query<{ n: number }, []>("SELECT COUNT(*) AS n FROM e2e_envelopes").get()!.n).toBe(1);
    receiver.destroy(); receiver = new E2EStore(db, key);
    expect(receiver.credentialPayload(f.binding, pending.header.sender, 1, 1, f.connector).body).toBe("unresolved");
    const duplicate = receiver.receive(pending, f.connector);
    expect(duplicate.duplicate).toBe(true);
    expect(duplicate.ack.through).toBe(11);
  } finally { receiver.destroy(); db.close(); key.fill(0); f.close(); }
});


test("a full legacy store reclaims settled history before new admission", () => {
  const f = setup();
  let reopened: E2EStore | undefined;
  try {
    const e = f.store.enqueue(f.binding, f.connector, { text: "x".repeat(10000) });
    const ack = { kind: "delivery_ack" as const, epoch: 1, sender: f.connector.device.id, through: e.header.seq, envelope_id: e.header.id, envelope_hash: hex(sha(C(e))) };
    for (const device of f.devices) f.db.query("INSERT INTO e2e_acks VALUES(?,?,?,?,?)").run(f.binding, 1, f.connector.device.id, device.device.id, 1);
    const used = f.db.query<{ n: number }, []>("SELECT (SELECT SUM(length(sealed)) FROM e2e_state)+(SELECT SUM(length(wire)) FROM e2e_envelopes)+(SELECT COUNT(*)*192 FROM e2e_ids) AS n").get()!.n;
    reopened = new E2EStore(f.db, f.wrapping, used);
    reopened.put(f.binding, "probe", "current", true);
    expect(reopened.outgoing(f.binding, f.connector.device.id)).toHaveLength(0);
    for (const device of f.devices) reopened.applyAck(f.binding, device.device.id, ack);
    expect(reopened.through(f.binding, 1, f.connector.device.id)).toBe(1);
  } finally { reopened?.destroy(); f.close(); }
});

type Fixture = ReturnType<typeof setup>;
const rotateKeys = (device: Fixture["connector"]["device"]) => ({ ...device, key_id: hex(random(16)), enc_key: hex(publicKey("X25519", random(32))) });
/** Installs epoch 2 with exactly `devices` and returns the connector's epoch-2 identity. */
function installEpoch2(f: Fixture, devices: Fixture["connector"]["device"][]) {
  const encryption = random(32), connector = { ...f.connector.device, key_id: hex(random(16)), enc_key: hex(publicKey("X25519", encryption)) };
  const list = signList({ ...f.list.body, epoch: 2, previous: hex(sha(C(f.list))), connector, devices }, "owner", f.owner);
  f.store.install(list, list.body.owner_key);
  return { ...f.connector, device: connector, encryption };
}
const usedBytes = (db: Database) => db.query<{ n: number }, []>("SELECT (SELECT COALESCE(SUM(length(sealed)),0) FROM e2e_state)+(SELECT COALESCE(SUM(length(wire)),0) FROM e2e_envelopes)+(SELECT COUNT(*)*192 FROM e2e_ids)+(SELECT COALESCE(SUM(bytes),0) FROM e2e_reservations)+(SELECT COUNT(*)*192 FROM e2e_multipart_seals) AS n").get()!.n;
const outgoingSeqs = (f: Fixture, epoch: number) => f.db.query<{ seq: number }, [string, number]>("SELECT seq FROM e2e_envelopes WHERE binding=? AND epoch=? AND outgoing=1 ORDER BY seq").all(f.binding, epoch).map(r => r.seq);
const ackFor = (f: Fixture, e: ReturnType<E2EStore["enqueue"]>) => ({ kind: "delivery_ack" as const, epoch: e.header.epoch, sender: e.header.sender, through: e.header.seq, envelope_id: e.header.id, envelope_hash: hex(sha(C(e))) });

test("a removed device's unacknowledged old-epoch sends are released when space is needed", () => {
  const f = setup();
  let reopened: E2EStore | undefined;
  try {
    const keep = f.devices[0]!, gone = f.devices[1]!, connector = f.connector.device.id;
    const first = f.store.enqueue(f.binding, f.connector, { text: "x".repeat(10000) }, "silent", ["head-a"]);
    const second = f.store.enqueue(f.binding, f.connector, { text: "x".repeat(10000) });
    f.store.applyAck(f.binding, keep.device.id, ackFor(f, second));
    expect(f.db.query("SELECT 1 FROM e2e_multipart_seals WHERE envelope_id=?").get(first.header.id)).not.toBeNull();
    const self2 = installEpoch2(f, [rotateKeys(keep.device)]);
    reopened = new E2EStore(f.db, f.wrapping, usedBytes(f.db));
    reopened.enqueue(f.binding, self2, { text: "x".repeat(10000) });
    expect(outgoingSeqs(f, 1)).toEqual([]);
    expect(outgoingSeqs(f, 2)).toEqual([1]);
    expect(f.db.query<{ n: number }, [string]>("SELECT COUNT(*) AS n FROM e2e_ids WHERE binding=? AND epoch=1").get(f.binding)!.n).toBe(2);
    expect(reopened.through(f.binding, 1, connector)).toBe(2);
    expect(f.db.query<{ through: number }, [string, string, string]>("SELECT through FROM e2e_acks WHERE binding=? AND epoch=1 AND sender=? AND recipient=?").get(f.binding, connector, keep.device.id)!.through).toBe(2);
    expect(reopened.get(f.binding, "delivery_ack", `1_${connector}_${keep.device.id}`)).not.toBeNull();
    expect(f.db.query("SELECT 1 FROM e2e_multipart_seals WHERE envelope_id=?").get(first.header.id)).toBeNull();
    expect(reopened.get(f.binding, "list_epoch", "1")).not.toBeNull();
    expect(reopened.get(f.binding, "retired_device", gone.device.id)).toBe(true);
  } finally { reopened?.destroy(); f.close(); }
});

test("an old-epoch send a remaining device has not acknowledged stays after the removal", () => {
  const f = setup();
  let reopened: E2EStore | undefined;
  try {
    const keep = f.devices[0]!;
    const first = f.store.enqueue(f.binding, f.connector, { text: "x".repeat(10000) }, "silent", ["head-a"]);
    f.store.enqueue(f.binding, f.connector, { text: "x".repeat(10000) });
    f.store.applyAck(f.binding, keep.device.id, ackFor(f, first));
    const self2 = installEpoch2(f, [rotateKeys(keep.device)]);
    reopened = new E2EStore(f.db, f.wrapping, usedBytes(f.db));
    reopened.enqueue(f.binding, self2, { text: "x" });
    expect(outgoingSeqs(f, 1)).toEqual([2]);
  } finally { reopened?.destroy(); f.close(); }
});

test("removing every old device releases all of their old-epoch sends", () => {
  const f = setup();
  let reopened: E2EStore | undefined;
  try {
    f.store.enqueue(f.binding, f.connector, { text: "x".repeat(10000) });
    f.store.enqueue(f.binding, f.connector, { text: "x".repeat(10000) });
    const self2 = installEpoch2(f, [createIdentity().device]);
    reopened = new E2EStore(f.db, f.wrapping, usedBytes(f.db));
    reopened.enqueue(f.binding, self2, { text: "x" });
    expect(outgoingSeqs(f, 1)).toEqual([]);
    expect(reopened.get(f.binding, "list_epoch", "1")).not.toBeNull();
    for (const device of f.devices) expect(reopened.get(f.binding, "retired_device", device.device.id)).toBe(true);
  } finally { reopened?.destroy(); f.close(); }
});
