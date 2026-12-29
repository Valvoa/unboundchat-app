// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { Database } from "bun:sqlite";
import { hex, hpkeSeal, publicKey, random, unhex } from "../../src/e2e/crypto";
import { bootstrapEnvelope, openBootstrap, padded, signList } from "../../src/e2e/wire";
import { E2EStore } from "../../src/e2e/store";
import { createIdentity, PairingSessions, saveIdentity } from "../../src/e2e/pairing";
import * as wire from "../../src/e2e/trusted-add-code-wire";

const version = { extension: "trusted_add_code_v1", revision: 6 };
const id = () => hex(random(16));

// One connector and one device per list: a chain page carries 32 epochs.
function reserved(epochs: number) {
  const db = new Database(":memory:"), store = new E2EStore(db, random(32));
  const self = createIdentity(), a = createIdentity(true), b = createIdentity(), owner = random(32);
  const binding = "gw-add-code", logs: string[] = [], time = { wall: Date.now(), mono: 100 };
  let list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: hex(publicKey("Ed25519", owner)), connector: self.device, devices: [a.device] }, "owner", owner);
  store.install(list, list.body.owner_key);
  for (let epoch = 2; epoch <= epochs; epoch++) {
    // Owner-signed successors must rotate every survivor's encryption key.
    for (const peer of [self, a]) {
      const fresh = createIdentity(); peer.encryption = fresh.encryption;
      peer.device = { ...peer.device, enc_key: fresh.device.enc_key, key_id: fresh.device.key_id };
    }
    list = signList({ ...list.body, epoch, previous: wire.codeHash(list), connector: self.device, devices: [a.device] }, "owner", owner);
    store.install(list, list.body.owner_key);
  }
  saveIdentity(store, binding, self);
  const sessions = new PairingSessions(store, binding, self, () => time.wall,
    (code, count) => logs.push(count === undefined ? code : `${code}:${count}`), { id: "test-boot", now: () => time.mono });
  const offerFor = () => {
    const request = { ...version, origin: "https://mail.test", locator: "AB", record_id: id(), record_salt: id(), binding, requester: a.device.id, clientActionId: id(), epoch: epochs, list_hash: wire.codeHash(list), owner_key: list.body.owner_key, admin: false };
    return sessions.code.offer(a.device.id, { request, owner_signature: wire.signCodeMessage("offer-request", request, owner).signature }, "wss://mail.test/e2e/v1");
  };
  const offered = offerFor(), pair = offered.pair_id;
  const { offer, ticket } = openBootstrap(offered.envelope, binding, a, self.device).body as { offer: wire.CodeOffer; ticket: wire.CodeTicket };
  const redeem = { ...version, origin: ticket.origin, ticket_id: ticket.ticket_id, ticket_hash: offer.body.ticket_hash, request_id: id(), device: b.device, issued: ticket.issued, expires: ticket.expires };
  const proof = wire.ticketRequestProof(ticket.ticket_key, redeem);
  const header = { ...version, origin: ticket.origin, ticket_id: ticket.ticket_id, request_id: redeem.request_id };
  const ctx = wire.ticketHpkeContext("request", offer.body.ticket_hash, header);
  const sealed = hpkeSeal(unhex(ticket.bootstrap_enc), ctx.info, ctx.aad, padded({ body: redeem, proof, signature: wire.signCodeMessage("ticket-redeem-signature", redeem, b.signing, proof).signature }, 4096));
  sessions.code.redeem({ header, enc: hex(sealed.enc), ciphertext: hex(sealed.ct) });
  const send = (operation: string, body: unknown) =>
    sessions.receive(pair, bootstrapEnvelope(binding, { kind: version.extension, revision: 6, operation, body }, b, self.device));
  const page = (after: number) => openBootstrap(send("chain_request", { device: b.device, invitation_hash: wire.codeHash(offer.body.invitation), after_epoch: after })!, binding, b, self.device).body;
  function confirm() {
    const hello = { pair_id: pair, offer_hash: wire.codeHash(offer), invitation_hash: wire.codeHash(offer.body.invitation), sas_commitment: offer.body.sas_commitment, device: b.device, device_nonce: hex(random(32)) };
    const challenge = openBootstrap(send("hello", hello)!, binding, b, self.device).body, transcript = challenge.transcript;
    send("proof", { ...challenge, device_proof: wire.codePairValues(transcript, offer.body.invitation.body.qr.secret).device_proof, device_signature: wire.signCodeMessage("pair-transcript", transcript, b.signing).signature });
    send("ready", wire.signCodeMessage("ready", { ...version, pair_id: pair, offer_hash: wire.codeHash(offer), transcript_hash: wire.codeHash(transcript), device_id: b.device.id, displayed: true }, b.signing));
    send("comparison", wire.signCodeMessage("joiner-comparison", { ...wire.comparisonContext(offer, transcript), sas_commitment: offer.body.sas_commitment, confirmation_action_id: id() }, b.signing));
  }
  const state = () => store.get<any>(binding, "code_pair", pair);
  return { db, logs, page, confirm, state, offerFor };
}
const history = (logs: string[]) => logs.filter(code => code.startsWith("trusted_add_code_history_too_long"));

test("a chain needing a sixth page is classified once, before the generic limit", () => {
  const f = reserved(161);
  try {
    for (const after of [0, 32, 64, 96]) expect(f.page(after).more).toBe(true);
    expect(history(f.logs)).toEqual([]);
    expect(f.page(128).more).toBe(true);
    expect(history(f.logs)).toEqual(["trusted_add_code_history_too_long:5"]);
    // An older joiner that keeps going still meets the unchanged frozen limit.
    expect(f.page(160).more).toBe(false);
    expect(() => f.confirm()).toThrow("limit_exceeded");
    expect(f.state().packet_count).toBe(16);
    expect(history(f.logs)).toEqual(["trusted_add_code_history_too_long:5"]);
    expect(f.logs).toContain("trusted_add_code_error_limit");
  } finally { f.db.close(); }
});

test("a chain that fits in five pages confirms exactly as before", () => {
  const f = reserved(160);
  try {
    for (const after of [0, 32, 64, 96]) expect(f.page(after).more).toBe(true);
    expect(f.page(128).more).toBe(false);
    f.confirm();
    expect(f.state().state).toBe("joiner_confirmed");
    expect(f.state().packet_count).toBe(15);
    expect(history(f.logs)).toEqual([]);
  } finally { f.db.close(); }
});

test("another limit_exceeded refusal is not classified as history", () => {
  const f = reserved(1);
  try {
    expect(f.page(0).more).toBe(false);
    f.offerFor();
    expect(() => f.offerFor()).toThrow("limit_exceeded");
    expect(f.logs).toContain("trusted_add_code_error_limit");
    expect(history(f.logs)).toEqual([]);
  } finally { f.db.close(); }
});
