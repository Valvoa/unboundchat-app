// SPDX-License-Identifier: MIT
import { readFileSync } from 'node:fs';
import { expect, test } from 'bun:test';
import { accepted, setup } from '../support/add-auto-fixture';
import { E2EAppTransport } from '../../src/e2e/transport';
import { bootstrapEnvelope, openBootstrap, pairing, domain, signList } from '../../src/e2e/wire';
import { MembershipManager } from '../../src/e2e/membership';
import * as r7 from '../../src/e2e/trusted-add-auto-wire';
import { C, cat, hex, random, sign, publicKey, unhex } from '../../src/e2e/crypto';

for (const revision of [6, 7]) test(`public plan embeds immutable start only for selected revision ${revision}`, async () => {
  const f = setup(); let transport: E2EAppTransport | undefined;
  try {
    const s = await accepted(f);
    let plan: any;
    const membership = new MembershipManager(f.store, f.binding, f.self, f.pairing);
    if (revision === 7) {
      f.pairing.receive(s.pair, s.acceptWire);
      const approval = await r7.signMessage('auto-approve', { ...s.acceptance.body, acceptance_hash: await r7.hash(s.acceptance) }, f.owner);
      f.auto.approve(f.a.device.id, approval);
      plan = membership.prepare(f.a.device.id, { clientActionId: hex(random(16)), expectedEpoch: 1, remove: [], pair_id: s.pair });
    } else {
      // An ordinary plan must retain its exact legacy public bytes, even on a
      // binding whose peers have advertised r7. No r7 pair ID is attached.
      plan = membership.prepare(f.a.device.id, { clientActionId: hex(random(16)), expectedEpoch: 1, remove: [], pair_id: null });
    }
    transport = new E2EAppTransport(f.store, f.binding, f.self, {
      async send() {}, async receive() { throw Error('unexpected_reader'); }, async close() {},
    }, code => f.logs.push(code), { pairing: f.pairing, membership });
    const publicPlan = (transport as any).publicPlan(plan);
    const old = { plan_id: plan.plan_id, clientActionId: plan.clientActionId, next_epoch: plan.next_epoch,
      previous: plan.previous, remove: plan.remove, added: plan.added, proposals: plan.proposals, candidate_hash: plan.candidate_hash };
    if (revision === 7) {
      expect(publicPlan.add_auto_start).toEqual(f.auto.load(s.group).start);
      await r7.verifyMessage('plan-start', publicPlan.add_auto_start, f.list.body.connector.sign_key);
      expect(publicPlan.plan_binding).toBeUndefined();
      f.restart();
      expect((transport as any).publicPlan(plan).add_auto_start).toEqual(publicPlan.add_auto_start);
    } else {
      expect(C(publicPlan)).toEqual(C(old));
    }
  } finally { await transport?.close(); f.db.close(); }
});

test('ordinary QR enrollment after r7 acceptance keeps legacy bytes and commits', async () => {
  const f = setup(); let transport: E2EAppTransport | undefined;
  try {
    f.auto.configure(true, true); f.accept();
    const qr = f.pairing.offer('wss://mail.test/e2e/v1');
    const packet = (operation: string, body: any) => bootstrapEnvelope(f.binding, { kind: 'pair', operation, body }, f.b, f.self.device);
    const response = f.pairing.receive(qr.pair_id, packet('hello', { device: f.b.device, device_nonce: hex(random(32)), owner_key: f.list.body.owner_key }))!;
    const challenge = openBootstrap(response, f.binding, f.b, f.self.device).body;
    const proof = pairing(challenge.transcript, unhex(qr.secret), f.time.wall);
    f.pairing.receive(qr.pair_id, packet('proof', { transcript: challenge.transcript, device_proof: proof.device_proof,
      connector_proof: challenge.connector_proof, connector_signature: challenge.connector_signature,
      device_signature: hex(sign(f.b.signing, cat(domain('pair-transcript'), C(challenge.transcript)))) }));
    f.pairing.confirmConsole(qr.pair_id, true);
    f.pairing.receive(qr.pair_id, packet('confirm', { pair_id: qr.pair_id, transcript_hash: proof.hash, confirmed: true }));
    const membership = new MembershipManager(f.store, f.binding, f.self, f.pairing);
    let plan = membership.prepare(f.a.device.id, { clientActionId: hex(random(16)), expectedEpoch: 1, remove: [], pair_id: qr.pair_id });
    transport = new E2EAppTransport(f.store, f.binding, f.self, {
      async send() {}, async receive() { throw Error('unexpected_reader'); }, async close() {},
    }, code => f.logs.push(code), { pairing: f.pairing, membership });
    expect(C((transport as any).publicPlan(plan))).toEqual(C({ plan_id: plan.plan_id, clientActionId: plan.clientActionId,
      next_epoch: plan.next_epoch, previous: plan.previous, remove: [], added: f.b.device, proposals: [], candidate_hash: null }));
    membership.stageConnector(plan.plan_id);
    const body = { plan_id: plan.plan_id, binding: f.binding, next_epoch: 2, previous: plan.previous,
      endpoint_id: f.a.device.id, key_id: hex(random(16)), enc_key: hex(publicKey('X25519', random(32))) };
    membership.propose(f.a.device.id, plan.plan_id, { body, signature: hex(sign(f.a.signing, cat(domain('key-proposal'), C(body)))) });
    plan = membership.plan(plan.plan_id);
    const rotated = [f.self.device, f.a.device].map(device => {
      const proposal = plan.proposals.find(p => p.body.endpoint_id === device.id)!.body;
      return { ...device, key_id: proposal.key_id, enc_key: proposal.enc_key };
    });
    const next = signList({ ...f.list.body, epoch: 2, previous: plan.previous,
      connector: rotated[0]!, devices: [rotated[1]!, f.b.device].sort((a, b) => a.id.localeCompare(b.id)) }, 'owner', f.owner);
    membership.commit(plan.plan_id, next, f.a.device.id);
    expect(f.store.list(f.binding)).toEqual(next);
    expect(f.pairing.status(qr.pair_id).state).toBe('paired');
  } finally { await transport?.close(); f.db.close(); }
});

test('shared ordinary and embedded-start fixtures have identical Dart/TypeScript bytes', async () => {
  const wire = JSON.parse(readFileSync(new URL('../../../protocol/vectors/membership-plan-start-r7.json', import.meta.url), 'utf8'));
  const core = JSON.parse(readFileSync(new URL('../../../protocol/vectors/trusted-add-auto-v1-r7.json', import.meta.url), 'utf8'));
  await r7.verifyMessage('plan-start', wire.r7.add_auto_start, core.predecessor.body.connector.sign_key);
  expect(hex(C(wire.ordinary))).toBe(wire.ordinary_bytes);
  expect(hex(C(wire.r7))).toBe(wire.r7_bytes);
  expect({ ...wire.ordinary, add_auto_start: wire.r7.add_auto_start }).toEqual(wire.r7);
});
