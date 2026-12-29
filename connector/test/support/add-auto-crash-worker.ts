// SPDX-License-Identifier: MIT
// Abrupt subprocess death exercises SQLite rollback and committed replay.
// Inputs remain in a private worktree-local fixture; output is codes/counts only.
import { Database } from 'bun:sqlite';
import { E2EStore } from '../../src/e2e/store';
import { loadIdentity, PairingSessions } from '../../src/e2e/pairing';
import { MembershipManager } from '../../src/e2e/membership';
import { MailboxTrustedAddAutoChannel } from '../../src/e2e/trusted-add-auto-channel';
import * as r7 from '../../src/e2e/trusted-add-auto-wire';
import { ticketPage } from '../../src/e2e/trusted-add-auto-adapter-wire';
import { codeHash } from '../../src/e2e/trusted-add-code-wire';
import { redeem } from './add-auto-fixture';
import { unhex } from '../../src/e2e/crypto';
const input = await Bun.file(process.argv[2]!).json();
const db = new Database(input.path), store = new E2EStore(db, unhex(input.key));
const self = loadIdentity(store, input.binding), clock = { id: input.clock, now: () => input.mono };
const pairing = new PairingSessions(store, input.binding, self, () => input.now, () => {}, clock);
pairing.auto.configure(true, true);
const membership = new MembershipManager(store, input.binding, self, pairing);
const die = () => { process.kill(process.pid, 'SIGKILL'); };
if (input.fault === 'durable' || input.fault?.startsWith('durable:')) {
  const target = input.fault === 'durable' ? null : input.fault.slice('durable:'.length);
  let depth = 0, writes = 0; const transaction = store.transaction.bind(store), put = store.put.bind(store), remove = store.remove.bind(store);
  store.put = (...args) => { put(...args); if (!target || args[1] === target) { writes++; if (!depth) die(); } };
  store.remove = (...args) => { remove(...args); if (!target || args[1] === target) { writes++; if (!depth) die(); } };
  store.transaction = fn => {
    const before = writes; depth++; let result;
    try { result = transaction(fn); } finally { depth--; }
    if (depth === 0 && writes > before) die();
    return result;
  };
} else if (input.fault) {
  const put = store.put.bind(store), remove = store.remove.bind(store);
  store.put = (binding, kind, id, value) => { put(binding, kind, id, value); if (kind === input.fault) die(); };
  store.remove = (binding, kind, id) => { remove(binding, kind, id); if (kind === input.fault) die(); };
}
const a = input.args;
switch (input.operation) {
  case 'race': {
    process.stdout.write('ready\n');
    await Bun.stdin.text();
    try { redeem(pairing.auto, a.group, a.revision, a.packet); process.stdout.write('won\n'); }
    catch (error) {
      if (!(error instanceof Error) || !['pair_used', 'upgrade_required'].includes(error.message)) throw Error('unexpected_race_outcome');
      process.stdout.write('lost\n');
    }
    break;
  }
  case 'register':
  case 'delivery': {
    const group = store.entries<any>(input.binding, 'auto_group')[0]!.value, group_id = group.route.group_id;
    const channel = new MailboxTrustedAddAutoChannel(async outer => {
      if (outer.type === 'add_auto_subscribe') { channel.receive(r7.RELAY_READY); return; }
      if (outer.type === 'add_auto_work_subscribe') { channel.receive({ type: 'add_auto_work_ready', request_id: outer.request_id }); return; }
      const frame = outer.frame; let response;
      switch (frame.type) {
        case 'add_auto_packet_probe': response = { type: 'add_auto_packet_ready', revision: 7 }; break;
        case 'add_auto_packet_poll': response = { type: 'add_auto_packet_jobs', group_id, after: frame.after, next: frame.after, more: false, jobs: [] }; break;
        case 'add_auto_terminal_probe': response = { type: 'add_auto_terminal_ready', revision: 7, disposition: 'no_admissions' }; break;
        case 'add_auto_group_register': response = { type: 'add_auto_group_registered', group_id, route_hash: codeHash(frame.route) }; break;
        case 'add_auto_context_register': response = { type: 'add_auto_context_registered', group_id, context_hash: codeHash(frame.context) }; break;
        case 'add_auto_plan_register': response = { type: 'add_auto_plan_registered', group_id, plan_id: frame.route.plan_id, route_hash: codeHash(frame.route) }; break;
        case 'add_auto_group_inspect': response = group.publication; break;
        case 'add_auto_notice': response = { type: 'add_auto_notice_stored', group_id, id: frame.envelope.header.id }; break;
        case 'add_auto_ticket_poll': response = ticketPage(frame, [{ admission: 1, revision: 7, packet_hash: codeHash(a.packet), packet: a.packet }]); break;
        case 'add_auto_ticket_result': response = { type: 'add_auto_ticket_result_stored', group_id, packet_hash: frame.packet_hash, request_id: frame.packet.header.request_id }; break;
        default: response = { type: 'add_auto_read_requests', channel: frame.channel, requests: [] };
      }
      channel.receive({ type: 'add_auto_rpc_result', request_id: outer.request_id, response });
    }, () => {});
    await channel.initialize(true, () => {});
    if (input.operation === 'register') await channel.metadata(pairing.auto); else await channel.synchronize(pairing.auto);
    channel.close(); break;
  }
  case 'fence': pairing.auto.configure(false, false); break;
  case 'offer': pairing.auto.offer(a.sender, a.body, 'wss://mail.test/e2e/v1'); break;
  case 'published': pairing.auto.published(a.group, a.body); break;
  case 'select-frozen': pairing.auto.selectFrozen(a.group, a.fence, a.entries); break;
  case 'redeem': redeem(pairing.auto, a.group, a.revision, a.packet); break;
  case 'pair': pairing.receive(a.pair, a.packet); break;
  case 'approve': pairing.auto.approve(a.sender, a.body); break;
  case 'prepare': membership.prepare(a.sender, a.body); break;
  case 'snapshot': pairing.auto.snapshotAck(a.kind, a.snapshot, a.hash); break;
  case 'stage': membership.stageConnector(a.plan); break;
  case 'propose': membership.propose(a.sender, a.plan, a.proposal); break;
  case 'bind': pairing.auto.bind(a.plan, a.list); break;
  case 'commit': membership.commit(a.plan, a.list, a.sender); break;
  case 'cancel': pairing.auto.cancel(a.sender, a.body); break;
  case 'withdraw': pairing.auto.withdrawPacket(a.group, a.request, a.entries); break;
  case 'read': await pairing.auto.readResult(a.job); break;
  case 'events': pairing.auto.queueEvents(self); break;
  case 'stored': pairing.auto.eventStored(a.envelope); break;
  case 'ack': store.applyAck(input.binding, a.sender, a.ack); break;
  default: throw Error('invalid_test_operation');
}
if (input.fault) die();
db.close();
