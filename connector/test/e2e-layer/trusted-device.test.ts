// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { fixture } from "../hardening/fixtures";
import { createIdentity, PairingSessions } from "../../src/e2e/pairing";
import { MembershipManager } from "../../src/e2e/membership";
import { EncryptedMedia } from "../../src/e2e/media";
import { C, cat, hex, publicKey, random, sha, sign, unhex } from "../../src/e2e/crypto";
import { bootstrapEnvelope, buildEnvelope, domain, newHeader, openBootstrap, openEnvelope, pairing, signList, type Envelope, type QR } from "../../src/e2e/wire";
import { verifyInvitation, verifyTrustedChain } from "../../src/e2e/trusted-add";
import * as reference from "../fixtures/protocol/reference/protocol";

async function setup() {
  const f = await fixture(), offers: { qr: QR; envelope: Envelope }[] = [];
  const clock = { now: Date.now() };
  const sessions = new PairingSessions(f.store, f.binding, f.self, () => clock.now);
  f.transport.services.pairing = sessions;
  f.transport.services.membership = new MembershipManager(f.store, f.binding, f.self, sessions);
  f.transport.services.pairOffers = {
    url: "https://127.0.0.1/e2e/v1",
    deliver(qr: QR, envelope: Envelope) { offers.push({ qr, envelope }); },
  };
  return { ...f, get store() { return f.store; }, get transport() { return f.transport; }, sessions, offers, clock };
}

test("trusted device offer stays private, exact retries reuse it, changed or stolen IDs fail", async () => {
  const f = await setup();
  try {
    const request = { clientActionId: hex(random(16)), admin: false };
    const firstPacket = f.envelope("pair_offer", request);
    await f.transport.receive(firstPacket);
    expect(f.offers).toHaveLength(1);
    await f.transport.receive(firstPacket);
    expect(f.offers).toHaveLength(1);
    const offered = f.offers[0]!;
    const body = openBootstrap(offered.envelope, f.binding, f.phone, f.self.device);
    expect(body.kind).toBe("pair"); expect(body.operation).toBe("offer");
    verifyInvitation(body.body, f.clock.now); verifyTrustedChain(body.body, [f.list]);
    expect(body.body.body.qr).toEqual(offered.qr);
    expect(body.body.body.admin).toBe(false);
    expect(offered.envelope.header.recipients).toEqual([{ id: f.phone.device.id, key_id: f.phone.device.key_id }]);
    const apps = f.store.outgoing(f.binding, f.self.device.id).map(e => openEnvelope(e, f.phone.device.id, f.phone.encryption, f.list));
    expect(JSON.stringify(apps)).not.toContain(offered.qr.secret);
    expect(apps.some(a => a.operation === "error")).toBe(false);
    await f.send("pair_offer", request);
    expect(f.offers).toHaveLength(2);
    expect(f.offers[1]).toEqual(offered);
    expect(f.store.entries(f.binding, "pair")).toHaveLength(1);
    expect((await f.send("pair_offer", { ...request, admin: true })).body.code).toBe("idempotency_conflict");
    expect((await f.send("pair_offer", { ...request, extra: true })).body.code).toBe("invalid_shape");
    expect(f.store.list(f.binding)).toEqual(f.list);
    // Expiry is terminal. Replaying an action cannot mint a fresh bearer secret.
    f.clock.now = offered.qr.expires;
    expect((await f.send("pair_offer", request)).body.code).toBe("pair_expired");
    expect(f.offers).toHaveLength(2);
    expect(f.store.get<any>(f.binding, "pair", offered.qr.pair_id).secret).toBeNull();
  } finally { await f.close(); }
});

test("trusted add requires both SAS checks, survivor keys and owner signature; old ciphertext stays closed", async () => {
  const f = await setup();
  try {
    const old = f.store.enqueue(f.binding, f.self, { kind: "app_v3", operation: "live", body: { text: "before join" } });
    const oldMedia = new EncryptedMedia(f.store, f.binding).prepare(new Uint8Array([1, 2, 3]), "old.bin", "application/octet-stream");
    f.store.enqueue(f.binding, f.self, { kind: "app_v3", operation: "media_manifest", body: { eventId: "old-media", manifest: oldMedia.manifest } });
    await f.send("pair_offer", { clientActionId: hex(random(16)), admin: false });
    expect(f.offers).toHaveLength(1);
    const qr = f.offers[0]!.qr, added = createIdentity();
    const packet = (operation: string, body: unknown) => bootstrapEnvelope(f.binding, { kind: "pair", operation, body }, added, f.self.device);
    const invitation = openBootstrap(f.offers[0]!.envelope, f.binding, f.phone, f.self.device).body;
    const chain = f.sessions.receive(qr.pair_id, bootstrapEnvelope(f.binding, { kind: "trusted_add_v1", operation: "chain_request", body: { device: added.device, invitation_hash: hex(sha(C(invitation))), after_epoch: 0 } }, added, f.self.device))!;
    expect(openBootstrap(chain, f.binding, added, f.self.device).body.lists).toEqual([f.list]);
    const challenge = openBootstrap(f.sessions.receive(qr.pair_id, packet("hello", { device: added.device, device_nonce: hex(random(32)), owner_key: f.list.body.owner_key }))!, f.binding, added, f.self.device).body;
    const proof = pairing(challenge.transcript, unhex(qr.secret), Date.now());
    f.sessions.receive(qr.pair_id, packet("proof", { transcript: challenge.transcript, device_proof: proof.device_proof, connector_proof: challenge.connector_proof, connector_signature: challenge.connector_signature, device_signature: hex(sign(added.signing, cat(domain("pair-transcript"), C(challenge.transcript)))) }));
    const prepare = { clientActionId: hex(random(16)), expectedEpoch: 1, remove: [], pair_id: qr.pair_id };
    expect((await f.send("membership_prepare", prepare)).body.code).toBe("pair_used");
    f.sessions.receive(qr.pair_id, packet("confirm", { pair_id: qr.pair_id, transcript_hash: proof.hash, confirmed: true }));
    expect(f.sessions.sas(qr.pair_id)).toBe(proof.sas);
    f.sessions.confirmConsole(qr.pair_id, true);
    const plan = (await f.send("membership_prepare", prepare)).body;
    expect(plan.added).toEqual(added.device);
    const nextKey = random(32), proposalBody = { plan_id: plan.plan_id, binding: f.binding, next_epoch: 2, previous: plan.previous, endpoint_id: f.phone.device.id, key_id: hex(random(16)), enc_key: hex(publicKey("X25519", nextKey)) };
    const proposal = { body: proposalBody, signature: hex(sign(f.phone.signing, cat(domain("key-proposal"), C(proposalBody)))) };
    const ready = (await f.send("key_proposal", { plan_id: plan.plan_id, proposal })).body;
    const connectorProposal = ready.proposals.find((p: any) => p.body.endpoint_id === f.self.device.id).body;
    const survivor = { ...f.phone.device, key_id: proposalBody.key_id, enc_key: proposalBody.enc_key };
    const next = signList({ ...f.list.body, epoch: 2, previous: plan.previous, connector: { ...f.self.device, key_id: connectorProposal.key_id, enc_key: connectorProposal.enc_key }, devices: [survivor, added.device].sort((a, b) => a.id < b.id ? -1 : 1) }, "owner", f.owner);
    const forged = signList(next.body, "owner", added.signing);
    expect((await f.send("membership_commit", { plan_id: plan.plan_id, list: forged })).body.code).toBe("invalid_signature");
    await f.send("pair_offer", { clientActionId: hex(random(16)), admin: false });
    const retiredOffer = f.offers.at(-1)!.qr;
    // receive() emits the reply under the new epoch, so open it with the staged key.
    const commit = f.envelope("membership_commit", { plan_id: plan.plan_id, list: next });
    await f.transport.receive(commit);
    await reference.verifyList(next, f.list.body.owner_key, f.list);
    const messages = f.store.outgoing(f.binding, f.self.device.id).map(e => openEnvelope(e, added.device.id, added.encryption, next));
    expect(messages[0].operation).toBe("membership_result");
    expect(messages.some(m => m.operation === "media_manifest")).toBe(false);
    expect(f.sessions.status(qr.pair_id).state).toBe("paired");
    expect(f.sessions.status(retiredOffer.pair_id).state).toBe("cancelled");
    expect(f.store.get<any>(f.binding, "pair", retiredOffer.pair_id).secret).toBeNull();
    expect(f.store.get<any>(f.binding, "pair", qr.pair_id).secret).toBeNull();
    const receipt = f.store.get<Envelope>(f.binding, "pair_result", qr.pair_id)!;
    expect(openBootstrap(receipt, f.binding, added, f.list.body.connector).body).toEqual(next);
    expect(() => openEnvelope(old, added.device.id, added.encryption, f.list)).toThrow();
    expect(() => f.sessions.completedPair(qr.pair_id)).toThrow("pair_used");
    expect(() => f.sessions.receive(qr.pair_id, packet("hello", { device: added.device, device_nonce: hex(random(32)), owner_key: f.list.body.owner_key }))).toThrow("pair_used");
    f.transport.reconcileScopes();
    const freshScope = f.store.get<any>(f.binding, "scope", added.device.id).scope;
    const payload = { kind: "app_v3", operation: "protocol", request_id: hex(random(16)), scope: freshScope, body: { maxVersion: 3, accept: [] }, preview: null };
    await f.transport.receive(buildEnvelope(newHeader(next, added.device.id, 1, payload), payload, next, added.signing));
    expect(f.store.outgoing(f.binding, f.self.device.id).map(e => openEnvelope(e, added.device.id, added.encryption, next)).some(m => m.operation === "protocol_result")).toBe(true);
    f.transport.publish({ event: { eventId: crypto.randomUUID(), gatewayId: f.binding, content: "after join", metadata: { version: 2, contentKind: "text", textFormat: "plain" } } as any, notify_class: "final", preview: "after join", displayText: "after join", cron: null });
    expect(f.store.outgoing(f.binding, f.self.device.id).map(e => openEnvelope(e, added.device.id, added.encryption, next)).find(m => m.operation === "event").body.content).toBe("after join");
    // §11 permits new-epoch history snapshots; it never grants old envelope/media keys.
    expect(f.store.outgoing(f.binding, f.self.device.id).every(e => e.header.epoch === 2)).toBe(true);
  } finally { await f.close(); }
});

test("unknown and revoked devices cannot request offers, even with a saved scope", async () => {
  const f = await setup();
  try {
    const unknown = createIdentity(true), payload = { kind: "app_v3", operation: "pair_offer", request_id: hex(random(16)), scope: f.scope, body: { clientActionId: hex(random(16)), admin: false }, preview: null };
    const injected = { ...f.list, body: { ...f.list.body, devices: [unknown.device] } };
    const forged = buildEnvelope(newHeader(injected, unknown.device.id, 1, payload), payload, injected, unknown.signing);
    await expect(f.transport.receive(forged)).rejects.toThrow();
    const revoked = f.envelope("pair_offer", payload.body);
    const survivor = createIdentity(true), key = random(32);
    const next = signList({ ...f.list.body, epoch: 2, previous: hex(sha(C(f.list))), connector: { ...f.self.device, key_id: hex(random(16)), enc_key: hex(publicKey("X25519", key)) }, devices: [survivor.device] }, "owner", f.owner);
    f.store.install(next, f.list.body.owner_key);
    f.self.encryption.fill(0); f.self.encryption = key; f.self.device = next.body.connector;
    await expect(f.transport.receive(revoked)).rejects.toThrow("stale_epoch");
    const fakeList = { ...next, body: { ...next.body, devices: [f.phone.device] } };
    const freshForgery = buildEnvelope(newHeader(fakeList, f.phone.device.id, 1, payload), payload, fakeList, f.phone.signing);
    await expect(f.transport.receive(freshForgery)).rejects.toThrow();
    expect(f.offers).toHaveLength(0);
  } finally { await f.close(); }
});

test("a current unflagged device has no offer authority", async () => {
  const f = await setup();
  try {
    // Fixture genesis: a normal member, with a valid owner signature.
    const list = signList({ ...f.list.body, devices: [{ ...f.phone.device, admin: false }] }, "owner", f.owner);
    f.store.put(f.binding, "list", "current", list);
    expect((await f.send("pair_offer", { clientActionId: hex(random(16)), admin: false })).body.code).toBe("forbidden");
    expect(f.offers).toHaveLength(0);
  } finally { await f.close(); }
});

test("an offer action stays bound to its requester after the pairing manager reloads", async () => {
  const f = await setup();
  try {
    const other = createIdentity(true), list = signList({ ...f.list.body, devices: [f.phone.device, other.device].sort((a, b) => a.id < b.id ? -1 : 1) }, "owner", f.owner);
    f.store.put(f.binding, "list", "current", list);
    const before = f.store.through(f.binding, 1, f.self.device.id);
    const otherScope = f.transport.enrollScope(other.device.id), request = { clientActionId: hex(random(16)), admin: true };
    await f.transport.receive(f.envelope("pair_offer", request));
    expect(f.offers).toHaveLength(1);
    f.transport.services.pairing = new PairingSessions(f.store, f.binding, f.self, () => f.clock.now);
    await f.transport.receive(f.envelope("pair_offer", request));
    expect(f.offers[1]).toEqual(f.offers[0]);
    const payload = { kind: "app_v3", operation: "pair_offer", request_id: hex(random(16)), scope: otherScope, body: request, preview: null };
    await f.transport.receive(buildEnvelope(newHeader(list, other.device.id, 1, payload), payload, list, other.signing));
    const result = f.store.outgoing(f.binding, f.self.device.id, before).map(e => openEnvelope(e, other.device.id, other.encryption, list)).find(m => m.request_id === payload.request_id);
    expect(result.body.code).toBe("forbidden");
    expect(f.offers).toHaveLength(2);
  } finally { await f.close(); }
});

test("a lost asynchronous offer handoff is retried with the saved QR", async () => {
  const f = await setup();
  try {
    const delivery = f.transport.services.pairOffers!, deliver = delivery.deliver;
    delivery.deliver = async () => { throw Error("mailbox_timeout_unknown"); };
    const request = { clientActionId: hex(random(16)), admin: false };
    expect((await f.send("pair_offer", request)).body.code).toBe("mailbox_timeout_unknown");
    const pairId = f.store.entries(f.binding, "pair")[0]!.id;
    delivery.deliver = deliver;
    await f.send("pair_offer", request);
    expect(f.offers).toHaveLength(1);
    expect(f.offers[0]!.qr.pair_id).toBe(pairId);
    expect(f.store.entries(f.binding, "pair")).toHaveLength(1);
  } finally { await f.close(); }
});

test("trusted invite binds one endpoint and chain head; unknown owners still fail", async () => {
  const f = await setup();
  try {
    await f.send("pair_offer", { clientActionId: hex(random(16)), admin: false });
    const offer = f.offers[0]!, invite = openBootstrap(offer.envelope, f.binding, f.phone, f.self.device).body;
    const added = createIdentity(), other = createIdentity();
    const request = (peer: typeof added, after_epoch = 0) => bootstrapEnvelope(f.binding, {
      kind: "trusted_add_v1", operation: "chain_request", body: { device: peer.device, invitation_hash: hex(sha(C(invite))), after_epoch },
    }, peer, f.self.device);
    const first = request(added);
    const page = f.sessions.receive(offer.qr.pair_id, first)!;
    expect(openBootstrap(page, f.binding, added, f.self.device).body.lists).toEqual([f.list]);
    expect(f.sessions.receive(offer.qr.pair_id, first)).toEqual(page);
    expect(() => f.sessions.receive(offer.qr.pair_id, request(other))).toThrow("forbidden");
    expect(() => f.sessions.receive(offer.qr.pair_id, request(added, 1))).toThrow("list_rollback");
    const wrongOwner = bootstrapEnvelope(f.binding, { kind: "pair", operation: "hello", body: { device: added.device, device_nonce: hex(random(32)), owner_key: hex(publicKey("Ed25519", random(32))) } }, added, f.self.device);
    expect(() => f.sessions.receive(offer.qr.pair_id, wrongOwner)).toThrow("untrusted_signer");
    const saved = f.store.get<any>(f.binding, "pair", offer.qr.pair_id);
    expect(saved.secret).toBeNull(); expect(saved.invitation).toBeUndefined();
  } finally { await f.close(); }
});

test("trusted hello cannot skip chain verification, and stale invitations cannot fetch", async () => {
  const f = await setup();
  try {
    await f.send("pair_offer", { clientActionId: hex(random(16)), admin: false });
    const offer = f.offers[0]!, added = createIdentity();
    const hello = bootstrapEnvelope(f.binding, { kind: "pair", operation: "hello", body: { device: added.device, device_nonce: hex(random(32)), owner_key: f.list.body.owner_key } }, added, f.self.device);
    expect(() => f.sessions.receive(offer.qr.pair_id, hello)).toThrow("list_rollback");
    await f.send("pair_offer", { clientActionId: hex(random(16)), admin: false });
    const newer = f.offers[1]!, invite = openBootstrap(newer.envelope, f.binding, f.phone, f.self.device).body;
    const key = random(32), phoneKey = random(32);
    const next = signList({ ...f.list.body, epoch: 2, previous: hex(sha(C(f.list))), connector: { ...f.self.device, key_id: hex(random(16)), enc_key: hex(publicKey("X25519", key)) }, devices: [{ ...f.phone.device, key_id: hex(random(16)), enc_key: hex(publicKey("X25519", phoneKey)) }] }, "owner", f.owner);
    f.store.install(next, f.list.body.owner_key);
    const packet = bootstrapEnvelope(f.binding, { kind: "trusted_add_v1", operation: "chain_request", body: { device: added.device, invitation_hash: hex(sha(C(invite))), after_epoch: 0 } }, added, f.self.device);
    expect(() => f.sessions.receive(newer.qr.pair_id, packet)).toThrow("revision_conflict");
  } finally { await f.close(); }
});

test("authenticated cancel erases the invite, rejects a copied chain request, and survives file-backed restart", async () => {
  const f = await setup();
  try {
    const request = { clientActionId: hex(random(16)), admin: false };
    await f.send("pair_offer", request);
    const offer = f.offers[0]!;
    const invitation = openBootstrap(offer.envelope, f.binding, f.phone, f.self.device).body;
    const joining = createIdentity();
    const chain = bootstrapEnvelope(f.binding, { kind: "trusted_add_v1", operation: "chain_request", body: { device: joining.device, invitation_hash: hex(sha(C(invitation))), after_epoch: 0 } }, joining, f.self.device);
    expect(f.sessions.receive(offer.qr.pair_id, chain)).not.toBeNull();
    const cancel = { pair_id: offer.qr.pair_id, clientActionId: request.clientActionId };
    expect(() => f.sessions.cancelOffer(joining.device.id, cancel)).toThrow("forbidden");
    expect(() => f.sessions.cancelOffer(f.phone.device.id, { ...cancel, pair_id: hex(random(16)) })).toThrow("forbidden");
    const cancelled = await f.send("membership_cancel", { plan_id: request.clientActionId, clientActionId: request.clientActionId });
    expect(cancelled.operation).toBe("membership_plan");
    expect(cancelled.body.plan_id).toBe(request.clientActionId);
    expect(cancelled.body.added).toBeNull();
    expect(cancelled.body.proposals).toEqual([]);
    expect(() => f.sessions.receive(offer.qr.pair_id, chain)).toThrow("pair_used");
    expect(f.store.get<any>(f.binding, "pair", offer.qr.pair_id).secret).toBeNull();
    expect(f.store.get<any>(f.binding, "pair", offer.qr.pair_id).invitation).toBeUndefined();
    await f.reopen();
    const restarted = new PairingSessions(f.store, f.binding, f.self);
    expect(restarted.status(offer.qr.pair_id).state).toBe("cancelled");
    f.transport.services.pairing = restarted;
    f.transport.services.membership = new MembershipManager(f.store, f.binding, f.self, restarted);
    expect((await f.send("membership_cancel", { plan_id: request.clientActionId, clientActionId: request.clientActionId })).body).toEqual(cancelled.body);
    expect(() => restarted.receive(offer.qr.pair_id, chain)).toThrow("pair_used");
    expect(() => restarted.requestOffer(f.phone.device.id, request, "https://127.0.0.1/e2e/v1")).toThrow("pair_used");
  } finally { await f.close(); }
});

test("offer cancel handle cannot stage or commit membership and preserves another active plan", async () => {
  const f = await setup();
  try {
    const actionId = hex(random(16));
    await f.send("pair_offer", { clientActionId: actionId, admin: false });
    const prepare = { clientActionId: hex(random(16)), expectedEpoch: 1, remove: [], pair_id: null };
    const manager = f.transport.services.membership!;
    const active = manager.prepare(f.phone.device.id, prepare);
    const lock = f.store.get(f.binding, "membership_active", active.previous);
    expect(() => manager.stageConnector(actionId)).toThrow("revision_conflict");
    expect(() => manager.propose(f.phone.device.id, actionId, {})).toThrow("revision_conflict");
    expect(() => manager.commit(actionId, f.list)).toThrow("revision_conflict");
    expect((await f.send("membership_cancel", { plan_id: actionId, clientActionId: hex(random(16)) })).body.code).toBe("revision_conflict");
    expect((await f.send("membership_cancel", { plan_id: actionId, clientActionId: actionId })).operation).toBe("membership_plan");
    expect(f.store.get(f.binding, "membership_active", active.previous)).toEqual(lock);
    expect(manager.plan(active.plan_id).state).toBe("staging");
  } finally { await f.close(); }
});
