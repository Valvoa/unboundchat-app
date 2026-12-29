// SPDX-License-Identifier: MIT
// Public counterfactual cancellation/expiry executions, not two outcomes in a
// single production journal. All older successful enrollment bytes are inputs.
import { C, hex, unhex, publicKey, hpkeSeal, cat } from './crypto';
import { padded } from './protocol';
import * as r7 from './trusted-add-auto';
import * as terminal from './trusted-add-auto-terminal';
import type { Body } from './trusted-add-auto';

export async function buildTerminalVectors(originalRoute: Body, v: Body) {
  const seed = '9e'.repeat(32), verification_key = hex(await publicKey('Ed25519', unhex(seed)));
  const ticket = { ...v.ticket, ticket_id: await terminal.terminalTicketId(v.ticket.group_id, v.ticket.origin, verification_key) };
  const route = { ...originalRoute, r7: { ...originalRoute.r7, ticket_id: ticket.ticket_id } };
  const body = { ...v.ticket_request.body, ticket_id: ticket.ticket_id, ticket_hash: await r7.hash(ticket) };
  const proof = await r7.ticketProof(ticket.ticket_key, body);
  const request = await r7.signMessage('ticket-request', body, unhex(v.seeds.device), proof);
  const oldPacket = v.hpke.find((h: Body) => h.id === 'ticket_request').packet;
  const header = { ...oldPacket.header, ticket_id: ticket.ticket_id };
  const ctx = r7.ticketHpkeContext('request', await r7.hash(ticket), header);
  const sealed = await hpkeSeal(unhex(ticket.bootstrap_enc), ctx.info, ctx.aad, padded({ ...request, proof }, 4096), unhex('9f'.repeat(32)));
  const packet = { header, enc: hex(sealed.enc), ciphertext: hex(sealed.ct) };
  const anchor = await terminal.saveTerminalAnchor(ticket, packet);
  const encoded = async (value: Body) => ({ value, canonical: hex(C(value)), hash: await r7.hash(value) });
  const fenceRequest = { type: 'add_auto_terminal_fence', group_id: route.group_id, route_hash: await r7.hash(route) };
  const fence = await terminal.terminalFence(route, { through: 0, inbox_hash: await r7.hash([]) });
  const nonemptyFence = await terminal.terminalFence(route, { through: 1, inbox_hash: await r7.hash([
    { admission: 1, revision: 7, packet_hash: anchor.packet_hash }]) });
  const scenarios: Body[] = [];
  for (const state of ['cancelled', 'expired'] as const) {
    const now = state === 'cancelled' ? v.now : ticket.expires;
    const notice = await terminal.prepareTerminalNotice(ticket, unhex(seed), state, now);
    const journal = await terminal.terminalTransaction({ generation: 9, state: 'live', notice: null,
      group_id: ticket.group_id, ticket_hash: await r7.hash(ticket), disposition: 'undecided',
      admission_count: 0, reservation: null, context: null, packet_work: 0, packet_outcomes: [] }, notice, 9);
    await terminal.releaseTerminalNotice(journal, route, fence, 9);
    const store = { type: 'add_auto_group_terminal', group_id: route.group_id, route_hash: await r7.hash(route), notice };
    const ack = { type: 'add_auto_group_terminal_stored', group_id: route.group_id, route_hash: store.route_hash, notice_hash: await r7.hash(notice) };
    await terminal.checkTerminalStore(route, store, now, fence);
    const response = await terminal.terminalResponse(notice, packet, now);
    const verified = await terminal.verifyGroupTerminal(response, anchor);
    scenarios.push({ state, now, notice: await encoded(notice), store: await encoded(store), ack: await encoded(ack),
      response: await encoded(response), signature_input: hex(cat(r7.A7('group-terminal'), C(notice.body))),
      journal, projection: terminal.projectGroupTerminal(verified, 9, 9, 'unresolved') });
  }
  return { seed, verification_key, ticket, route, request, proof,
    fence_request: await encoded(fenceRequest), fence: await encoded(fence),
    nonempty_fence: await encoded(nonemptyFence),
    record: await r7.sealRecord(v.code, ticket, unhex('a0'.repeat(12))), anchor, scenarios,
    id_input: hex(cat(r7.A7('terminal-ticket-id'), C({ ...r7.MODE, group_id: ticket.group_id, origin: ticket.origin, verification_key }))),
    admission_count: 0, context: null, reservation: null, hosted_qualified: false,
    milestones: ['saved_ticket_and_anchor', 'terminal_notice_and_erasure_journal', 'keyless_mirror', 'verified_terminal_projection'] };
}
