// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { Database } from 'bun:sqlite';
import { E2EStore } from '../../src/e2e/store';
import { createIdentity, PairingSessions, saveIdentity } from '../../src/e2e/pairing';
import { hex, publicKey, random } from '../../src/e2e/crypto';
import { signList } from '../../src/e2e/wire';
import * as r7 from '../../src/e2e/trusted-add-auto-wire';
import * as r6 from '../../src/e2e/trusted-add-code-wire';
import { C, cat, hpkeSeal, unhex } from '../../src/e2e/crypto';
import { padded } from '../../src/e2e/wire';
import { bootstrapEnvelope, openBootstrap, domain } from '../../src/e2e/wire';
import { codeHash } from '../../src/e2e/trusted-add-code-wire';
import { sign } from '../../src/e2e/crypto';
import { ticketFence } from '../../src/e2e/trusted-add-auto-loser';
import type { TrustedAddAutoSessions } from '../../src/e2e/trusted-add-auto';
// Unit tests model a one-entry relay inbox. Hosted tests exercise real fences.
export function redeem(auto: TrustedAddAutoSessions, group: string, revision: number, packet: any) {
  if (auto.load(group).context) return auto.redeem(group, revision, packet);
  const entry = { admission: 1, revision, packet_hash: codeHash(packet), packet };
  auto.candidate(group, entry);
  auto.selectFrozen(group, ticketFence(auto.load(group).route, [entry]), [entry]);
  return auto.redeem(group, revision, packet);
}
const id = () => hex(random(16));
export function setup(extra: boolean | number = false, database = ':memory:') {
  const db = new Database(database), key = random(32), store = new E2EStore(db, key);
  const self = createIdentity(), a = createIdentity(true), b = createIdentity(), c = createIdentity(), owner = random(32), binding = 'gw-auto';
  const peers = extra ? [c, ...Array.from({ length: Math.max(0, (typeof extra === 'number' ? extra : 1) - 1) }, () => createIdentity())] : [];
  const time = { wall: 1800000000000, mono: 100, boot: 'boot' }, logs: string[] = [];
  const clock = { get id() { return time.boot; }, now: () => time.mono };
  const list = signList({ v: 1, binding, epoch: 1, previous: '00'.repeat(32), owner_key: hex(publicKey('Ed25519', owner)), connector: self.device,
    devices: [a.device, ...peers.map(peer => peer.device)].sort((a,b) => a.id.localeCompare(b.id)) }, 'owner', owner);
  store.install(list, list.body.owner_key); saveIdentity(store, binding, self);
  let pairing = new PairingSessions(store, binding, self, () => time.wall, code => logs.push(code), clock);
  let auto = pairing.auto;
  const restart = () => { pairing = new PairingSessions(new E2EStore(db, key), binding, self, () => time.wall, code => logs.push(code), clock); auto = pairing.auto; auto.configure(true, true); };
  const accept = () => { for (const peer of [a, ...peers]) auto.accept(peer.device.id, [r7.MODE.capability]); };
  const creation = async () => {
    const old = { extension: 'trusted_add_code_v1', revision: 6, origin: 'https://mail.test', locator: 'AB', record_id: id(), record_salt: id(),
      binding, requester: a.device.id, clientActionId: id(), epoch: 1, list_hash: r6.codeHash(list), owner_key: list.body.owner_key, admin: false };
    const body = { ...r7.MODE, group_id: id(), origin: old.origin, locator: old.locator, record_id: id(), record_salt: id(), binding,
      requester: a.device.id, action_id: id(), predecessor_epoch: 1, predecessor_hash: r6.codeHash(list), owner_key: list.body.owner_key, admin: false,
      issued: time.wall, expires: time.wall + 120000, r6_record: { origin: old.origin, locator: old.locator, record_id: old.record_id, record_salt: old.record_salt }, r6_action_id: old.clientActionId };
    return { ...r7.MODE, group_id: body.group_id, request: await r7.signMessage('offer-request', body, owner), r6_request: r6.signCodeMessage('offer-request', old, owner) };
  };
  return { db, key, clock, store, self, a, b, c, peers, owner, binding, time, logs, list, restart, accept, creation, get pairing() { return pairing; }, get auto() { return auto; } };
}


export async function packet(f: ReturnType<typeof setup>, bundle: any, revision = 7, peer = f.b) {
  const t = revision === 7 ? bundle.ticket : bundle.r6_ticket;
  const header = { ...(revision === 7 ? { ...r7.MODE, group_id: t.group_id } : { extension: 'trusted_add_code_v1', revision: 6 }), origin: t.origin, ticket_id: t.ticket_id, request_id: id() };
  const body = { ...header, ticket_hash: r6.codeHash(t), device: peer.device, issued: t.issued, expires: t.expires };
  const proof = revision === 7 ? await r7.ticketProof(t.ticket_key, body) : r6.ticketRequestProof(t.ticket_key, body);
  const signed = revision === 7 ? await r7.signMessage('ticket-request', body, peer.signing, proof) : r6.signCodeMessage('ticket-redeem-signature', body, peer.signing, proof);
  const ctx = revision === 7 ? r7.ticketHpkeContext('request', r6.codeHash(t), header) : r6.ticketHpkeContext('request', r6.codeHash(t), header);
  const seal = hpkeSeal(unhex(t.bootstrap_enc), ctx.info, ctx.aad, padded({ body, signature: signed.signature, proof }, 4096));
  return { header, enc: hex(seal.enc), ciphertext: hex(seal.ct) };
}

export function published(f: ReturnType<typeof setup>, group: string) {
  const s = f.auto.load(group);
  f.auto.published(group, { type: 'add_auto_group_state', group_id: group, route_hash: s.route_hash, state: 'published', r6_record_hash: '01'.repeat(32), r7_record_hash: '02'.repeat(32) });
}

export function serveChain(f: ReturnType<typeof setup>, group: string) {
  const s = f.auto.load(group), offer = s.bundle!.offer;
  let after_epoch = 0;
  while (after_epoch < s.route.predecessor_epoch) {
    const request_id = id(), payload = { kind: r7.MODE.extension, revision: 7, operation: 'chain_request', body: {
      ...r7.MODE, group_id: group, binding: f.binding, pair_id: s.context!.pair_id, offer_hash: codeHash(offer),
      invitation_hash: codeHash(offer.body.invitation), request_id, device: f.b.device, after_epoch,
    } };
    const request = bootstrapEnvelope(f.binding, payload, f.b, f.self.device, request_id);
    const response = f.pairing.receive(s.context!.pair_id, request)!;
    const page = openBootstrap(response, f.binding, f.b, f.self.device).body;
    if (page.error) throw Error(page.error);
    after_epoch += page.lists.length;
  }
}

export async function accepted(f: ReturnType<typeof setup>) {
  f.auto.configure(true, true); f.accept(); const creation = await f.creation(), group = creation.group_id;
  const bundle = f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1'); published(f, group);
  redeem(f.auto, group, 7, await packet(f, bundle));
  const pair = bundle.offer.body.invitation.body.qr.pair_id;
  const envelope = (operation: string, body: any) => bootstrapEnvelope(f.binding, { kind: r7.MODE.extension, revision: 7, operation, body }, f.b, f.self.device);
  serveChain(f, group);
  const hello = { ...r7.MODE, group_id: group, pair_id: pair, offer_hash: r6.codeHash(bundle.offer), device: f.b.device, device_nonce: hex(random(32)) };
  const helloWire = envelope('hello', hello), challengeWire = f.pairing.receive(pair, helloWire)!;
  expect(f.pairing.receive(pair, helloWire)).toEqual(challengeWire);
  const challenge = openBootstrap(challengeWire, f.binding, f.b, f.self.device).body;
  const proof = { ...challenge, device_proof: (await r7.pairValues(challenge.transcript, bundle.offer.body.invitation.body.qr.secret)).device_proof,
    device_signature: (await r7.signMessage('pair-transcript', challenge.transcript, f.b.signing)).signature };
  const label = await r7.signMessage('device-label', { ...r7.MODE, group_id: group, binding: f.binding, pair_id: pair, transcript_hash: r6.codeHash(challenge.transcript), device: f.b.device, name: 'PRIVATE_NAME_SENTINEL', platform: 'linux' }, f.b.signing);
  const acceptance = await r7.signMessage('auto-accept', await r7.acceptanceContext(bundle.offer, challenge.transcript, label), f.b.signing);
  const acceptWire = envelope('accept', { proof, label, acceptance });
  return { group, pair, bundle, proof, label, acceptance, acceptWire, envelope, creation };
}


import { MembershipManager } from '../../src/e2e/membership';
export async function commitFixture(f: ReturnType<typeof setup>) {
  const s = await accepted(f); f.pairing.receive(s.pair, s.acceptWire);
  const approval = await r7.signMessage('auto-approve', { ...s.acceptance.body, acceptance_hash: r6.codeHash(s.acceptance) }, f.owner);
  f.auto.approve(f.a.device.id, approval);
  const manager = new MembershipManager(f.store, f.binding, f.self, f.pairing);
  const plan = manager.prepare(f.a.device.id, { clientActionId: id(), expectedEpoch: 1, remove: [], pair_id: s.pair });
  const snapshot = f.auto.load(s.group).planRoute!; f.auto.snapshotAck('plan', snapshot, r6.codeHash(snapshot));
  manager.stageConnector(plan.plan_id);
  const seed = random(32), body = { plan_id: plan.plan_id, binding: f.binding, next_epoch: 2, previous: r6.codeHash(f.list), endpoint_id: f.a.device.id,
    key_id: id(), enc_key: hex(publicKey('X25519', seed)) };
  manager.propose(f.a.device.id, plan.plan_id, { body, signature: hex(sign(f.a.signing, cat(domain('key-proposal'), C(body)))) });
  const current = manager.plan(plan.plan_id), rotated = [f.self.device, f.a.device].map(d => {
    const q = current.proposals.find(q => q.body.endpoint_id === d.id).body; return { ...d, key_id: q.key_id, enc_key: q.enc_key };
  });
  const list = signList({ ...f.list.body, epoch: 2, previous: r6.codeHash(f.list), connector: rotated[0]!, devices: [rotated[1]!, f.b.device].sort((a,b)=>a.id.localeCompare(b.id)) }, 'owner', f.owner);
  const finalRoute = f.auto.load(s.group).planRoute!; f.auto.snapshotAck('plan', finalRoute, r6.codeHash(finalRoute));
  f.auto.bind(plan.plan_id, list); manager.commit(plan.plan_id, list, f.a.device.id);
  return { ...s, plan, list, approval, seed };
}
