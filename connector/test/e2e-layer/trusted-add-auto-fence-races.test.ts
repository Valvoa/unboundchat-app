// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { redeem, setup, packet, published, accepted } from '../support/add-auto-fixture';
import { MembershipManager } from '../../src/e2e/membership';
import { MailboxTrustedAddAutoChannel } from '../../src/e2e/trusted-add-auto-channel';
import { C, cat, hex, publicKey, random, sign } from '../../src/e2e/crypto';
import { codeHash } from '../../src/e2e/trusted-add-code-wire';
import { domain, signList } from '../../src/e2e/wire';
import * as r7 from '../../src/e2e/trusted-add-auto-wire';
const id = () => hex(random(16));

test('acceptance withdrawn by another SQLite writer cannot authorize a reservation after the initial sweep', async () => {
  const f = setup();
  try {
    f.auto.configure(true, true); f.accept(); const creation = await f.creation(), group = creation.group_id;
    const bundle = f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1'); published(f, group);
    const request = await packet(f, bundle), verify = f.pairing.code.verifyGroupedTicket.bind(f.pairing.code);
    f.pairing.code.verifyGroupedTicket = group => {
      verify(group);
      // Model withdrawal committed by another writer which dies before its
      // local sweep. The accepting transaction must independently recheck it.
      const saved = f.store.get<any>(f.binding, 'auto_acceptance', f.a.device.id)!;
      f.store.put(f.binding, 'auto_acceptance', f.a.device.id, { ...saved, accepted: false });
    };
    expect(() => redeem(f.auto, group, 7, request)).toThrow('upgrade_required');
    expect(f.auto.load(group).context).toBeNull(); expect(f.auto.load(group).result).toBeNull();
    f.auto.sweep(); expect(f.auto.load(group).state).toBe('stale');
    expect(f.logs).toContain('add_auto_error_upgrade_required');
  } finally { f.db.close(); }
});

for (const phase of ['reservation', 'proof', 'approval', 'plan', 'stage', 'proposal', 'binding', 'commit'])
  test(`serialized recovery fence wins before ${phase} authority and survives reopening`, async () => {
    const f = setup();
    try {
      let group: string, operation!: () => unknown;
      if (phase === 'reservation') {
        f.auto.configure(true, true); f.accept(); const creation = await f.creation(); group = creation.group_id;
        const bundle = f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1'); published(f, group);
        const request = await packet(f, bundle); operation = () => redeem(f.auto, group, 7, request);
      } else {
        const s = await accepted(f); group = s.group;
        if (phase === 'proof') operation = () => f.pairing.receive(s.pair, s.acceptWire);
        else {
          f.pairing.receive(s.pair, s.acceptWire);
          const approval = await r7.signMessage('auto-approve', { ...s.acceptance.body, acceptance_hash: codeHash(s.acceptance) }, f.owner);
          if (phase === 'approval') operation = () => f.auto.approve(f.a.device.id, approval);
          else {
            f.auto.approve(f.a.device.id, approval);
            const m = new MembershipManager(f.store, f.binding, f.self, f.pairing);
            const prepare = { clientActionId: id(), expectedEpoch: 1, remove: [], pair_id: s.pair };
            if (phase === 'plan') operation = () => m.prepare(f.a.device.id, prepare);
            else {
              const plan = m.prepare(f.a.device.id, prepare), route = f.auto.load(group).planRoute!;
              f.auto.snapshotAck('plan', route, codeHash(route));
              if (phase === 'stage') operation = () => m.stageConnector(plan.plan_id);
              else {
                m.stageConnector(plan.plan_id);
                const body = { plan_id: plan.plan_id, binding: f.binding, next_epoch: 2, previous: codeHash(f.list),
                  endpoint_id: f.a.device.id, key_id: id(), enc_key: hex(publicKey('X25519', random(32))) };
                const proposal = { body, signature: hex(sign(f.a.signing, cat(domain('key-proposal'), C(body)))) };
                if (phase === 'proposal') operation = () => m.propose(f.a.device.id, plan.plan_id, proposal);
                else {
                  m.propose(f.a.device.id, plan.plan_id, proposal);
                  const p = m.plan(plan.plan_id), rotated = [f.self.device, f.a.device].map(device => {
                    const q = p.proposals.find(q => q.body.endpoint_id === device.id)!.body;
                    return { ...device, enc_key: q.enc_key, key_id: q.key_id };
                  });
                  const list = signList({ ...f.list.body, epoch: 2, previous: codeHash(f.list), connector: rotated[0]!,
                    devices: [rotated[1]!, f.b.device].sort((a,b) => a.id.localeCompare(b.id)) }, 'owner', f.owner);
                  const snapshot = f.auto.load(group).planRoute!; f.auto.snapshotAck('plan', snapshot, codeHash(snapshot));
                  if (phase === 'binding') operation = () => f.auto.bind(plan.plan_id, list);
                  else { f.auto.bind(plan.plan_id, list); operation = () => m.commit(plan.plan_id, list, f.a.device.id); }
                }
              }
            }
          }
        }
      }
      // This is the deterministic writer ordering: an operation has entered its
      // public API, but the recovery writer acquires SQLite serialization first.
      const transaction = f.store.transaction.bind(f.store); let pending = true;
      f.store.transaction = fn => {
        if (pending) { pending = false; f.auto.configure(false, false, true); }
        return transaction(fn);
      };
      expect(operation).toThrow(); f.store.transaction = transaction;
      expect(f.store.list(f.binding)).toEqual(f.list); expect(f.auto.load(group).state).toBe('stale');
      expect(f.store.entries(f.binding, 'auto_event')).toHaveLength(0);
      expect(f.store.entries(f.binding, 'staged_key')).toHaveLength(0);
      expect(f.store.entries<any>(f.binding, 'membership_plan').every(row => row.value.state === 'cancelled')).toBe(true);
      f.restart(); expect(f.auto.load(group).state).toBe('stale');
      expect(f.logs).toContain('add_auto_error_upgrade_required');
      expect(f.logs.join()).not.toContain('PRIVATE_NAME_SENTINEL');
    } finally { f.db.close(); }
  });

test('RPC ACK arriving after recovery fence cannot certify a new registration', async () => {
  const f = setup(); let c!: MailboxTrustedAddAutoChannel;
  try {
    f.auto.configure(true, true); f.accept(); const creation = await f.creation();
    f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1');
    c = new MailboxTrustedAddAutoChannel(async frame => {
      if (frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_terminal_probe') { c.receive({type:'add_auto_rpc_result',request_id:frame.request_id,response:{type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'}}); return; }
      if (frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_packet_probe') { c.receive({type:'add_auto_rpc_result',request_id:frame.request_id,response:{type:'add_auto_packet_ready',revision:7}}); return; }
      if (frame.type === 'add_auto_subscribe') c.receive(r7.RELAY_READY);
      else if (frame.type === 'add_auto_work_subscribe') c.receive({ type: 'add_auto_work_ready', request_id: frame.request_id });
      else {
        f.auto.configure(false, false, true);
        c.receive({ type: 'add_auto_rpc_result', request_id: frame.request_id, response: {
          type: 'add_auto_group_registered', group_id: creation.group_id, route_hash: codeHash(frame.frame.route),
        } });
      }
    }, code => f.logs.push(code));
    await c.initialize(true, () => {});
    await expect(c.metadata(f.auto)).rejects.toThrow('upgrade_required');
    expect(f.store.get(f.binding, 'auto_registration', creation.group_id)).toBeNull();
    expect(f.auto.load(creation.group_id).state).toBe('stale'); expect(f.logs).toContain('add_auto.read.blocked');
  } finally { c?.close(); f.db.close(); }
});
