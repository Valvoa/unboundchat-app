// SPDX-License-Identifier: MIT
import { redeem, setup, packet, published, accepted } from '../support/add-auto-fixture';
import { expect, test } from 'bun:test';
import { Database } from 'bun:sqlite';
import { E2EStore } from '../../src/e2e/store';
import { createIdentity, PairingSessions, saveIdentity } from '../../src/e2e/pairing';
import { hex, publicKey, random } from '../../src/e2e/crypto';
import { signList } from '../../src/e2e/wire';
import * as r7 from '../../src/e2e/trusted-add-auto-wire';
import * as r6 from '../../src/e2e/trusted-add-code-wire';

const id = () => hex(random(16));
test('r7 is default-off, requires relay readiness and all current identity/head acceptances', async () => {
  const f = setup(true);
  try {
    f.accept(); expect(f.auto.eligible()).toBe(false);
    f.auto.configure(true, false); expect(f.auto.eligible()).toBe(false);
    f.auto.configure(true, true); expect(f.auto.eligible()).toBe(true);
    f.auto.accept(f.c.device.id, []); expect(f.auto.eligible()).toBe(false);
    const request = await f.creation(); expect(() => f.auto.offer(f.a.device.id, request, 'wss://mail.test/e2e/v1')).toThrow('upgrade_required');
    expect(f.store.entries(f.binding, 'auto_group')).toHaveLength(0);
    expect(f.logs).toContain('add_auto.negotiate.blocked');
  } finally { f.db.close(); }
});

test('group creation and immutable original windows survive restart; both requests are saved atomically', async () => {
  const f = setup();
  try {
    f.auto.configure(true, true); f.accept(); const request = await f.creation();
    const bundle = f.auto.offer(f.a.device.id, request, 'wss://mail.test/e2e/v1');
    expect(bundle.request).toEqual(request.request); expect(bundle.r6_request).toEqual(request.r6_request);
    expect(bundle.r6_ticket.expires).toBe(request.request.body.expires); expect(bundle.r6_ticket.issued).toBe(request.request.body.issued);
    expect(bundle.ticket.ticket_id).not.toBe(bundle.r6_ticket.ticket_id);
    expect(bundle.offer.body.invitation.body.qr.secret).not.toBe(bundle.r6_offer.body.invitation.body.qr.secret);
    f.restart(); expect(f.auto.offer(f.a.device.id, request, 'wss://mail.test/e2e/v1')).toEqual(bundle);
    expect(f.pairing.code.routes()).toHaveLength(0);
    const altered = structuredClone(request); altered.r6_request.body.record_id = id();
    expect(() => f.auto.offer(f.a.device.id, altered, 'wss://mail.test/e2e/v1')).toThrow();
    expect(f.store.entries(f.binding, 'auto_group')).toHaveLength(1);
  } finally { f.db.close(); }
});

import { C, cat, hpkeSeal, unhex } from '../../src/e2e/crypto';
import { padded } from '../../src/e2e/wire';
for (const revision of [6, 7]) test(`sibling reservation ${revision}: junk cannot burn; exact seal restart; other mode/endpoint fenced`, async () => {
  const f = setup();
  try {
    f.auto.configure(true, true); f.accept(); const creation = await f.creation(), group = creation.group_id;
    const bundle = f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1'), request = await packet(f, bundle, revision);
    expect(() => redeem(f.auto, group, revision, request)).toThrow('unavailable'); published(f, group);
    const junk = structuredClone(request); junk.ciphertext = '00'.repeat(4112);
    expect(() => redeem(f.auto, group, revision, junk)).toThrow();
    expect(f.auto.load(group).context).toBeNull();
    const seal = redeem(f.auto, group, revision, request);
    expect(f.auto.load(group).context?.selected_revision).toBe(revision);
    f.restart(); expect(redeem(f.auto, group, revision, request)).toEqual(seal);
    expect(() => redeem(f.auto, group, revision === 7 ? 6 : 7, request)).toThrow();
    const other = await packet(f, bundle, revision, f.c);
    expect(() => redeem(f.auto, group, revision, other)).toThrow('pair_used');
    if (revision === 7) expect(() => f.pairing.code.redeem(awaitNever())).toThrow();
    expect(f.logs).toContain('add_auto.ticket.failed');
  } finally { f.db.close(); }
});
function awaitNever(): any { return {}; }

test('expiry and cancellation persist both sibling fences without a relay; rollback cannot renew deadline', async () => {
  const f = setup();
  try {
    f.auto.configure(true, true); f.accept(); const creation = await f.creation(), group = creation.group_id;
    f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1');
    f.time.mono += 120000; f.time.wall -= 60000; f.auto.sweep();
    expect(f.auto.load(group).terminal?.body.state).toBe('expired');
    expect(f.auto.load(group).terminal_candidate).toBeNull();
    expect(f.auto.load(group).terminal_seed).toBeNull();
    expect(f.logs).toContain('add_auto.notice.blocked');
    expect(f.logs).toContain('add_auto_error_pair_expired');
    expect(f.auto.load(group).bundle).toBeNull(); f.restart();
    expect(f.auto.load(group).terminal?.body.plans).toEqual([]);
    const sibling = f.store.get<any>(f.binding, 'code_pair', f.auto.load(group).route.r6.pair_id);
    expect(sibling.offer).toBeNull(); expect(sibling.ticket).toBeNull(); expect(sibling.state).toBe('expired');
  } finally { f.db.close(); }
});

import { bootstrapEnvelope, openBootstrap, domain } from '../../src/e2e/wire';
import { MembershipManager } from '../../src/e2e/membership';
import { sign } from '../../src/e2e/crypto';
test('full proof and identity-bound acceptance precede authorization; owner authority is never delegated', async () => {
  const f = setup();
  try {
    const s = await accepted(f);
    f.pairing.receive(s.pair, s.acceptWire); f.restart();
    const auth = f.auto.authorization(f.a.device.id, { ...r7.MODE, group_id: s.group, binding: f.binding });
    expect(auth?.acceptance).toEqual(s.acceptance);
    const bad = await r7.signMessage('auto-approve', { ...s.acceptance.body, acceptance_hash: r6.codeHash(s.acceptance) }, f.self.signing);
    expect(() => f.auto.approve(f.a.device.id, bad)).toThrow('invalid_signature');
    const approval = await r7.signMessage('auto-approve', bad.body, f.owner);
    f.auto.approve(f.a.device.id, approval);
    expect(f.auto.authorized(s.pair, f.a.device.id)).toEqual(f.b.device);
    expect(f.logs.join()).not.toContain('PRIVATE_NAME_SENTINEL');
    expect(f.logs).toContain('add_auto.authorize.failed');
  } finally { f.db.close(); }
});

test('authenticated reserved invalid proof burns both siblings; unsigned junk does not', async () => {
  const f = setup();
  try {
    const s = await accepted(f);
    const junk = structuredClone(s.acceptWire); junk.signature = '00'.repeat(64);
    expect(() => f.pairing.receive(s.pair, junk)).toThrow(); expect(f.auto.load(s.group).terminal).toBeNull();
    const proof = structuredClone(s.proof); proof.device_proof = '00'.repeat(32);
    expect(() => f.pairing.receive(s.pair, s.envelope('accept', { proof, label: s.label, acceptance: s.acceptance }))).toThrow();
    f.restart(); expect(f.auto.load(s.group).terminal?.body.reason).toBe('invalid_proof');
    expect(() => f.pairing.receive(s.pair, s.acceptWire)).toThrow();
    expect(f.store.get<any>(f.binding, 'code_pair', f.auto.load(s.group).route.r6.pair_id).offer).toBeNull();
  } finally { f.db.close(); }
});

test('plan snapshot ACK precedes staging; exact successor commits receipt, metadata and one event atomically', async () => {
  const f = setup();
  try {
    const s = await accepted(f); f.pairing.receive(s.pair, s.acceptWire);
    const approval = await r7.signMessage('auto-approve', { ...s.acceptance.body, acceptance_hash: r6.codeHash(s.acceptance) }, f.owner);
    f.auto.approve(f.a.device.id, approval);
    let manager = new MembershipManager(f.store, f.binding, f.self, f.pairing);
    const plan = manager.prepare(f.a.device.id, { clientActionId: id(), expectedEpoch: 1, remove: [], pair_id: s.pair });
    expect(() => manager.stageConnector(plan.plan_id)).toThrow('unavailable');
    const snapshot = f.auto.load(s.group).planRoute!;
    f.auto.snapshotAck('plan', snapshot, r6.codeHash(snapshot));
    manager.stageConnector(plan.plan_id);
    const body = { plan_id: plan.plan_id, binding: f.binding, next_epoch: 2, previous: r6.codeHash(f.list), endpoint_id: f.a.device.id,
      key_id: id(), enc_key: hex(publicKey('X25519', random(32))) };
    manager.propose(f.a.device.id, plan.plan_id, { body, signature: hex(sign(f.a.signing, cat(domain('key-proposal'), C(body)))) });
    const current = manager.plan(plan.plan_id), rotated = [f.self.device, f.a.device].map(d => {
      const q = current.proposals.find(q => q.body.endpoint_id === d.id).body; return { ...d, key_id: q.key_id, enc_key: q.enc_key };
    });
    const list = signList({ ...f.list.body, epoch: 2, previous: r6.codeHash(f.list), connector: rotated[0]!, devices: [rotated[1]!, f.b.device].sort((a,b)=>a.id.localeCompare(b.id)) }, 'owner', f.owner);
    expect(() => f.auto.bind(plan.plan_id, list)).toThrow('unavailable');
    const finalRoute = f.auto.load(s.group).planRoute!; f.auto.snapshotAck('plan', finalRoute, r6.codeHash(finalRoute));
    const binding = f.auto.bind(plan.plan_id, list);
    expect(binding.body.list_hash).toBe(r6.codeHash(list));
    manager.commit(plan.plan_id, list, f.a.device.id);
    expect(f.logs).toContain('add_auto.commit.started'); expect(f.logs).toContain('add_auto.commit.ok');
    const committed = f.auto.load(s.group);
    await r7.verifyCommit(committed.receipt!, committed.plan!, committed.start!, s.acceptance, approval, f.list, list);
    await r7.verifyEvent(committed.event!, committed.metadata!, s.label, committed.receipt!, f.a.device.id, f.time.wall, f.self.device.sign_key);
    expect(committed.bundle).toBeNull(); expect(f.store.entries(f.binding, 'auto_event')).toHaveLength(1);
    f.restart(); manager = new MembershipManager(f.store, f.binding, f.self, f.pairing);
    expect(manager.commit(plan.plan_id, list, f.a.device.id)).toEqual(list);
    expect(f.store.entries(f.binding, 'auto_event')).toHaveLength(1);
  } finally { f.db.close(); }
});

test('historical saved-key reads cache one exact seal and never accept caller encryption keys', async () => {
  const f = setup();
  try {
    f.auto.configure(true, true); f.accept(); const creation = await f.creation(), group = creation.group_id;
    f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1');
    const body = { ...r7.MODE, group_id: group, binding: f.binding, pair_id: null, transcript_hash: null, device_id: f.a.device.id, request_id: id(),
      recipient: 'predecessor', plan_id: null, plan_start_hash: null, predecessor_epoch: 1, predecessor_hash: r6.codeHash(f.list) };
    const request = await r7.signMessage('evidence-request', body, f.a.signing), job = { endpoint: f.a.device.id, admission: 'historical', request };
    expect(await f.auto.readResult(job)).toBeNull();
    f.auto.cancel(f.a.device.id, await r7.signMessage('cancel', { ...r7.MODE, group_id: group, binding: f.binding, pair_id: null, transcript_hash: null,
      requester: f.a.device.id, request_id: id(), reason: 'user_cancelled' }, f.a.signing));
    const result = await f.auto.readResult(job); f.restart(); expect(await f.auto.readResult(job)).toEqual(result);
    const corrupt = structuredClone(job); corrupt.request.signature = '00'.repeat(64);
    await expect(f.auto.readResult(corrupt)).rejects.toThrow('unavailable');
    expect(f.logs).toContain('add_auto.read.failed');
  } finally { f.db.close(); }
});

import { commitFixture } from '../support/add-auto-fixture';
import { loadIdentity } from '../../src/e2e/pairing';
import { openEnvelope } from '../../src/e2e/wire';

test('event waits for every current-head negotiation without allocating a sequence; restart and exact ACK dedupe', async () => {
  const f = setup();
  try {
    const s = await commitFixture(f), active = loadIdentity(f.store, f.binding), key = `${s.group}_${s.list.body.epoch}`;
    const before = f.store.through(f.binding, s.list.body.epoch, active.device.id);
    expect(f.auto.queueEvents(active)).toBe(0); expect(f.store.through(f.binding, s.list.body.epoch, active.device.id)).toBe(before);
    f.auto.accept(f.a.device.id, [r7.MODE.capability]); expect(f.auto.queueEvents(active)).toBe(0);
    f.auto.accept(f.b.device.id, [r7.MODE.capability]); expect(f.auto.queueEvents(active)).toBe(1);
    const event = f.store.get<any>(f.binding, 'auto_event', key), envelope = event.envelope;
    const body = openEnvelope(envelope, f.b.device.id, f.b.encryption, s.list);
    expect(body.operation).toBe('trusted_add_auto_device_added'); expect(body.request_id).toBe(event.request_id);
    f.restart(); expect(f.auto.queueEvents(active)).toBe(0);
    expect(f.store.get<any>(f.binding, 'auto_event', key).envelope).toEqual(envelope);
    const ack = { kind: 'delivery_ack' as const, epoch: s.list.body.epoch, sender: active.device.id, through: envelope.header.seq, envelope_id: envelope.header.id, envelope_hash: r6.codeHash(envelope) };
    expect(() => f.store.applyAck(f.binding, f.a.device.id, { ...ack, envelope_hash: '00'.repeat(32) })).toThrow('invalid_ack');
    f.store.applyAck(f.binding, f.a.device.id, ack); f.auto.queueEvents(active);
    expect(f.store.get<any>(f.binding, 'auto_event', key).recipients.find((r:any)=>r.id===f.b.device.id).state).toBe('pending');
    f.store.applyAck(f.binding, f.b.device.id, ack); f.auto.queueEvents(active);
    expect(f.store.get<any>(f.binding, 'auto_event', key).recipients.every((r:any)=>r.state==='delivered')).toBe(true);
    expect(f.logs).toContain('add_auto_event_deferred');
  } finally { f.db.close(); }
});

test('invalid signed cancellation is refused without converting it into a proof-failure terminal', async () => {
  const f = setup();
  try {
    const s = await accepted(f);
    const cancel = await r7.signMessage('cancel', { ...r7.MODE, group_id: s.group, binding: f.binding, pair_id: s.pair, transcript_hash: null,
      requester: f.b.device.id, request_id: id(), reason: 'user_cancelled' }, f.owner);
    expect(() => f.pairing.receive(s.pair, s.envelope('cancel', cancel))).toThrow('invalid_signature');
    expect(f.auto.load(s.group).terminal).toBeNull();
  } finally { f.db.close(); }
});

test('connector never signs a plan binding before verifying the exact owner successor and all proposals', async () => {
  const f = setup();
  try {
    const s = await accepted(f); f.pairing.receive(s.pair, s.acceptWire);
    f.auto.approve(f.a.device.id, await r7.signMessage('auto-approve', { ...s.acceptance.body, acceptance_hash: r6.codeHash(s.acceptance) }, f.owner));
    const manager = new MembershipManager(f.store, f.binding, f.self, f.pairing);
    const plan = manager.prepare(f.a.device.id, { clientActionId: id(), expectedEpoch: 1, remove: [], pair_id: s.pair });
    expect(() => f.auto.bind(plan.plan_id, f.list)).toThrow();
    expect(f.auto.load(s.group).plan).toBeNull();
  } finally { f.db.close(); }
});

for (const revision of [6, 7]) test(`grouped verification refuses are durable and share the sibling allowance: ${revision}`, async () => {
  const f = setup();
  try {
    f.auto.configure(true, true); f.accept(); const creation = await f.creation(), group = creation.group_id;
    const bundle = f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1'); published(f, group);
    const request = await packet(f, bundle, revision); request.ciphertext = '00'.repeat(4112);
    expect(() => redeem(f.auto, group, revision, request)).toThrow();
    const state = f.auto.load(group);
    expect(revision === 6 ? f.store.get<string[]>(f.binding, 'code_ticket_rejected', state.route.r6.ticket_id) : state.refusals).toContain(r6.codeHash(request));
    f.restart();
    for (let i = 0; i < 5; i++) {
      const bad = await packet(f, bundle, i % 2 ? 7 : 6); bad.ciphertext = '00'.repeat(4112);
      expect(() => redeem(f.auto, group, i % 2 ? 7 : 6, bad)).toThrow();
    }
    expect(() => redeem(f.auto, group, 7, request)).toThrow();
    expect(() => redeem(f.auto, group, 7, { ...request, header: { ...request.header, request_id: id() } })).toThrow('limit_exceeded');
    expect(f.auto.load(group).context).toBeNull();
  } finally { f.db.close(); }
});

test('event publication admission rechecks capability withdrawal, preserving exact stored replay', async () => {
  const f = setup();
  try {
    const s = await commitFixture(f), active = loadIdentity(f.store, f.binding);
    f.auto.accept(f.a.device.id, [r7.MODE.capability]); f.auto.accept(f.b.device.id, [r7.MODE.capability]);
    f.auto.queueEvents(active);
    const event = f.store.entries<any>(f.binding, 'auto_event')[0]!.value;
    expect(f.auto.admitEvent(event.envelope)).toBe(true);
    f.auto.accept(f.b.device.id, []);
    expect(f.auto.admitEvent(event.envelope)).toBe(false);
    f.auto.eventStored(event.envelope);
    expect(f.auto.admitEvent(event.envelope)).toBe(true);
    expect(f.auto.load(s.group).state).toBe('committed');
  } finally { f.db.close(); }
});

test('creation rollback retains selected revision and source proof but fences fresh acceptance', async () => {
  const f = setup();
  try {
    const s = await accepted(f); f.auto.configure(false, true);
    expect(f.auto.load(s.group).state).toBe('stale');
    expect(f.auto.load(s.group).context?.selected_revision).toBe(7);
    expect(() => f.pairing.receive(s.pair, s.acceptWire)).toThrow();
    expect(f.auto.load(s.group).acceptance).toBeNull();
    expect(f.auto.load(s.group).terminal?.body.reason).toBe('stale_epoch');
    expect(f.auto.eligible()).toBe(false);
  } finally { f.db.close(); }
});
