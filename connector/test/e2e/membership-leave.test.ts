// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { profileFixture } from '../e2e-layer/agent-profile-fixture';
import { C, cat, hex, publicKey, random, sign } from '../../src/e2e/crypto';
import { MembershipManager } from '../../src/e2e/membership';
import { PairingSessions } from '../../src/e2e/pairing';
import { E2EAppTransport } from '../../src/e2e/transport';
import { buildEnvelope, domain, newHeader, signList } from '../../src/e2e/wire';

const capability = { maxVersion: 3, accept: ['membership_leave_v1'] };

test('self-only leave is durable offline, owner-delivered after restart, retired by signed removal', async () => {
  const f = await profileFixture(false, true);
  const membership = new MembershipManager(f.store, f.binding, f.self, new PairingSessions(f.store, f.binding, f.self));
  f.transport.services.membership = membership;
  let sequence = 0;
  const peer = async (operation: string, body: unknown) => {
    const id = hex(random(16)), payload = { kind: 'app_v3', operation, request_id: id, scope: f.transport.enrollScope(f.older.device.id), body, preview: null };
    await f.transport.receive(buildEnvelope(newHeader(f.list, f.older.device.id, ++sequence, payload), payload, f.list, f.older.signing));
    return f.opened().find(p => p.request_id === id)!;
  };
  try {
    expect((await f.send('protocol', capability)).body.capabilities).not.toContain('membership_leave_v1');
    expect((await peer('membership_leave', { endpoint: f.older.device.id })).operation).toBe('error');
    await peer('protocol', capability);
    expect((await f.send('protocol', capability)).body.capabilities).toContain('membership_leave_v1');
    expect((await peer('membership_leave', { endpoint: f.phone.device.id })).body.code).toBe('forbidden');
    expect((await peer('membership_leave', { endpoint: f.older.device.id })).operation).toBe('membership_leave_result');
    expect((await peer('membership_leave', { endpoint: f.older.device.id })).body).toEqual({ endpoint: f.older.device.id });
    expect(f.opened().some(p => p.operation === 'membership_leave_notice' && p.body.endpoint === f.older.device.id)).toBe(true);
    expect(f.store.entries(f.binding, 'membership_leave')).toHaveLength(1);
    expect((await peer('membership_leaves', {})).body.code).toBe('forbidden');
    // No owner was processing while the request was accepted. A new connector
    // transport reads the protected queue; delivery alone must not retire it.
    const restarted = new E2EAppTransport(f.store, f.binding, f.self, f.transport.mailbox, c => f.codes.push(c), { membership });
    restarted.attach((f.transport as any).port());
    const id = hex(random(16)), payload = { kind: 'app_v3', operation: 'membership_leaves', request_id: id, scope: f.scope, body: {}, preview: null };
    await restarted.receive(buildEnvelope(newHeader(f.list, f.phone.device.id, 3, payload), payload, f.list, f.phone.signing));
    const delivered = f.opened().find(p => p.request_id === id)!;
    expect(delivered.body.endpoints).toEqual([f.older.device.id]);
    expect(f.store.entries(f.binding, 'membership_leave')).toHaveLength(1);
    const p = membership.prepare(f.phone.device.id, { clientActionId: hex(random(16)), expectedEpoch: 1, remove: [f.older.device.id], pair_id: null });
    const connector = membership.stageConnector(p.plan_id).body;
    const body = { plan_id: p.plan_id, binding: f.binding, next_epoch: 2, previous: p.previous, endpoint_id: f.phone.device.id, key_id: hex(random(16)), enc_key: hex(publicKey('X25519', random(32))) };
    membership.propose(f.phone.device.id, p.plan_id, { body, signature: hex(sign(f.phone.signing, cat(domain('key-proposal'), C(body)))) });
    const next = signList({ ...f.list.body, epoch: 2, previous: p.previous, connector: { ...f.self.device, key_id: connector.key_id, enc_key: connector.enc_key }, devices: [{ ...f.phone.device, key_id: body.key_id, enc_key: body.enc_key }] }, 'owner', f.owner);
    membership.commit(p.plan_id, next, f.phone.device.id);
    expect(f.store.entries(f.binding, 'membership_leave')).toHaveLength(0);
    expect(f.codes).toContain('membership_leave_accepted');
    expect(f.codes).toContain('membership_leaves_delivered');
    await restarted.close();
  } finally { await f.close(); }
});
