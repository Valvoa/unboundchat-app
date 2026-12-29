// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { setup, accepted } from '../support/add-auto-fixture';
import { MembershipManager } from '../../src/e2e/membership';
import { C, cat, hex, publicKey, random, sign } from '../../src/e2e/crypto';
import { codeHash } from '../../src/e2e/trusted-add-code-wire';
import { domain, signList } from '../../src/e2e/wire';
import * as r7 from '../../src/e2e/trusted-add-auto-wire';

test('a full shared notice cache refuses plan authority atomically and diagnoses the bound', async () => {
  const f = setup();
  try {
    const s = await accepted(f); f.pairing.receive(s.pair, s.acceptWire);
    f.auto.approve(f.a.device.id, await r7.signMessage('auto-approve', { ...s.acceptance.body, acceptance_hash: codeHash(s.acceptance) }, f.owner));
    const envelope = f.store.entries<any>(f.binding, 'auto_notices')[0]!.value.envelope;
    const sibling = f.auto.load(s.group).route.r6.pair_id;
    for (let i = 0; i < 63; i++) f.store.put(f.binding, 'code_progress_notifications', `cache_${i}`, { pair_id: sibling, envelope });
    const m = new MembershipManager(f.store, f.binding, f.self, f.pairing);
    expect(() => m.prepare(f.a.device.id, { clientActionId: hex(random(16)), expectedEpoch: 1, remove: [], pair_id: s.pair })).toThrow('quota_exceeded');
    expect(f.auto.load(s.group).start).toBeNull(); expect(f.store.entries(f.binding, 'membership_plan')).toHaveLength(0);
    expect(f.logs).toContain('add_auto.notice.failed'); expect(f.logs).toContain('add_auto_error_quota_exceeded');
    expect(f.logs.join()).not.toContain('PRIVATE_NAME_SENTINEL');
  } finally { f.db.close(); }
});

test('maximum membership shares the notice budget across both siblings without blocking commit', async () => {
  const f = setup(30);
  try {
    f.store.put(f.binding, 'trusted_add_code_owner_pass_capable', f.a.device.id, true);
    const s = await accepted(f); f.pairing.receive(s.pair, s.acceptWire);
    f.auto.approve(f.a.device.id, await r7.signMessage('auto-approve', { ...s.acceptance.body, acceptance_hash: codeHash(s.acceptance) }, f.owner));
    const m = new MembershipManager(f.store, f.binding, f.self, f.pairing), plan = m.prepare(f.a.device.id, {
      clientActionId: hex(random(16)), expectedEpoch: 1, remove: [], pair_id: s.pair,
    });
    let route = f.auto.load(s.group).planRoute!; f.auto.snapshotAck('plan', route, codeHash(route)); m.stageConnector(plan.plan_id);
    for (const peer of [f.a, ...f.peers]) {
      const body = { plan_id: plan.plan_id, binding: f.binding, next_epoch: 2, previous: codeHash(f.list), endpoint_id: peer.device.id,
        key_id: hex(random(16)), enc_key: hex(publicKey('X25519', random(32))) };
      m.propose(peer.device.id, plan.plan_id, { body, signature: hex(sign(peer.signing, cat(domain('key-proposal'), C(body)))) });
    }
    const p = m.plan(plan.plan_id), rotated = [f.self.device, ...f.list.body.devices].map(device => {
      const q = p.proposals.find(q => q.body.endpoint_id === device.id)!.body; return { ...device, key_id: q.key_id, enc_key: q.enc_key };
    });
    const list = signList({ ...f.list.body, epoch: 2, previous: codeHash(f.list), connector: rotated[0]!,
      devices: [...rotated.slice(1), f.b.device].sort((a,b) => a.id.localeCompare(b.id)) }, 'owner', f.owner);
    route = f.auto.load(s.group).planRoute!; f.auto.snapshotAck('plan', route, codeHash(route)); f.auto.bind(plan.plan_id, list);
    const notices = ['auto_notices', 'code_notifications', 'code_plan_notifications', 'code_progress_notifications']
      .flatMap(kind => f.store.entries<any>(f.binding, kind).map(row => row.value));
    expect(notices.length).toBeLessThanOrEqual(64);
    expect(notices.reduce((n, row) => n + C(row.envelope).length, 0)).toBeLessThanOrEqual(1048576);
    m.commit(plan.plan_id, list, f.a.device.id);
    expect(f.auto.load(s.group).state).toBe('committed'); expect(list.body.devices).toHaveLength(32);
    expect(f.store.entries(f.binding, 'auto_event')).toHaveLength(1);
  } finally { f.db.close(); }
}, 15000);
