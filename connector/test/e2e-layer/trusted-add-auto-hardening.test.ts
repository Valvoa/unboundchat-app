// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { redeem, setup, packet, published, accepted, commitFixture } from '../support/add-auto-fixture';
import { E2EAppTransport } from '../../src/e2e/transport';
import { MembershipManager } from '../../src/e2e/membership';
import { createIdentity, loadIdentity, saveIdentity } from '../../src/e2e/pairing';
import { hex, random, publicKey } from '../../src/e2e/crypto';
import { openEnvelope, signList } from '../../src/e2e/wire';
import * as r7 from '../../src/e2e/trusted-add-auto-wire';
import { codeHash } from '../../src/e2e/trusted-add-code-wire';
const id = () => hex(random(16));

for (const winner of [6, 7]) test(`reservation rechecks the sibling winner after waiting for the SQLite writer: ${winner}`, async () => {
  const f = setup();
  try {
    f.auto.configure(true, true); f.accept(); const creation = await f.creation(), group = creation.group_id;
    const bundle = f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1'); published(f, group);
    const first = await packet(f, bundle, winner), second = await packet(f, bundle, 7, f.c);
    const charge = f.pairing.code.verifyGroupedTicket.bind(f.pairing.code); let inject = true;
    f.pairing.code.verifyGroupedTicket = group => {
      charge(group);
      // Model another SQLite writer winning after the caller's initial read
      // and before it acquires its reservation transaction.
      if (inject) { inject = false; redeem(f.auto, group, winner, first); }
    };
    expect(() => { redeem(f.auto, group, 7, second); }).toThrow('pair_used');
    expect(f.auto.load(group).context?.joiner).toEqual(f.b.device);
    expect(f.auto.load(group).context?.selected_revision).toBe(winner);
    expect(f.logs).toContain('add_auto.ticket.failed');
  } finally { f.db.close(); }
});

test('connector never self-issues a future-dated Window from peer clock tolerance', async () => {
  const f = setup();
  try {
    f.auto.configure(true, true); f.accept(); const creation = await f.creation();
    creation.request.body.issued += 60000; creation.request.body.expires += 60000;
    creation.request = await r7.signMessage('offer-request', creation.request.body, f.owner);
    expect(() => { f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1'); }).toThrow('pair_expired');
    expect(f.store.entries(f.binding, 'auto_group')).toHaveLength(0);
  } finally { f.db.close(); }
});

test('reserved evidence grace also expires on trusted monotonic time despite wall rollback', async () => {
  const f = setup();
  try {
    const s = await accepted(f), body = { ...r7.MODE, group_id: s.group, binding: f.binding, pair_id: s.pair, transcript_hash: s.acceptance.body.transcript_hash,
      device_id: f.b.device.id, request_id: id(), recipient: 'reserved', plan_id: null, plan_start_hash: null, predecessor_epoch: 1, predecessor_hash: codeHash(f.list) };
    const request = await r7.signMessage('evidence-request', body, f.b.signing);
    f.time.mono += 720000; f.time.wall -= 1000; f.auto.sweep();
    await expect(f.auto.readResult({ endpoint: f.b.device.id, admission: 'historical', request })).rejects.toThrow('unavailable');
    expect(f.logs).toContain('add_auto.read.failed');
  } finally { f.db.close(); }
});

test('ordinary unsigned plan cancellation cannot erase an r7 stage; exact signed cancel can', async () => {
  const f = setup();
  try {
    const s = await accepted(f); f.pairing.receive(s.pair, s.acceptWire);
    f.auto.approve(f.a.device.id, await r7.signMessage('auto-approve', { ...s.acceptance.body, acceptance_hash: codeHash(s.acceptance) }, f.owner));
    const manager = new MembershipManager(f.store, f.binding, f.self, f.pairing), p = manager.prepare(f.a.device.id, { clientActionId: id(), expectedEpoch: 1, remove: [], pair_id: s.pair });
    const route = f.auto.load(s.group).planRoute!; f.auto.snapshotAck('plan', route, codeHash(route)); manager.stageConnector(p.plan_id);
    expect(() => manager.cancel(f.a.device.id, p.plan_id)).toThrow('invalid_shape');
    expect(f.store.get(f.binding, 'staged_key', p.plan_id)).not.toBeNull();
    const cancel = await r7.signMessage('cancel', { ...r7.MODE, group_id: s.group, binding: f.binding, pair_id: s.pair,
      transcript_hash: s.acceptance.body.transcript_hash, requester: f.a.device.id, request_id: id(), reason: 'user_cancelled' }, f.a.signing);
    f.auto.cancel(f.a.device.id, cancel); f.restart();
    expect(f.store.get(f.binding, 'staged_key', p.plan_id)).toBeNull();
    expect(f.auto.load(s.group).terminal?.body.plans).toEqual([{ plan_id: p.plan_id, plan_start_hash: codeHash(f.auto.load(s.group).start) }]);
    expect(f.logs).toContain('add_auto.cancel.failed');
  } finally { f.db.close(); }
});

test('event capability withdrawal during an earlier publish await holds the complete ordered suffix', async () => {
  const f = setup(); let transport: E2EAppTransport | undefined;
  try {
    await commitFixture(f); const active = loadIdentity(f.store, f.binding);
    f.auto.accept(f.a.device.id, [r7.MODE.capability]); f.auto.accept(f.b.device.id, [r7.MODE.capability]);
    f.store.enqueue(f.binding, active, { kind: 'app_v3', operation: 'fixture', request_id: id(), scope: null, body: {}, preview: null });
    f.auto.queueEvents(active);
    f.store.enqueue(f.binding, active, { kind: 'app_v3', operation: 'fixture', request_id: id(), scope: null, body: {}, preview: null });
    const sent: any[] = [], replies: any[] = [];
    transport = new E2EAppTransport(f.store, f.binding, active, {
      publishReceipts: true,
      async send(frame: any) {
        sent.push(frame.envelope); replies.push({ type: 'stored', id: frame.envelope.header.id, hash: codeHash(frame.envelope), expires: f.time.wall + 100000 });
        if (sent.length === 1) { await Promise.resolve(); f.auto.accept(f.b.device.id, []); }
      },
      async receive() { return replies.shift(); }, async close() {},
    }, code => f.logs.push(code), { pairing: f.pairing });
    await transport.flushBootstrapSnapshot(); expect(sent).toHaveLength(2);
    f.auto.accept(f.b.device.id, [r7.MODE.capability]); await transport.flushBootstrapSnapshot(); expect(sent).toHaveLength(4);
    const event = f.store.entries<any>(f.binding, 'auto_event')[0]!.value;
    expect(event.published).toBe(true); expect(sent[2]).toEqual(event.envelope);
  } finally { await transport?.close(); f.db.close(); }
});

test('28-day retention and later rotation retain one logical event and request ID, retiring revoked recipients', async () => {
  const f = setup();
  try {
    await commitFixture(f); let active = loadIdentity(f.store, f.binding);
    f.auto.accept(f.a.device.id, [r7.MODE.capability]); f.auto.accept(f.b.device.id, [r7.MODE.capability]); f.auto.queueEvents(active);
    const original = f.store.entries<any>(f.binding, 'auto_event')[0]!.value;
    f.time.wall += 29 * 86400000; f.time.mono += 29 * 86400000; f.restart();
    expect(f.store.entries<any>(f.binding, 'auto_event')[0]!.value.body).toEqual(original.body);
    const head = f.store.list(f.binding), cSeed = random(32), aSeed = random(32), late = createIdentity();
    const connector = { ...head.body.connector, key_id: id(), enc_key: hex(publicKey('X25519', cSeed)) }, a = { ...head.body.devices.find(d=>d.id===f.a.device.id)!, key_id: id(), enc_key: hex(publicKey('X25519', aSeed)) };
    const next = signList({ ...head.body, epoch: head.body.epoch + 1, previous: codeHash(head), connector, devices: [a, late.device].sort((a,b)=>a.id.localeCompare(b.id)) }, 'owner', f.owner);
    f.store.install(next, next.body.owner_key); active = { ...active, device: connector, encryption: cSeed }; saveIdentity(f.store, f.binding, active);
    expect(f.auto.queueEvents(active)).toBe(0); f.auto.accept(a.id, [r7.MODE.capability]); f.auto.accept(late.device.id, [r7.MODE.capability]);
    expect(f.auto.queueEvents(active)).toBe(1);
    const repaired = f.store.entries<any>(f.binding, 'auto_event')[0]!.value;
    expect(repaired.body).toEqual(original.body); expect(repaired.request_id).toBe(original.request_id); expect(repaired.envelope.header.id).not.toBe(original.envelope.header.id);
    expect(repaired.recipients.find((r:any)=>r.id===f.b.device.id).state).toBe('retired');
    expect(openEnvelope(repaired.envelope, late.device.id, late.encryption, next).body).toEqual(original.body);
    expect(repaired.envelope.header.recipients.map((r:any)=>r.id)).toEqual(next.body.devices.map(d=>d.id));
  } finally { f.db.close(); }
});

test('local notice persistence failure rolls back proof admission without inventing a negative terminal', async () => {
  const f = setup();
  try {
    const s = await accepted(f), put = f.store.put.bind(f.store);
    f.store.put = (binding, kind, id, value) => { if (kind === 'auto_notices') throw Error('storage_overflow'); put(binding, kind, id, value); };
    expect(() => f.pairing.receive(s.pair, s.acceptWire)).toThrow('storage_overflow');
    f.store.put = put;
    expect(f.auto.load(s.group).terminal).toBeNull(); expect(f.auto.load(s.group).state).toBe('challenged');
    f.pairing.receive(s.pair, s.acceptWire); expect(f.auto.load(s.group).acceptance).toEqual(s.acceptance);
    expect(f.logs).toContain('add_auto_error_storage_overflow');
  } finally { f.db.close(); }
});

test('a held evidence observation cannot renew its sixty-second cache through wall rollback', async () => {
  const f = setup();
  try {
    f.auto.configure(true, true); f.accept(); const creation = await f.creation(), group = creation.group_id;
    f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1');
    const body = { ...r7.MODE, group_id: group, binding: f.binding, pair_id: null, transcript_hash: null,
      device_id: f.a.device.id, request_id: id(), recipient: 'predecessor', plan_id: null, plan_start_hash: null, predecessor_epoch: 1, predecessor_hash: codeHash(f.list) };
    const job = { endpoint: f.a.device.id, admission: 'historical', request: await r7.signMessage('evidence-request', body, f.a.signing) };
    expect(await f.auto.readResult(job)).toBeNull();
    f.time.mono += 60000; f.time.wall -= 5000;
    await expect(f.auto.readResult(job)).rejects.toThrow('unavailable');
  } finally { f.db.close(); }
});

test('r7 commits membership_result as the first successor stream item before scope or event delivery', async () => {
  const f = setup();
  try {
    const s = await commitFixture(f), active = loadIdentity(f.store, f.binding);
    const first = f.store.outgoing(f.binding, active.device.id)[0];
    expect(first).toBeDefined();
    const message = openEnvelope(first!, f.b.device.id, f.b.encryption, s.list);
    expect(message.operation).toBe('membership_result'); expect(message.body.list).toEqual(s.list); expect(first!.header.seq).toBe(1);
  } finally { f.db.close(); }
});

test('r6 and r7 status observations spend the same original group allowance', async () => {
  const f = setup();
  try {
    f.auto.configure(true, true); f.accept(); const creation = await f.creation(), group = creation.group_id;
    const bundle = f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1');
    f.auto.cancel(f.a.device.id, await r7.signMessage('cancel', { ...r7.MODE, group_id: group, binding: f.binding, pair_id: null,
      transcript_hash: null, requester: f.a.device.id, request_id: id(), reason: 'user_cancelled' }, f.a.signing));
    for (let i = 0; i < 40; i++) f.pairing.code.status(f.a.device.id, { clientActionId: id(), pair_id: bundle.r6_offer.body.invitation.body.qr.pair_id, offer_hash: codeHash(bundle.r6_offer) });
    const read = async () => f.auto.readResult({ endpoint: f.a.device.id, admission: 'historical', request: await r7.signMessage('evidence-request', {
      ...r7.MODE, group_id: group, binding: f.binding, pair_id: null, transcript_hash: null, device_id: f.a.device.id, request_id: id(),
      recipient: 'predecessor', plan_id: null, plan_start_hash: null, predecessor_epoch: 1, predecessor_hash: codeHash(f.list),
    }, f.a.signing) });
    for (let i = 0; i < 24; i++) expect(await read()).not.toBeNull();
    await expect(read()).rejects.toThrow('limit_exceeded');
  } finally { f.db.close(); }
});

test('ordinary event catch-up survives relay creation rollback with no r7 channel', async () => {
  const f = setup(); let transport: E2EAppTransport | undefined;
  try {
    await commitFixture(f); const active = loadIdentity(f.store, f.binding);
    f.auto.configure(false, false); f.auto.accept(f.a.device.id, [r7.MODE.capability]); f.auto.accept(f.b.device.id, [r7.MODE.capability]);
    const sent: any[] = [];
    transport = new E2EAppTransport(f.store, f.binding, active, {
      async send(frame: any) { sent.push(frame.envelope); }, async receive() { throw Error('unexpected_read'); }, async close() {},
    }, code => f.logs.push(code), { pairing: f.pairing, trustedAddAutoEnabled: false });
    await transport.flush();
    expect(sent.some(envelope => openEnvelope(envelope, f.b.device.id, f.b.encryption, f.store.list(f.binding)).operation === 'trusted_add_auto_device_added')).toBe(true);
  } finally { await transport?.close(); f.db.close(); }
});

test('a pending r7 observation fences r6 reads across groups and restart until its original expiry', async () => {
  const f = setup();
  try {
    f.auto.configure(true, true); f.accept(); const creation = await f.creation(), group = creation.group_id;
    const bundle = f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1');
    const body = { ...r7.MODE, group_id: group, binding: f.binding, pair_id: null, transcript_hash: null,
      device_id: f.a.device.id, request_id: id(), recipient: 'predecessor', plan_id: null, plan_start_hash: null,
      predecessor_epoch: 1, predecessor_hash: codeHash(f.list) };
    expect(await f.auto.readResult({ endpoint: f.a.device.id, admission: 'historical', request: await r7.signMessage('evidence-request', body, f.a.signing) })).toBeNull();
    f.restart();
    const request = { type: 'add_code_status_fetch', pair_id: bundle.r6_offer.body.invitation.body.qr.pair_id, offer_hash: codeHash(bundle.r6_offer), request_id: id() };
    expect(() => { f.pairing.code.readResult('a_status', f.a.device.id, request); }).toThrow('request_in_flight');
    expect(f.logs).toContain('trusted_add_code_read_failed');
    f.time.mono += 60000; f.time.wall += 60000;
    expect(f.pairing.code.readResult('a_status', f.a.device.id, request).type).toBe('add_code_status_result');
  } finally { f.db.close(); }
});

test('recovery rollback durably terminalizes grouped offers before an update restart', async () => {
  const f = setup();
  try {
    f.auto.configure(true, true); f.accept(); const creation = await f.creation();
    f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1');
    expect(f.pairing.active()).toBe(true);
    f.restart(); f.auto.configure(false, false); expect(f.pairing.active()).toBe(false);
    f.time.mono += 120000; f.time.wall -= 60000;
    expect(f.pairing.active()).toBe(false);
    expect(f.auto.load(creation.group_id).state).toBe('stale');
    expect(f.logs).toContain('add_auto.negotiate.degraded');
  } finally { f.db.close(); }
});

test('a grouped sibling pair consumes both live r6 slots and cannot admit a third standalone route', async () => {
  const f = setup();
  try {
    f.auto.configure(true, true); f.accept(); const creation = await f.creation();
    f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1');
    const another = await f.creation(), request = { request: another.r6_request.body, owner_signature: another.r6_request.signature };
    expect(() => { f.pairing.code.offer(f.a.device.id, request, 'wss://mail.test/e2e/v1'); }).toThrow('limit_exceeded');
    expect(f.logs).toContain('trusted_add_code_offer_failed');
    expect(f.store.entries(f.binding, 'code_pair')).toHaveLength(1);
  } finally { f.db.close(); }
});

test('the fenced r6 sibling cannot cancel a selected r7 group or erase its linked stage', async () => {
  const f = setup();
  try {
    const s = await accepted(f); f.pairing.receive(s.pair, s.acceptWire);
    f.auto.approve(f.a.device.id, await r7.signMessage('auto-approve', { ...s.acceptance.body, acceptance_hash: codeHash(s.acceptance) }, f.owner));
    const manager = new MembershipManager(f.store, f.binding, f.self, f.pairing), p = manager.prepare(f.a.device.id, { clientActionId: id(), expectedEpoch: 1, remove: [], pair_id: s.pair });
    const route = f.auto.load(s.group).planRoute!; f.auto.snapshotAck('plan', route, codeHash(route)); manager.stageConnector(p.plan_id);
    expect(() => { f.pairing.code.cancel(f.a.device.id, { pair_id: f.auto.load(s.group).route.r6.pair_id,
      clientActionId: s.creation.r6_request.body.clientActionId, reason: 'user_cancelled' }); }).toThrow('pair_used');
    expect(f.auto.load(s.group).terminal).toBeNull(); expect(f.store.get(f.binding, 'staged_key', p.plan_id)).not.toBeNull();
    expect(f.logs).toContain('trusted_add_code_cancel_failed');
  } finally { f.db.close(); }
});
