// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { accepted, commitFixture, packet, published, redeem, setup } from '../support/add-auto-fixture';
import { E2EAppTransport } from '../../src/e2e/transport';
import { MailboxTrustedAddAutoChannel } from '../../src/e2e/trusted-add-auto-channel';
import { MembershipManager } from '../../src/e2e/membership';
import { HostedE2ERuntime } from '../../src/e2e/hosted-runtime';
import { C, cat, hex, publicKey, random, sign } from '../../src/e2e/crypto';
import { bootstrapEnvelope, domain, openBootstrap, signList } from '../../src/e2e/wire';
import { codeHash } from '../../src/e2e/trusted-add-code-wire';
import { ticketFence } from '../../src/e2e/trusted-add-auto-loser';
import * as r7 from '../../src/e2e/trusted-add-auto-wire';
const id = () => hex(random(16));

test('grouped-only metadata avoids repeated legacy snapshots and an ungrouped session restores them', async () => {
  const f = setup(); let actor: E2EAppTransport | undefined, handlers: any;
  try {
    f.auto.configure(true, true); f.accept();
    const creation = await f.creation(), group = creation.group_id;
    const bundle = f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1');
    published(f, group); redeem(f.auto, group, 6, await packet(f, bundle, 6));
    const pairId = f.auto.load(group).route.r6.pair_id;
    const channel = {
      revision: 6 as const, async register() {}, async retire() {}, async offer() {}, async pair() {}, async synchronize() {},
      listen(value: any) { handlers = value; return () => {}; },
    };
    actor = new E2EAppTransport(f.store, f.binding, f.self, {
      async send() {}, async receive() { throw Error('unexpected_reader'); }, async close() {},
    }, code => f.logs.push(code), {
      pairing: f.pairing, membership: new MembershipManager(f.store, f.binding, f.self, f.pairing),
      trustedAddCode: channel, pairOffers: { url: 'wss://mail.test/e2e/v1', deliver() {} },
    });
    await actor.initializeTrustedAddCode(); f.logs.length = 0;
    for (let i = 0; i < 10; i++) expect(handlers.snapshot()).toEqual({ statuses: [], plans: [] });
    expect(f.logs.filter(code => code === 'trusted_add_code_relay_snapshot_started')).toHaveLength(0);
    expect(f.logs.filter(code => code === 'trusted_add_code_relay_snapshot_empty')).toHaveLength(1);
    const pair = f.store.get<any>(f.binding, 'code_pair', pairId), legacy = { ...pair, pair_id: id() };
    expect(pair.reserved).toEqual(f.b.device);
    delete legacy.group_id;
    f.store.put(f.binding, 'code_pair', legacy.pair_id, legacy);
    expect(handlers.snapshot().statuses.filter((row: any) => !f.auto.has(row.pair_id)).map((row: any) => row.pair_id)).toEqual([legacy.pair_id]);
    expect(f.logs).toContain('trusted_add_code_relay_snapshot_started');
    f.time.wall += 120000; f.time.mono += 120000;
    handlers.snapshot();
    expect(f.store.get<any>(f.binding, 'code_pair', pairId).state).toBe('expired');
    expect(f.logs).toContain('trusted_add_code_sweep_ok');
    const sweep = f.pairing.code.sweep;
    try {
      f.pairing.code.sweep = () => { throw Error('invalid_shape'); };
      expect(() => handlers.snapshot()).toThrow('invalid_shape');
      expect(f.logs).toContain('trusted_add_code_error_type_native');
      expect(f.logs).toContain('trusted_add_code_relay_snapshot_failed');
      expect(f.logs).toContain('trusted_add_code_error_invalid');
    } finally { f.pairing.code.sweep = sweep; }
  } finally { await actor?.close(); f.db.close(); }
});

test('a Pair queued during negative work runs after that scan and before ordinary publication', async () => {
  const f = setup(), order: string[] = [];
  let release!: () => void, entered!: () => void, actor: E2EAppTransport | undefined, runtime: any, work: Promise<void> | undefined;
  const held = new Promise<void>(resolve => release = resolve), scanned = new Promise<void>(resolve => entered = resolve);
  try {
    f.auto.configure(true, true); f.accept();
    const creation = await f.creation(), group = creation.group_id;
    const bundle = f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1');
    published(f, group); redeem(f.auto, group, 7, await packet(f, bundle));
    const pair = f.auto.load(group).context!.pair_id, request = id();
    const channel = {
      ready: true, readingHistory: false, async metadata() {}, async foregroundTickets() {}, async notices() {},
      async terminalReads() { entered(); await held; order.push('negative_applied'); },
    };
    actor = new E2EAppTransport(f.store, f.binding, f.self, {
      async send(frame) { order.push(frame.type === 'pair' ? 'pair' : 'ordinary'); },
      async receive() { throw Error('unexpected_reader'); }, async close() { release(); },
    }, code => f.logs.push(code), {
      pairing: f.pairing, trustedAddAuto: channel as any,
      drainBootstrap: async () => runtime.drainForegroundPairs(),
    } as any);
    runtime = Object.assign(Object.create(HostedE2ERuntime.prototype), {
      binding: f.binding, store: f.store, pairing: f.pairing, transport: actor,
      core: { log: (code: string) => f.logs.push(code) }, schedule() {},
    });
    actor.transient(f.binding, { type: 'fixture' });
    work = actor.flushForeground(); await scanned;
    runtime.queuePair({ type: 'pair', pair_id: pair, envelope: bootstrapEnvelope(f.binding, {
      kind: r7.MODE.extension, revision: 7, operation: 'chain_request', body: {
        ...r7.MODE, group_id: group, binding: f.binding, pair_id: pair,
        offer_hash: codeHash(bundle.offer), invitation_hash: codeHash(bundle.offer.body.invitation),
        request_id: request, device: f.b.device, after_epoch: 0,
      },
    }, f.b, f.self.device, request) });
    await Promise.resolve(); expect(order).toEqual([]);
    release(); await work;
    expect(order).toEqual(['negative_applied', 'pair', 'ordinary']);
    expect(f.logs).toContain('trusted_add_bootstrap_boundary_drain');
    expect(f.store.entries(f.binding, 'hosted_pair_inbox')).toHaveLength(0);
  } finally { release(); await work; await runtime?.drainPairs(); await actor?.close(); f.db.close(); }
});

test('an authenticated live ticket finishes admission before unrelated ordinary replies', async () => {
  const f = setup(), order: string[] = [];
  let channel!: MailboxTrustedAddAutoChannel, actor: E2EAppTransport | undefined;
  try {
    f.auto.configure(true, true); f.accept();
    const creation = await f.creation(), group = creation.group_id;
    const bundle = f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1');
    published(f, group);
    f.store.put(f.binding, 'auto_registration', group, { route_hash: f.auto.load(group).route_hash });
    const p = await packet(f, bundle);
    const entry = { admission: 1, revision: 7, packet_hash: codeHash(p), packet: p };
    channel = new MailboxTrustedAddAutoChannel(async outer => {
      if (outer.type === 'add_auto_subscribe') { channel.receive(r7.RELAY_READY); return; }
      if (outer.type === 'add_auto_work_subscribe') {
        channel.receive({ type: 'add_auto_work_ready', request_id: outer.request_id }); return;
      }
      const frame = outer.frame; let response: any;
      order.push(frame.type);
      switch (frame.type) {
        case 'add_auto_terminal_probe': response = { type: 'add_auto_terminal_ready', revision: 7, disposition: 'no_admissions' }; break;
        case 'add_auto_packet_probe': response = { type: 'add_auto_packet_ready', revision: 7 }; break;
        case 'add_auto_packet_poll': response = { type: 'add_auto_packet_jobs', group_id: group, after: 0, next: 1, more: false, jobs: [{ ...entry, header: p.header, withdrawal: null }] }; break;
        case 'add_auto_ticket_fence': response = ticketFence(f.auto.load(group).route, [entry]); break;
        case 'add_auto_ticket_poll': response = { type: 'add_auto_ticket_packets', group_id: group, after: 0, next: 1, more: false, packets: [entry] }; break;
        case 'add_auto_context_register': response = { type: 'add_auto_context_registered', group_id: group, context_hash: codeHash(frame.context) }; break;
        case 'add_auto_ticket_result': response = { type: 'add_auto_ticket_result_stored', group_id: group, packet_hash: frame.packet_hash, request_id: p.header.request_id }; break;
        case 'add_auto_notice': response = { type: 'add_auto_notice_stored', group_id: group, id: frame.envelope.header.id }; break;
        default: throw Error('unexpected_rpc');
      }
      channel.receive({ type: 'add_auto_rpc_result', request_id: outer.request_id, response });
    }, code => f.logs.push(code));
    await channel.initialize(true, () => {});
    actor = new E2EAppTransport(f.store, f.binding, f.self, {
      async send(frame) { expect(frame.type).toBe('publish'); order.push('ordinary'); },
      async receive() { throw Error('unexpected_reader'); }, async close() {},
    }, code => f.logs.push(code), { pairing: f.pairing, trustedAddAuto: channel, trustedAddAutoEnabled: true });
    actor.transient(f.binding, { type: 'fixture' });
    await actor.flushForeground();
    expect(f.auto.load(group).context?.selected_revision).toBe(7);
    expect(order.indexOf('add_auto_ticket_result')).toBeGreaterThan(order.indexOf('add_auto_context_register'));
    expect(order.indexOf('ordinary')).toBeGreaterThan(order.indexOf('add_auto_ticket_result'));
    expect(f.logs).toContain('add_auto_ticket_foreground_selection');
  } finally { channel?.close(); await actor?.close(); f.db.close(); }
});

test('live cleanup checks coalesce their idle diagnostic and still report actual expiration', async () => {
  const f = setup();
  try {
    f.auto.configure(true, true); f.accept();
    const creation = await f.creation(), group = creation.group_id;
    f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1'); published(f, group);
    f.logs.length = 0;
    for (let i = 0; i < 10; i++) f.auto.sweep();
    expect(f.logs.filter(code => code === 'add_auto.cleanup.started')).toHaveLength(0);
    expect(f.logs.filter(code => code === 'add_auto_cleanup_idle')).toHaveLength(1);
    f.time.wall += 120000; f.time.mono += 120000;
    f.auto.sweep();
    expect(f.auto.load(group).state).toBe('expired');
    expect(f.logs).toContain('add_auto.cleanup.started');
    expect(f.logs).toContain('add_auto.cleanup.ok');
  } finally { f.db.close(); }
});

test('a complete empty negative scan does not repeat the same ticket read before another wake', async () => {
  const f = setup(); let channel!: MailboxTrustedAddAutoChannel, ticketPolls = 0;
  try {
    f.auto.configure(true, true); f.accept();
    const creation = await f.creation(), group = creation.group_id;
    f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1'); published(f, group);
    channel = new MailboxTrustedAddAutoChannel(async outer => {
      if (outer.type === 'add_auto_subscribe') { channel.receive(r7.RELAY_READY); return; }
      if (outer.type === 'add_auto_work_subscribe') {
        channel.receive({ type: 'add_auto_work_ready', request_id: outer.request_id }); return;
      }
      const frame = outer.frame; let response: any;
      switch (frame.type) {
        case 'add_auto_terminal_probe': response = { type: 'add_auto_terminal_ready', revision: 7, disposition: 'no_admissions' }; break;
        case 'add_auto_packet_probe': response = { type: 'add_auto_packet_ready', revision: 7 }; break;
        case 'add_auto_group_register': response = { type: 'add_auto_group_registered', group_id: group, route_hash: f.auto.load(group).route_hash }; break;
        case 'add_auto_notice': response = { type: 'add_auto_notice_stored', group_id: group, id: frame.envelope.header.id }; break;
        case 'add_auto_packet_poll': response = { type: 'add_auto_packet_jobs', group_id: group, after: frame.after, next: frame.after, more: false, jobs: [] }; break;
        case 'add_auto_ticket_poll': ticketPolls++; response = { type: 'add_auto_ticket_packets', group_id: group, after: frame.after, next: frame.after, more: false, packets: [] }; break;
        case 'add_auto_read_poll': response = { type: 'add_auto_read_requests', channel: frame.channel, requests: [] }; break;
        default: throw Error('unexpected_rpc');
      }
      channel.receive({ type: 'add_auto_rpc_result', request_id: outer.request_id, response });
    }, code => f.logs.push(code));
    await channel.initialize(true, () => {});
    await channel.synchronize(f.auto);
    expect(ticketPolls).toBe(0);
    expect(f.auto.load(group).context).toBeNull();
  } finally { channel?.close(); f.db.close(); }
});

for (const revision of [6, 7]) test(`negative scan supplies the first authenticated revision ${revision} candidate without a duplicate poll`, async () => {
  const f = setup(); let channel!: MailboxTrustedAddAutoChannel;
  try {
    f.auto.configure(true, true); f.accept();
    const creation = await f.creation(), group = creation.group_id;
    const bundle = f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1');
    published(f, group);
    f.store.put(f.binding, 'auto_registration', group, { route_hash: f.auto.load(group).route_hash });
    const junk = await packet(f, bundle), valid = await packet(f, bundle, revision);
    junk.ciphertext = '00'.repeat(junk.ciphertext.length / 2);
    const jobs = [junk, valid].map((packet, index) => ({
      admission: index + 1, revision: index === 0 ? 7 : revision,
      packet_hash: codeHash(packet), header: packet.header, packet, withdrawal: null,
    }));
    channel = new MailboxTrustedAddAutoChannel(async outer => {
      if (outer.type === 'add_auto_subscribe') { channel.receive(r7.RELAY_READY); return; }
      if (outer.type === 'add_auto_work_subscribe') {
        channel.receive({ type: 'add_auto_work_ready', request_id: outer.request_id }); return;
      }
      const frame = outer.frame;
      const response = frame.type === 'add_auto_terminal_probe'
        ? { type: 'add_auto_terminal_ready', revision: 7, disposition: 'no_admissions' }
        : frame.type === 'add_auto_packet_probe'
          ? { type: 'add_auto_packet_ready', revision: 7 }
          : { type: 'add_auto_packet_jobs', group_id: group, after: 0, next: 2, more: false, jobs };
      if (!['add_auto_terminal_probe', 'add_auto_packet_probe', 'add_auto_packet_poll'].includes(frame.type)) throw Error('duplicate_ticket_poll');
      channel.receive({ type: 'add_auto_rpc_result', request_id: outer.request_id, response });
    }, code => f.logs.push(code));
    await channel.initialize(true, () => {});
    await channel.packetWork(f.auto);
    expect(f.store.get(f.binding, 'auto_ticket_candidate', group)).toEqual({ packet_hash: codeHash(valid), revision });
    expect(f.auto.load(group).refusals).toContain(codeHash(junk));
    expect(f.auto.load(group).context).toBeNull();
    expect(f.logs).toContain('add_auto_ticket_scan_reused');
    expect(f.logs).toContain('add_auto.ticket.blocked');
  } finally { channel?.close(); f.db.close(); }
});

for (const phase of ['published', 'accepted']) test(`pre-plan groups skip the impossible survivor queue and a new plan wake restores its drain: ${phase}`, async () => {
  const f = setup(), polls: string[] = []; let packetPolls = 0;
  let channel!: MailboxTrustedAddAutoChannel, subscription = '';
  try {
    let s: Awaited<ReturnType<typeof accepted>>;
    if (phase === 'accepted') {
      s = await accepted(f); f.pairing.receive(s.pair, s.acceptWire);
    } else {
      f.auto.configure(true, true); f.accept();
      const creation = await f.creation(), group = creation.group_id;
      f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1'); published(f, group);
      // Only the group is used before the selected-path assertions below.
      s = { group } as typeof s;
    }
    channel = new MailboxTrustedAddAutoChannel(async outer => {
      if (outer.type === 'add_auto_subscribe') { channel.receive(r7.RELAY_READY); return; }
      if (outer.type === 'add_auto_work_subscribe') {
        subscription = outer.request_id; channel.receive({ type: 'add_auto_work_ready', request_id: subscription }); return;
      }
      const frame = outer.frame; let response: any;
      if (frame.type === 'add_auto_terminal_probe') response = { type: 'add_auto_terminal_ready', revision: 7, disposition: 'no_admissions' };
      else if (frame.type === 'add_auto_packet_probe') response = { type: 'add_auto_packet_ready', revision: 7 };
      else if (frame.type === 'add_auto_packet_poll') { packetPolls++; response = { type: 'add_auto_packet_jobs', group_id: frame.group_id, after: frame.after, next: frame.after, more: false, jobs: [] }; }
      else if (frame.type === 'add_auto_group_register') response = { type: 'add_auto_group_registered', group_id: s.group, route_hash: codeHash(frame.route) };
      else if (frame.type === 'add_auto_context_register') response = { type: 'add_auto_context_registered', group_id: s.group, context_hash: codeHash(frame.context) };
      else if (frame.type === 'add_auto_plan_register') response = { type: 'add_auto_plan_registered', group_id: s.group, plan_id: frame.route.plan_id, route_hash: codeHash(frame.route) };
      else if (frame.type === 'add_auto_ticket_result') response = { type: 'add_auto_ticket_result_stored', group_id: s.group, packet_hash: frame.packet_hash, request_id: frame.packet.header.request_id };
      else if (frame.type === 'add_auto_notice') response = { type: 'add_auto_notice_stored', group_id: s.group, id: frame.envelope.header.id };
      else if (frame.type === 'add_auto_read_poll') {
        polls.push(frame.channel); response = { type: 'add_auto_read_requests', channel: frame.channel, requests: [] };
      } else throw Error('unexpected_fixture_rpc');
      channel.receive({ type: 'add_auto_rpc_result', request_id: outer.request_id, response });
    }, code => f.logs.push(code));
    await channel.initialize(true, () => {});
    await channel.synchronize(f.auto);
    expect(polls).toEqual(['status']);
    expect(f.logs).toContain('add_auto_survivor_queue_ineligible');
    await channel.synchronize(f.auto); expect(polls).toEqual(['status']);
    if (phase === 'published') return;
    f.auto.approve(f.a.device.id, await r7.signMessage('auto-approve', { ...s.acceptance.body, acceptance_hash: codeHash(s.acceptance) }, f.owner));
    new MembershipManager(f.store, f.binding, f.self, f.pairing).prepare(f.a.device.id, { clientActionId: id(), expectedEpoch: 1, remove: [], pair_id: s.pair });
    const inspected = packetPolls;
    await channel.packetWork(f.auto);
    expect(packetPolls).toBe(inspected);
    expect(f.logs).toContain('add_auto_packet_scan_reused');
    channel.receive({ type: 'add_auto_work_available', request_id: subscription });
    await channel.synchronize(f.auto);
    expect(packetPolls).toBe(inspected + 1);
    expect(polls.slice(1).sort()).toEqual(['status', 'survivor_evidence']);
  } finally { channel?.close(); f.db.close(); }
});

test('live Pair metadata and authorization flush before unrelated ordinary catch-up', async () => {
  const f = setup(), order: string[] = [];
  try {
    const runtime: any = Object.assign(Object.create(HostedE2ERuntime.prototype), {
      pendingMailboxSenders: new Set<string>(),
      binding: f.binding, store: f.store, pairing: f.pairing,
      session: { expire() {}, state: () => ({ state: 'paired' }) },
      config: { engine: { kind: 'openclaw' } }, port: {}, activeEpoch: 1, renewAt: Infinity,
      core: { log: (code: string) => f.logs.push(code) }, async enroll() { return true; },
      async drainPairs() { return true; },
      // An open mailbox: the relay has not ended its socket.
      transport: { mailbox: {}, async flush() { order.push('flush'); }, async drain() { order.push('drain'); } },
      mailboxPump: { async run() { order.push('ordinary'); } },
    });
    await runtime.pump();
    expect(order).toEqual(['flush', 'ordinary', 'drain', 'flush']);
    expect(f.logs).toContain('trusted_add_bootstrap_foreground_flush');
  } finally { f.db.close(); }
});

for (const pending of [false, true]) test(`ordinary replies publish between queued fetches only when pending=${pending}`, async () => {
  const f = setup(), order: string[] = [];
  try {
    const runtime: any = Object.assign(Object.create(HostedE2ERuntime.prototype), {
      pendingMailboxSenders: new Set<string>(),
      binding: f.binding, store: f.store, pairing: f.pairing,
      session: { expire() {}, state: () => ({ state: 'paired' }) },
      config: { engine: { kind: 'openclaw' } }, port: {}, activeEpoch: 1, renewAt: Infinity,
      core: { log: (code: string) => f.logs.push(code) }, async enroll() { return true; },
      async drainPairs() { return false; },
      transport: {
        mailbox: {},
        get foregroundRepliesPending() { return pending; },
        async poll(sender: string) { order.push('fetch_' + sender); return false; },
        async drain() { order.push('drain'); },
        async flushForeground() { order.push('publish'); },
        async flush() { order.push('extensions'); },
      },
      mailboxPump: { async run(_senders: string[], poll: (sender: string) => Promise<boolean>) {
        await poll('first'); await poll('second');
      } },
    });
    await runtime.pump();
    expect(order).toEqual(pending
      ? ['fetch_first', 'drain', 'publish', 'fetch_second', 'drain', 'publish', 'drain', 'extensions']
      : ['fetch_first', 'drain', 'fetch_second', 'drain', 'drain', 'extensions']);
    expect(f.logs.includes('trusted_add_foreground_reply_flush')).toBe(pending);
  } finally { f.db.close(); }
});

test('Pair progress during an ordinary fetch publishes before the follow-up fetch', async () => {
  const f = setup(), order: string[] = [];
  try {
    const runtime: any = Object.assign(Object.create(HostedE2ERuntime.prototype), {
      pendingMailboxSenders: new Set<string>(),
      binding: f.binding, store: f.store, pairing: f.pairing,
      session: { expire() {}, state: () => ({ state: 'paired' }) },
      config: { engine: { kind: 'openclaw' } }, port: {}, activeEpoch: 1, renewAt: Infinity,
      core: { log: (code: string) => f.logs.push(code) }, async enroll() { return true; },
      async drainPairs() { return false; },
      async joinPairDrain() { order.push('join_pair'); },
      transport: {
        mailbox: {},
        foregroundRepliesPending: false,
        async poll(sender: string) {
          order.push('fetch_' + sender);
          if (sender === 'first') runtime.pairForegroundPending = true;
          return false;
        },
        async drain() { order.push('drain'); },
        async flushForeground() { order.push('publish'); },
        async flush() { order.push('extensions'); },
      },
      mailboxPump: { async run(_senders: string[], poll: (sender: string) => Promise<boolean>) {
        await poll('first'); await poll('second');
      } },
    });
    await runtime.pump();
    expect(order).toEqual(['fetch_first', 'drain', 'join_pair', 'publish', 'fetch_second', 'drain', 'drain', 'extensions']);
    expect(runtime.pairForegroundPending).toBe(false);
    expect(f.logs).toContain('trusted_add_bootstrap_foreground_flush');
  } finally { f.db.close(); }
});

for (const waiting of ['fetch', 'receipt']) test(`r7 Pair response progresses during a held ordinary ${waiting} with one ordinary reader`, async () => {
  const f = setup(), sends: any[] = [];
  let release!: () => void, entered!: () => void, work: Promise<unknown> | undefined;
  const held = new Promise<void>(resolve => release = resolve);
  const fetched = new Promise<void>(resolve => entered = resolve);
  let actor: E2EAppTransport | undefined, runtime: any, readers = 0, peak = 0;
  try {
    f.auto.configure(true, true); f.accept();
    const creation = await f.creation(), group = creation.group_id;
    const bundle = f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1');
    published(f, group); redeem(f.auto, group, 7, await packet(f, bundle));
    const s = { group, bundle, pair: f.auto.load(group).context!.pair_id }, request = id();
    actor = new E2EAppTransport(f.store, f.binding, f.self, {
      publishReceipts: waiting === 'receipt',
      async send(frame) { sends.push(frame); },
      async receive() {
        peak = Math.max(peak, ++readers); entered();
        try {
          await held;
          if (waiting === 'fetch') return { type: 'batch', envelopes: [], more: false };
          const envelope = sends.filter(frame => frame.type === 'publish').at(-1).envelope;
          return { type: 'stored', id: envelope.header.id, hash: f.store.fingerprint(envelope), expires: f.time.wall + 60000 };
        }
        finally { readers--; }
      }, async close() { release(); },
    }, code => f.logs.push(code), { pairing: f.pairing });
    runtime = Object.assign(Object.create(HostedE2ERuntime.prototype), {
      binding: f.binding, store: f.store, pairing: f.pairing, transport: actor,
      core: { log: (code: string) => f.logs.push(code) }, schedule() {},
    });
    const frame = { type: 'pair', pair_id: s.pair, envelope: bootstrapEnvelope(f.binding, {
      kind: r7.MODE.extension, revision: 7, operation: 'chain_request', body: {
        ...r7.MODE, group_id: s.group, binding: f.binding, pair_id: s.pair,
        offer_hash: codeHash(s.bundle.offer), invitation_hash: codeHash(s.bundle.offer.body.invitation),
        request_id: request, device: f.b.device, after_epoch: 0,
      },
    }, f.b, f.self.device, request) };
    if (waiting === 'receipt') actor.transient(f.binding, { type: 'fixture' });
    work = waiting === 'fetch' ? actor.poll(f.a.device.id) : actor.flushForeground(); await fetched;
    runtime.queuePair(frame);
    for (let turn = 0; turn < 200; turn++) await Promise.resolve();
    const replies = sends.filter(frame => frame.type === 'pair');
    expect(replies).toHaveLength(1);
    expect(openBootstrap(replies[0].envelope, f.binding, f.b, f.self.device).operation).toBe('chain_result');
    expect(f.logs).toContain(`trusted_add_bootstrap_${waiting}_overlap`);
    expect(peak).toBe(1);
    release(); await work; await runtime.drainPairs();
    expect((actor as any).waitingForFetch).toBe(false);
    expect(!!(actor as any).waitingForReceipt).toBe(false);
  } finally { release(); await work; await runtime?.drainPairs(); await actor?.close(); f.db.close(); }
});

for (const waiting of ['history', 'receipt']) test(`overlapped Pair send failure is diagnosed, joined and replays the exact saved response: ${waiting}`, async () => {
  const f = setup();
  try {
    f.auto.configure(true, true); f.accept();
    const creation = await f.creation(), group = creation.group_id;
    const bundle = f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1');
    published(f, group); redeem(f.auto, group, 7, await packet(f, bundle));
    const s = { group, bundle, pair: f.auto.load(group).context!.pair_id }, request = id(), sends: any[] = [];
    const frame = { type: 'pair', pair_id: s.pair, envelope: bootstrapEnvelope(f.binding, {
      kind: r7.MODE.extension, revision: 7, operation: 'chain_request', body: {
        ...r7.MODE, group_id: s.group, binding: f.binding, pair_id: s.pair,
        offer_hash: codeHash(s.bundle.offer), invitation_hash: codeHash(s.bundle.offer.body.invitation),
        request_id: request, device: f.b.device, after_epoch: 0,
      },
    }, f.b, f.self.device, request) };
    let fail = true;
    const runtime: any = Object.assign(Object.create(HostedE2ERuntime.prototype), {
      pendingMailboxSenders: new Set<string>(),
      binding: f.binding, store: f.store, pairing: f.pairing,
      core: { log: (code: string) => f.logs.push(code) }, schedule() {},
      transport: { waitingForReceipt: waiting === 'receipt', services: { trustedAddAuto: { readingHistory: waiting === 'history' } }, mailbox: {
        async send(response: any) { sends.push(response); if (fail) throw Error('mailbox_closed'); },
      } },
    });
    runtime.queuePair(frame);
    for (let i = 0; i < 100; i++) await Promise.resolve();
    expect(f.logs).toContain('trusted_add_bootstrap_delivery_unknown');
    expect(f.logs).toContain('boot_pairing_error_type_native');
    expect(f.logs).toContain('boot_error_native_error');
    expect(f.store.entries(f.binding, 'hosted_pair_inbox')).toHaveLength(1);
    await expect(runtime.drainPairs()).rejects.toThrow('mailbox_closed');
    fail = false; await runtime.drainPairs();
    expect(sends).toHaveLength(2); expect(sends[1]).toEqual(sends[0]);
    expect(f.store.entries(f.binding, 'hosted_pair_inbox')).toHaveLength(0);
  } finally { f.db.close(); }
});

test('authenticated Pair work progresses during an unrelated historical RPC without another reader', async () => {
  const f = setup();
  let channel!: MailboxTrustedAddAutoChannel, release!: () => void, work: Promise<void> | undefined;
  const held = new Promise<void>(resolve => release = resolve);
  let started!: () => void;
  const history = new Promise<void>(resolve => started = resolve);
  let runtime: any;
  try {
    const s = await accepted(f);
    channel = new MailboxTrustedAddAutoChannel(async outer => {
      if (outer.type === 'add_auto_subscribe') { channel.receive(r7.RELAY_READY); return; }
      if (outer.type === 'add_auto_work_subscribe') {
        channel.receive({ type: 'add_auto_work_ready', request_id: outer.request_id }); return;
      }
      const frame = outer.frame;
      let response: any;
      if (frame.type === 'add_auto_terminal_probe') response = { type: 'add_auto_terminal_ready', revision: 7, disposition: 'no_admissions' };
      else if (frame.type === 'add_auto_packet_probe') response = { type: 'add_auto_packet_ready', revision: 7 };
      else if (frame.type === 'add_auto_packet_poll') response = { type: 'add_auto_packet_jobs', group_id: frame.group_id, after: frame.after, next: frame.after, more: false, jobs: [] };
      else if (frame.type === 'add_auto_group_register') response = { type: 'add_auto_group_registered', group_id: s.group, route_hash: codeHash(frame.route) };
      else if (frame.type === 'add_auto_context_register') response = { type: 'add_auto_context_registered', group_id: s.group, context_hash: codeHash(frame.context) };
      else if (frame.type === 'add_auto_ticket_result') response = { type: 'add_auto_ticket_result_stored', group_id: s.group, packet_hash: frame.packet_hash, request_id: frame.packet.header.request_id };
      else if (frame.type === 'add_auto_notice') response = { type: 'add_auto_notice_stored', group_id: s.group, id: frame.envelope.header.id };
      else if (frame.type === 'add_auto_read_poll') {
        started(); await held;
        response = { type: 'add_auto_read_requests', channel: frame.channel, requests: [] };
      } else throw Error(`unexpected_rpc_${frame.type}`);
      channel.receive({ type: 'add_auto_rpc_result', request_id: outer.request_id, response });
    }, code => f.logs.push(code));
    await channel.initialize(true, () => {});
    runtime = Object.assign(Object.create(HostedE2ERuntime.prototype), {
      binding: f.binding, store: f.store, pairing: f.pairing,
      core: { log: (code: string) => f.logs.push(code) }, schedule() {},
      transport: { services: { trustedAddAuto: channel }, mailbox: { async send() { throw Error('unexpected_response'); } } },
    });
    work = channel.synchronize(f.auto);
    await history;
    runtime.queuePair({ type: 'pair', pair_id: s.pair, envelope: s.acceptWire });
    for (let i = 0; i < 100; i++) await Promise.resolve();
    expect(f.auto.load(s.group).state).toBe('auto_accepted');
    expect(f.store.entries(f.binding, 'hosted_pair_inbox')).toHaveLength(0);
    expect(f.logs).toContain('trusted_add_bootstrap_history_overlap');
    release(); await work; expect(await runtime.drainPairs()).toBe(true);
  } finally { release(); await work; if (runtime) await runtime.drainPairs(); channel?.close(); f.db.close(); }
});

test('accepted proposal echo overlaps slot admission without admitting evidence early', async () => {
  const f = setup();
  let channel!: MailboxTrustedAddAutoChannel, transport: E2EAppTransport | undefined;
  let release!: () => void, work: Promise<void> | undefined, hold = false, publishedEcho = false;
  const held = new Promise<void>(resolve => release = resolve);
  try {
    const s = await accepted(f); f.pairing.receive(s.pair, s.acceptWire);
    f.auto.approve(f.a.device.id, await r7.signMessage('auto-approve', {
      ...s.acceptance.body, acceptance_hash: codeHash(s.acceptance),
    }, f.owner));
    const manager = new MembershipManager(f.store, f.binding, f.self, f.pairing);
    const plan = manager.prepare(f.a.device.id, { clientActionId: id(), expectedEpoch: 1, remove: [], pair_id: s.pair });
    channel = new MailboxTrustedAddAutoChannel(async outer => {
      if (outer.type === 'add_auto_subscribe') { channel.receive(r7.RELAY_READY); return; }
      if (outer.type === 'add_auto_work_subscribe') {
        channel.receive({ type: 'add_auto_work_ready', request_id: outer.request_id }); return;
      }
      const frame = outer.frame;
      let response: any;
      if (frame.type === 'add_auto_terminal_probe') response = { type: 'add_auto_terminal_ready', revision: 7, disposition: 'no_admissions' };
      else if (frame.type === 'add_auto_packet_probe') response = { type: 'add_auto_packet_ready', revision: 7 };
      else if (frame.type === 'add_auto_packet_poll') response = { type: 'add_auto_packet_jobs', group_id: frame.group_id, after: frame.after, next: frame.after, more: false, jobs: [] };
      else if (frame.type === 'add_auto_group_register') response = { type: 'add_auto_group_registered', group_id: s.group, route_hash: codeHash(frame.route) };
      else if (frame.type === 'add_auto_context_register') response = { type: 'add_auto_context_registered', group_id: s.group, context_hash: codeHash(frame.context) };
      else if (frame.type === 'add_auto_plan_register') {
        if (hold) await held;
        response = { type: 'add_auto_plan_registered', group_id: s.group, plan_id: plan.plan_id, route_hash: codeHash(frame.route) };
      } else if (frame.type === 'add_auto_notice') response = { type: 'add_auto_notice_stored', group_id: s.group, id: frame.envelope.header.id };
      else if (frame.type === 'add_auto_ticket_result') response = { type: 'add_auto_ticket_result_stored', group_id: s.group, packet_hash: frame.packet_hash, request_id: frame.packet.header.request_id };
      else if (frame.type === 'add_auto_read_poll') response = { type: 'add_auto_read_requests', channel: frame.channel, requests: [] };
      else throw Error(`unexpected_rpc_${frame.type}`);
      channel.receive({ type: 'add_auto_rpc_result', request_id: outer.request_id, response });
    }, code => f.logs.push(code));
    await channel.initialize(true, () => {});
    await channel.metadata(f.auto);
    manager.stageConnector(plan.plan_id);
    const body = { plan_id: plan.plan_id, binding: f.binding, next_epoch: 2, previous: codeHash(f.list),
      endpoint_id: f.a.device.id, key_id: id(), enc_key: hex(publicKey('X25519', random(32))) };
    manager.propose(f.a.device.id, plan.plan_id, { body, signature: hex(sign(f.a.signing, cat(domain('key-proposal'), C(body)))) });
    const before = f.store.get<any>(f.binding, 'auto_snapshot_ack', `${s.group}_plan`);
    hold = true;
    transport = new E2EAppTransport(f.store, f.binding, f.self, {
      async send(frame) { expect(frame.type).toBe('publish'); publishedEcho = true; },
      async receive() { throw Error('unexpected_read'); }, async close() {},
    }, code => f.logs.push(code), { pairing: f.pairing, membership: manager, trustedAddAuto: channel, trustedAddAutoEnabled: true });
    (transport as any).queue('membership_plan', id(), (transport as any).publicPlan(manager.plan(plan.plan_id)));
    work = transport.flush();
    for (let i = 0; i < 200; i++) await Promise.resolve();
    expect(publishedEcho).toBe(true);
    expect(f.store.get(f.binding, 'auto_snapshot_ack', `${s.group}_plan`)).toEqual(before);
    expect(f.logs).toContain('add_auto_plan_slot_overlap');
    release(); await work;
    expect(f.store.get<any>(f.binding, 'auto_snapshot_ack', `${s.group}_plan`).hash).toBe(codeHash(f.auto.load(s.group).planRoute));
  } finally { release(); await work; channel?.close(); await transport?.close(); f.db.close(); }
});

for (const fault of ['none', 'wrong_hash', 'duplicate', 'error', 'timeout']) test(`r7 foreground publications use the exact bounded receipt window: ${fault}`, async () => {
  const f = setup(), sent: any[] = [], replies: any[] = [];
  let closed = false, reader = false, page = 0, mode = fault, time = 0;
  const channel = {
    ready: true, async metadata() {}, async terminalReads() {}, async foregroundTickets() {},
    async notices() {}, async synchronize() {},
  };
  const make = () => new E2EAppTransport(f.store, f.binding, f.self, {
    publishReceipts: true,
    async send(frame) {
      expect(frame.type).toBe('publish'); sent.push(frame.envelope);
    },
    async receive() {
      expect(reader).toBe(false); reader = true;
      try {
        if (!replies.length) {
          expect(sent.length - page).toBe(Math.min(8, original.length - page));
          replies.push(...sent.slice(page).reverse().map(envelope => ({
            type: 'stored', id: envelope.header.id,
            hash: f.store.fingerprint(envelope), expires: Date.now() + 600000,
          })));
          page = sent.length;
          if (mode === 'wrong_hash') replies[0].hash = '00'.repeat(32);
          if (mode === 'duplicate') replies[1] = replies[0];
          if (mode === 'error') replies[0] = { type: 'error', code: 'storage_overflow' };
        }
        if (mode === 'timeout') return await new Promise(() => {});
        return replies.shift();
      } finally { reader = false; }
    },
    async close() { closed = true; },
  }, code => f.logs.push(code), {
    pairing: f.pairing, trustedAddAuto: channel as any, trustedAddAutoEnabled: true,
    receiptTimeoutMs: 40, clock: { id: 'r7-window', now: () => time },
  });
  let actor = make();
  expect(actor.foregroundRepliesPending).toBe(false);
  for (let n = 0; n < 9; n++) actor.transient(f.binding, { type: 'fixture' });
  expect(actor.foregroundRepliesPending).toBe(true);
  const original = f.store.outgoing(f.binding, f.self.device.id);
  try {
    if (fault === 'none') {
      await actor.flush(); expect(sent).toEqual(original);
      expect(actor.foregroundRepliesPending).toBe(false);
      expect(closed).toBe(false); expect(f.logs).toContain('mailbox_publish_window_ok');
    } else {
      const work = actor.flush();
      if (fault === 'error') await work;
      else await expect(work).rejects.toThrow(fault === 'timeout' ? 'mailbox_receipt_timeout' : 'mailbox_receipt_mismatch');
      expect(closed).toBe(true); expect(f.logs).toContain('mailbox_publish_window_unknown');
      expect(f.store.outgoing(f.binding, f.self.device.id)).toEqual(original);
      await actor.close();
      mode = 'none'; replies.length = 0; sent.length = 0; page = 0; reader = false; time += 15000;
      actor = make();
      expect(actor.foregroundRepliesPending).toBe(true);
      await actor.flush(); expect(sent).toEqual(original);
      expect(actor.foregroundRepliesPending).toBe(false);
    }
  } finally { await actor.close(); f.db.close(); }
});

for (const quota of [false, true]) test(`verified terminal notice precedes independent read-store ACK, quota=${quota}`, async () => {
  const f = setup();
  let channel!: MailboxTrustedAddAutoChannel, release!: () => void, work: Promise<void> | undefined;
  const held = new Promise<void>(resolve => release = resolve);
  let notice = false, read = false;
  let failure: Error | undefined;
  try {
    const s = await commitFixture(f);
    const request = await r7.signMessage('evidence-request', {
      ...r7.MODE, group_id: s.group, binding: f.binding, pair_id: s.pair,
      transcript_hash: s.acceptance.body.transcript_hash, device_id: f.a.device.id,
      request_id: id(), recipient: 'predecessor', plan_id: null, plan_start_hash: null,
      predecessor_epoch: 1, predecessor_hash: codeHash(f.list),
    }, f.a.signing);
    await f.auto.readResult({ endpoint: f.a.device.id, admission: 'historical', request });
    channel = new MailboxTrustedAddAutoChannel(async frame => {
      let response: any;
      if (frame.type === 'add_auto_subscribe') { channel.receive(r7.RELAY_READY); return; }
      if (frame.type === 'add_auto_work_subscribe') {
        channel.receive({ type: 'add_auto_work_ready', request_id: frame.request_id }); return;
      }
      const rpc = frame.frame;
      if (rpc.type === 'add_auto_terminal_probe') response = { type: 'add_auto_terminal_ready', revision: 7, disposition: 'no_admissions' };
      else if (rpc.type === 'add_auto_packet_probe') response = { type: 'add_auto_packet_ready', revision: 7 };
      else if (rpc.type === 'add_auto_notice') {
        const payload = openBootstrap(rpc.envelope, f.binding, f.a, f.self.device);
        expect(payload.operation).toBe('evidence');
        await r7.verifyMessage('evidence-result', payload.body, f.self.device.sign_key);
        expect(payload.body.body.request).toEqual(request.body);
        expect(payload.body.body.state).toBe('committed');
        notice = true;
        response = quota ? { type: 'error', code: 'quota_exceeded' }
          : { type: 'add_auto_notice_stored', group_id: s.group, id: rpc.envelope.header.id };
      } else if (rpc.type === 'add_auto_read_result') {
        read = true; await held;
        response = { type: 'add_auto_read_result_stored', group_id: s.group, request_id: request.body.request_id };
      } else throw Error('unexpected_rpc');
      channel.receive({ type: 'add_auto_rpc_result', request_id: frame.request_id, response });
    }, code => f.logs.push(code));
    await channel.initialize(true, () => {});
    work = channel.terminalReads(f.auto).catch(error => { failure = error; });
    for (let i = 0; i < 100 && !read; i++) await Bun.sleep(1);
    expect(read).toBe(true);
    expect(notice).toBe(true);
  } finally {
    release(); await work;
    try {
      if (read) {
        expect(f.store.entries<any>(f.binding, 'auto_reads').every(row => row.value.sent)).toBe(true);
        expect(f.store.entries<any>(f.binding, 'auto_notices').filter(row => row.value.read_cache_id)
          .every(row => !!row.value.sent === !quota)).toBe(true);
      }
    } finally { channel?.close(); f.db.close(); }
  }
  if (quota) {
    expect(failure?.message).toBe('quota_exceeded');
    expect(f.logs).toContain('add_auto.notice.degraded');
    expect(f.logs).toContain('add_auto_error_quota_exceeded');
  } else expect(failure).toBeUndefined();
});

for (const heldSide of ['app', 'notice']) for (const failedPeer of [false, true]) test(`authenticated plan notice and App publication overlap while ${heldSide} ACK is held, failedPeer=${failedPeer}`, async () => {
  const f = setup();
  let release!: () => void, flushing: Promise<void> | undefined;
  const held = new Promise<void>(resolve => release = resolve);
  let appStarted = false, noticeStarted = false;
  const channel = {
    ready: true,
    async metadata() {},
    async terminalReads() {},
    async foregroundTickets() {},
    async notices() {
      noticeStarted = true;
      if (heldSide === 'notice') await held;
      else if (failedPeer) throw Error('mailbox_closed');
    },
    async synchronize() { await this.notices(); },
  };
  const transport = new E2EAppTransport(f.store, f.binding, f.self, {
    async send(frame) {
      if (frame.type === 'publish') {
        appStarted = true;
        if (heldSide === 'app') await held;
        else if (failedPeer) throw Error('mailbox_closed');
      }
    },
    async receive() { throw Error('unexpected_read'); }, async close() {},
  }, code => f.logs.push(code), { pairing: f.pairing, trustedAddAuto: channel as any });
  try {
    // An ordinary authenticated plan/result already queued by dispatch. Both
    // deliveries have independent ACKs after the shared public admission fence.
    (transport as any).queue('protocol_result', id(), { protocolVersion: 3, capabilities: [] });
    let settled = false;
    flushing = transport.flush().then(() => { settled = true; }, error => {
      settled = true;
      expect(failedPeer).toBe(true);
      expect(error.message).toBe('mailbox_closed');
    });
    for (let i = 0; i < 100; i++) await Promise.resolve();
    expect(appStarted).toBe(true);
    expect(noticeStarted).toBe(true);
    expect(settled).toBe(false);
  } finally { release(); await flushing; await transport.close(); f.db.close(); }
});

test('terminal reads queue exact saved-key evidence notices without a polling interval', async () => {
  const f = setup();
  try {
    const s = await commitFixture(f);
    for (const peer of [f.a, f.b]) {
      const request = await r7.signMessage('evidence-request', {
        ...r7.MODE, group_id: s.group, binding: f.binding, pair_id: s.pair,
        transcript_hash: s.acceptance.body.transcript_hash, device_id: peer.device.id,
        request_id: id(), recipient: peer === f.a ? 'predecessor' : 'reserved',
        plan_id: null, plan_start_hash: null, predecessor_epoch: 1, predecessor_hash: codeHash(f.list),
      }, peer.signing);
      const job = { endpoint: peer.device.id, admission: 'historical', request };
      const response = await f.auto.readResult(job);
      const notice = f.store.entries<any>(f.binding, 'auto_notices').find(row =>
        row.value.phase === 'evidence' && row.value.envelope.header.recipients[0].id === peer.device.id);
      expect(notice).toBeDefined();
      const payload = openBootstrap(notice!.value.envelope, f.binding, peer, f.self.device);
      expect(payload.operation).toBe('evidence');
      await r7.verifyMessage('evidence-result', payload.body, f.self.device.sign_key);
      expect(payload.body.body.request).toEqual(request.body);
      expect(payload.body.body.state).toBe('committed');
      expect(await f.auto.readResult(job)).toEqual(response);
      expect(f.store.get<any>(f.binding, 'auto_notices', notice!.id).envelope).toEqual(notice!.value.envelope);
    }
  } finally { f.db.close(); }
});

test('terminal drain pushes saved read evidence before returning to epoch activation', async () => {
  const f = setup();
  let channel: MailboxTrustedAddAutoChannel | undefined;
  try {
    const s = await commitFixture(f);
    const request = await r7.signMessage('evidence-request', {
      ...r7.MODE, group_id: s.group, binding: f.binding, pair_id: s.pair,
      transcript_hash: s.acceptance.body.transcript_hash, device_id: f.b.device.id,
      request_id: id(), recipient: 'reserved', plan_id: null, plan_start_hash: null,
      predecessor_epoch: 1, predecessor_hash: codeHash(f.list),
    }, f.b.signing);
    await f.auto.readResult({ endpoint: f.b.device.id, admission: 'historical', request });
    const sent: string[] = [];
    channel = new MailboxTrustedAddAutoChannel(async frame => {
      if (frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_terminal_probe') { channel!.receive({type:'add_auto_rpc_result',request_id:frame.request_id,response:{type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'}}); return; }
      if (frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_packet_probe') { channel!.receive({type:'add_auto_rpc_result',request_id:frame.request_id,response:{type:'add_auto_packet_ready',revision:7}}); return; }
      if (frame.type === 'add_auto_subscribe') channel!.receive(r7.RELAY_READY);
      else if (frame.type === 'add_auto_work_subscribe') channel!.receive({ type: 'add_auto_work_ready', request_id: frame.request_id });
      else if (frame.type === 'add_auto_rpc') {
        const rpc = frame.frame;
        sent.push(rpc.type);
        const response = rpc.type === 'add_auto_read_result'
          ? { type: 'add_auto_read_result_stored', group_id: s.group, request_id: request.body.request_id }
          : rpc.type === 'add_auto_notice'
            ? { type: 'add_auto_notice_stored', group_id: s.group, id: rpc.envelope.header.id }
            : undefined;
        if (!response) throw Error('unexpected_rpc');
        channel!.receive({ type: 'add_auto_rpc_result', request_id: frame.request_id, response });
      } else throw Error('unexpected_rpc');
    }, code => f.logs.push(code));
    await channel.initialize(true, () => {});
    await channel.terminalReads(f.auto);
    expect(sent).toEqual(['add_auto_notice', 'add_auto_read_result']);
    const notices = f.store.entries<any>(f.binding, 'auto_notices');
    expect(notices.find(row => row.value.read_cache_id)?.value.sent).toBe(true);
    expect(notices.filter(row => !row.value.read_cache_id).every(row => !row.value.sent)).toBe(true);
  } finally { channel?.close(); f.db.close(); }
});

test('commit discovers a newly admitted owner read before retiring its predecessor socket', async () => {
  const f = setup();
  let channel!: MailboxTrustedAddAutoChannel;
  try {
    const s = await commitFixture(f);
    const request = await r7.signMessage('evidence-request', {
      ...r7.MODE, group_id: s.group, binding: f.binding, pair_id: s.pair,
      transcript_hash: s.acceptance.body.transcript_hash, device_id: f.a.device.id,
      request_id: id(), recipient: 'predecessor', plan_id: null, plan_start_hash: null,
      predecessor_epoch: 1, predecessor_hash: codeHash(f.list),
    }, f.a.signing);
    const job = { endpoint: f.a.device.id, admission: 'historical', request }, sent: string[] = [];
    channel = new MailboxTrustedAddAutoChannel(async outer => {
      if (outer.type === 'add_auto_subscribe') { channel.receive(r7.RELAY_READY); return; }
      if (outer.type === 'add_auto_work_subscribe') {
        channel.receive({ type: 'add_auto_work_ready', request_id: outer.request_id }); return;
      }
      const frame = outer.frame;
      let response: any;
      if (frame.type === 'add_auto_terminal_probe') response = { type: 'add_auto_terminal_ready', revision: 7, disposition: 'no_admissions' };
      else if (frame.type === 'add_auto_packet_probe') response = { type: 'add_auto_packet_ready', revision: 7 };
      else if (frame.type === 'add_auto_packet_poll') response = { type: 'add_auto_packet_jobs', group_id: frame.group_id, after: frame.after, next: frame.after, more: false, jobs: [] };
      else if (frame.type === 'add_auto_read_poll') {
        expect(frame.channel).toBe('status');
        response = { type: 'add_auto_read_requests', channel: 'status', requests: [job] };
      } else if (frame.type === 'add_auto_notice') response = { type: 'add_auto_notice_stored', group_id: s.group, id: frame.envelope.header.id };
      else if (frame.type === 'add_auto_read_result') response = { type: 'add_auto_read_result_stored', group_id: s.group, request_id: request.body.request_id };
      else throw Error(`unexpected_rpc_${frame.type}`);
      if (!['add_auto_terminal_probe', 'add_auto_packet_probe'].includes(frame.type)) sent.push(frame.type);
      channel.receive({ type: 'add_auto_rpc_result', request_id: outer.request_id, response });
    }, code => f.logs.push(code));
    await channel.initialize(true, () => {});
    await channel.terminalReads(f.auto, true);
    expect(sent).toEqual(['add_auto_read_poll', 'add_auto_notice', 'add_auto_read_result']);
    expect(f.logs).toContain('add_auto_terminal_status_drain');
    const cache = f.store.entries<any>(f.binding, 'auto_reads');
    expect(cache).toHaveLength(1);
    expect(cache[0]!.value.sent).toBe(true);
    expect(cache[0]!.value.response.request_id).toBe(request.body.request_id);
  } finally { channel?.close(); f.db.close(); }
});

test('a full notice budget preserves terminal read delivery and diagnoses the refused acceleration', async () => {
  const f = setup();
  try {
    const s = await commitFixture(f), old = f.store.entries<any>(f.binding, 'auto_notices')[0]!.value;
    const count = f.store.entries(f.binding, 'auto_notices').length;
    for (let i = count; i < 64; i++) f.store.put(f.binding, 'auto_notices', `full_${i}`, old);
    const request = await r7.signMessage('evidence-request', {
      ...r7.MODE, group_id: s.group, binding: f.binding, pair_id: s.pair,
      transcript_hash: s.acceptance.body.transcript_hash, device_id: f.b.device.id,
      request_id: id(), recipient: 'reserved', plan_id: null, plan_start_hash: null,
      predecessor_epoch: 1, predecessor_hash: codeHash(f.list),
    }, f.b.signing);
    const response = await f.auto.readResult({ endpoint: f.b.device.id, admission: 'historical', request });
    expect(response?.type).toBe('add_auto_evidence_result');
    expect(f.store.entries(f.binding, 'auto_notices')).toHaveLength(64);
    expect(f.logs).toContain('add_auto.notice.degraded');
    expect(f.logs).toContain('add_auto_error_quota_exceeded');
  } finally { f.db.close(); }
});

test('queued member evidence cannot be pushed after its admitted head changes', async () => {
  const f = setup();
  try {
    const s = await commitFixture(f);
    const request = await r7.signMessage('evidence-request', {
      ...r7.MODE, group_id: s.group, binding: f.binding, pair_id: s.pair,
      transcript_hash: s.acceptance.body.transcript_hash, device_id: f.b.device.id,
      request_id: id(), recipient: 'reserved', plan_id: null, plan_start_hash: null,
      predecessor_epoch: 1, predecessor_hash: codeHash(f.list),
    }, f.b.signing);
    await f.auto.readResult({ endpoint: f.b.device.id, admission: 'member', request });
    const notice = f.store.entries<any>(f.binding, 'auto_notices').find(row =>
      row.value.phase === 'evidence' && row.value.envelope.header.recipients[0].id === f.b.device.id)!.value;
    const head = f.store.list(f.binding);
    const rotate = (d: typeof f.b.device) => ({ ...d, key_id: id(), enc_key: hex(publicKey('X25519', random(32))) });
    f.store.install(signList({ ...head.body, epoch: 3, previous: codeHash(head),
      connector: rotate(head.body.connector),
      devices: head.body.devices.filter(d => d.id !== f.b.device.id).map(rotate) }, 'owner', f.owner), head.body.owner_key);
    expect(() => f.auto.admitRpc({ type: 'add_auto_notice', group_id: s.group, envelope: notice.envelope }, false)).toThrow('unavailable');
  } finally { f.db.close(); }
});

for (const phase of ['approve', 'prepare', 'commit']) test(`r7 ${phase} does not wait for the durable notice outbox to reach R`, async () => {
  const f = setup(); let release!: () => void, work: Promise<any> | undefined, transport: E2EAppTransport | undefined;
  const held = new Promise<void>(resolve => release = resolve);
  let channel!: MailboxTrustedAddAutoChannel, noticeCalls = 0, complete = false;
  try {
    const s = await accepted(f); f.pairing.receive(s.pair, s.acceptWire);
    const approval = await r7.signMessage('auto-approve', { ...s.acceptance.body, acceptance_hash: codeHash(s.acceptance) }, f.owner);
    if (phase !== 'approve') f.auto.approve(f.a.device.id, approval);
    const manager = new MembershipManager(f.store, f.binding, f.self, f.pairing);
    channel = new MailboxTrustedAddAutoChannel(async frame => {
      if (frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_terminal_probe') { channel.receive({type:'add_auto_rpc_result',request_id:frame.request_id,response:{type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'}}); return; }
      if (frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_packet_probe') { channel.receive({type:'add_auto_rpc_result',request_id:frame.request_id,response:{type:'add_auto_packet_ready',revision:7}}); return; }
      if (frame.type === 'add_auto_subscribe') channel.receive(r7.RELAY_READY);
      else if (frame.type === 'add_auto_work_subscribe') channel.receive({ type: 'add_auto_work_ready', request_id: frame.request_id });
      else throw Error('unexpected_rpc');
    }, code => f.logs.push(code));
    await channel.initialize(true, () => {});
    // Hold only delivery, never the public snapshot fence required by staging.
    channel.metadata = async auto => {
      const route = auto.load(s.group).planRoute;
      if (route) auto.snapshotAck('plan', route, codeHash(route));
    };
    channel.notices = async () => { noticeCalls++; await held; };
    transport = new E2EAppTransport(f.store, f.binding, f.self, {
      async send() {}, async receive() { throw Error('unexpected_read'); }, async close() {},
    }, code => f.logs.push(code), {
      pairing: f.pairing, membership: manager, trustedAddAuto: channel, trustedAddAutoEnabled: true,
      trustedAddCode: { revision: 6, register: async () => {}, retire: async () => {}, offer: async () => {}, pair: async () => {},
        listen: () => () => {}, synchronize: async () => {} }, pairOffers: { url: 'wss://mail.test/e2e/v1', deliver: () => {} },
    });
    transport.attach({ authorize() {} } as any); await transport.initializeTrustedAddCode();
    f.store.put(f.binding, 'trusted_add_code_capable', f.a.device.id, true);
    const scope = { deviceId: id(), deviceGeneration: 1, capabilityRevision: 1 };
    f.store.put(f.binding, 'scope', f.a.device.id, { endpoint: f.a.device.id, scope, accept: '' });
    const action = id(), queued: { operation: string; request: string; body: any }[] = [];
    const queue = (transport as any).queue.bind(transport);
    (transport as any).queue = (operation: string, request: string, body: any) => {
      queued.push({ operation, request, body }); return queue(operation, request, body);
    };
    const dispatch = (operation: string, body: any) => (transport as any).dispatch(f.a.device.id,
      { kind: 'app_v3', operation, request_id: action, scope, body, preview: null });
    const prepare = { clientActionId: action, expectedEpoch: 1, remove: [], pair_id: s.pair };
    if (phase === 'approve') {
      f.store.put(f.binding, 'inbox', 'approval-order', { sender: f.a.device.id, epoch: 1, seq: 1, state: 'accepted',
        payload: { kind: 'app_v3', operation: 'trusted_add_auto_approve', request_id: action, scope, body: approval, preview: null } });
      work = transport.drain();
    }
    else if (phase === 'prepare') work = dispatch('membership_prepare', prepare);
    else {
      const plan = manager.prepare(f.a.device.id, prepare);
      await channel.metadata(f.auto); manager.stageConnector(plan.plan_id);
      const body = { plan_id: plan.plan_id, binding: f.binding, next_epoch: 2, previous: codeHash(f.list), endpoint_id: f.a.device.id,
        key_id: id(), enc_key: hex(publicKey('X25519', random(32))) };
      manager.propose(f.a.device.id, plan.plan_id, { body, signature: hex(sign(f.a.signing, cat(domain('key-proposal'), C(body)))) });
      const p = manager.plan(plan.plan_id), rotated = [f.self.device, f.a.device].map(d => {
        const q = p.proposals.find(q => q.body.endpoint_id === d.id)!.body; return { ...d, key_id: q.key_id, enc_key: q.enc_key };
      });
      const list = signList({ ...f.list.body, epoch: 2, previous: codeHash(f.list), connector: rotated[0]!,
        devices: [rotated[1]!, f.b.device].sort((a, b) => a.id.localeCompare(b.id)) }, 'owner', f.owner);
      work = dispatch('membership_commit', { plan_id: p.plan_id, list });
    }
    work = work!.then(result => { complete = true; return result; });
    for (let i = 0; i < 30; i++) await Promise.resolve();
    expect(complete).toBe(true); expect(noticeCalls).toBe(0);
    const state = f.auto.load(s.group);
    if (phase !== 'commit') {
      if (phase === 'approve') {
        // A fetch can split the two publications. The owner must stage the
        // exact pushed plan before its approval ACK releases foreground work.
        expect(queued.map(row => row.operation)).toEqual(['membership_plan', 'trusted_add_auto_approve_result']);
        expect(queued[1]!.request).toBe(action);
        expect(f.logs).toContain('add_auto_approval_plan_first');
        expect(state.start).not.toBeNull();
        const plan = manager.plan(state.start!.body.plan_id);
        expect(plan.clientActionId).toBe(action);
        const pushed = queued.find(row => row.operation === 'membership_plan')!;
        expect(pushed.request).not.toBe(action);
        expect(pushed.body.clientActionId).toBe(action);
        expect(manager.prepare(f.a.device.id, prepare).plan_id).toBe(plan.plan_id);
        expect(() => manager.prepare(f.a.device.id, { ...prepare, expectedEpoch: 2 })).toThrow('idempotency_conflict');
        expect(await dispatch('trusted_add_auto_approve', approval)).toBeNull();
        expect(f.store.entries(f.binding, 'membership_plan')).toHaveLength(1);
      }
      expect(f.store.entries(f.binding, 'staged_key')).toHaveLength(1);
      expect(f.store.entries<any>(f.binding, 'auto_notices').some(r => r.value.phase === 'plan_start' && !r.value.sent)).toBe(true);
    } else {
      expect(state.state).toBe('committed'); expect(state.receipt).not.toBeNull();
      expect(f.logs).toContain('add_auto.commit.ok');
      expect(f.store.entries<any>(f.binding, 'auto_notices').some(r => r.value.phase === 'plan_binding' && !r.value.sent)).toBe(true);
      const notices = f.store.entries<any>(f.binding, 'auto_notices');
      expect(notices.every(r => ['plan_start', 'plan_binding'].includes(r.value.phase))).toBe(true);
      f.restart(); f.auto.configure(false, false, true);
      for (const row of notices) {
        expect(f.store.get<any>(f.binding, 'auto_notices', row.id).envelope).toEqual(row.value.envelope);
        expect(() => f.auto.admitRpc({ type: 'add_auto_notice', group_id: s.group, envelope: row.value.envelope }, false)).not.toThrow();
      }
    }
  } finally { release(); await work; channel?.close(); await transport?.close(); f.db.close(); }
});

test('a pending mailbox wake precedes unrelated ticket scans without consuming their work version', async () => {
  const f = setup();
  let channel!: MailboxTrustedAddAutoChannel, pending = true;
  const polls: string[] = [];
  try {
    f.auto.configure(true, true); f.accept();
    const creation = await f.creation();
    f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1');
    published(f, creation.group_id);
    channel = new MailboxTrustedAddAutoChannel(async outer => {
      if (outer.type === 'add_auto_subscribe') { channel.receive(r7.RELAY_READY); return; }
      if (outer.type === 'add_auto_work_subscribe') {
        channel.receive({ type: 'add_auto_work_ready', request_id: outer.request_id }); return;
      }
      const frame = outer.frame;
      let response: any;
      if (frame.type === 'add_auto_terminal_probe') response = { type: 'add_auto_terminal_ready', revision: 7, disposition: 'no_admissions' };
      else if (frame.type === 'add_auto_packet_probe') response = { type: 'add_auto_packet_ready', revision: 7 };
      else if (frame.type === 'add_auto_group_register') response = { type: 'add_auto_group_registered', group_id: frame.route.group_id, route_hash: codeHash(frame.route) };
      else if (frame.type === 'add_auto_notice') response = { type: 'add_auto_notice_stored', group_id: frame.group_id, id: frame.envelope.header.id };
      else if (frame.type === 'add_auto_packet_poll') {
        polls.push('packet');
        response = {type:'add_auto_packet_jobs',group_id:frame.group_id,after:frame.after,next:frame.after,more:false,jobs:[]};
      }
      else if (frame.type === 'add_auto_ticket_poll') {
        polls.push('ticket');
        response = { type: 'add_auto_ticket_packets', group_id: frame.group_id, after: frame.after, next: frame.after, more: false, packets: [] };
      } else {
        expect(frame.type).toBe('add_auto_read_poll');
        response = { type: 'add_auto_read_requests', channel: frame.channel, requests: [] };
      }
      channel.receive({ type: 'add_auto_rpc_result', request_id: outer.request_id, response });
    }, code => f.logs.push(code));
    await channel.initialize(true, () => {});
    await channel.synchronize(f.auto, undefined, () => pending);
    expect(polls).toEqual([]);
    expect(f.logs).toContain('add_auto_read_foreground_yield');
    pending = false;
    await channel.synchronize(f.auto, undefined, () => pending);
    expect(polls).toEqual(['packet']);
    await channel.synchronize(f.auto, undefined, () => pending);
    expect(polls).toEqual(['packet']);
  } finally { channel?.close(); f.db.close(); }
});

test('a mailbox wake between empty history polls yields before the next RPC and resumes its cursor', async () => {
  const f = setup();
  let channel!: MailboxTrustedAddAutoChannel, pending = false;
  const polls: string[] = [];
  try {
    channel = new MailboxTrustedAddAutoChannel(async outer => {
      if (outer.type === 'add_auto_subscribe') { channel.receive(r7.RELAY_READY); return; }
      if (outer.type === 'add_auto_work_subscribe') {
        channel.receive({ type: 'add_auto_work_ready', request_id: outer.request_id }); return;
      }
      const frame = outer.frame;
      let response: any;
      if (frame.type === 'add_auto_terminal_probe') response = { type: 'add_auto_terminal_ready', revision: 7, disposition: 'no_admissions' };
      else if (frame.type === 'add_auto_packet_probe') response = { type: 'add_auto_packet_ready', revision: 7 };
      else {
        expect(frame.type).toBe('add_auto_read_poll');
        polls.push(frame.channel);
        pending = true;
        response = { type: 'add_auto_read_requests', channel: frame.channel, requests: [] };
      }
      channel.receive({ type: 'add_auto_rpc_result', request_id: outer.request_id, response });
    }, code => f.logs.push(code));
    await channel.initialize(true, () => {});
    await channel.synchronize(f.auto, undefined, () => pending);
    expect(polls).toEqual(['status']);
    expect(f.logs).toContain('add_auto_read_foreground_yield');
    pending = false;
    await channel.synchronize(f.auto, undefined, () => pending);
    expect(polls).toEqual(['status', 'survivor_evidence']);
    pending = false;
    await channel.synchronize(f.auto, undefined, () => pending);
    expect(polls).toHaveLength(2);
  } finally { channel?.close(); f.db.close(); }
});

test('Pair progress during a receipt yields history until the next foreground turn', async () => {
  const f = setup(), polls: string[] = [];
  let actor: E2EAppTransport | undefined, channel!: MailboxTrustedAddAutoChannel;
  let publishedEnvelope: any, runtime: any;
  try {
    f.auto.configure(true, true);
    channel = new MailboxTrustedAddAutoChannel(async outer => {
      if (outer.type === 'add_auto_subscribe') { channel.receive(r7.RELAY_READY); return; }
      if (outer.type === 'add_auto_work_subscribe') {
        channel.receive({ type: 'add_auto_work_ready', request_id: outer.request_id }); return;
      }
      const frame = outer.frame;
      let response: any;
      if (frame.type === 'add_auto_terminal_probe') response = { type: 'add_auto_terminal_ready', revision: 7, disposition: 'no_admissions' };
      else if (frame.type === 'add_auto_packet_probe') response = { type: 'add_auto_packet_ready', revision: 7 };
      else {
        expect(frame.type).toBe('add_auto_read_poll');
        polls.push(frame.channel);
        response = { type: 'add_auto_read_requests', channel: frame.channel, requests: [] };
      }
      channel.receive({ type: 'add_auto_rpc_result', request_id: outer.request_id, response });
    }, code => f.logs.push(code));
    await channel.initialize(true, () => {});
    runtime = Object.assign(Object.create(HostedE2ERuntime.prototype), {
      pairPassPending: false, pairForegroundPending: false,
      mailboxPump: { foregroundPending: false },
    });
    actor = new E2EAppTransport(f.store, f.binding, f.self, {
      publishReceipts: true,
      async send(frame) { expect(frame.type).toBe('publish'); publishedEnvelope = frame.envelope; },
      async receive() {
        expect(actor!.waitingForReceipt).toBe(true);
        runtime.pairForegroundPending = true;
        return { type: 'stored', id: publishedEnvelope.header.id, hash: f.store.fingerprint(publishedEnvelope), expires: f.time.wall + 60000 };
      }, async close() {},
    }, code => f.logs.push(code), {
      pairing: f.pairing, trustedAddAuto: channel, trustedAddAutoEnabled: true,
      foregroundPending: () => runtime.foregroundPending(),
    });
    actor.transient(f.binding, { type: 'fixture' });
    await actor.flush();
    expect(polls).toEqual([]);
    expect(f.logs).toContain('add_auto_read_foreground_yield');
    runtime.pairForegroundPending = false;
    await actor.flush();
    expect(polls).toEqual(['status', 'survivor_evidence']);
    await actor.flush();
    expect(polls).toEqual(['status', 'survivor_evidence']);
  } finally { channel?.close(); await actor?.close(); f.db.close(); }
});

test('terminal evidence notices deliver the earliest expiring read first', async () => {
  const f = setup(); let channel!: MailboxTrustedAddAutoChannel;
  try {
    const s = await commitFixture(f);
    for (const peer of [f.a, f.b]) {
      const request = await r7.signMessage('evidence-request', {
        ...r7.MODE, group_id: s.group, binding: f.binding, pair_id: s.pair,
        transcript_hash: s.acceptance.body.transcript_hash, device_id: peer.device.id,
        request_id: id(), recipient: peer === f.a ? 'predecessor' : 'reserved', plan_id: null, plan_start_hash: null,
        predecessor_epoch: 1, predecessor_hash: codeHash(f.list),
      }, peer.signing);
      await f.auto.readResult({ endpoint: peer.device.id, admission: 'historical', request });
    }
    const notices = f.store.entries<any>(f.binding, 'auto_notices').filter(row => row.value.read_cache_id);
    expect(notices).toHaveLength(2);
    for (const [index, row] of notices.entries()) {
      const cached = f.store.get<any>(f.binding, 'auto_reads', row.value.read_cache_id);
      f.store.put(f.binding, 'auto_reads', row.value.read_cache_id, { ...cached, expires: f.time.wall + (index ? 10000 : 50000) });
    }
    const sent: string[] = [];
    channel = new MailboxTrustedAddAutoChannel(async outer => {
      if (outer.type === 'add_auto_subscribe') { channel.receive(r7.RELAY_READY); return; }
      if (outer.type === 'add_auto_work_subscribe') { channel.receive({ type: 'add_auto_work_ready', request_id: outer.request_id }); return; }
      const frame = outer.frame; let response: any;
      if (frame.type === 'add_auto_terminal_probe') response = { type: 'add_auto_terminal_ready', revision: 7, disposition: 'no_admissions' };
      else if (frame.type === 'add_auto_packet_probe') response = { type: 'add_auto_packet_ready', revision: 7 };
      else if (frame.type === 'add_auto_notice') {
        sent.push(frame.envelope.header.id);
        response = { type: 'add_auto_notice_stored', group_id: s.group, id: frame.envelope.header.id };
      } else throw Error('unexpected_rpc');
      channel.receive({ type: 'add_auto_rpc_result', request_id: outer.request_id, response });
    }, code => f.logs.push(code));
    await channel.initialize(true, () => {}); await channel.notices(f.auto, true);
    expect(sent).toEqual([notices[1]!.value.envelope.header.id, notices[0]!.value.envelope.header.id]);
    expect(f.logs).toContain('add_auto_terminal_notice_deadline_order');
    expect(f.store.entries<any>(f.binding, 'auto_notices').filter(row => row.value.read_cache_id).every(row => row.value.sent)).toBe(true);
    expect(f.store.entries<any>(f.binding, 'auto_notices').filter(row => !row.value.read_cache_id).every(row => !row.value.sent)).toBe(true);
  } finally { channel?.close(); f.db.close(); }
});
