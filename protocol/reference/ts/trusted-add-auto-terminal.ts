// SPDX-License-Identifier: MIT
// Adapter-only group-terminal observation. No ticket admission, secret recovery,
// membership authority, I/O or telemetry. Adapters own the winner-first durable
// transition and report every thrown failure at their diagnostic boundary.
import { C, cat, hex, unhex, sha, publicKey, sign, verify } from './crypto';
import { exact } from './protocol';
import * as r7 from './trusted-add-auto';
import * as adapter from './trusted-add-auto-adapter';
import type { Body } from './trusted-add-auto';

const same = (a: unknown, b: unknown) => { if (hex(C(a)) !== hex(C(b))) throw Error('scope_mismatch'); };
const uint = (v: number) => { if (!Number.isSafeInteger(v) || Object.is(v, -0) || v < 0) throw Error('invalid_shape'); };
export const TERMINAL_GRACE = 600000;
export const TERMINAL_DISPOSITION = 'no_admissions';

/** A fresh independent signing seed supplies this pseudorandom 128-bit ID.
 * This issuance constraint changes no frozen Ticket schema or constructor. */
export async function terminalTicketId(groupId: string, origin: string, verificationKey: string) {
  r7.bytes(verificationKey, 32);
  const scope = { ...r7.MODE, group_id: groupId, origin, verification_key: verificationKey };
  r7.checkBody('hpke-header', { ...r7.MODE, group_id: groupId, origin, ticket_id: '00'.repeat(16), request_id: '00'.repeat(16) });
  return hex((await sha(cat(r7.A7('terminal-ticket-id'), C(scope)))).slice(0, 16));
}

export function checkTerminalNotice(notice: Body) {
  exact(notice, ['body', 'verification_key', 'signature']);
  r7.bytes(notice.verification_key, 32); r7.bytes(notice.signature, 64);
  const b = notice.body;
  exact(b, [...Object.keys(r7.MODE), 'group_id', 'origin', 'ticket_id', 'ticket_hash', 'issued', 'expires', 'disposition', 'state', 'reason']);
  const { ticket_hash, issued, expires, disposition, state, reason, ...header } = b;
  same(disposition, TERMINAL_DISPOSITION);
  r7.checkBody('hpke-header', { ...header, request_id: '00'.repeat(16) });
  r7.bytes(ticket_hash, 32); r7.lifetime({ issued, expires });
  if (!(state === 'cancelled' && reason === 'user_cancelled' || state === 'expired' && reason === 'pair_expired')) throw Error('invalid_shape');
  if (C(notice).length > 2048) throw Error('limit_exceeded');
}

export async function verifyTerminalNotice(notice: Body) {
  checkTerminalNotice(notice);
  const b = notice.body;
  same(b.ticket_id, await terminalTicketId(b.group_id, b.origin, notice.verification_key));
  if (!await verify(unhex(notice.verification_key), cat(r7.A7('group-terminal'), C(b)), unhex(notice.signature))) throw Error('invalid_signature');
}

/** Preparation is not an authoritative outcome. The caller MUST recheck the
 * durable commit winner/generations after this await in its terminal transaction. */
export async function prepareTerminalNotice(ticket: Body, seed: Uint8Array, state: 'cancelled' | 'expired', now: number) {
  r7.checkBody('ticket', ticket); uint(now);
  if (now < ticket.issued || state === 'cancelled' && now >= ticket.expires || state === 'expired' && now < ticket.expires) throw Error('pair_expired');
  const verification_key = hex(await publicKey('Ed25519', seed));
  same(ticket.ticket_id, await terminalTicketId(ticket.group_id, ticket.origin, verification_key));
  const body = { ...r7.MODE, group_id: ticket.group_id, origin: ticket.origin, ticket_id: ticket.ticket_id,
    ticket_hash: await r7.hash(ticket), issued: ticket.issued, expires: ticket.expires, disposition: TERMINAL_DISPOSITION,
    state, reason: state === 'cancelled' ? 'user_cancelled' : 'pair_expired' };
  const notice = { body, verification_key, signature: hex(await sign(seed, cat(r7.A7('group-terminal'), C(body)))) };
  checkTerminalNotice(notice); return notice;
}

function noPacketOutcomes(saved: Body) {
  if (saved.admission_count !== 0 || saved.reservation !== null || saved.context !== null || saved.packet_work !== 0 || !Array.isArray(saved.packet_outcomes) ||
      saved.packet_outcomes.length !== 0) throw Error('packet_outcome_exists');
}

/** C records even an invalid admitted packet before asynchronous processing.
 * This irreversible branch is checked again by every result/reservation commit. */
export function packetDispositionTransaction(saved: Body, admissionCount: number, expectedGeneration: number) {
  uint(admissionCount);
  if (saved.generation !== expectedGeneration) throw Error('receipt_mismatch');
  if (saved.state !== 'live' || saved.notice || !['undecided', 'packet_outcomes'].includes(saved.disposition)) throw Error('packet_outcome_exists');
  if (!Number.isSafeInteger(saved.admission_count) || admissionCount < 1 || admissionCount > 30 ||
      admissionCount < saved.admission_count) throw Error('invalid_shape');
  return { ...saved, disposition: 'packet_outcomes', admission_count: admissionCount, erase_terminal_key: true };
}

/** Pure C transaction decision. The prepared notice is private until the empty
 * terminal fence is verified. C irrevocably forbids all packet processing before
 * erasure, even if a malicious R later lies about its own admission snapshot. */
export async function terminalTransaction(saved: Body, prepared: Body, expectedGeneration: number) {
  await verifyTerminalNotice(prepared);
  same([saved.group_id, saved.ticket_hash], [prepared.body.group_id, prepared.body.ticket_hash]);
  if (saved.generation !== expectedGeneration) throw Error('receipt_mismatch');
  if (saved.state === 'committed') throw Error('outcome_committed');
  noPacketOutcomes(saved);
  if (saved.notice) {
    same(saved.disposition, TERMINAL_DISPOSITION);
    if (hex(C(saved.notice)) !== hex(C(prepared))) throw Error('idempotency_conflict');
    return structuredClone(saved);
  }
  if (saved.state !== 'live') throw Error('unavailable');
  if (saved.disposition !== 'undecided') throw Error('packet_outcome_exists');
  return { ...saved, disposition: TERMINAL_DISPOSITION, state: prepared.body.state,
    notice: structuredClone(prepared), positive_work: false, erase: true };
}

/** R's transaction uses the retained lifetime high-water/hash, never current
 * queue length (which may already be zero after Close/expiry). Same admission
 * latch as TicketFence; this operation also works in recovery through grace. */
export async function terminalFence(route: Body, summary: Body) {
  adapter.checkGroupRoute(route); exact(summary, ['through', 'inbox_hash']);
  const frame = { type: 'add_auto_terminal_fenced', group_id: route.group_id,
    route_hash: await r7.hash(route), ...summary };
  adapter.checkFrame(frame);
  if (summary.through === 0) same(summary.inbox_hash, await r7.hash([]));
  return frame;
}

async function emptyTerminalFence(route: Body, fence: Body) {
  adapter.checkFrame(fence); same(fence.type, 'add_auto_terminal_fenced');
  same([fence.group_id, fence.route_hash], [route.group_id, await r7.hash(route)]);
  if (fence.through !== 0) throw Error('packet_outcome_exists');
  same(fence.inbox_hash, await r7.hash([]));
}

/** Keyless release only after correlated current-generation empty-fence ACK.
 * Production owns the durable RPC/fence journal and release transaction. */
export async function releaseTerminalNotice(saved: Body, route: Body, fence: Body, expectedGeneration: number) {
  if (saved.generation !== expectedGeneration) throw Error('receipt_mismatch');
  noPacketOutcomes(saved); same(saved.disposition, TERMINAL_DISPOSITION);
  await verifyTerminalNotice(saved.notice);
  same([saved.group_id, saved.ticket_hash, saved.state],
    [saved.notice.body.group_id, saved.notice.body.ticket_hash, saved.notice.body.state]);
  const b = saved.notice.body;
  same([b.group_id, b.origin, b.ticket_id, b.issued, b.expires],
    [route.group_id, route.r7.header.origin, route.r7.ticket_id, route.issued, route.expires]);
  await emptyTerminalFence(route, fence);
  if (saved.generation !== expectedGeneration) throw Error('receipt_mismatch');
  noPacketOutcomes(saved); same(saved.disposition, TERMINAL_DISPOSITION);
  return structuredClone(saved.notice);
}

/** This public, immutable journal is saved with selection before submission.
 * Retain the exact opaque request for bounded observation, never for positive
 * replay after local rejection. No ticket_key, skT, pair secret or code survives. */
export async function saveTerminalAnchor(ticket: Body, packet: Body) {
  r7.checkBody('ticket', ticket); r7.checkPacket(packet, 'request');
  const h = packet.header;
  same([h.group_id, h.origin, h.ticket_id], [ticket.group_id, ticket.origin, ticket.ticket_id]);
  return { packet: structuredClone(packet), packet_hash: await r7.hash(packet), ticket_hash: await r7.hash(ticket),
    issued: ticket.issued, expires: ticket.expires };
}

export function checkTerminalResult(result: Body) {
  exact(result, ['type', 'packet_hash', 'header', 'notice']);
  same(result.type, 'add_auto_ticket_terminal'); r7.bytes(result.packet_hash, 32);
  r7.checkBody('hpke-header', result.header); checkTerminalNotice(result.notice);
  const b = result.notice.body, h = result.header;
  same([h.group_id, h.origin, h.ticket_id], [b.group_id, b.origin, b.ticket_id]);
  if (C(result).length > 4096) throw Error('limit_exceeded');
}

export async function checkTerminalStore(route: Body, store: Body, now: number, fence: Body) {
  exact(store, ['type', 'group_id', 'route_hash', 'notice']);
  same(store.type, 'add_auto_group_terminal'); r7.bytes(store.group_id, 16); r7.bytes(store.route_hash, 32);
  if (C(store).length > 4096) throw Error('limit_exceeded');
  await verifyTerminalNotice(store.notice);
  await emptyTerminalFence(route, fence);
  const b = store.notice.body;
  same([store.group_id, store.route_hash, b.group_id, b.origin, b.ticket_id, b.issued, b.expires],
    [route.group_id, await r7.hash(route), route.group_id, route.r7.header.origin, route.r7.ticket_id, route.issued, route.expires]);
  uint(now);
  if (now >= route.expires + TERMINAL_GRACE) throw Error('unavailable');
  if (now < route.issued || b.state === 'expired' && now < route.expires) throw Error('pair_expired');
}

export function cacheTerminal(saved: Body | null, next: Body) {
  checkTerminalNotice(next);
  if (saved && hex(C(saved)) !== hex(C(next))) throw Error('idempotency_conflict');
  return structuredClone(next);
}

export function terminalWaitDeadline(expires: number, now: number, waitMs: number) {
  uint(expires); uint(now); uint(waitMs); uint(expires + TERMINAL_GRACE);
  if (waitMs > 25000) throw Error('invalid_shape');
  if (now >= expires + TERMINAL_GRACE) throw Error('unavailable');
  return Math.min(now + waitMs, expires + TERMINAL_GRACE);
}

/** R wraps its one group certificate for the exact opaque submitted packet.
 * The wrapper is correlation, not a signed assertion of admission/participation. */
export async function terminalResponse(notice: Body, packet: Body, now: number) {
  checkTerminalNotice(notice); r7.checkPacket(packet, 'request');
  terminalWaitDeadline(notice.body.expires, now, 0);
  const result = { type: 'add_auto_ticket_terminal', packet_hash: await r7.hash(packet), header: packet.header, notice };
  checkTerminalResult(result); return structuredClone(result);
}

/** Works after both C and B erased all bearer/HPKE private material. A network
 * response at/after grace has no delivery promise; saved evidence verifies locally. */
export async function verifyGroupTerminal(result: Body, anchor: Body) {
  checkTerminalResult(result);
  exact(anchor, ['packet', 'packet_hash', 'ticket_hash', 'issued', 'expires']);
  r7.checkPacket(anchor.packet, 'request'); r7.bytes(anchor.packet_hash, 32); r7.bytes(anchor.ticket_hash, 32);
  r7.lifetime({ issued: anchor.issued, expires: anchor.expires });
  same(anchor.packet_hash, await r7.hash(anchor.packet));
  same(result.packet_hash, anchor.packet_hash); same(result.header, anchor.packet.header);
  const b = result.notice.body;
  same([b.ticket_hash, b.issued, b.expires], [anchor.ticket_hash, anchor.issued, anchor.expires]);
  await verifyTerminalNotice(result.notice);
  return result.notice;
}

export type PacketDisposition = 'unresolved' | 'admitted' | 'reserved' | 'refused' | 'committed';
export function projectGroupTerminal(verified: Body, currentGeneration: number, responseGeneration: number,
  disposition: PacketDisposition) {
  checkTerminalNotice(verified);
  if (currentGeneration !== responseGeneration) throw Error('receipt_mismatch');
  if (disposition !== 'unresolved') throw Error('packet_outcome_exists');
  return { state: verified.body.state, reason: verified.body.reason, terminal: true, member: false };
}

/** Each failed positive phase must yield to bounded observation; a rejection
 * fence forbids positive replay irrespective of missing context/evidence. */
export function reconciliationAction(context: boolean, positiveFailed: boolean, rejected: boolean) {
  return positiveFailed || rejected ? context ? 'observe_status' : 'observe_terminal' : 'advance_live';
}
