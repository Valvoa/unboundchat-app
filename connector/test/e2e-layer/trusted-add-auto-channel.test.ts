// SPDX-License-Identifier: MIT
import { expect, spyOn, test } from 'bun:test';
import { MailboxTrustedAddAutoChannel } from '../../src/e2e/trusted-add-auto-channel';
import * as r7 from '../../src/e2e/trusted-add-auto-wire';
import { hex, random } from '../../src/e2e/crypto';
const id = () => hex(random(16));

test('one reader: exact negotiation, correlated RPCs, wake versions and prompt close', async () => {
  const frames: any[] = [], logs: string[] = []; let wakes = 0;
  const c = new MailboxTrustedAddAutoChannel(async frame => {
      if (frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_terminal_probe') { c.receive({type:'add_auto_rpc_result',request_id:frame.request_id,response:{type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'}}); return; }
      if (frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_packet_probe') { c.receive({type:'add_auto_rpc_result',request_id:frame.request_id,response:{type:'add_auto_packet_ready',revision:7}}); return; }
    frames.push(frame);
    if (frame.type === 'add_auto_subscribe') c.receive(r7.RELAY_READY);
    if (frame.type === 'add_auto_work_subscribe') c.receive({ type: 'add_auto_work_ready', request_id: frame.request_id });
    if (frame.type === 'add_auto_rpc') c.receive({ type: 'add_auto_rpc_result', request_id: frame.request_id, response: { type: 'add_auto_group_closed', group_id: frame.frame.group_id, route_hash: frame.frame.route_hash } });
  }, code => logs.push(code));
  expect(await c.initialize(true, () => wakes++)).toBe(true); expect(c.ready).toBe(true);
  const sub = frames.find(f => f.type === 'add_auto_work_subscribe').request_id;
  c.receive({ type: 'add_auto_work_available', request_id: sub }); expect(wakes).toBeGreaterThan(0);
  expect(c.receive({ type: 'batch', envelopes: [], more: false })).toBe(false);
  const group_id = id(), route_hash = '11'.repeat(32);
  await c.request({ type: 'add_auto_group_close', group_id, route_hash, completed: true }, 'add_auto_group_closed', { group_id, route_hash });
  c.close(); expect(c.ready).toBe(false);
});

test('wrong or late RPC retires the socket before any App reader can see it', async () => {
  let aborted = 0;
  const c = new MailboxTrustedAddAutoChannel(async frame => {
      if (frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_terminal_probe') { c.receive({type:'add_auto_rpc_result',request_id:frame.request_id,response:{type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'}}); return; }
      if (frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_packet_probe') { c.receive({type:'add_auto_rpc_result',request_id:frame.request_id,response:{type:'add_auto_packet_ready',revision:7}}); return; }
    if (frame.type === 'add_auto_subscribe') c.receive(r7.RELAY_READY);
    if (frame.type === 'add_auto_work_subscribe') c.receive({ type: 'add_auto_work_ready', request_id: frame.request_id });
    if (frame.type === 'add_auto_rpc') c.receive({ type: 'add_auto_rpc_result', request_id: id(), response: { type: 'add_auto_group_closed', group_id: frame.frame.group_id, route_hash: frame.frame.route_hash } });
  }, () => {}, () => aborted++);
  await c.initialize(true, () => {});
  await expect(c.request({ type: 'add_auto_group_close', group_id: id(), route_hash: '11'.repeat(32), completed: true }, 'add_auto_group_closed', {})).rejects.toThrow('receipt_mismatch');
  expect(aborted).toBe(1); expect(c.ready).toBe(false);
  expect(() => c.receive({ type: 'add_auto_rpc_result', request_id: id(), response: { type: 'error', code: 'unavailable' } })).toThrow();
});

import { redeem, setup, packet, accepted, published } from '../support/add-auto-fixture';
import { codeHash } from '../../src/e2e/trusted-add-code-wire';
import * as adapter from '../../src/e2e/trusted-add-auto-adapter-wire';
import { ticketFence } from '../../src/e2e/trusted-add-auto-loser';

test('restart after reservation replays Context and the saved result before advancing cursor', async () => {
  const f = setup(); let channel: MailboxTrustedAddAutoChannel;
  try {
    f.auto.configure(true, true); f.accept(); const creation = await f.creation(), group = creation.group_id;
    const bundle = f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1'), request = await packet(f, bundle);
    const s = f.auto.load(group), published = { type: 'add_auto_group_state', group_id: group, route_hash: s.route_hash, state: 'published', r6_record_hash: '01'.repeat(32), r7_record_hash: '02'.repeat(32) };
    f.auto.published(group, published); const seal = redeem(f.auto, group, 7, request); f.restart();
    const sequence: string[] = [];
    channel = new MailboxTrustedAddAutoChannel(async outer => {
      if (outer.type === 'add_auto_rpc' && outer.frame.type === 'add_auto_terminal_probe') { channel.receive({type:'add_auto_rpc_result',request_id:outer.request_id,response:{type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'}}); return; }
      if (outer.type === 'add_auto_rpc' && outer.frame.type === 'add_auto_packet_probe') { channel.receive({type:'add_auto_rpc_result',request_id:outer.request_id,response:{type:'add_auto_packet_ready',revision:7}}); return; }
      if (outer.type === 'add_auto_subscribe') { channel.receive(r7.RELAY_READY); return; }
      if (outer.type === 'add_auto_work_subscribe') { channel.receive({ type: 'add_auto_work_ready', request_id: outer.request_id }); return; }
      const frame = outer.frame; sequence.push(frame.type); let response: any;
      if (frame.type === 'add_auto_group_register') response = { type: 'add_auto_group_registered', group_id: group, route_hash: codeHash(frame.route) };
      else if (frame.type === 'add_auto_context_register') response = { type: 'add_auto_context_registered', group_id: group, context_hash: codeHash(frame.context) };
      else if (frame.type === 'add_auto_group_inspect') response = published;
      else if (frame.type === 'add_auto_notice') response = { type: 'add_auto_notice_stored', group_id: group, id: frame.envelope.header.id };
      else if (frame.type === 'add_auto_packet_poll') response = {type:'add_auto_packet_jobs',group_id:group,after:frame.after,next:frame.after,more:false,jobs:[]};
      else if (frame.type === 'add_auto_ticket_poll') response = adapter.ticketPage(frame, [{ admission: 1, revision: 7, packet_hash: codeHash(request), packet: request }]);
      else if (frame.type === 'add_auto_ticket_result') {
        expect(frame.packet).toEqual(seal); response = { type: 'add_auto_ticket_result_stored', group_id: group, packet_hash: codeHash(request), request_id: request.header.request_id };
      } else response = { type: 'add_auto_read_requests', channel: frame.channel, requests: [] };
      channel.receive({ type: 'add_auto_rpc_result', request_id: outer.request_id, response });
    }, () => {});
    await channel.initialize(true, () => {}); await channel.synchronize(f.auto);
    expect(sequence).toContain('add_auto_ticket_result');
    expect(sequence.indexOf('add_auto_context_register')).toBeLessThan(sequence.indexOf('add_auto_ticket_result'));
    expect(f.auto.load(group).cursor).toBe(1);
    channel.close();
  } finally { f.db.close(); }
});

import { ExtensionQuotaRefusal, ExtensionRpcFence } from '../../src/e2e/extension-rpc-fence';
import { MailboxTrustedAddCodeChannel } from '../../src/e2e/trusted-add-code-channel';
test('r6 and r7 share one extension mutation fence on the socket', async () => {
  const fence = new ExtensionRpcFence(); let busy = 0, maximum = 0;
  const send = async (frame: any) => {
    if (frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_terminal_probe') { auto.receive({type:'add_auto_rpc_result',request_id:frame.request_id,response:{type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'}}); return; }
    if (frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_packet_probe') { auto.receive({type:'add_auto_rpc_result',request_id:frame.request_id,response:{type:'add_auto_packet_ready',revision:7}}); return; }
    busy++; maximum = Math.max(maximum, busy);
    await new Promise(resolve => setTimeout(resolve, 5)); busy--;
    if (frame.type === 'add_auto_subscribe') auto.receive(r7.RELAY_READY);
    else if (frame.type === 'add_auto_work_subscribe') auto.receive({ type: 'add_auto_work_ready', request_id: frame.request_id });
    else if (frame.type === 'add_code_work_subscribe') code.receive({ type: 'add_code_work_ready', request_id: frame.request_id });
  };
  const auto = new MailboxTrustedAddAutoChannel(send, () => {}, () => {}, 15000, fence);
  const code = new MailboxTrustedAddCodeChannel(send, () => {}, () => {}, fence);
  await Promise.all([auto.initialize(true, () => {}), code.subscribeWork(() => {})]);
  expect(maximum).toBe(1); auto.close(); code.close();
});

test('absolute RPC timeout and close reject promptly and fence late replies', async () => {
  let aborted = 0; const logs: string[] = [];
  const c = new MailboxTrustedAddAutoChannel(async () => {}, code => logs.push(code), () => aborted++, 10);
  await expect(c.initialize(true, () => {})).rejects.toThrow();
  expect(aborted).toBe(1); expect(logs).toContain('add_auto.read.timedOut');
  expect(() => c.receive(r7.RELAY_READY)).toThrow();
});

for (const initialPublication of [false, true]) test(`eight refused tickets preserve cursor across the shared budget window and reach the honest ninth, published=${initialPublication}`, async () => {
  const f = setup(); let c: MailboxTrustedAddAutoChannel, subscription = '', retry: (() => void) | undefined;
  const nativeTimer = globalThis.setTimeout;
  const timers = spyOn(globalThis, 'setTimeout').mockImplementation(((wake: () => void, ms: number) => {
    const timer = nativeTimer(wake, ms);
    if (ms === 60000) retry = () => { clearTimeout(timer); wake(); };
    return timer;
  }) as typeof setTimeout);
  try {
    f.auto.configure(true, true); f.accept(); const creation = await f.creation(), group = creation.group_id;
    const bundle = f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1');
    if (initialPublication) published(f, group);
    const entries: any[] = [];
    for (let i = 0; i < 9; i++) {
      const p = await packet(f, bundle, i % 2 ? 6 : 7);
      if (i < 8) p.ciphertext = '00'.repeat(4112);
      entries.push({ admission: i + 1, revision: i % 2 ? 6 : 7, packet_hash: codeHash(p), packet: p });
    }
    const connect = () => new MailboxTrustedAddAutoChannel(async outer => {
      if (outer.type === 'add_auto_rpc' && outer.frame.type === 'add_auto_terminal_probe') { c.receive({type:'add_auto_rpc_result',request_id:outer.request_id,response:{type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'}}); return; }
      if (outer.type === 'add_auto_rpc' && outer.frame.type === 'add_auto_packet_probe') { c.receive({type:'add_auto_rpc_result',request_id:outer.request_id,response:{type:'add_auto_packet_ready',revision:7}}); return; }
      if (outer.type === 'add_auto_subscribe') { c.receive(r7.RELAY_READY); return; }
      if (outer.type === 'add_auto_work_subscribe') { subscription = outer.request_id; c.receive({ type: 'add_auto_work_ready', request_id: outer.request_id }); return; }
      const frame = outer.frame, s = f.auto.load(group); let response;
      switch (frame.type) {
        case 'add_auto_group_register': response = { type: 'add_auto_group_registered', group_id: group, route_hash: s.route_hash }; break;
        case 'add_auto_group_inspect': response = { type: 'add_auto_group_state', group_id: group, route_hash: s.route_hash, state: 'published', r6_record_hash: '01'.repeat(32), r7_record_hash: '02'.repeat(32) }; break;
        case 'add_auto_context_register': response = { type: 'add_auto_context_registered', group_id: group, context_hash: codeHash(frame.context) }; break;
        case 'add_auto_notice': response = { type: 'add_auto_notice_stored', group_id: group, id: frame.envelope.header.id }; break;
        case 'add_auto_ticket_fence': response = ticketFence(s.route, entries); break;
        case 'add_auto_packet_poll': {
          const page = adapter.ticketPage({ ...frame, type: 'add_auto_ticket_poll' }, entries);
          response = { type: 'add_auto_packet_jobs', group_id: group, after: page.after, next: page.next, more: page.more,
            jobs: page.packets.map((entry: any) => ({ ...entry, header: entry.packet.header, withdrawal: null })) };
          break;
        }
        case 'add_auto_ticket_poll': response = adapter.ticketPage(frame, entries); break;
        case 'add_auto_ticket_result': response = { type: 'add_auto_ticket_result_stored', group_id: group, packet_hash: frame.packet_hash, request_id: frame.packet.header.request_id }; break;
        default: response = { type: 'add_auto_read_requests', channel: frame.channel, requests: [] };
      }
      c.receive({ type: 'add_auto_rpc_result', request_id: outer.request_id, response });
    }, code => f.logs.push(code));
    c = connect(); await c.initialize(true, () => {}); await c.synchronize(f.auto);
    expect(f.auto.load(group).cursor).toBe(0); expect(f.auto.load(group).refusals.length).toBe(6);
    expect(f.logs).toContain('add_auto_ticket_backoff_ms'); expect(retry).toBeDefined();
    f.time.wall += 60000; f.time.mono += 60000;
    // No reconnect and no new relay admission are needed to resume this page.
    retry!();
    // A durable budget blocks repeated background crypto until its window ends.
    await c.synchronize(f.auto);
    expect(f.auto.load(group).cursor).toBe(9); expect(f.auto.load(group).refusals.length).toBe(8);
    expect(f.auto.load(group).context?.joiner).toEqual(f.b.device); expect(f.logs).toContain('add_auto.ticket.blocked'); c.close();
  } finally { timers.mockRestore(); c!.close(); f.db.close(); }
});

import { commitFixture } from '../support/add-auto-fixture';
import { signList, type Device } from '../../src/e2e/wire';
import { createIdentity } from '../../src/e2e/pairing';
import { MembershipManager } from '../../src/e2e/membership';
test('revocation while a member result waits for the shared RPC fence cannot block foreground drain or publish that result', async () => {
  const f = setup(), fence = new ExtensionRpcFence(); let c: MailboxTrustedAddAutoChannel, stored = 0;
  try {
    const s = await commitFixture(f), request = await r7.signMessage('evidence-request', {
      ...r7.MODE, group_id: s.group, binding: f.binding, pair_id: s.pair, transcript_hash: s.acceptance.body.transcript_hash,
      device_id: f.b.device.id, request_id: id(), recipient: 'reserved', plan_id: null, plan_start_hash: null,
      predecessor_epoch: 1, predecessor_hash: codeHash(f.list),
    }, f.b.signing);
    await f.auto.readResult({ endpoint: f.b.device.id, admission: 'member', request });
    c = new MailboxTrustedAddAutoChannel(async outer => {
      if (outer.type === 'add_auto_rpc' && outer.frame.type === 'add_auto_terminal_probe') { c.receive({type:'add_auto_rpc_result',request_id:outer.request_id,response:{type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'}}); return; }
      if (outer.type === 'add_auto_rpc' && outer.frame.type === 'add_auto_packet_probe') { c.receive({type:'add_auto_rpc_result',request_id:outer.request_id,response:{type:'add_auto_packet_ready',revision:7}}); return; }
      if (outer.type === 'add_auto_subscribe') c.receive(r7.RELAY_READY);
      if (outer.type === 'add_auto_work_subscribe') c.receive({ type: 'add_auto_work_ready', request_id: outer.request_id });
      if (outer.type === 'add_auto_rpc') stored++;
    }, code => f.logs.push(code), () => {}, 15000, fence);
    await c.initialize(true, () => {});
    let release!: () => void, entered!: () => void;
    const holding = fence.run(() => new Promise<void>(resolve => release = resolve));
    const admission = new Promise<void>(resolve => entered = resolve), rpc = c.request.bind(c);
    c.request = (...args) => { entered(); return rpc(...args); };
    const drain = c.terminalReads(f.auto); await admission;
    const head = f.store.list(f.binding);
    const rotate = (d: Device) => ({ ...d, key_id: id(), enc_key: createIdentity().device.enc_key });
    f.store.install(signList({ ...head.body, epoch: head.body.epoch + 1, previous: codeHash(head), connector: rotate(head.body.connector), devices: head.body.devices.filter(d => d.id !== f.b.device.id).map(rotate) }, 'owner', f.owner), head.body.owner_key);
    release(); await holding; await drain;
    expect(stored).toBe(0); expect(f.logs).toContain('add_auto.read.degraded'); c.close();
  } finally { f.db.close(); }
});

test('a wake arriving during an empty drain survives more=false and schedules exactly one further drain', async () => {
  const f = setup(); let c: MailboxTrustedAddAutoChannel, subscription = '', polls = 0, wake = true;
  try {
    c = new MailboxTrustedAddAutoChannel(async outer => {
      if (outer.type === 'add_auto_rpc' && outer.frame.type === 'add_auto_terminal_probe') { c.receive({type:'add_auto_rpc_result',request_id:outer.request_id,response:{type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'}}); return; }
      if (outer.type === 'add_auto_rpc' && outer.frame.type === 'add_auto_packet_probe') { c.receive({type:'add_auto_rpc_result',request_id:outer.request_id,response:{type:'add_auto_packet_ready',revision:7}}); return; }
      if (outer.type === 'add_auto_subscribe') { c.receive(r7.RELAY_READY); return; }
      if (outer.type === 'add_auto_work_subscribe') { subscription = outer.request_id; c.receive({ type: 'add_auto_work_ready', request_id: subscription }); return; }
      const frame = outer.frame; expect(frame.type).toBe('add_auto_read_poll'); polls++;
      c.receive({ type: 'add_auto_rpc_result', request_id: outer.request_id, response: { type: 'add_auto_read_requests', channel: frame.channel, requests: [] } });
      if (wake) { wake = false; c.receive({ type: 'add_auto_work_available', request_id: subscription }); }
    }, code => f.logs.push(code));
    await c.initialize(true, () => {});
    await c.synchronize(f.auto); expect(polls).toBe(2);
    await c.synchronize(f.auto); expect(polls).toBe(4);
    await c.synchronize(f.auto); expect(polls).toBe(4);
  } finally { c!.close(); f.db.close(); }
});

test('eight authenticated survivor jobs retain one page and yield after two observations per turn', async () => {
  const f = setup(7); let c: MailboxTrustedAddAutoChannel;
  try {
    const s = await accepted(f); f.pairing.receive(s.pair, s.acceptWire);
    f.auto.approve(f.a.device.id, await r7.signMessage('auto-approve', { ...s.acceptance.body, acceptance_hash: codeHash(s.acceptance) }, f.owner));
    const manager = new MembershipManager(f.store, f.binding, f.self, f.pairing), p = manager.prepare(f.a.device.id, { clientActionId: id(), expectedEpoch: 1, remove: [], pair_id: s.pair });
    const state = f.auto.load(s.group), jobs = await Promise.all([f.a, ...f.peers].map(async peer => ({ endpoint: peer.device.id, admission: 'historical', request: await r7.signMessage('evidence-request', {
      ...r7.MODE, group_id: s.group, binding: f.binding, pair_id: s.pair, transcript_hash: s.acceptance.body.transcript_hash,
      device_id: peer.device.id, request_id: id(), recipient: 'predecessor', plan_id: p.plan_id, plan_start_hash: codeHash(state.start),
      predecessor_epoch: 1, predecessor_hash: codeHash(f.list),
    }, peer.signing) })));
    f.store.put(f.binding, 'auto_ticket_delivered', s.group, { packet_hash: state.accepted_packet });
    for (const row of f.store.entries<any>(f.binding, 'auto_ticket_outbox')) f.store.put(f.binding, 'auto_ticket_outbox', row.id, { ...row.value, sent: true });
    let observations = 0, polls = 0;
    const read = f.auto.readResult.bind(f.auto); f.auto.readResult = job => { observations++; return read(job); };
    c = new MailboxTrustedAddAutoChannel(async outer => {
      if (outer.type === 'add_auto_rpc' && outer.frame.type === 'add_auto_terminal_probe') { c.receive({type:'add_auto_rpc_result',request_id:outer.request_id,response:{type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'}}); return; }
      if (outer.type === 'add_auto_rpc' && outer.frame.type === 'add_auto_packet_probe') { c.receive({type:'add_auto_rpc_result',request_id:outer.request_id,response:{type:'add_auto_packet_ready',revision:7}}); return; }
      if (outer.type === 'add_auto_subscribe') { c.receive(r7.RELAY_READY); return; }
      if (outer.type === 'add_auto_work_subscribe') { c.receive({ type: 'add_auto_work_ready', request_id: outer.request_id }); return; }
      const frame = outer.frame; let response;
      switch (frame.type) {
        case 'add_auto_group_register': response = { type: 'add_auto_group_registered', group_id: s.group, route_hash: codeHash(frame.route) }; break;
        case 'add_auto_context_register': response = { type: 'add_auto_context_registered', group_id: s.group, context_hash: codeHash(frame.context) }; break;
        case 'add_auto_packet_poll': response = {type:'add_auto_packet_jobs',group_id:s.group,after:frame.after,next:frame.after,more:false,jobs:[]}; break;
        case 'add_auto_plan_register': response = { type: 'add_auto_plan_registered', group_id: s.group, plan_id: p.plan_id, route_hash: codeHash(frame.route) }; break;
        case 'add_auto_notice': response = { type: 'add_auto_notice_stored', group_id: s.group, id: frame.envelope.header.id }; break;
        case 'add_auto_read_poll': polls++; response = { type: 'add_auto_read_requests', channel: frame.channel, requests: frame.channel === 'survivor_evidence' ? jobs : [] }; break;
        default: throw Error('unexpected_fixture_rpc');
      }
      c.receive({ type: 'add_auto_rpc_result', request_id: outer.request_id, response });
    }, code => f.logs.push(code));
    await c.initialize(true, () => {});
    for (let turn = 1; turn <= 4; turn++) { await c.synchronize(f.auto); expect(observations).toBe(turn * 2); expect(polls).toBe(2); }
    expect(f.store.entries(f.binding, 'auto_reads')).toHaveLength(8);
    expect(f.logs).not.toContain('add_auto.read.failed');
  } finally { c!.close(); f.db.close(); }
});


test('an unresolved group with drained push queues does not poll again after five seconds', async () => {
  const f = setup(); let c: MailboxTrustedAddAutoChannel; const polls: string[] = [];
  let elapsed = 0;
  const clock = spyOn(performance, 'now').mockImplementation(() => elapsed);
  try {
    c = new MailboxTrustedAddAutoChannel(async outer => {
      if (outer.type === 'add_auto_rpc' && outer.frame.type === 'add_auto_terminal_probe') { c.receive({type:'add_auto_rpc_result',request_id:outer.request_id,response:{type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'}}); return; }
      if (outer.type === 'add_auto_rpc' && outer.frame.type === 'add_auto_packet_probe') { c.receive({type:'add_auto_rpc_result',request_id:outer.request_id,response:{type:'add_auto_packet_ready',revision:7}}); return; }
      if (outer.type === 'add_auto_subscribe') { c.receive(r7.RELAY_READY); return; }
      if (outer.type === 'add_auto_work_subscribe') { c.receive({ type: 'add_auto_work_ready', request_id: outer.request_id }); return; }
      const frame = outer.frame; let response;
      if (frame.type === 'add_auto_read_poll') { polls.push(frame.channel); response = { type: 'add_auto_read_requests', channel: frame.channel, requests: [] }; }
      else if (frame.type === 'add_auto_group_register') response = { type: 'add_auto_group_registered', group_id: frame.route.group_id, route_hash: codeHash(frame.route) };
      else if (frame.type === 'add_auto_notice') response = { type: 'add_auto_notice_stored', group_id: frame.group_id, id: frame.envelope.header.id };
      else if (frame.type === 'add_auto_group_inspect') response = { type: 'add_auto_group_state', group_id: frame.group_id, route_hash: frame.route_hash, state: 'registered', r6_record_hash: null, r7_record_hash: null };
      else throw Error('unexpected_rpc');
      c.receive({ type: 'add_auto_rpc_result', request_id: outer.request_id, response });
    }, () => {});
    await c.initialize(true, () => {}); f.auto.configure(true, true); f.accept();
    f.auto.offer(f.a.device.id, await f.creation(), 'wss://mail.test/e2e/v1');
    await c.synchronize(f.auto); expect(polls).toEqual(['status']);
    elapsed = 5001; await c.synchronize(f.auto); expect(polls).toEqual(['status']);
  } finally { clock.mockRestore(); c!.close(); f.db.close(); }
});

for (const quota of [false, true]) test(`pending observation drains once and delivers its terminal cache, quota retry=${quota}`, async () => {
  const f = setup(); let c: MailboxTrustedAddAutoChannel, observations = 0, stored = 0, subscription = ''; const polls: string[] = [];
  try {
    f.auto.configure(true, true); f.accept(); const creation = await f.creation(), group = creation.group_id;
    f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1');
    const job = { endpoint: f.a.device.id, admission: 'historical', request: await r7.signMessage('evidence-request', {
      ...r7.MODE, group_id: group, binding: f.binding, pair_id: null, transcript_hash: null,
      device_id: f.a.device.id, request_id: id(), recipient: 'predecessor', plan_id: null, plan_start_hash: null,
      predecessor_epoch: 1, predecessor_hash: codeHash(f.list),
    }, f.a.signing) };
    const read = f.auto.readResult.bind(f.auto); f.auto.readResult = job => { observations++; return read(job); };
    c = new MailboxTrustedAddAutoChannel(async outer => {
      if (outer.type === 'add_auto_rpc' && outer.frame.type === 'add_auto_terminal_probe') { c.receive({type:'add_auto_rpc_result',request_id:outer.request_id,response:{type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'}}); return; }
      if (outer.type === 'add_auto_rpc' && outer.frame.type === 'add_auto_packet_probe') { c.receive({type:'add_auto_rpc_result',request_id:outer.request_id,response:{type:'add_auto_packet_ready',revision:7}}); return; }
      if (outer.type === 'add_auto_subscribe') { c.receive(r7.RELAY_READY); return; }
      if (outer.type === 'add_auto_work_subscribe') { subscription = outer.request_id; c.receive({ type: 'add_auto_work_ready', request_id: subscription }); return; }
      const frame = outer.frame; let response;
      if (frame.type === 'add_auto_read_poll') { polls.push(frame.channel); response = { type: 'add_auto_read_requests', channel: frame.channel, requests: frame.channel === 'status' ? [job] : [] }; }
      else if (frame.type === 'add_auto_group_register') response = { type: 'add_auto_group_registered', group_id: group, route_hash: codeHash(frame.route) };
      else if (frame.type === 'add_auto_notice') response = { type: 'add_auto_notice_stored', group_id: group, id: frame.envelope.header.id };
      else if (frame.type === 'add_auto_packet_poll') response = {type:'add_auto_packet_jobs',group_id:group,after:frame.after,next:frame.after,more:false,jobs:[]};
      else if (frame.type === 'add_auto_terminal_fence') response = {type:'add_auto_terminal_fenced',group_id:group,route_hash:frame.route_hash,through:0,inbox_hash:codeHash([])};
      else if (frame.type === 'add_auto_group_terminal') response = {type:'add_auto_group_terminal_stored',group_id:group,route_hash:frame.route_hash,notice_hash:codeHash(frame.notice)};
      else if (frame.type === 'add_auto_group_inspect') response = { type: 'add_auto_group_state', group_id: group, route_hash: frame.route_hash, state: 'registered', r6_record_hash: null, r7_record_hash: null };
      else if (frame.type === 'add_auto_read_result') { stored++; response = { type: 'add_auto_read_result_stored', group_id: group, request_id: frame.request_id }; }
      else throw Error('unexpected_rpc');
      c.receive({ type: 'add_auto_rpc_result', request_id: outer.request_id, response });
    }, code => f.logs.push(code));
    await c.initialize(true, () => {});
    if (quota) {
      const verify = f.pairing.code.verifyAutoRead.bind(f.pairing.code); let refuse = true;
      f.pairing.code.verifyAutoRead = () => { if (refuse) { refuse = false; throw Error('quota_exceeded'); } verify(); };
      await expect(c.synchronize(f.auto)).rejects.toBeInstanceOf(ExtensionQuotaRefusal);
      expect(f.store.entries(f.binding, 'auto_reads')).toHaveLength(0);
      expect(f.logs).toContain('add_auto.read.failed');
    }
    for (let turn = 0; turn < 6; turn++) await c.synchronize(f.auto);
    expect(observations).toBe(1 + Number(quota)); expect(polls).toEqual(['status']);
    expect(f.store.entries(f.binding, 'auto_reads')).toHaveLength(1);
    c.receive({ type: 'add_auto_work_available', request_id: subscription });
    await c.synchronize(f.auto); await c.synchronize(f.auto);
    expect(observations).toBe(2 + Number(quota)); expect(polls).toEqual(['status', 'status']);
    f.auto.cancel(f.a.device.id, await r7.signMessage('cancel', { ...r7.MODE, group_id: group, binding: f.binding,
      pair_id: null, transcript_hash: null, requester: f.a.device.id, request_id: id(), reason: 'user_cancelled' }, f.a.signing));
    await c.terminalReads(f.auto); await c.terminalReads(f.auto);
    expect(stored).toBe(1); expect(f.logs).toContain('add_auto.read.ok');
  } finally { c!.close(); f.db.close(); }
});
