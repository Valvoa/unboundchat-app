// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { Database } from 'bun:sqlite';
import { C, cat, hex, publicKey, random, sign } from '../../src/e2e/crypto';
import { MembershipManager } from '../../src/e2e/membership';
import { createIdentity, loadIdentity, PairingSessions } from '../../src/e2e/pairing';
import { E2EStore } from '../../src/e2e/store';
import { domain, signList } from '../../src/e2e/wire';

// Exercise the real CAS and receipts independently of relay transport timing.
test('a refused competing removal can re-plan at the committed revision', () => {
  const db = new Database(':memory:'), store = new E2EStore(db, random(32));
  const binding = 'gw-revoke-cas', owner = random(32), connector = createIdentity();
  const admin = createIdentity(true), b = createIdentity(), c = createIdentity();
  const genesis = signList({ v: 1, binding, epoch: 1, previous: '00'.repeat(32), owner_key: hex(publicKey('Ed25519', owner)), connector: connector.device, devices: [admin.device, b.device, c.device].sort((x, y) => x.id.localeCompare(y.id)) }, 'owner', owner);
  store.install(genesis, genesis.body.owner_key);
  let manager = new MembershipManager(store, binding, connector, new PairingSessions(store, binding, connector));
  const request = (epoch: number, remove: string) => ({ clientActionId: hex(random(16)), expectedEpoch: epoch, remove: [remove], pair_id: null });
  try {
    const winner = request(1, b.device.id), loser = request(1, c.device.id);
    const p = manager.prepare(admin.device.id, winner);
    expect(() => manager.prepare(admin.device.id, loser)).toThrow('revision_conflict');
    const connectorProposal = manager.stageConnector(p.plan_id).body;
    const survivors = [admin, c].map(member => {
      const body = { plan_id: p.plan_id, binding, next_epoch: 2, previous: p.previous, endpoint_id: member.device.id, key_id: hex(random(16)), enc_key: hex(publicKey('X25519', random(32))) };
      manager.propose(member.device.id, p.plan_id, { body, signature: hex(sign(member.signing, cat(domain('key-proposal'), C(body)))) });
      return { ...member.device, key_id: body.key_id, enc_key: body.enc_key };
    });
    const next = signList({ ...genesis.body, epoch: 2, previous: p.previous, connector: { ...connector.device, key_id: connectorProposal.key_id, enc_key: connectorProposal.enc_key }, devices: survivors.sort((x, y) => x.id.localeCompare(y.id)) }, 'owner', owner);
    manager.commit(p.plan_id, next, admin.device.id);
    expect(() => manager.prepare(admin.device.id, loser)).toThrow('revision_conflict');
    const fresh = loadIdentity(store, binding);
    manager = new MembershipManager(store, binding, fresh, new PairingSessions(store, binding, fresh));
    const retry = request(2, c.device.id), prepared = manager.prepare(admin.device.id, retry);
    expect(prepared.previous).not.toBe(p.previous);
    expect(prepared.next_epoch).toBe(3);
    expect(prepared.remove).toEqual([c.device.id]);
    expect(manager.prepare(admin.device.id, retry).plan_id).toBe(prepared.plan_id);
    expect(() => manager.prepare(b.device.id, retry)).toThrow('forbidden');
    expect(store.list(binding)).toEqual(next);
  } finally { store.destroy(); db.close(); }
});

test('lost prepare reply can be cancelled by its exact action without allocating another plan', () => {
  const db = new Database(':memory:'), store = new E2EStore(db, random(32));
  const binding = 'gw-revoke-cancel', owner = random(32), connector = createIdentity(), admin = createIdentity(true), b = createIdentity();
  const genesis = signList({ v: 1, binding, epoch: 1, previous: '00'.repeat(32), owner_key: hex(publicKey('Ed25519', owner)), connector: connector.device, devices: [admin.device, b.device].sort((x, y) => x.id.localeCompare(y.id)) }, 'owner', owner);
  store.install(genesis, genesis.body.owner_key);
  const manager = new MembershipManager(store, binding, connector, new PairingSessions(store, binding, connector));
  try {
    const request = { clientActionId: hex(random(16)), expectedEpoch: 1, remove: [b.device.id], pair_id: null };
    const prepared = manager.prepare(admin.device.id, request);
    manager.stageConnector(prepared.plan_id);
    const cancel = { plan_id: request.clientActionId, clientActionId: request.clientActionId };
    expect(() => manager.cancelPrepared(b.device.id, cancel)).toThrow('forbidden');
    expect(manager.cancelPrepared(admin.device.id, cancel).plan_id).toBe(prepared.plan_id);
    expect(manager.plan(prepared.plan_id).state).toBe('cancelled');
    expect(store.get(binding, 'membership_active', prepared.previous)).toBeNull();
    expect(store.get(binding, 'staged_key', prepared.plan_id)).toBeNull();
    expect(() => manager.stageConnector(prepared.plan_id)).toThrow('revision_conflict');
    expect(store.entries(binding, 'membership_plan')).toHaveLength(1);
    expect(store.list(binding)).toEqual(genesis);
  } finally { store.destroy(); db.close(); }
});
