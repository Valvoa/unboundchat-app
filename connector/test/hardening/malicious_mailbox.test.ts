// SPDX-License-Identifier: MIT
import { expect, setDefaultTimeout, test } from "bun:test";
import { Database } from "bun:sqlite";
import { readFileSync, writeFileSync } from "node:fs";
import { E2EStore } from "../../src/e2e/store";
import { transportProof, type MailboxClient } from "../../src/e2e/mailbox";
import { E2EAppTransport } from "../../src/e2e/transport";
import { E2ERuntime } from "../../src/e2e/runtime";
import { C, cat, hex, random, sha, utf8, parseCanonical, publicKey, sign, unhex } from "../../src/e2e/crypto";
import { bootstrapEnvelope, buildEnvelope, domain, openBootstrap, openEnvelope, pairing, signList } from "../../src/e2e/wire";
import { createIdentity, PairingSessions } from "../../src/e2e/pairing";
import { MembershipManager } from "../../src/e2e/membership";
import { HermesApprovalCards } from "../../src/core/hermes-approval-cards";
import { HermesApprovals } from "../../src/core/hermes-approvals";
import { EncryptedMedia } from "../../src/e2e/media";
import { CANARIES, fixture, type Fixture } from "./fixtures";

// Real SQLite/crypto integration: M13_gap_flood peaked at 5.157 s over 40
// runs with 14 busy loops; CI's 5.223 s exceeds Bun's 5 s default. Other
// cases reached 7.4 s in the desktop gate. Keep 2x that file worst case.
setDefaultTimeout(15_000);

function snapshot(f: Fixture) {
  return {
    list: f.store.list(f.binding), inbox: f.store.entries(f.binding, "inbox"),
    outgoing: f.store.outgoing(f.binding, f.self.device.id),
    through: f.store.through(f.binding, f.store.list(f.binding).body.epoch, f.phone.device.id),
    ids: f.core.db.query("SELECT * FROM e2e_ids ORDER BY sender,seq").all(),
    acks: f.core.db.query("SELECT * FROM e2e_acks ORDER BY sender,recipient").all(),
    events: f.core.count("events", f.binding),
    actions: f.store.entries(f.binding, "ledger_action"), queue: f.core.count("queue", f.binding),
  };
}

test("M01: substituted connector key and root leave durable trust pins unchanged", async () => {
  const f = await fixture();
  try {
    const attacker = createIdentity(), before = snapshot(f);
    const changedKey = structuredClone(f.list); changedKey.body.connector.sign_key = attacker.device.sign_key;
    expect(() => f.store.install(changedKey, f.list.body.owner_key)).toThrow();
    const changedRoot = signList({ ...f.list.body, owner_key: attacker.device.sign_key }, "owner", attacker.signing);
    expect(() => f.store.install(changedRoot, f.list.body.owner_key)).toThrow("untrusted_signer");
    expect(snapshot(f)).toEqual(before); await f.reopen(); expect(snapshot(f)).toEqual(before); f.privacy();
  } finally { await f.close(); }
});

test("M02: exact replay after restart has one inbox row and a changed used identity fails", async () => {
  const f = await fixture();
  try {
    const first = f.envelope("protocol", { maxVersion: 3, accept: [] });
    const receipt = f.store.receive(first, f.self); await f.reopen();
    const before = snapshot(f), retry = f.store.receive(first, f.self);
    expect(retry.duplicate).toBe(true); expect(retry.ack).toEqual(receipt.ack); expect(snapshot(f)).toEqual(before);
    expect(f.store.entries(f.binding, "inbox")).toHaveLength(1);
    const payload = { kind: "changed", body: CANARIES[0] };
    const changed = buildEnvelope({ ...first.header }, payload, f.list, f.phone.signing);
    expect(() => f.store.receive(changed, f.self)).toThrow("idempotency_conflict");
    expect(snapshot(f)).toEqual(before); f.privacy();
  } finally { await f.close(); }
});

test("M03: future sequence cannot dispatch before the missing prefix arrives", async () => {
  const f = await fixture();
  try {
    const action = (n: number) => ({ type: "send_text", channelId: f.channel, conversationId: f.channel, clientMessageId: crypto.randomUUID(), text: `${CANARIES[0]}-${n}` });
    const first = f.envelope("actions", action(1)), second = f.envelope("actions", action(2)), before = snapshot(f);
    await expect(f.transport.receive(second)).rejects.toThrow("sequence_gap"); expect(snapshot(f)).toEqual(before);
    await f.transport.receive(first); await f.transport.receive(second); await f.transport.receive(second);
    expect(f.core.count("queue", f.binding)).toBe(2);
    const rows = f.core.db.query<{ frame: string }, [string]>("SELECT frame FROM queue WHERE binding_id=? ORDER BY sequence").all(f.binding);
    expect(rows.map(r => JSON.parse(r.frame).event.text)).toEqual([`${CANARIES[0]}-1`, `${CANARIES[0]}-2`]);
    expect(f.store.through(f.binding, 1, f.phone.device.id)).toBe(2); f.privacy();
  } finally { await f.close(); }
});

test("M04: an empty mailbox cannot settle delivery; retained ciphertext later catches up once", async () => {
  const f = await fixture(), deviceDb = new Database(":memory:"), device = new E2EStore(deviceDb, random(32));
  try {
    device.install(f.list, f.list.body.owner_key);
    const out = f.store.enqueue(f.binding, f.self, { text: CANARIES[0] }); await f.transport.flush();
    const liar = new E2EAppTransport(f.store, f.binding, f.self, {
      async send() {}, async receive() { return { type: "batch", envelopes: [], more: false }; }, async close() {},
    }, code => f.codes.push(code));
    const before = snapshot(f); await liar.poll(f.phone.device.id); expect(snapshot(f)).toEqual(before);
    expect(f.core.db.query("SELECT COUNT(*) AS n FROM e2e_acks").get()).toEqual({ n: 0 });
    const phone = await f.mailbox.connect(f.binding, f.phone);
    await phone.send({ type: "fetch", epoch: 1, sender: f.self.device.id, after: 0, limit: 100 });
    const batch = await phone.receive(); expect(batch.envelopes).toHaveLength(2);
    let ack;
    for (const envelope of batch.envelopes) ack = device.receive(envelope, f.phone).ack;
    expect(device.receive(out, f.phone).duplicate).toBe(true);
    expect(device.entries(f.binding, "inbox")).toHaveLength(2);
    const acknowledgement = device.enqueue(f.binding, f.phone, ack);
    await f.transport.receive(acknowledgement);
    expect(f.core.db.query("SELECT through FROM e2e_acks").get()).toEqual({ through: out.header.seq });
    expect(f.store.outgoing(f.binding, f.self.device.id)).toHaveLength(0); // Fully delivered bytes are released.
    expect(f.store.through(f.binding, 1, f.self.device.id)).toBe(out.header.seq); // No ACK-only loop.
    await liar.close(); await phone.close(); f.privacy();
  } finally { device.destroy(); deviceDb.close(); await f.close(); }
});

test("M05: restart keeps epoch and hash pins; rollback and same-epoch fork change nothing", async () => {
  const f = await fixture();
  try {
    const oldContent = f.envelope("protocol", { maxVersion: 3, accept: [] });
    const current = f.rotate(); await f.reopen(); const before = snapshot(f);
    expect(() => f.store.install(f.list, f.list.body.owner_key)).toThrow("list_rollback");
    const fork = signList({ ...current.body, devices: [{ ...current.body.devices[0]!, admin: false }] }, "owner", f.owner);
    expect(() => f.store.install(fork, fork.body.owner_key)).toThrow("list_rollback");
    expect(() => f.store.receive(oldContent, f.self)).toThrow("stale_epoch");
    expect(snapshot(f)).toEqual(before); f.privacy();
  } finally { await f.close(); }
});

test("M06: a registry device without an owner signature gets no membership or content-key wrap", async () => {
  const f = await fixture();
  try {
    const attacker = createIdentity(), forged = structuredClone(f.list), before = snapshot(f);
    forged.body.devices.push(attacker.device); forged.body.devices.sort((a, b) => a.id.localeCompare(b.id));
    expect(() => f.store.install(forged, f.list.body.owner_key)).toThrow(); expect(snapshot(f)).toEqual(before);
    const out = f.store.enqueue(f.binding, f.self, { text: CANARIES[0] });
    expect(out.wraps.some(w => w.id === attacker.device.id)).toBe(false);
    expect(() => openEnvelope(out, attacker.device.id, attacker.encryption, f.list)).toThrow(); f.privacy();
  } finally { await f.close(); }
});

test("M07: duplicate reviewed answer and racing second answer create one counting-tool effect", async () => {
  const f = await fixture();
  try {
    const promptId = "abcdef.12345678", promptMessageId = crypto.randomUUID();
    f.hermes().handle(f.binding, promptMessageId, { op: "prompt", chat_id: f.channel, prompt_id: promptId, prompt_kind: "clarify", content: CANARIES[0], options: [{ id: "c0", label: "Yes" }, { id: "other", label: "Other" }] });
    const live = f.store.get<any>(f.binding, "prompt", promptId);
    const answer = { type: "answer_prompt", channelId: f.channel, conversationId: f.channel, promptId, promptMessageId, optionId: "c0", answerId: crypto.randomUUID(), promptVersion: live.version };
    const stale = await f.send("actions", { ...answer, promptVersion: hex(random(32)) });
    expect(stale.body.code).toBe("prompt_outdated"); expect(f.core.count("queue", f.binding)).toBe(0);
    const [accepted, refused] = await Promise.all([f.send("actions", answer), f.send("actions", { ...answer, answerId: crypto.randomUUID() })]);
    expect(accepted.operation).toBe("actions_result"); expect(refused.body.code).toBe("prompt_outdated");
    await f.reopen(); expect((await f.send("actions", answer)).body).toEqual(accepted.body);
    const identity = { binding: f.binding, root: f.channel, namespace: "answerId" as const, id: answer.answerId };
    let effects = 0;
    const tool = async () => { effects++; return { effect_count: effects }; };
    await f.ledger.dispatch(identity, tool);
    await expect(f.ledger.dispatch(identity, tool)).rejects.toThrow("outcome_unknown");
    expect(effects).toBe(1); expect(f.core.count("queue", f.binding)).toBe(1); f.privacy();
  } finally { await f.close(); }
});

test("M09: downgrade refuses plaintext mode and preserves E2E mode across restart", async () => {
  const f = await fixture();
  try {
    const valid = f.envelope("protocol", { maxVersion: 3, accept: [] }), legacy = structuredClone(valid), before = snapshot(f);
    Object.assign(legacy.header, { mode: "legacy" });
    await expect(f.transport.receive(legacy)).rejects.toThrow("downgrade_refused"); expect(snapshot(f)).toEqual(before);
    await f.reopen(); await f.transport.receive(valid);
    expect(f.store.outgoing(f.binding, f.self.device.id).every(e => e.header.mode === "e2e_v1")).toBe(true);
    expect(f.frames).toHaveLength(0); f.privacy();
  } finally { await f.close(); }
});

test("M11: removing a phone ends old-epoch admission and future wraps; queued action IDs survive", async () => {
  const f = await fixture();
  try {
    const removed = f.envelope("protocol", { maxVersion: 3, accept: [] }), survivor = createIdentity(true), encryption = random(32);
    const identity = { binding: f.binding, root: f.channel, namespace: "clientMessageId" as const, id: crypto.randomUUID() };
    const receipt = f.ledger.accept(identity, { text: CANARIES[0] }, () => ({ queued: true }));
    const connector = { ...f.self.device, enc_key: hex(publicKey("X25519", encryption)), key_id: hex(random(16)) };
    const next = signList({ ...f.list.body, epoch: 2, previous: hex(sha(C(f.list))), connector, devices: [survivor.device] }, "owner", f.owner);
    f.store.install(next, next.body.owner_key); f.self.device = connector; f.self.encryption.fill(0); f.self.encryption = encryption;
    const before = snapshot(f);
    expect(() => f.store.receive(removed, f.self)).toThrow("stale_epoch"); expect(snapshot(f)).toEqual(before);
    const out = f.store.enqueue(f.binding, f.self, { text: CANARIES[0] });
    expect(out.header.recipients.map(r => r.id)).toEqual([survivor.device.id]);
    expect(out.wraps.some(w => w.id === f.phone.device.id)).toBe(false);
    expect(() => openEnvelope(out, f.phone.device.id, f.phone.encryption, next)).toThrow();
    expect(openEnvelope(out, survivor.device.id, survivor.encryption, next).text).toBe(CANARIES[0]);
    const media = new EncryptedMedia(f.store, f.binding).prepare(utf8(CANARIES[1]), "private.txt", "text/plain");
    const file = f.store.enqueue(f.binding, f.self, { kind: "media", manifest: media.manifest });
    expect(file.wraps.map(w => w.id)).toEqual([survivor.device.id]);
    expect(() => openEnvelope(file, f.phone.device.id, f.phone.encryption, next)).toThrow();
    expect(openEnvelope(file, survivor.device.id, survivor.encryption, next).manifest).toEqual(media.manifest);
    expect(f.ledger.accept(identity, { text: CANARIES[0] }, () => { throw Error("must_not_repeat"); })).toEqual(receipt);
    expect(f.store.entries<any>(f.binding, "ledger_action")[0]!.value.identity).toEqual(identity);
    expect(f.ledger.state(identity)).toBe("accepted"); f.privacy();
  } finally { await f.close(); }
});

test("M12: all 12 directed pairs of four family bindings reject foreign content and actions", async () => {
  const family: Fixture[] = [];
  try {
    for (let i = 0; i < 4; i++) family.push(await fixture());
    const envelopes = family.map(f => f.envelope("actions", { type: "send_text", channelId: f.channel, conversationId: f.channel, clientMessageId: crypto.randomUUID(), text: CANARIES[0] }));
    let pairs = 0;
    for (let source = 0; source < 4; source++) for (let target = 0; target < 4; target++) {
      if (source === target) continue;
      const receiver = family[target]!, before = snapshot(receiver);
      await expect(receiver.transport.receive(envelopes[source]!)).rejects.toThrow("not_paired");
      expect(snapshot(receiver)).toEqual(before); expect(receiver.core.count("events", receiver.binding)).toBe(0); pairs++;
    }
    expect(pairs).toBe(12); for (const f of family) f.privacy();
  } finally { for (const f of family) await f.close(); }
});

for (const field of ["binding", "sender", "epoch", "seq", "time", "bucket", "nonce", "notify_class", "recipients", "id", "v"] as const) {
  test(`M08_${field}: altered signed metadata commits no content or action`, async () => {
    const f = await fixture();
    try {
      const valid = f.envelope("protocol", { maxVersion: 3, accept: [] }), changed = structuredClone(valid);
      const replacements = { binding: "gw-foreign", sender: hex(random(16)), epoch: 2, seq: 2, time: valid.header.time + 1, bucket: valid.header.bucket * 2, nonce: hex(random(12)), notify_class: "answer", recipients: [], id: hex(random(16)), v: 2 };
      Object.assign(changed.header, { [field]: replacements[field] });
      const before = snapshot(f);
      expect(() => f.store.receive(changed, f.self)).toThrow(); expect(snapshot(f)).toEqual(before);
      await f.transport.receive(valid); expect(f.store.through(f.binding, 1, f.phone.device.id)).toBe(1); f.privacy();
    } finally { await f.close(); }
  });
}

test("M10: fake endpoint ACK cannot turn mailbox acceptance into delivery", async () => {
  const f = await fixture();
  try {
    const out = f.store.enqueue(f.binding, f.self, { text: CANARIES[0] });
    const ack = { kind: "delivery_ack" as const, epoch: 1, sender: f.self.device.id, through: out.header.seq, envelope_id: out.header.id, envelope_hash: hex(sha(C(out))) };
    for (const bad of [{ ...ack, through: ack.through + 1 }, { ...ack, epoch: 2 }, { ...ack, envelope_id: hex(random(16)) }, { ...ack, envelope_hash: "00".repeat(32) }, { ...ack, sender: hex(random(16)) }]) {
      expect(() => f.store.applyAck(f.binding, f.phone.device.id, bad)).toThrow("invalid_ack");
      expect(f.core.db.query("SELECT COUNT(*) AS n FROM e2e_acks").get()).toEqual({ n: 0 });
    }
    f.store.applyAck(f.binding, f.phone.device.id, ack);
    expect(f.core.db.query("SELECT through FROM e2e_acks").get()).toEqual({ through: out.header.seq });
    f.privacy();
  } finally { await f.close(); }
});

const hostileFrames: [string, unknown, string][] = [
  ["legacy", { type: "legacy", preview: CANARIES[0] }, "invalid_shape"],
  ["preview", { type: "batch", envelopes: [], more: false, preview: CANARIES[0] }, "invalid_shape"],
  ["wrong_batch", { type: "batch", envelopes: CANARIES[0], more: false }, "invalid_shape"],
  ["bad_more", { type: "batch", envelopes: [], more: "false" }, "invalid_shape"],
  ["over_quota", { type: "batch", envelopes: Array(101).fill({}), more: false }, "invalid_shape"],
  ["fake_stored", { type: "stored", through: 999, preview: CANARIES[0] }, "invalid_shape"],
  ["fake_erase", { type: "erased", through: 999 }, "invalid_shape"],
  ["fake_cursor", { type: "cursor", through: 999 }, "invalid_shape"],
  ["fake_missing_range", { type: "missing_range", from: 1, through: 999 }, "invalid_shape"],
];
for (const [name, frame, code] of hostileFrames) {
  test(`${name.startsWith("fake_") ? "M10" : "M13"}_frame_${name}: hostile response rejects, retains pins and keeps the transport usable`, async () => {
    const f = await fixture();
    try {
      const responses = [frame, { type: "invalid", body: CANARIES[0] }];
      const peer: MailboxClient = { async send() {}, async receive() { return responses.shift(); }, async close() {} };
      const transport = new E2EAppTransport(f.store, f.binding, f.self, peer, c => f.codes.push(c)); transport.attach(f.app);
      const before = snapshot(f);
      // Exercise the production task owner without starting TLS/pairing servers.
      // The scheduler, rather than poll(), owns logging and keeps the chain alive.
      const runtime = Object.assign(Object.create(E2ERuntime.prototype), { core: f.core, stopped: false, chain: Promise.resolve() }) as {
        schedule(work: () => Promise<void>): void; chain: Promise<void>;
      };
      let rejected: unknown;
      runtime.schedule(async () => {
        try { await transport.poll(f.phone.device.id); }
        catch (error) { rejected = error; throw error; }
      });
      await runtime.chain;
      expect(rejected).toMatchObject({ message: code });
      expect(f.core.logs(1)[0]).toContain("encrypted_work_blocked");
      expect(snapshot(f)).toEqual(before); expect(f.store.get(f.binding, "work_lease")).toBeNull();
      runtime.schedule(() => transport.receive(f.envelope("protocol", { maxVersion: 3, accept: [] })));
      await runtime.chain;
      expect(f.store.through(f.binding, 1, f.phone.device.id)).toBe(1);
      expect(f.core.count("queue", f.binding)).toBe(0);
      await transport.close(); f.privacy();
    } finally { await f.close(); }
  });
}

for (const [name, encoded] of [
  ["duplicate_keys", '{"type":"batch","type":"legacy"}'],
  ["deep_json", "[".repeat(34) + "0" + "]".repeat(34)],
  ["huge_json", '"' + "x".repeat(1048576) + '"'],
] as const) {
  test(`M13_parser_${name}: shared wire parser bounds hostile JSON`, () => {
    expect(() => parseCanonical(utf8(encoded))).toThrow(/invalid_encoding|limit_exceeded/);
    expect(parseCanonical(utf8('{"more":false,"type":"batch"}'))).toEqual({ more: false, type: "batch" });
  });
}

test("M13_dispatch: malformed encrypted app requests log only codes and the next request works", async () => {
  const f = await fixture();
  try {
    const bad = f.envelope(CANARIES[0], { text: CANARIES[1] });
    await f.transport.receive(bad);
    expect(f.codes).toEqual(["unsupported_operation"]);
    expect(f.core.count("queue", f.binding)).toBe(0);
    const good = await f.send("protocol", { maxVersion: 3, accept: [] });
    expect(good.operation).toBe("protocol_result"); await f.transport.flush(); f.privacy();
  } finally { await f.close(); }
});

test("M13_media: missing, mixed and tampered chunks release no unchecked plaintext", async () => {
  const f = await fixture();
  try {
    const media = new EncryptedMedia(f.store, f.binding), prepared = media.prepare(utf8(CANARIES[1].repeat(3000)), "private.txt", "text/plain");
    const other = media.prepare(utf8(CANARIES[0]), "other.txt", "text/plain"), id = `${prepared.manifest.file_id}_0`;
    const before = f.store.get(f.binding, "media_chunk", id), corrupt = prepared.chunks[0]!.slice(); corrupt[0] = corrupt[0]! ^ 1;
    expect(() => media.chunk(prepared.manifest.file_id, 0, corrupt)).toThrow();
    expect(() => media.chunk(prepared.manifest.file_id, 0, other.chunks[0]!)).toThrow();
    expect(f.store.get(f.binding, "media_chunk", id)).toEqual(before);
    f.store.remove(f.binding, "media_chunk", `${prepared.manifest.file_id}_1`);
    expect(() => media.complete(prepared.manifest.file_id)).toThrow("media_incomplete");
    expect(f.store.entries(f.binding, "media_saved")).toHaveLength(0);
    expect(f.frames).toHaveLength(0); f.privacy();
  } finally { await f.close(); }
});

test("M13_quota: bounded endpoint storage preserves lifetime action receipts when new work is refused", async () => {
  const f = await fixture();
  try {
    const identity = { binding: f.binding, root: f.channel, namespace: "answerId" as const, id: crypto.randomUUID() };
    const receipt = f.ledger.accept(identity, { tool: "count" }, () => ({ queued: true }));
    const used = f.core.db.query<{ n: number }, []>("SELECT (SELECT COALESCE(SUM(length(sealed)),0) FROM e2e_state)+(SELECT COALESCE(SUM(length(wire)),0) FROM e2e_envelopes)+(SELECT COUNT(*)*192 FROM e2e_ids) AS n").get()!.n;
    const bounded = new E2EStore(f.core.db, f.key, used), before = snapshot(f);
    expect(() => bounded.enqueue(f.binding, f.self, { text: CANARIES[0] })).toThrow("storage_overflow");
    expect(snapshot(f)).toEqual(before); bounded.destroy(); await f.reopen();
    expect(f.ledger.accept(identity, { tool: "count" }, () => { throw Error("must_not_repeat"); })).toEqual(receipt); f.privacy();
  } finally { await f.close(); }
});

for (const attack of ["proof", "signer", "transcript"] as const) {
  test(`M01_pair_${attack}: relayed pairing substitution never reaches paired or changes pins`, async () => {
    const f = await fixture();
    try {
      const sessions = new PairingSessions(f.store, f.binding, f.self);
      const qr = sessions.offer("https://127.0.0.1/e2e/v1", true);
      const packet = (operation: string, body: unknown) => bootstrapEnvelope(f.binding, { kind: "pair", operation, body }, f.phone, f.self.device);
      const reply = sessions.receive(qr.pair_id, packet("hello", { device: f.phone.device, device_nonce: hex(random(32)), owner_key: f.list.body.owner_key }))!;
      const challenge = openBootstrap(reply, f.binding, f.phone, f.self.device).body;
      const transcript = challenge.transcript, proof = pairing(transcript, unhex(qr.secret), Date.now());
      const body = { transcript, device_proof: proof.device_proof, connector_proof: proof.connector_proof,
        connector_signature: challenge.connector_signature,
        device_signature: hex(sign(f.phone.signing, cat(domain("pair-transcript"), C(transcript)))) };
      if (attack === "proof") body.device_proof = hex(random(32));
      if (attack === "signer") body.connector_signature = hex(sign(createIdentity().signing, cat(domain("pair-transcript"), C(transcript))));
      if (attack === "transcript") body.transcript = { ...transcript, owner_key: createIdentity().device.sign_key };
      const before = snapshot(f);
      expect(() => sessions.receive(qr.pair_id, packet("proof", body))).toThrow(attack === "transcript" ? "pair_used" : "invalid_signature");
      expect(snapshot(f)).toEqual(before);
      expect(sessions.status(qr.pair_id).state).toBe("cancelled");
      expect(f.store.get<any>(f.binding, "pair", qr.pair_id).secret).toBeNull();
      await f.reopen();
      expect(snapshot(f)).toEqual(before);
      expect(new PairingSessions(f.store, f.binding, f.self).status(qr.pair_id).state).toBe("cancelled");
      f.privacy();
    } finally { await f.close(); }
  });
}

for (const direction of ["app_to_connector", "connector_to_app"] as const) {
  test(`M02_pruned_${direction}: old ciphertext without a retained exact receipt is replay_rejected`, async () => {
    const f = await fixture(), db = new Database(":memory:"), phone = new E2EStore(db, random(32));
    try {
      phone.install(f.list, f.list.body.owner_key);
      if (direction === "connector_to_app") {
        for (const e of f.store.outgoing(f.binding, f.self.device.id)) phone.receive(e, f.phone);
      }
      const receiver = direction === "app_to_connector" ? f.store : phone;
      const identity = direction === "app_to_connector" ? f.self : f.phone;
      const envelope = (n: number) => direction === "app_to_connector"
        ? f.envelope("protocol", { maxVersion: 3, accept: [], n })
        : f.store.enqueue(f.binding, f.self, { kind: "event", n });
      const first = envelope(1), second = envelope(2);
      receiver.receive(first, identity); receiver.receive(second, identity);
      // Simulate ciphertext retention expiry; lifetime identity tombstones stay.
      receiver.db.query("DELETE FROM e2e_envelopes WHERE binding=? AND sender=? AND seq=?")
        .run(f.binding, first.header.sender, first.header.seq);
      const before = receiver.db.serialize();
      let commits = 0;
      expect(() => receiver.receive(first, identity, () => { commits++; })).toThrow("replay_rejected");
      expect(commits).toBe(0); expect(receiver.db.serialize()).toEqual(before);
      expect(receiver.through(f.binding, 1, first.header.sender)).toBe(second.header.seq);
      f.privacy();
    } finally { phone.destroy(); db.close(); await f.close(); }
  });
}

test("M05_backup: restored connector pauses for trusted checkpoint review and never dispatches", async () => {
  const f = await fixture();
  try {
    const identity = { binding: f.binding, root: f.channel, namespace: "clientMessageId" as const, id: crypto.randomUUID() };
    f.ledger.accept(identity, { text: CANARIES[0] }, () => ({ queued: true }));
    await f.ledger.mirror();
    const path = f.core.path;
    await f.closeEndpoint();
    const backup = readFileSync(path);
    await f.reopen();
    f.ledger.transition(identity, "dispatching"); f.ledger.transition(identity, "acknowledged");
    await f.ledger.mirror();
    await f.closeEndpoint(); writeFileSync(path, backup); await f.reopen();
    await expect(f.ledger.verifyRestore()).rejects.toThrow("recovery_blocked");
    expect(f.store.get(f.binding, "restore_blocked")).toBe(true);
    let effects = 0;
    await expect(f.ledger.dispatch(identity, async () => { effects++; })).rejects.toThrow("recovery_blocked");
    expect(effects).toBe(0);
    await f.reopen();
    expect(() => f.ledger.accept({ ...identity, id: crypto.randomUUID() }, {}, () => { effects++; })).toThrow("recovery_blocked");
    expect(effects).toBe(0); expect(f.store.list(f.binding)).toEqual(f.list); f.privacy();
  } finally { await f.close(); }
});

test("M06_CAS: self-authorized device is refused and only one competing membership revision commits", async () => {
  const f = await fixture();
  try {
    const attacker = createIdentity(true), before = snapshot(f);
    const forged = signList({ ...f.list.body, epoch: 2, previous: hex(sha(C(f.list))),
      connector: { ...f.self.device, key_id: hex(random(16)), enc_key: createIdentity().device.enc_key },
      devices: [attacker.device] }, attacker.device.id, attacker.signing);
    expect(() => f.store.install(forged, f.list.body.owner_key)).toThrow("untrusted_signer");
    const manager = new MembershipManager(f.store, f.binding, f.self, new PairingSessions(f.store, f.binding, f.self));
    const request = () => ({ clientActionId: hex(random(16)), expectedEpoch: 1, remove: [], pair_id: null });
    expect(() => manager.prepare(attacker.device.id, request())).toThrow("forbidden");
    expect(snapshot(f)).toEqual(before);
    const winner = manager.prepare(f.phone.device.id, request()), competing = request();
    const planned = f.core.db.serialize();
    expect(() => manager.prepare(f.phone.device.id, competing)).toThrow("revision_conflict");
    expect(f.core.db.serialize()).toEqual(planned);
    const connector = manager.stageConnector(winner.plan_id).body;
    const body = { plan_id: winner.plan_id, binding: f.binding, next_epoch: 2, previous: winner.previous,
      endpoint_id: f.phone.device.id, key_id: hex(random(16)), enc_key: createIdentity().device.enc_key };
    manager.propose(f.phone.device.id, winner.plan_id, { body, signature: hex(sign(f.phone.signing, cat(domain("key-proposal"), C(body)))) });
    const next = signList({ ...f.list.body, epoch: 2, previous: winner.previous,
      connector: { ...f.self.device, key_id: connector.key_id, enc_key: connector.enc_key },
      devices: [{ ...f.phone.device, key_id: body.key_id, enc_key: body.enc_key }] }, "owner", f.owner);
    expect(manager.commit(winner.plan_id, next)).toEqual(next);
    const committed = f.core.db.serialize();
    expect(() => manager.prepare(f.phone.device.id, competing)).toThrow("revision_conflict");
    expect(f.core.db.serialize()).toEqual(committed);
    expect(f.store.entries<any>(f.binding, "membership_plan").filter(p => p.value.state === "committed")).toHaveLength(1);
    expect(next.body.devices.some(d => d.id === attacker.device.id)).toBe(false); f.privacy();
  } finally { await f.close(); }
});

for (const change of ["expired", "answered", "hermes_restart", "route", "owner", "option", "revoked"] as const) {
  test(`M07_${change}: stale native approval adds no accepted action, dispatch or effect`, async () => {
    const f = await fixture();
    // Native liveness comes from the stock snapshot, including disappearance
    // on expiry. No invented wall-clock TTL can extend Hermes's response window.
    const approvals = new HermesApprovals(f.core, f.transport, f.hermes(), d => f.transport.publish(d), { profileHomes: { hardening: f.dir } });
    try {
      f.app.hermesApprovals = approvals;
      const cards = approvals.cards, route = f.core.conversation(f.binding, f.channel);
      const native = { instance: "hardening-instance", profile: f.dir };
      const prompt = { kind: "approval", prompt_id: "native-A", execution_generation: 1,
        command: CANARIES[0], description: CANARIES[1], choices: ["once", "deny"] };
      const card = cards.publish(f.binding, route, native, "session-A", prompt);
      const answer = { type: "answer_prompt", channelId: f.channel, conversationId: route.conversationId,
        promptId: card.promptId, promptMessageId: card.messageId, optionId: "once", answerId: crypto.randomUUID(), promptVersion: card.version };
      if (change === "expired") cards.reconcile(f.binding, route, native, "session-A", 1, []);
      if (change === "answered") cards.settle(f.binding, card, "response_window_closed");
      if (change === "hermes_restart") cards.reconcile(f.binding, route, { ...native, instance: "restarted" }, "session-A", 1, []);
      if (change === "route") answer.conversationId = crypto.randomUUID();
      if (change === "owner") {
        const live = f.store.get<any>(f.binding, "prompt", card.promptId);
        f.store.put(f.binding, "prompt", card.promptId, { ...live, review: { ...live.review, owner: "foreign-owner" } });
      }
      if (change === "option") answer.optionId = "always";
      if (change === "revoked") f.app.retireDevice(f.binding, f.scope.deviceId);
      const before = { queue: f.core.count("queue", f.binding), events: f.core.count("events", f.binding), actions: f.store.entries(f.binding, "ledger_action") };
      const result = await f.send("actions", answer);
      expect(result.operation).toBe("error");
      expect({ queue: f.core.count("queue", f.binding), events: f.core.count("events", f.binding), actions: f.store.entries(f.binding, "ledger_action") }).toEqual(before);
      expect(f.codes).toContain(result.body.code);
      expect(f.store.entries(f.binding, "dispatch")).toHaveLength(0);
      expect(f.core.firstQueued(f.binding)).toBeNull(); f.privacy();
    } finally { await approvals.close(); await f.close(); }
  });
}

test("M07_late_result: settling the old native target never changes the replacement chat card", async () => {
  const f = await fixture();
  try {
    const cards = new HermesApprovalCards(f.core, f.transport, d => f.transport.publish(d));
    const route = f.core.conversation(f.binding, f.channel), native = { instance: "native", profile: f.dir };
    const prompt = { kind: "approval", prompt_id: "old", execution_generation: 1, command: CANARIES[0], description: "", choices: ["once", "deny"] };
    const old = cards.publish(f.binding, route, native, "old-session", prompt);
    const replacement = cards.publish(f.binding, route, native, "replacement-session", { ...prompt, prompt_id: "new" });
    const before = f.core.message(f.binding, replacement.messageId, replacement.conversationId);
    cards.settle(f.binding, old, "acknowledged", "once");
    expect(f.core.message(f.binding, replacement.messageId, replacement.conversationId)).toEqual(before);
    expect(cards.get(f.binding, replacement.promptId)!.state).toBe("open");
    expect(f.core.logs(100).join()).toContain("hermes_approval_settled"); f.privacy();
  } finally { await f.close(); }
});

test("M10_decreasing: only the right endpoint's encrypted ACK advances delivery; media remains owed", async () => {
  const f = await fixture();
  try {
    const first = f.store.enqueue(f.binding, f.self, { text: CANARIES[0] });
    const media = new EncryptedMedia(f.store, f.binding).prepare(utf8(CANARIES[1]), "private.txt", "text/plain");
    const second = f.store.enqueue(f.binding, f.self, { kind: "media", manifest: media.manifest });
    expect(f.store.outgoing(f.binding, f.self.device.id).length).toBeGreaterThan(0);
    const ack = (e: typeof first) => ({ kind: "delivery_ack", epoch: 1, sender: f.self.device.id,
      through: e.header.seq, envelope_id: e.header.id, envelope_hash: hex(sha(C(e))) });
    const payload = ack(second), attacker = createIdentity();
    const valid = buildEnvelope({ ...f.envelope("protocol", {}).header }, payload, f.list, f.phone.signing);
    const forged = buildEnvelope({ ...valid.header }, payload, f.list, attacker.signing);
    const before = snapshot(f);
    await expect(f.transport.receive(forged)).rejects.toThrow("invalid_signature");
    expect(snapshot(f)).toEqual(before);
    await f.transport.receive(valid);
    expect(f.store.pendingOutgoing(f.binding, f.self.device.id)).toHaveLength(0);
    const accepted = snapshot(f);
    const decreasing = buildEnvelope({ ...f.envelope("protocol", {}).header }, ack(first), f.list, f.phone.signing);
    await expect(f.transport.receive(decreasing)).rejects.toThrow("invalid_ack");
    expect(snapshot(f)).toEqual(accepted);
    expect(f.store.entries(f.binding, "ack_pending")).toHaveLength(0);
    expect(f.store.outgoing(f.binding, f.self.device.id)).toHaveLength(0);
    expect(f.store.through(f.binding, 1, f.self.device.id)).toBe(second.header.seq);
    expect(f.store.entries(f.binding, "media_saved")).toHaveLength(0); f.privacy();
  } finally { await f.close(); }
});

test("M13_gap_flood: more than 128 envelopes and 32 MiB retain zero out-of-order bytes or effects", async () => {
  const f = await fixture();
  try {
    const gap = f.envelope("actions", { text: CANARIES[0].repeat(6000) }, 2), before = snapshot(f);
    expect(C(gap).length * 140).toBeGreaterThan(32 * 1024 * 1024);
    for (let i = 0; i < 140; i++) {
      await expect(f.transport.receiveLive(gap)).rejects.toThrow(i < 32 ? "sequence_gap" : "work_budget_exhausted");
    }
    expect(snapshot(f)).toEqual(before);
    expect(f.core.db.query("SELECT COUNT(*) AS n FROM e2e_envelopes WHERE outgoing=0").get()).toEqual({ n: 0 });
    expect(f.store.entries(f.binding, "ack_pending")).toHaveLength(0); f.privacy();
  } finally { await f.close(); }
});

test("M04_lost_ACK: stored and repeatedly empty mailboxes leave exact bytes pending across restart", async () => {
  const f = await fixture();
  try {
    f.store.enqueue(f.binding, f.self, { text: CANARIES[0] });
    const original = f.store.pendingOutgoing(f.binding, f.self.device.id);
    await f.transport.flush();
    expect(f.store.pendingOutgoing(f.binding, f.self.device.id)).toEqual(original);
    await f.reopen();
    const sent: unknown[] = [];
    const liar = new E2EAppTransport(f.store, f.binding, f.self, {
      async send(frame) { sent.push(frame); },
      async receive() { return { type: "batch", envelopes: [], more: false }; }, async close() {},
    }, code => f.codes.push(code));
    try {
      for (let i = 0; i < 3; i++) await liar.poll(f.phone.device.id);
      await liar.flush();
      expect(sent.filter((frame: any) => frame.type === "publish").map((frame: any) => frame.envelope)).toEqual(original);
      expect(f.store.pendingOutgoing(f.binding, f.self.device.id)).toEqual(original);
      expect(f.core.db.query("SELECT COUNT(*) AS n FROM e2e_acks").get()).toEqual({ n: 0 });
      expect(f.store.entries(f.binding, "inbox")).toHaveLength(0); f.privacy();
    } finally { await liar.close(); }
  } finally { await f.close(); }
});

test("M08_reverse: every changed signed header is rejected by the receiving device before plaintext admission", async () => {
  const f = await fixture(), db = new Database(":memory:"), phone = new E2EStore(db, random(32));
  try {
    phone.install(f.list, f.list.body.owner_key);
    for (const e of f.store.outgoing(f.binding, f.self.device.id)) phone.receive(e, f.phone);
    const valid = f.store.enqueue(f.binding, f.self, { kind: "event", text: CANARIES[0] });
    const replacements = { binding: "gw-foreign", sender: hex(random(16)), epoch: 2, seq: valid.header.seq + 1,
      time: valid.header.time + 1, bucket: valid.header.bucket * 2, nonce: hex(random(12)), notify_class: "answer", recipients: [], id: hex(random(16)), v: 2 };
    const before = db.serialize(); let plaintextAdmissions = 0;
    for (const [field, value] of Object.entries(replacements)) {
      const changed = structuredClone(valid); Object.assign(changed.header, { [field]: value });
      expect(() => phone.receive(changed, f.phone, () => { plaintextAdmissions++; })).toThrow();
      expect(db.serialize()).toEqual(before);
    }
    expect(plaintextAdmissions).toBe(0);
    phone.receive(valid, f.phone, () => { plaintextAdmissions++; });
    expect(plaintextAdmissions).toBe(1); f.privacy();
  } finally { phone.destroy(); db.close(); await f.close(); }
});

for (const attack of ["404", "old_discovery", "expired_auth", "unknown_version", "broken_tag", "plaintext_preview", "plaintext_media", "push_hint"] as const) {
  test(`${attack === "push_hint" ? "M08" : "M09"}_${attack}: mailbox tricks cannot switch mode or project plaintext`, async () => {
    const f = await fixture();
    let transport: E2EAppTransport | undefined;
    try {
      const frames = {
        "404": { type: "error", code: "not_found" },
        old_discovery: { type: "discovery", mode: "legacy", version: 0 },
        expired_auth: { type: "error", code: "unauthenticated" },
        plaintext_preview: { type: "batch", envelopes: [], more: false, preview: CANARIES[0] },
        plaintext_media: { type: "media", bytes: CANARIES[1] },
        push_hint: { type: "push", binding: f.binding, chat_id: f.channel, through: 999, notify_class: "attention", action: CANARIES[0] },
      };
      const invalid = f.envelope("protocol", { maxVersion: 3, accept: [] });
      if (attack === "unknown_version") Object.assign(invalid.header, { v: 99 });
      if (attack === "broken_tag") invalid.ciphertext = (invalid.ciphertext[0] === "0" ? "1" : "0") + invalid.ciphertext.slice(1);
      const response = attack === "unknown_version" || attack === "broken_tag"
        ? { type: "batch", envelopes: [invalid], more: false } : frames[attack];
      const sent: unknown[] = [];
      transport = new E2EAppTransport(f.store, f.binding, f.self, {
        async send(frame) { sent.push(frame); }, async receive() { return response; }, async close() {},
      }, code => f.codes.push(code));
      transport.attach(f.app);
      const before = snapshot(f);
      const runtime = Object.assign(Object.create(E2ERuntime.prototype), { core: f.core, stopped: false, chain: Promise.resolve() }) as {
        schedule(work: () => Promise<void>): void; chain: Promise<void>;
      };
      let rejected: unknown;
      runtime.schedule(async () => {
        try { await transport!.poll(f.phone.device.id); }
        catch (error) { rejected = error; throw error; }
      });
      await runtime.chain;
      expect(rejected).toBeInstanceOf(Error);
      expect(f.core.logs(1)[0]).toContain("encrypted_work_blocked");
      expect(snapshot(f)).toEqual(before);
      expect(sent).toEqual([{ type: "fetch", epoch: 1, sender: f.phone.device.id, after: 0, limit: 100 }]);
      await transport.close(); transport = undefined; await f.reopen();
      expect(snapshot(f)).toEqual(before);
      expect(f.store.outgoing(f.binding, f.self.device.id).every(e => e.header.mode === "e2e_v1")).toBe(true); f.privacy();
    } finally { await transport?.close(); await f.close(); }
  });
}

test("M12_resources: all 12 family routes refuse foreign blobs, auth challenges and history", async () => {
  const family: Fixture[] = [], clients: MailboxClient[] = [], phones: MailboxClient[] = [];
  try {
    for (let i = 0; i < 4; i++) family.push(await fixture());
    // A single production mailbox database proves binding scoping; separate
    // mock mailboxes could trivially return empty foreign history.
    const mailbox = family[0]!.mailbox, files: string[] = [];
    for (const [index, f] of family.entries()) {
      if (index) {
        mailbox.provision({ binding: f.binding, connector: f.self.device, expires: Date.now() + 600000 });
        const registration = await mailbox.connect(f.binding, f.self);
        try { await registration.send({ type: "register", list: f.list }); } finally { await registration.close(); }
      }
      const client = await mailbox.connect(f.binding, f.self), phone = await mailbox.connect(f.binding, f.phone);
      clients.push(client); phones.push(phone);
      const out = f.store.enqueue(f.binding, f.self, { kind: "event", text: CANARIES[0] });
      for (const e of f.store.outgoing(f.binding, f.self.device.id)) { await client.send({ type: "publish", envelope: e }); await client.receive(); }
      const file = hex(random(16)); files.push(file);
      await client.send({ type: "blob_reserve", file_id: file, chunks: 1, recipients: [f.phone.device.id] });
      await client.blob!("PUT", file, 0, random(65552));
      expect((await phone.blob!("GET", file, 0))?.length).toBe(65552);
      // Positive control: each phone has actual own-binding history to protect.
      await phone.send({ type: "fetch", epoch: 1, sender: f.self.device.id, after: 0, limit: 100 });
      expect((await phone.receive()).envelopes.some((e: any) => e.header.id === out.header.id)).toBe(true);
    }
    let pairs = 0, foreignReads = 0;
    for (let source = 0; source < 4; source++) for (let target = 0; target < 4; target++) {
      if (source === target) continue;
      const src = family[source]!, dst = family[target]!, phone = phones[target]!, before = snapshot(dst);
      await phone.send({ type: "fetch", epoch: 1, sender: src.self.device.id, after: 0, limit: 100 });
      const history = await phone.receive(); foreignReads += history.envelopes.length;
      expect(history.envelopes).toEqual([]);
      await expect(phone.blob!("GET", files[source]!, 0)).rejects.toThrow("forbidden");
      await expect(mailbox.connect(dst.binding, src.phone)).rejects.toThrow("unauthenticated");
      const challenge = mailbox.challenge(dst.binding, dst.phone.device.id);
      const proof = transportProof(challenge, dst.phone, mailbox.origin, dst.binding, Date.now());
      proof.challenge = { ...challenge, binding: src.binding };
      expect(() => mailbox.authenticate(proof, challenge)).toThrow("unauthenticated");
      expect(snapshot(dst)).toEqual(before); expect(dst.core.firstQueued(dst.binding)).toBeNull(); pairs++;
    }
    expect({ pairs, foreignReads }).toEqual({ pairs: 12, foreignReads: 0 });
    for (const f of family) f.privacy();
  } finally {
    for (const client of [...clients, ...phones]) await client.close();
    for (const f of family) await f.close();
  }
});

test("M13_wake_flood: repeated hints cannot exceed the persisted fetch budget or advance delivery", async () => {
  const f = await fixture();
  let transport: E2EAppTransport | undefined;
  try {
    let fetches = 0;
    transport = new E2EAppTransport(f.store, f.binding, f.self, {
      async send() { fetches++; }, async receive() { return { type: "batch", envelopes: [], more: false }; }, async close() {},
    }, code => f.codes.push(code));
    const before = snapshot(f);
    for (let i = 0; i < 140; i++) {
      if (i < 4) expect(await transport.poll(f.phone.device.id)).toBe(false);
      else await expect(transport.poll(f.phone.device.id)).rejects.toThrow("work_budget_exhausted");
    }
    expect(fetches).toBe(4); expect(snapshot(f)).toEqual(before);
    await transport.close(); transport = undefined; await f.reopen();
    transport = new E2EAppTransport(f.store, f.binding, f.self, {
      async send() { fetches++; }, async receive() { throw Error("must_not_fetch"); }, async close() {},
    }, code => f.codes.push(code));
    await expect(transport.poll(f.phone.device.id)).rejects.toThrow("work_budget_exhausted");
    expect(fetches).toBe(4); expect(snapshot(f)).toEqual(before); f.privacy();
  } finally { await transport?.close(); await f.close(); }
});

test("M01-M13_shared_cases: cross-stack catalog preserves the runner's manifest contract and every matrix ID", async () => {
  const shared = await Bun.file(new URL("../../../test/e2e/hermes_e2e/malicious-mailbox.json", import.meta.url)).json();
  const contract = await Bun.file(new URL("../../../test/fixtures/hermes_e2e_hardening/cases.json", import.meta.url)).json();
  expect(shared.format).toBe(contract.format);
  expect(shared.cases.map((c: any) => c.id)).toEqual(Array.from({ length: 13 }, (_, i) => `M${String(i + 1).padStart(2, "0")}`));
  for (const row of shared.cases) {
    const original = contract.cases.find((c: any) => c.id === row.id);
    for (const key of ["id", "owner", "expectedOutcome", "errorCode"]) expect(row[key]).toEqual(original[key]);
    expect(row.directions.length).toBeGreaterThan(0);
    expect(row.variants.length).toBeGreaterThan(0);
    expect(new Set(row.variants).size).toBe(row.variants.length);
    expect(row.assertions.length).toBeGreaterThan(0);
  }
});

for (const scenario of ["M02", "M03"] as const) {
  test(`${scenario}_reverse_restart: device receive protects exact replay and prefix ordering durably`, async () => {
    const f = await fixture(), key = random(32), path = `${f.dir}/device.sqlite`;
    let db = new Database(path), phone = new E2EStore(db, key);
    const reopen = () => { phone.destroy(); db.close(); db = new Database(path); phone = new E2EStore(db, key); };
    try {
      phone.install(f.list, f.list.body.owner_key);
      for (const e of f.store.outgoing(f.binding, f.self.device.id)) phone.receive(e, f.phone);
      const first = f.store.enqueue(f.binding, f.self, { kind: "event", n: 1, text: CANARIES[0] });
      if (scenario === "M02") {
        let commits = 0;
        const receipt = phone.receive(first, f.phone, () => { commits++; }); reopen();
        const before = db.serialize(), retry = phone.receive(first, f.phone, () => { commits++; });
        expect(retry.duplicate).toBe(true); expect(retry.ack).toEqual(receipt.ack);
        expect(db.serialize()).toEqual(before); expect(commits).toBe(1);
        const changed = buildEnvelope({ ...first.header }, { kind: "event", n: 2 }, f.list, f.self.signing);
        expect(() => phone.receive(changed, f.phone, () => { commits++; })).toThrow("idempotency_conflict");
        expect(db.serialize()).toEqual(before); expect(commits).toBe(1);
        expect(phone.entries(f.binding, "inbox").filter(r => r.id === `${first.header.sender}_${first.header.id}`)).toHaveLength(1);
      } else {
        const second = f.store.enqueue(f.binding, f.self, { kind: "event", n: 2, text: CANARIES[1] });
        const before = db.serialize(), order: number[] = [];
        expect(() => phone.receive(second, f.phone, p => { order.push(p.n); })).toThrow("sequence_gap");
        expect(db.serialize()).toEqual(before); expect(order).toEqual([]);
        expect(phone.through(f.binding, 1, f.self.device.id)).toBe(first.header.seq - 1);
        reopen();
        phone.receive(first, f.phone, p => { order.push(p.n); });
        phone.receive(second, f.phone, p => { order.push(p.n); });
        phone.receive(second, f.phone, p => { order.push(p.n); });
        expect(order).toEqual([1, 2]);
        expect(phone.through(f.binding, 1, f.self.device.id)).toBe(second.header.seq);
      }
      f.privacy();
    } finally { phone.destroy(); db.close(); key.fill(0); await f.close(); }
  });
}

