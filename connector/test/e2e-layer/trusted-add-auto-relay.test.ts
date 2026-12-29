// SPDX-License-Identifier: MIT
import { expect, spyOn, test } from 'bun:test';
import { setup, packet } from '../support/add-auto-fixture';
import { hostedMailbox } from '../support/hosted-mailbox';
import { MailboxTrustedAddAutoChannel } from '../../src/e2e/trusted-add-auto-channel';
import { WssMailboxClient } from '../../src/e2e/mailbox';
import { HostedE2ERuntime } from '../../src/e2e/hosted-runtime';
import { codeHash, signCodeMessage } from '../../src/e2e/trusted-add-code-wire';
import * as r7 from '../../src/e2e/trusted-add-auto-wire';

async function fixture() {
  const f = setup(), host = hostedMailbox(false, true, undefined, true), clients: WssMailboxClient[] = [];
  f.time.wall = Date.now();
  host.box.provision({ binding: f.binding, connector: f.self.device, expires: Date.now() + 600000 });
  const connect = async (identity = f.self) => {
    const client = await WssMailboxClient.connect(host.url, f.binding, identity, undefined, host.cert);
    clients.push(client); return client;
  };
  const registration = await connect();
  await registration.send({ type: 'register', list: f.list }); await registration.receive(); await registration.close();
  const client = await connect(), owner = await connect(f.a);
  let wakes = 0;
  await client.negotiateTrustedAddAuto(true, () => wakes++, code => f.logs.push(code));
  const channel = client.trustedAddAuto!;
  f.auto.configure(true, true); f.accept();
  const origin = new URL(host.url).origin.replace('wss:', 'https:'), creation = await f.creation();
  creation.request = await r7.signMessage('offer-request', { ...creation.request.body, origin, r6_record: { ...creation.request.body.r6_record, origin } }, f.owner);
  creation.r6_request = signCodeMessage('offer-request', { ...creation.r6_request.body, origin }, f.owner);
  const bundle = f.auto.offer(f.a.device.id, creation, host.url), group = creation.group_id;
  await channel.metadata(f.auto);
  const state = f.auto.load(group);
  const publish = { type: 'add_auto_group_put', group_id: group, route_hash: state.route_hash,
    r6_record: { header: state.route.r6.header, nonce: '01'.repeat(12), ciphertext: '02'.repeat(16400) },
    r7_record: { header: state.route.r7.header, nonce: '03'.repeat(12), ciphertext: '04'.repeat(16400) } };
  await owner.send(publish); expect((await owner.receive()).type).toBe('add_auto_group_stored');
  const inspect = async () => {
    await owner.send({ type: 'add_auto_group_inspect', group_id: group, route_hash: state.route_hash });
    let reply; do { reply = await owner.receive(); } while (reply.type === 'add_auto_notice');
    expect(reply.type).toBe('add_auto_group_state');
    await Bun.sleep(2);
  };
  const close = async () => { for (const c of clients) await c.close(); await host.close(); f.db.close(); };
  return { f, host, client, owner, channel, group, bundle, inspect, connect, close, wakes: () => wakes };
}

test('owner publication observations do not wake duplicate r6/r7 drains or spend the member observation reserve', async () => {
  const x = await fixture();
  const log = spyOn(console, 'log').mockImplementation(() => {});
  x.f.time.wall = Date.now();
  const clock = spyOn(Date, 'now').mockImplementation(() => x.f.time.wall);
  try {
    await x.channel.synchronize(x.f.auto);
    await x.channel.synchronize(x.f.auto);
    const before = x.host.frames.length, wakes = x.wakes(), charges = x.host.storage.get('adc-read:quota:member-binding').length;
    // One owner observation per simulated second, inside the original code lifetime.
    for (let second = 1; second <= 30; second++) {
      x.f.time.wall += 1000; x.f.time.mono += 1000;
      await x.inspect();
      try { await x.channel.synchronize(x.f.auto); }
      catch (error) {
        console.error('D1 first refusal', JSON.stringify({ second, operation: x.host.frames.at(-1)!.input.frame.type, charges: x.host.storage.get('adc-read:quota:member-binding').length }));
        throw error;
      }
    }
    const polls = x.host.frames.slice(before).filter(f => f.input.type === 'add_auto_rpc' && ['add_auto_group_inspect', 'add_auto_ticket_poll', 'add_auto_read_poll'].includes(f.input.frame.type)).map(f => f.input.frame.type);
    expect(x.wakes()).toBe(wakes);
    expect(polls).toEqual([]);
    expect(x.host.storage.get('adc-read:quota:member-binding')).toHaveLength(charges);
  } finally { clock.mockRestore(); log.mockRestore(); await x.close(); }
});

test('correlated quota refusal keeps the real socket and creation generation through the hosted scheduler', async () => {
  const x = await fixture(), logs: string[] = [];
  try {
    while ((x.host.storage.get('adc-read:quota:member-binding')?.length ?? 0) < 80)
      await x.channel.request({ type: 'add_auto_read_poll', channel: 'status', limit: 8 }, 'add_auto_read_requests', { channel: 'status' });
    const lease = x.host.storage.get('adc7-bind:control'); let closes = 0, attempts = 0, activations = 1, channel = x.channel;
    const runtime = Object.assign(Object.create(HostedE2ERuntime.prototype), {
      core: { log: (code: string) => logs.push(code) }, chain: Promise.resolve(), stopped: false, queued: false,
      transport: { async close() { closes++; await x.client.close(); } },
      async pump() {
        attempts++;
        if (!runtime.transport) {
          const next = await x.connect(); activations++;
          await next.negotiateTrustedAddAuto(true, () => {}, code => logs.push(code));
          channel = next.trustedAddAuto!;
          runtime.transport = { async close() { closes++; await next.close(); } };
        }
        if (attempts < 4) runtime.schedule();
        await channel.request({ type: 'add_auto_read_poll', channel: 'status', limit: 8 }, 'add_auto_read_requests', { channel: 'status' });
      },
    });
    runtime.schedule();
    for (let i = 0; i < 6; i++) await runtime.chain;
    if (closes) for (let i = 0; i < 100 && x.host.storage.get('adc7-bind:control').mode === 'creation'; i++) await Bun.sleep(1);
    if (closes) console.error('D1 reconnect loop', JSON.stringify({ attempts, activations, closes, mode: x.host.storage.get('adc7-bind:control').mode, logs }));
    expect(closes).toBe(0);
    expect(activations).toBe(1);
    expect(x.channel.creationReady).toBe(true);
    expect(x.host.storage.get('adc7-bind:control').generation).toBe(lease.generation);
    for (let i = 0; i < 20; i++) runtime.schedule();
    await runtime.chain; expect(attempts).toBe(1);
    expect(logs).toContain('hosted_quota_backoff_scheduled');
    expect(logs).not.toContain('boot_pairing_transport_failed');
    clearTimeout(runtime.quotaTimer);
  } finally { await x.close(); }
});


test('publication delivers group-ready in the same push drain, without another runtime tick', async () => {
  const x = await fixture();
  try {
    await x.channel.synchronize(x.f.auto);
    const notices = x.f.store.entries<any>(x.f.binding, 'auto_notices');
    expect(notices.find(row => row.value.phase === 'group_ready')?.value.sent).toBe(true);
  } finally { await x.close(); }
});

import { AppSocket } from '../support/app-device';
import { bootstrapEnvelope, openBootstrap, domain, signList, unpad } from '../../src/e2e/wire';
import { C, cat, canonical, hex, publicKey, random, sign, hpkeOpen, unhex } from '../../src/e2e/crypto';
import { MembershipManager } from '../../src/e2e/membership';
const id = () => hex(random(16));

for (const side of ['owner', 'joiner']) test(`real relay round11 ${side} cancel before storage ACK closes the exact selected packet`, async () => {
  const x = await fixture();
  try {
    await x.channel.synchronize(x.f.auto);
    const p = await packet(x.f, x.bundle);
    const terminal = await import('../../src/e2e/trusted-add-auto-terminal');
    const negative = await import('../../src/e2e/trusted-add-auto-packet-terminal');
    const anchor = terminal.saveTerminalAnchor(x.bundle.ticket, p);
    if (side === 'owner') {
      // R admitted the packet, but neither C nor B consumed its storage ACK.
      await x.host.rendezvous.ticketAuto(p, p.header.origin, 'loopback');
      x.f.auto.cancel(x.f.a.device.id, await r7.signMessage('cancel', {
        ...r7.MODE, group_id: x.group, binding: x.f.binding, pair_id: null,
        transcript_hash: null, requester: x.f.a.device.id, request_id: id(), reason: 'user_cancelled',
      }, x.f.a.signing));
    } else {
      const request = negative.withdrawal(p, x.f.b.signing);
      const {AutoTicketTransport} = await import(new URL('../../../relay/src/mailbox/add-auto-tickets.ts', import.meta.url).href);
      let attachment:any = {role:'auto-ticket',ip:'loopback',phase:'first',deadline:Date.now()+5000,seen:Date.now()};
      const replies:any[]=[];
      const socket={deserializeAttachment:()=>structuredClone(attachment),serializeAttachment:(value:any)=>{attachment=structuredClone(value);},
        send:(value:string)=>replies.push(JSON.parse(value)),close:()=>{throw Error('unexpected_negative_socket_close');}};
      const transport=new AutoTicketTransport(()=>x.host.rendezvous,{sockets:()=>[socket],accept(){},async alarm(){}});
      await transport.message(socket,canonical({type:'add_auto_packet_withdraw',...request,wait_ms:0}),p.header.origin,true);
      expect(replies).toEqual([{ pending: true }]);
    }
    await Bun.sleep(2);
    const started = performance.now();
    await x.channel.packetWork(x.f.auto);
    expect(x.f.auto.load(x.group).state).toBe('cancelled');
    expect(x.f.auto.load(x.group).context).toBeNull();
    const result = (await x.host.rendezvous.terminalObservation(p, p.header.origin, 'loopback')).response;
    expect(negative.verifyPacketTerminal(result, anchor).disposition).toBe('packet_noncommitted');
    expect(performance.now() - started).toBeLessThan(5000);
    expect(x.f.store.list(x.f.binding).body.devices).toHaveLength(1);
    x.f.restart();
    expect(x.f.auto.closePacket(x.group, p.header, codeHash(p))).toEqual(result);
    expect(x.f.logs).toContain('add_auto.cancel.ok');
  } finally { await x.close(); }
});

test('real r7 relay/channel add publishes, reserves, pairs, commits and pushes receipts with monotonic phase timings', async () => {
  const start = performance.now(), phases: { phase: string; elapsed_ms: number; delta_ms: number; submit_ms?: number }[] = [];
  let previous = start, submittedAt: number | undefined;
  const mark = (phase: string) => { const now = performance.now(); phases.push({ phase, elapsed_ms: +(now - start).toFixed(2), delta_ms: +(now - previous).toFixed(2),
    ...(submittedAt === undefined ? {} : { submit_ms: +(now - submittedAt).toFixed(2) }) }); previous = now; };
  const x = await fixture(); mark('tls_auth_negotiate_register_publish');
  const { f, channel, client, host, group, bundle } = x;
  let pairSocket: AppSocket | undefined;
  try {
    await channel.synchronize(f.auto); mark('publication_observed_group_ready_pushed');
    expect(f.store.entries<any>(f.binding, 'auto_notices').find(r => r.value.phase === 'group_ready')?.value.sent).toBe(true);
    submittedAt = performance.now(); mark('submit');
    const ticket = await packet(f, bundle);
    await host.rendezvous.ticketAuto(ticket, ticket.header.origin, 'loopback');
    await Bun.sleep(2); await channel.synchronize(f.auto);
    expect(f.auto.load(group).context?.joiner).toEqual(f.b.device); mark('ticket_admitted_context_registered_result_stored');
    const pair = f.auto.load(group).context!.pair_id;
    // Use production signed read admission with the same two pending endpoint
    // observations as a real add. No app evidence coordinator is simulated.
    const { AddAutoBinding } = await import(new URL('../../../relay/src/mailbox/add-auto-binding.ts', import.meta.url).href);
    const reads = new AddAutoBinding(host.storage), observations = await Promise.all([f.b, f.a].map(async peer => {
      const request = await r7.signMessage('evidence-request', { ...r7.MODE, group_id: group, binding: f.binding,
        pair_id: peer === f.b ? pair : null, transcript_hash: null, device_id: peer.device.id, request_id: id(),
        recipient: peer === f.b ? 'reserved' : 'predecessor', plan_id: null, plan_start_hash: null,
        predecessor_epoch: 1, predecessor_hash: codeHash(f.list) }, peer.signing);
      const frame = { type: 'add_auto_evidence_fetch', request, wait_ms: 0 };
      expect(await reads.request(frame, f.binding, 'loopback')).toMatchObject({ type: 'add_auto_read_pending' });
      return { peer, frame };
    }));
    const subscription = host.frames.find(f => f.input.type === 'add_auto_work_subscribe')!.input.request_id;
    channel.receive({ type: 'add_auto_work_available', request_id: subscription });
    await channel.synchronize(f.auto); await channel.synchronize(f.auto);
    const polls = host.frames.filter(f => f.input.type === 'add_auto_rpc' && f.input.frame.type === 'add_auto_read_poll').length;
    for (let turn = 0; turn < 6; turn++) await channel.synchronize(f.auto);
    expect(host.frames.filter(f => f.input.type === 'add_auto_rpc' && f.input.frame.type === 'add_auto_read_poll')).toHaveLength(polls);
    let tail = Promise.resolve(), handled = 0;
    client.subscribePairs(frame => {
      tail = tail.then(async () => {
        const response = f.pairing.receive(frame.pair_id, frame.envelope);
        await channel.metadata(f.auto);
        if (response) await client.send({ type: 'pair', pair_id: pair, envelope: response });
        handled++;
      });
    });
    pairSocket = new AppSocket(host.url, host.cert, { binding: f.binding, endpoint: f.b.device.id, pair_id: pair });
    await pairSocket.opened();
    const sendPair = async (operation: string, body: any, request_id?: string) => {
      const before = handled;
      const envelope = bootstrapEnvelope(f.binding, { kind: r7.MODE.extension, revision: 7, operation, body }, f.b, f.self.device, request_id);
      pairSocket!.send({ type: 'pair', pair_id: pair, envelope });
      for (let i = 0; handled === before && i < 1000; i++) await Bun.sleep(1);
      expect(handled).toBe(before + 1); await tail;
    };
    const reply = async () => {
      for (;;) {
        const frame = await pairSocket!.next();
        if (frame.type === 'error') throw Error(frame.code);
        if (frame.type === 'pair') return openBootstrap(frame.envelope, f.binding, f.b, f.self.device).body;
      }
    };
    const request_id = id();
    await sendPair('chain_request', { ...r7.MODE, group_id: group, binding: f.binding, pair_id: pair, offer_hash: codeHash(bundle.offer), invitation_hash: codeHash(bundle.offer.body.invitation), request_id, device: f.b.device, after_epoch: 0 }, request_id);
    expect((await reply()).lists).toEqual([f.list]); mark('fixed_head_chain_delivered');
    await sendPair('hello', { ...r7.MODE, group_id: group, pair_id: pair, offer_hash: codeHash(bundle.offer), device: f.b.device, device_nonce: hex(random(32)) });
    const challenge = await reply(); mark('hello_challenge_delivered');
    const proof = { ...challenge, device_proof: (await r7.pairValues(challenge.transcript, bundle.offer.body.invitation.body.qr.secret)).device_proof,
      device_signature: (await r7.signMessage('pair-transcript', challenge.transcript, f.b.signing)).signature };
    const label = await r7.signMessage('device-label', { ...r7.MODE, group_id: group, binding: f.binding, pair_id: pair, transcript_hash: codeHash(challenge.transcript), device: f.b.device, name: 'PRIVATE_NAME_SENTINEL', platform: 'linux' }, f.b.signing);
    const acceptance = await r7.signMessage('auto-accept', await r7.acceptanceContext(bundle.offer, challenge.transcript, label), f.b.signing);
    await sendPair('accept', { proof, label, acceptance });
    await channel.notices(f.auto); mark('proof_acceptance_registered_notice_pushed');
    f.auto.approve(f.a.device.id, await r7.signMessage('auto-approve', { ...acceptance.body, acceptance_hash: codeHash(acceptance) }, f.owner));
    mark('approval_durable');
    const manager = new MembershipManager(f.store, f.binding, f.self, f.pairing);
    const plan = manager.prepare(f.a.device.id, { clientActionId: id(), expectedEpoch: 1, remove: [], pair_id: pair });
    await channel.metadata(f.auto); manager.stageConnector(plan.plan_id);
    mark('plan_snapshot_registered_connector_staged');
    const seed = random(32), body = { plan_id: plan.plan_id, binding: f.binding, next_epoch: 2, previous: codeHash(f.list), endpoint_id: f.a.device.id, key_id: id(), enc_key: hex(publicKey('X25519', seed)) };
    manager.propose(f.a.device.id, plan.plan_id, { body, signature: hex(sign(f.a.signing, cat(domain('key-proposal'), C(body)))) });
    const current = manager.plan(plan.plan_id), rotated = [f.self.device, f.a.device].map(d => {
      const q = current.proposals.find(q => q.body.endpoint_id === d.id).body; return { ...d, key_id: q.key_id, enc_key: q.enc_key };
    });
    const list = signList({ ...f.list.body, epoch: 2, previous: codeHash(f.list), connector: rotated[0]!, devices: [rotated[1]!, f.b.device].sort((a,b) => a.id.localeCompare(b.id)) }, 'owner', f.owner);
    await channel.metadata(f.auto); f.auto.bind(plan.plan_id, list); mark('approval_plan_proposals_binding_registered');
    manager.commit(plan.plan_id, list, f.a.device.id);
    mark('authority_committed');
    await channel.terminalReads(f.auto);
    for (const { peer, frame } of observations) {
      const response = await reads.request(frame, f.binding, 'loopback'), ctx = await r7.evidenceHpkeContext(frame.request);
      const plain = hpkeOpen(peer.encryption, unhex(response.enc), ctx.info, ctx.aad, unhex(response.ciphertext));
      try {
        const evidence = unpad(plain);
        await r7.verifyMessage('evidence-result', evidence, f.self.device.sign_key);
        expect(evidence.body.request).toEqual(frame.request.body); expect(evidence.body.state).toBe('committed');
        await r7.verifyCommit(evidence.body.receipt, evidence.body.plan, evidence.body.start, acceptance, evidence.body.approval, f.list, list);
      } finally { plain.fill(0); }
      mark(peer === f.b ? 'joiner_commit_evidence_verified' : 'owner_commit_evidence_verified');
    }
    await channel.synchronize(f.auto); mark('committed_cleanup_receipts_pushed');
    expect(f.auto.load(group).state).toBe('committed');
    expect(f.store.list(f.binding).body.devices.some(d => d.id === f.b.device.id)).toBe(true);
    expect(f.store.entries<any>(f.binding, 'auto_notices').filter(r => r.value.group_id === group).every(r => r.value.sent)).toBe(true);
    expect(host.storage.get('adc7-bind:control').mode).toBe('creation');
    console.error('D1 critical path ms', JSON.stringify(phases));
  } finally { pairSocket?.close(); await x.close(); }
});

import { ExtensionQuotaRefusal } from '../../src/e2e/extension-rpc-fence';

test('correlated quota backoff is scheduled, capped, immune to queued wakes and resets after success', async () => {
  const scheduled: { wake: () => void; delay: number }[] = [], logs: { code: string; count?: number }[] = [];
  const nativeTimer = globalThis.setTimeout;
  const timers = spyOn(globalThis, 'setTimeout').mockImplementation(((wake: () => void, delay: number) => {
    const timer = nativeTimer(() => {}, 2147483647);
    scheduled.push({ wake: () => { clearTimeout(timer); wake(); }, delay }); return timer;
  }) as typeof setTimeout);
  let quota = true, attempts = 0, closes = 0;
  const runtime = Object.assign(Object.create(HostedE2ERuntime.prototype), {
    core: { log: (code: string, count?: number) => logs.push({ code, ...(count !== undefined ? { count } : {}) }) },
    chain: Promise.resolve(), stopped: false, queued: false,
    transport: { async close() { closes++; } },
    async pump() { attempts++; if (quota) { runtime.schedule(); throw new ExtensionQuotaRefusal(); } },
  });
  try {
    runtime.schedule(); await runtime.chain;
    for (let i = 0; i < 20; i++) runtime.schedule();
    await runtime.chain; expect(attempts).toBe(1);
    for (let i = 0; i < 6; i++) {
      runtime.quotaRetryAt = 0; scheduled.at(-1)!.wake(); await runtime.chain;
    }
    expect(scheduled.map(v => v.delay)).toEqual([1000, 2000, 4000, 8000, 16000, 30000, 30000]);
    expect(closes).toBe(0);
    expect(logs.filter(v => v.code === 'hosted_quota_backoff_scheduled').map(v => v.count)).toEqual(scheduled.map(v => v.delay));
    quota = false; runtime.quotaRetryAt = 0; scheduled.at(-1)!.wake(); await runtime.chain;
    expect(runtime.quotaDelay).toBe(1000);
    quota = true; runtime.schedule(); await runtime.chain;
    expect(scheduled.at(-1)!.delay).toBe(1000);
    expect(logs.some(v => v.code === 'boot_pairing_transport_failed')).toBe(false);
  } finally { runtime.stopped = true; clearTimeout(runtime.quotaTimer); timers.mockRestore(); }
});


test('a quota refusal retains grouped-r6 read work for the scheduled retry instead of dropping its page', async () => {
  const c = new MailboxTrustedAddAutoChannel(async () => {}, () => {});
  const job = { request: { pair_id: 'pair', request_id: 'request' } };
  const auto = { binding: 'binding', store: { entries: () => [{ id: 'group', value: { context: { selected_revision: 6, pair_id: 'pair' } } }] }, legacyRead: () => job.request } as any;
  let polls = 0, attempts = 0;
  c.legacyRequest = async (_auto, _group, frame) => {
    if (frame.type === 'add_code_read_poll') { polls++; return { requests: [job] }; }
    attempts++; if (attempts === 1) throw new ExtensionQuotaRefusal();
    return { request_id: 'request' };
  };
  try {
    await expect((c as any).legacyReads(auto)).rejects.toBeInstanceOf(ExtensionQuotaRefusal);
    await (c as any).legacyReads(auto);
    expect(polls).toBe(1); expect(attempts).toBe(2);
  } finally { c.close(); }
});
