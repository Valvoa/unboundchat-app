// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { redeem, setup, packet, published } from '../support/add-auto-fixture';
import { MailboxTrustedAddAutoChannel } from '../../src/e2e/trusted-add-auto-channel';
import { MembershipManager } from '../../src/e2e/membership';
import { bootstrapEnvelope, openBootstrap, domain, signList } from '../../src/e2e/wire';
import { C, cat, hex, publicKey, random, sign } from '../../src/e2e/crypto';
import * as r7 from '../../src/e2e/trusted-add-auto-wire';
import * as r6 from '../../src/e2e/trusted-add-code-wire';
import * as adapter from '../../src/e2e/trusted-add-auto-adapter-wire';
import { WssMailboxClient } from '../../src/e2e/mailbox';
import { loadIdentity } from '../../src/e2e/pairing';
import { hostedMailbox } from '../support/hosted-mailbox';
import { canonical } from '../../src/e2e/crypto';
import { mkdirSync, mkdtempSync, rmSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { E2EAppTransport, TRUSTED_ADD_CODE_CAPABILITY, TRUSTED_ADD_CODE_OWNER_PASS_CAPABILITY } from '../../src/e2e/transport';
const id = () => hex(random(16));

for (const mode of ['direct', 'socket', 'socket-fence', 'notice-full']) test(`durable grouped-r6 bridge: both human confirmations, initial live plan, slots, commit, recovery read; ${mode}`, async () => {
  const sockets = mode === 'socket' || mode === 'socket-fence';
  const scratch = resolve(import.meta.dir, '../../build/auto-legacy'); mkdirSync(scratch, { recursive: true });
  const root = mkdtempSync(join(scratch, 'case-'));
  const f = setup(true, sockets ? join(root, 'state.sqlite') : ':memory:'); let c!: MailboxTrustedAddAutoChannel, client: WssMailboxClient | undefined;
  const seen: string[] = [];
  let creationMode = true;
  const handle = async (socket: { send(frame: string): void }, outer: any) => {
      if (outer.type === 'add_auto_subscribe' || outer.type === 'add_auto_recovery_subscribe') { socket.send(canonical(creationMode ? r7.RELAY_READY : adapter.RECOVERY_READY)); return true; }
      if (outer.type === 'add_auto_work_subscribe') { socket.send(canonical({ type: 'add_auto_work_ready', request_id: outer.request_id })); return true; }
      if (outer.type === 'add_auto_rpc' && outer.frame.type === 'add_auto_packet_probe') { socket.send(canonical({type:'add_auto_rpc_result',request_id:outer.request_id,response:{type:'add_auto_packet_ready',revision:7}})); return true; }
      if (outer.type === 'add_auto_rpc' && outer.frame.type === 'add_auto_terminal_probe') { socket.send(canonical({type:'add_auto_rpc_result',request_id:outer.request_id,response:{type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'}})); return true; }
      if (outer.type !== 'add_auto_rpc') return false;
      adapter.checkFrame(outer); const frame = outer.frame; seen.push(frame.type);
      let response: any;
      switch (frame.type) {
        case 'add_auto_packet_poll': response = {type:'add_auto_packet_jobs',group_id:frame.group_id,after:frame.after,next:frame.after,more:false,jobs:[]}; break;
        case 'add_auto_group_register': response = { type: 'add_auto_group_registered', group_id: frame.route.group_id, route_hash: r6.codeHash(frame.route) }; break;
        case 'add_auto_context_register': response = { type: 'add_auto_context_registered', group_id: frame.context.group_id, context_hash: r6.codeHash(frame.context) }; break;
        case 'add_auto_notice': response = { type: 'add_auto_notice_stored', group_id: frame.group_id, id: frame.envelope.header.id }; break;
        case 'add_auto_legacy_recover': {
          seen.push(frame.frame.type); const inner = frame.frame;
          response = { type: 'add_auto_legacy_recovered', group_id: frame.group_id, response:
            inner.type === 'add_code_status_register' ? { type: 'add_code_status_registered', pair_id: inner.route.pair_id } :
            inner.type === 'add_code_plan_register' ? { type: 'add_code_plan_registered', plan_id: inner.route.plan_id } :
            inner.type === 'add_code_read_poll' ? { type: 'add_code_read_requests', requests: [] } :
            inner.type === 'add_code_read_result' ? { type: 'add_code_read_result_stored', request_id: inner.request_id } :
            inner.type === 'add_code_ticket_result' ? { type: 'add_code_ticket_result_stored', ticket_id: inner.packet.header.ticket_id } :
            { type: 'add_code_notice_stored', pair_id: inner.pair_id, id: inner.envelope.header.id } };
          break;
        }
        default: throw Error('unexpected_fixture_rpc');
      }
      socket.send(canonical({ type: 'add_auto_rpc_result', request_id: outer.request_id, response })); return true;
  };
  const host = sockets ? hostedMailbox(false, false, handle) : undefined;
  host?.box.provision({ binding: f.binding, connector: f.self.device, expires: Date.now() + 600000 });
  const connect = async (creation: boolean) => {
    creationMode = creation;
    if (host) {
      await client?.close();
      client = await WssMailboxClient.connect(host.url, f.binding, loadIdentity(f.store, f.binding), undefined, host.cert, 'hosted');
      await client.send({ type: 'register', list: f.store.list(f.binding) }); await client.receive();
      expect(await client.negotiateTrustedAddAuto(creation, () => {}, code => f.logs.push(code))).toBe(true);
      c = client.trustedAddAuto!;
    } else {
      c = new MailboxTrustedAddAutoChannel(async outer => { await handle({ send: text => { c.receive(JSON.parse(text)); } }, outer); }, code => f.logs.push(code));
      await c.initialize(creation, () => {});
    }
  };
  try {
    f.auto.configure(true, true); f.accept(); const creation = await f.creation(), group = creation.group_id;
    const bundle = f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1'); published(f, group);
    const p = await packet(f, bundle, 6), result = redeem(f.auto, group, 6, p), offer = bundle.r6_offer;
    const pair = offer.body.invitation.body.qr.pair_id, version = { extension: 'trusted_add_code_v1', revision: 6 };
    await connect(true); await c.metadata(f.auto);
    await c.legacyRequest(f.auto, group, { type: 'add_code_ticket_result', packet_hash: r6.codeHash(p), packet: result });
    const receive = (operation: string, body: any) => f.pairing.receive(pair, bootstrapEnvelope(f.binding, { kind: version.extension, revision: 6, operation, body }, f.b, f.self.device));
    receive('chain_request', { device: f.b.device, invitation_hash: r6.codeHash(offer.body.invitation), after_epoch: 0 });
    const challenge = openBootstrap(receive('hello', { pair_id: pair, offer_hash: r6.codeHash(offer), invitation_hash: r6.codeHash(offer.body.invitation), sas_commitment: offer.body.sas_commitment, device: f.b.device, device_nonce: hex(random(32)) })!, f.binding, f.b, f.self.device).body;
    const transcript = challenge.transcript;
    expect(f.store.entries<any>(f.binding, 'auto_notices').some(r => r.value.phase === 'status_changed')).toBe(false);
    const proof = { ...challenge, device_proof: r6.codePairValues(transcript, offer.body.invitation.body.qr.secret).device_proof,
      device_signature: r6.signCodeMessage('pair-transcript', transcript, f.b.signing).signature };
    if (mode === 'notice-full') {
      const kinds = ['auto_notices', 'code_notifications', 'code_plan_notifications', 'code_progress_notifications'];
      const count = kinds.flatMap(kind => f.store.entries(f.binding, kind)).length;
      const envelope = f.store.entries<any>(f.binding, 'auto_notices')[0]!.value.envelope;
      for (let i = count; i < 64; i++) f.store.put(f.binding, 'code_progress_notifications', `full_${i}`, { pair_id: pair, envelope });
      expect(() => receive('proof', proof)).toThrow('quota_exceeded');
      expect(f.store.get<any>(f.binding, 'code_pair', pair).proof).toBeNull();
      expect(f.store.entries<any>(f.binding, 'auto_notices').some(r => r.value.phase === 'status_changed')).toBe(false);
      expect(f.logs).toContain('add_auto.notice.failed'); expect(f.logs).toContain('add_auto_error_quota_exceeded');
      return;
    }
    receive('proof', proof);
    const wake = f.store.entries<any>(f.binding, 'auto_notices').find(r => r.value.phase === 'status_changed');
    expect(wake).toBeDefined();
    expect(wake!.value.envelope.header.recipients).toEqual([{ id: f.a.device.id, key_id: f.a.device.key_id }]);
    expect(openBootstrap(wake!.value.envelope, f.binding, f.a, f.self.device)).toEqual({ kind: r7.MODE.extension, revision: 7,
      operation: 'status_changed', body: { ...r7.MODE, group_id: group, binding: f.binding } });
    await c.notices(f.auto);
    expect(f.store.get<any>(f.binding, 'auto_notices', wake!.id).sent).toBe(true);
    expect(f.logs).toContain('add_auto.notice.ok');
    const m = new MembershipManager(f.store, f.binding, f.self, f.pairing), prepare = { clientActionId: id(), expectedEpoch: 1, remove: [], pair_id: pair };
    expect(() => m.prepare(f.a.device.id, prepare)).toThrow();
    receive('ready', r6.signCodeMessage('ready', { ...version, pair_id: pair, offer_hash: r6.codeHash(offer), transcript_hash: r6.codeHash(transcript), device_id: f.b.device.id, displayed: true }, f.b.signing));
    const comparison = r6.signCodeMessage('joiner-comparison', { ...r6.comparisonContext(offer, transcript), sas_commitment: offer.body.sas_commitment, confirmation_action_id: id() }, f.b.signing);
    receive('comparison', comparison); expect(() => m.prepare(f.a.device.id, prepare)).toThrow();
    expect(f.store.entries<any>(f.binding, 'auto_notices').filter(r => r.value.phase === 'status_changed')).toHaveLength(1);
    const approval = r6.signCodeMessage('approve', { ...r6.comparisonContext(offer, transcript), b_confirmation_hash: r6.codeHash(comparison), approval_action_id: id(), issued: f.time.wall }, f.owner);
    const approvalRequest = { clientActionId: approval.body.approval_action_id, approval };
    let plan: ReturnType<MembershipManager['prepare']>;
    if (sockets) {
      const transport = new E2EAppTransport(f.store, f.binding, f.self, client!, code => f.logs.push(code), {
        pairing: f.pairing, membership: m, trustedAddAuto: c, trustedAddAutoEnabled: true,
        trustedAddCode: { revision: 6, register: async () => {}, retire: async () => {}, offer: async () => {}, pair: async () => {},
          listen: () => () => {}, synchronize: async () => {} }, pairOffers: { url: 'wss://mail.test/e2e/v1', deliver: () => {} },
      });
      const scope = { deviceId: id(), deviceGeneration: 1, capabilityRevision: 1 };
      f.store.put(f.binding, 'scope', f.a.device.id, { endpoint: f.a.device.id, scope, accept: '' });
      transport.attach({ authorize: () => {} } as any);
      await transport.initializeTrustedAddCode();
      const request = (operation: string, body: any) => (transport as any).dispatch(f.a.device.id,
        { kind: 'app_v3', operation, request_id: id(), scope, body, preview: null });
      await request('protocol', { maxVersion: 3, accept: [TRUSTED_ADD_CODE_CAPABILITY, TRUSTED_ADD_CODE_OWNER_PASS_CAPABILITY, r7.MODE.capability] });
      const metadata = c.metadata.bind(c);
      c.metadata = async () => { throw Error('unavailable'); };
      await expect(request('trusted_add_approve', approvalRequest)).rejects.toThrow('unavailable');
      expect(f.store.entries(f.binding, 'membership_plan')).toHaveLength(1);
      expect(f.store.entries(f.binding, 'staged_key')).toHaveLength(0);
      expect(f.logs).toContain('add_auto.plan.failed'); expect(f.logs).toContain('add_auto_error_unavailable');
      c.metadata = async auto => { await metadata(auto); if (mode === 'socket-fence') auto.configure(false, false, true); };
      if (mode === 'socket-fence') {
        await expect(request('trusted_add_approve', approvalRequest)).rejects.toThrow();
        expect(f.store.entries(f.binding, 'staged_key')).toHaveLength(0);
        expect(f.auto.load(group).state).toBe('stale');
        expect(f.store.entries<any>(f.binding, 'membership_plan')[0]!.value.state).toBe('cancelled');
        expect(f.logs).toContain('add_auto_error_upgrade_required');
        expect(f.logs.join()).not.toContain('PRIVATE_NAME_SENTINEL'); return;
      }
      const status = (await request('trusted_add_approve', approvalRequest)).body;
      expect(status.state).toBe('staging');
      expect((await request('trusted_add_approve', approvalRequest)).body.plan_id).toBe(status.plan_id);
      plan = m.plan(status.plan_id);
      expect(f.store.get(f.binding, 'staged_key', plan.plan_id)).not.toBeNull();
      expect(f.store.entries(f.binding, 'membership_plan')).toHaveLength(1);
      expect(f.logs).toContain('add_auto.plan.ok'); expect(f.logs.join()).not.toContain('PRIVATE_NAME_SENTINEL');
    } else {
      f.pairing.code.approve(f.a.device.id, approvalRequest);
      plan = m.prepare(f.a.device.id, prepare);
      expect(() => m.stageConnector(plan.plan_id)).toThrow('unavailable');
      await c.metadata(f.auto); m.stageConnector(plan.plan_id);
    }
    for (const peer of [f.a, ...f.peers]) {
      const body = { plan_id: plan.plan_id, binding: f.binding, next_epoch: 2, previous: r6.codeHash(f.list), endpoint_id: peer.device.id, key_id: id(), enc_key: hex(publicKey('X25519', random(32))) };
      m.propose(peer.device.id, plan.plan_id, { body, signature: hex(sign(peer.signing, cat(domain('key-proposal'), C(body)))) });
    }
    await c.metadata(f.auto);
    const current = m.plan(plan.plan_id), rotated = [f.self.device, ...f.list.body.devices].map(d => {
      const q = current.proposals.find(p => p.body.endpoint_id === d.id).body; return { ...d, key_id: q.key_id, enc_key: q.enc_key };
    });
    const successor = signList({ ...f.list.body, epoch: 2, previous: r6.codeHash(f.list), connector: rotated[0]!, devices: [...rotated.slice(1), f.b.device].sort((a,b) => a.id.localeCompare(b.id)) }, 'owner', f.owner);
    m.commit(plan.plan_id, successor, f.a.device.id);
    expect(f.auto.load(group).state).toBe('committed'); expect(f.store.entries(f.binding, 'auto_event')).toHaveLength(0);
    const snapshot = f.store.get<any>(f.binding, 'auto_legacy_snapshot', group)!;
    c.close(); f.restart(); f.auto.configure(false, false, true); await connect(false);
    await c.legacyRequest(f.auto, group, { type: 'add_code_plan_register', route: snapshot.plan });
    const body = { extension: version.extension, revision: 6, binding: f.binding, pair_id: pair, offer_hash: r6.codeHash(offer), plan_id: plan.plan_id,
      plan_binding_hash: snapshot.plan.plan_binding_hash, predecessor_epoch: 1, predecessor_hash: r6.codeHash(f.list), device_id: f.a.device.id, request_id: id(), recipient: 'predecessor' };
    const job = { kind: 'terminal', endpoint: f.a.device.id, request: { type: 'add_terminal_fetch', request: r6.signCodeMessage('survivor-evidence-request', body, f.a.signing) } };
    const response = f.auto.legacyRead(group, job);
    await c.legacyRequest(f.auto, group, { type: 'add_code_read_result', request_id: body.request_id, response });
    const changed = structuredClone(snapshot.plan); changed.survivors[0].proposal_key = 'ff'.repeat(32);
    await expect(c.legacyRequest(f.auto, group, { type: 'add_code_plan_register', route: changed })).rejects.toThrow();
    expect(seen).toContain('add_code_status_register'); expect(seen).toContain('add_code_plan_register');
    expect(f.auto.load(group).context?.selected_revision).toBe(6);
  } finally { c?.close(); await client?.close(); await host?.close(); f.db.close(); rmSync(root, { recursive: true, force: true }); }
}, 15000);
