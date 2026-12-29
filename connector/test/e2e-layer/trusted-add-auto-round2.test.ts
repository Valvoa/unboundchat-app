// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import * as adapter from '../../src/e2e/trusted-add-auto-adapter-wire';
import * as r7 from '../../src/e2e/trusted-add-auto-wire';
import { MailboxTrustedAddAutoChannel } from '../../src/e2e/trusted-add-auto-channel';
import { HostedE2ERuntime } from '../../src/e2e/hosted-runtime';
import { loadIdentity } from '../../src/e2e/pairing';

test('WorkReady timeout retires recovery socket; enabling requires a fresh socket', async () => {
  const logs: string[] = []; let subscription: string | undefined, aborted = 0;
  const c = new MailboxTrustedAddAutoChannel(async frame => {
      if (frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_terminal_probe') { c.receive({type:'add_auto_rpc_result',request_id:frame.request_id,response:{type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'}}); return; }
      if (frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_packet_probe') { c.receive({type:'add_auto_rpc_result',request_id:frame.request_id,response:{type:'add_auto_packet_ready',revision:7}}); return; }
    if (frame.type === 'add_auto_recovery_subscribe') c.receive(adapter.RECOVERY_READY);
    if (frame.type === 'add_auto_work_subscribe') subscription = frame.request_id;
  }, code => logs.push(code), () => aborted++, 10);
  await expect(c.initialize(false, () => {})).rejects.toThrow('outcome_unknown');
  expect(aborted).toBe(1); expect(c.ready).toBe(false);
  expect(() => c.receive({ type: 'add_auto_work_ready', request_id: subscription })).toThrow();
  expect(logs).toContain('add_auto.read.timedOut');
  expect(logs).toContain('add_auto.negotiate.timedOut');
  expect(logs).not.toContain('add_auto.negotiate.failed');
  c.close();
  const next = new MailboxTrustedAddAutoChannel(async frame => {
      if (frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_terminal_probe') { next.receive({type:'add_auto_rpc_result',request_id:frame.request_id,response:{type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'}}); return; }
      if (frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_packet_probe') { next.receive({type:'add_auto_rpc_result',request_id:frame.request_id,response:{type:'add_auto_packet_ready',revision:7}}); return; }
    if (frame.type === 'add_auto_recovery_subscribe') next.receive(adapter.RECOVERY_READY);
    if (frame.type === 'add_auto_work_subscribe') next.receive({ type: 'add_auto_work_ready', request_id: frame.request_id });
  }, () => {});
  try {
    await next.initialize(false, () => {});
    await expect(next.initialize(true, () => {})).rejects.toThrow('upgrade_required');
    expect(next.ready).toBe(false);
  } finally { next.close(); }
});

test('old server recovery refusal retains unavailable mode and emits fixed diagnostics', async () => {
  const logs: string[] = [];
  const c = new MailboxTrustedAddAutoChannel(async frame => {
      if (frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_terminal_probe') { c.receive({type:'add_auto_rpc_result',request_id:frame.request_id,response:{type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'}}); return; }
      if (frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_packet_probe') { c.receive({type:'add_auto_rpc_result',request_id:frame.request_id,response:{type:'add_auto_packet_ready',revision:7}}); return; }
    if (frame.type === 'add_auto_recovery_subscribe') c.receive({ type: 'error', code: 'unknown_operation' });
  }, code => logs.push(code));
  try {
    expect(await c.initialize(false, () => {})).toBe(false); expect(c.ready).toBe(false);
    expect(logs).toContain('add_auto.negotiate.blocked'); expect(logs).toContain('add_auto_error_upgrade_required');
  } finally { c.close(); }
});

test('live relay flag loss retires an idle creation socket before ordinary dispatch', async () => {
  let aborted = 0;
  const logs: string[] = [];
  const c = new MailboxTrustedAddAutoChannel(async frame => {
      if (frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_terminal_probe') { c.receive({type:'add_auto_rpc_result',request_id:frame.request_id,response:{type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'}}); return; }
      if (frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_packet_probe') { c.receive({type:'add_auto_rpc_result',request_id:frame.request_id,response:{type:'add_auto_packet_ready',revision:7}}); return; }
    if (frame.type === 'add_auto_subscribe') c.receive(r7.RELAY_READY);
    if (frame.type === 'add_auto_work_subscribe') c.receive({ type: 'add_auto_work_ready', request_id: frame.request_id });
  }, code => logs.push(code), () => aborted++);
  try {
    await c.initialize(true, () => {});
    expect(c.receive({ type: 'error', code: 'not_found' })).toBe(true);
    expect(c.creationReady).toBe(false); expect(aborted).toBe(1);
    expect(logs).toContain('add_auto.read.degraded');
  } finally { c.close(); }
});

test('two-chain-request pump budget yields and schedules remaining durable Pair work', async () => {
  const pending = Array.from({ length: 3 }, (_, i) => ({ id: String(i), ordinal: i, value: { pair_id: 'pair', envelope: {} } }));
  let scheduled = 0, received = 0;
  const runtime: any = Object.assign(Object.create(HostedE2ERuntime.prototype), {
    binding: 'binding', store: { entries: () => pending.slice(), remove: (_b: string, _k: string, id: string) => pending.splice(pending.findIndex(r => r.id === id), 1) },
    pairing: { auto: { isR7: () => true, groupForPair: () => ({ state: 'reserved' }) }, receive: () => { received++; return null; } }, core: { log: () => {} }, schedule: () => scheduled++,
  });
  await runtime.drainPairs();
  expect(received).toBe(2); expect(pending).toHaveLength(1); expect(scheduled).toBe(1);
  await runtime.drainPairs();
  expect(received).toBe(3); expect(pending).toHaveLength(0);
});

test('grouped-r6 read lane retains eight jobs and yields after two, including an invalid first job', async () => {
  const c = new MailboxTrustedAddAutoChannel(async () => {}, () => {}), delivered: string[] = [];
  const jobs = Array.from({ length: 8 }, (_, i) => ({ request: { pair_id: 'pair', request_id: String(i) } }));
  let polls = 0;
  const auto = { binding: 'binding', store: { entries: () => [{ id: 'group', value: { context: { selected_revision: 6, pair_id: 'pair' } } }] },
    legacyRead: (_group: string, job: any) => { if (job === jobs[0]) throw Error('unavailable'); return job.request; } } as any;
  c.legacyRequest = async (_auto, _group, frame) => {
    if (frame.type === 'add_code_read_poll') { polls++; return { requests: jobs }; }
    delivered.push(frame.request_id); return {};
  };
  try {
    for (let turn = 1; turn <= 4; turn++) {
      await (c as any).legacyReads(auto);
      expect(polls).toBe(1); expect(delivered).toHaveLength(turn * 2 - 1);
    }
    expect(delivered).toEqual(['1', '2', '3', '4', '5', '6', '7']);
  } finally { c.close(); }
});

for (const sameIp of [false, true]) test(`expired socket reservations survive sweeps until actual close: same IP=${sameIp}`, () => {
  const p = new adapter.TicketSocketPolicy(), cap = sameIp ? 16 : 64;
  for (let i = 0; i < cap; i++) p.upgrade(String(i), sameIp ? 'ip' : String(i), 0);
  expect(p.expire(5000)).toHaveLength(cap);
  expect(p.expire(10000)).toEqual([]);
  expect(() => p.upgrade('new', sameIp ? 'ip' : 'new', 10000)).toThrow('quota_exceeded');
  expect(() => p.beginWait('0', 10000, 1, 120000)).toThrow('unavailable');
  p.close('0'); p.close('0'); p.upgrade('new', sameIp ? 'ip' : 'new', 10000);
  expect(() => p.upgrade('extra', sameIp ? 'ip' : 'extra', 10000)).toThrow('quota_exceeded');
});

for (const enabled of [true, false]) test(`recovery readiness and WorkReady with local flag=${enabled}`, async () => {
  const sent: any[] = [], logs: string[] = [];
  const c = new MailboxTrustedAddAutoChannel(async frame => {
      if (frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_terminal_probe') { c.receive({type:'add_auto_rpc_result',request_id:frame.request_id,response:{type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'}}); return; }
      if (frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_packet_probe') { c.receive({type:'add_auto_rpc_result',request_id:frame.request_id,response:{type:'add_auto_packet_ready',revision:7}}); return; }
    sent.push(frame);
    if (['add_auto_subscribe', 'add_auto_recovery_subscribe'].includes(frame.type)) c.receive({ ...r7.RELAY_READY, type: 'add_auto_recovery_ready' });
    if (frame.type === 'add_auto_work_subscribe') c.receive({ type: 'add_auto_work_ready', request_id: frame.request_id });
  }, code => logs.push(code));
  try {
    expect(await c.initialize(enabled, () => {})).toBe(true);
    expect(c.ready).toBe(true); expect(c.creationReady).toBe(false);
    expect(sent.map(f => f.type)).toEqual([enabled ? 'add_auto_subscribe' : 'add_auto_recovery_subscribe', 'add_auto_work_subscribe']);
    expect(logs).toContain('add_auto.negotiate.degraded');
  } finally { c.close(); }
});

import { redeem, setup, packet, published, accepted, commitFixture } from '../support/add-auto-fixture';
import { codeHash } from '../../src/e2e/trusted-add-code-wire';
for (const selected of [false, true]) test(`recovery fence durably terminalizes unfinished groups: selected=${selected}`, async () => {
  const f = setup();
  try {
    f.auto.configure(true, true); f.accept(); const create = await f.creation();
    const bundle = f.auto.offer(f.a.device.id, create, 'wss://mail.test/e2e/v1'); published(f, create.group_id);
    if (selected) redeem(f.auto, create.group_id, 7, await packet(f, bundle));
    f.auto.configure(false, false);
    const saved = f.auto.load(create.group_id);
    expect(saved.state).toBe('stale'); expect(saved.bundle).toBeNull(); expect(saved.terminal?.body.reason).toBe('stale_epoch');
    expect(f.store.get<any>(f.binding, 'auto_control')?.mode).toBe('recovery');
    f.restart(); expect(f.auto.load(create.group_id).state).toBe('stale');
    expect(f.logs).toContain('add_auto_error_upgrade_required');
  } finally { f.db.close(); }
});

test('fence preserves committed winner, event and exact receipt across restart', async () => {
  const f = setup();
  try {
    const s = await commitFixture(f), receipt = f.auto.load(s.group).receipt;
    f.auto.configure(false, false);
    expect(f.auto.load(s.group).receipt).toEqual(receipt);
    expect(f.store.entries(f.binding, 'auto_event')).toHaveLength(1);
    f.restart(); expect(f.auto.load(s.group).receipt).toEqual(receipt);
    f.auto.configure(false, false, true);
    f.auto.accept(f.a.device.id, [r7.MODE.capability]); f.auto.accept(f.b.device.id, [r7.MODE.capability]);
    const active = loadIdentity(f.store, f.binding);
    expect(f.auto.eligible()).toBe(false); expect(f.auto.queueEvents(active)).toBe(1);
    const event = f.store.entries<any>(f.binding, 'auto_event')[0]!.value;
    f.auto.eventStored(event.envelope);
    f.store.applyAck(f.binding, f.b.device.id, { kind: 'delivery_ack', epoch: event.envelope.header.epoch, sender: active.device.id,
      through: event.envelope.header.seq, envelope_id: event.envelope.header.id, envelope_hash: codeHash(event.envelope) });
    f.auto.queueEvents(active);
    expect(f.store.entries<any>(f.binding, 'auto_event')[0]!.value.recipients.find((r: any) => r.id === f.b.device.id).state).toBe('delivered');
    expect(f.auto.load(s.group).receipt).toEqual(receipt);
  } finally { f.db.close(); }
});

test('old session generation cannot reserve after newer readiness, and missing control journal fails closed', async () => {
  const f = setup();
  try {
    f.auto.configure(true, true); f.accept(); const create = await f.creation();
    const bundle = f.auto.offer(f.a.device.id, create, 'wss://mail.test/e2e/v1'); published(f, create.group_id);
    const old = f.auto, p = await packet(f, bundle); f.restart();
    expect(() => old.redeem(create.group_id, 7, p)).toThrow('upgrade_required');
    expect(f.auto.load(create.group_id).context).toBeNull();
    f.store.remove(f.binding, 'auto_control', 'current');
    expect(() => redeem(f.auto, create.group_id, 7, p)).toThrow('unavailable');
  } finally { f.db.close(); }
});

test('proposal snapshot source predates recovery fence and late ACK creates no authority', async () => {
  const f = setup();
  try {
    const s = await accepted(f); f.pairing.receive(s.pair, s.acceptWire);
    f.auto.approve(f.a.device.id, await r7.signMessage('auto-approve', { ...s.acceptance.body, acceptance_hash: codeHash(s.acceptance) }, f.owner));
    const { MembershipManager } = await import('../../src/e2e/membership');
    const m = new MembershipManager(f.store, f.binding, f.self, f.pairing), p = m.prepare(f.a.device.id, { clientActionId: 'aa'.repeat(16), expectedEpoch: 1, remove: [], pair_id: s.pair });
    const snapshot = f.auto.load(s.group).planRoute!;
    f.auto.configure(false, false);
    f.auto.snapshotAck('plan', snapshot, codeHash(snapshot));
    const ack = f.store.get<any>(f.binding, 'auto_snapshot_ack', `${s.group}_plan`);
    expect(ack.generation).toBeLessThan(f.store.get<any>(f.binding, 'auto_control')!.generation);
    expect(() => m.stageConnector(p.plan_id)).toThrow();
    const changed = structuredClone(snapshot); changed.survivors[0].proposal_key = 'bb'.repeat(32);
    expect(() => f.auto.snapshotAck('plan', changed, codeHash(changed))).toThrow();
    expect(f.auto.load(s.group).state).toBe('stale');
  } finally { f.db.close(); }
});

test('selected-r6 Context/status uses closed bridge without a raw r6 handshake', async () => {
  const f = setup(); let c!: MailboxTrustedAddAutoChannel;
  try {
    f.auto.configure(true, true); f.accept(); const create = await f.creation();
    const bundle = f.auto.offer(f.a.device.id, create, 'wss://mail.test/e2e/v1'); published(f, create.group_id);
    const req = await packet(f, bundle, 6), result = redeem(f.auto, create.group_id, 6, req);
    const sent: any[] = [];
    c = new MailboxTrustedAddAutoChannel(async outer => {
      if (outer.type === 'add_auto_rpc' && outer.frame.type === 'add_auto_terminal_probe') { c.receive({type:'add_auto_rpc_result',request_id:outer.request_id,response:{type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'}}); return; }
      if (outer.type === 'add_auto_rpc' && outer.frame.type === 'add_auto_packet_probe') { c.receive({type:'add_auto_rpc_result',request_id:outer.request_id,response:{type:'add_auto_packet_ready',revision:7}}); return; }
      if (outer.type === 'add_auto_subscribe') { c.receive(r7.RELAY_READY); return; }
      if (outer.type === 'add_auto_work_subscribe') { c.receive({ type: 'add_auto_work_ready', request_id: outer.request_id }); return; }
      sent.push(outer.frame);
      const { frame, group_id } = outer.frame;
      c.receive({ type: 'add_auto_rpc_result', request_id: outer.request_id, response: { type: 'add_auto_legacy_recovered', group_id,
        response: frame.type === 'add_code_ticket_result' ? { type: 'add_code_ticket_result_stored', ticket_id: frame.packet.header.ticket_id } : { type: 'add_code_status_registered', pair_id: frame.route.pair_id } } });
    }, code => f.logs.push(code));
    await c.initialize(true, () => {});
    await c.legacyRequest(f.auto, create.group_id, { type: 'add_code_ticket_result', packet_hash: codeHash(req), packet: result });
    expect(sent[0].type).toBe('add_auto_legacy_recover');
    expect(sent[0].frame.packet).toEqual(result);
  } finally { c?.close(); f.db.close(); }
});

test('stale socket authority is rejected after a newer readiness and diagnosed without content', async () => {
  const f = setup(); let c!: MailboxTrustedAddAutoChannel;
  try {
    f.auto.configure(true, true); f.accept(); const creation = await f.creation();
    f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1');
    c = new MailboxTrustedAddAutoChannel(async frame => {
      if (frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_terminal_probe') { c.receive({type:'add_auto_rpc_result',request_id:frame.request_id,response:{type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'}}); return; }
      if (frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_packet_probe') { c.receive({type:'add_auto_rpc_result',request_id:frame.request_id,response:{type:'add_auto_packet_ready',revision:7}}); return; }
      if (frame.type === 'add_auto_subscribe') c.receive(r7.RELAY_READY);
      if (frame.type === 'add_auto_work_subscribe') c.receive({ type: 'add_auto_work_ready', request_id: frame.request_id });
    }, code => f.logs.push(code));
    await c.initialize(true, () => {}); c.bind(f.auto); f.restart();
    await expect(c.metadata(f.auto)).rejects.toThrow('upgrade_required');
    expect(f.logs).toContain('add_auto.read.blocked');
    expect(f.logs).toContain('add_auto_error_upgrade_required');
    expect(f.logs.join()).not.toContain('PRIVATE_NAME_SENTINEL');
  } finally { c?.close(); f.db.close(); }
});
