// SPDX-License-Identifier: MIT
// Pure round-8 admission/refusal constructions. Callers own durable transactions,
// trusted time, generation fences and diagnostic reporting; no runtime I/O here.
import { timingSafeEqual } from 'node:crypto';
import { C, cat, hex, unhex, sha, hmac, extract, expand, dh, publicKey, hpkeSeal, hpkeOpen, random } from './crypto';
import { exact, padded, unpad } from './protocol';
import * as r7 from './trusted-add-auto';
import * as adapter from './trusted-add-auto-adapter';
import type { Body } from './trusted-add-auto';

const same = (a: unknown, b: unknown) => { if (hex(C(a)) !== hex(C(b))) throw Error('scope_mismatch'); };

/** Entries must be the complete persisted inbox, not one page or caller claims.
 * R stores the returned ACK with the admission latch in one transaction. */
export async function ticketFence(route: Body, entries: Body[]) {
  adapter.checkGroupRoute(route);
  adapter.ticketPage({ type: 'add_auto_ticket_poll', group_id: route.group_id, after: 0, limit: 8 }, entries);
  const identities = new Set<string>();
  for (const [i, entry] of entries.entries()) {
    same(entry.admission, i + 1);
    same(entry.packet_hash, await r7.hash(entry.packet));
    const slot = entry.revision === 7 ? route.r7 : route.r6;
    same([entry.packet.header.ticket_id, entry.packet.header.origin], [slot.ticket_id, slot.header.origin]);
    const identity = `${entry.packet.header.ticket_id}:${entry.packet.header.request_id}`;
    if (identities.has(identity)) throw Error('idempotency_conflict');
    identities.add(identity);
  }
  const frame = { type: 'add_auto_ticket_fenced', group_id: route.group_id, route_hash: await r7.hash(route),
    through: entries.length, inbox_hash: await r7.hash(entries.map(({ admission, revision, packet_hash }) => ({ admission, revision, packet_hash }))) };
  adapter.checkFrame(frame); return frame;
}
export async function checkTicketFence(route: Body, fence: Body, entries: Body[]) {
  adapter.checkFrame(fence);
  same(fence, await ticketFence(route, entries));
}

export function checkTicketRefusal(value: Body) {
  exact(value, ['body', 'auth']); r7.bytes(value.auth, 32);
  exact(value.body, [...Object.keys(r7.MODE), 'group_id', 'request_id', 'ticket_hash', 'packet_hash', 'device', 'state', 'reason']);
  const { packet_hash, state, reason, ...scope } = value.body;
  // Reuse the frozen closed request validator for MODE/Device/hash/ID fields.
  r7.checkBody('ticket-request', { ...scope, origin: 'https://refusal.invalid', ticket_id: '00'.repeat(16), issued: 1, expires: 2 });
  r7.bytes(packet_hash, 32);
  if (state !== 'refused' || reason !== 'pair_used') throw Error('invalid_shape');
  if (C(value).length > 2048) throw Error('limit_exceeded');
}

async function refusalKey(privateSeed: Uint8Array, peerKey: string, ticket: Body, packetHash: string) {
  r7.bytes(peerKey, 32); r7.bytes(packetHash, 32); r7.checkBody('ticket', ticket);
  const salt = await sha(cat(r7.A7('ticket-refusal-salt'), unhex(await r7.hash(ticket))));
  return expand(await extract(salt, await dh(privateSeed, unhex(peerKey))), cat(r7.A7('ticket-refusal-key'), unhex(packetHash)), 32);
}
async function refusalAuth(key: Uint8Array, body: Body) {
  return hex(await hmac(key, cat(r7.A7('ticket-refusal-auth'), C(body))));
}

/** Verifies actual HPKE, MAC and B signature before returning a candidate. A
 * failed packet is merely invalid input; it cannot select or terminalize. */
export async function openAdmittedTicket(route: Body, entry: Body, ticket: Body, bootstrapSeed: Uint8Array, now: number) {
  await ticketFence(route, [{ ...entry, admission: 1 }]);
  if (entry.revision !== 7) throw Error('unsupported_version');
  same(hex(await publicKey('X25519', bootstrapSeed)), ticket.bootstrap_enc);
  same(ticket.group_id, route.group_id); same(entry.packet.header.ticket_id, ticket.ticket_id);
  const { ticket_id, ticket_key, bootstrap_enc, ...header } = ticket;
  same(header, route.r7.header);
  const ctx = r7.ticketHpkeContext('request', await r7.hash(ticket), entry.packet.header);
  const plaintext = unpad(await hpkeOpen(bootstrapSeed, unhex(entry.packet.enc), ctx.info, ctx.aad, unhex(entry.packet.ciphertext)));
  exact(plaintext, ['body', 'signature', 'proof']);
  const request = { body: plaintext.body, signature: plaintext.signature };
  await r7.verifyTicketRequest(request, plaintext.proof, ticket, now);
  const b = request.body;
  same(entry.packet.header, { ...r7.MODE, group_id: b.group_id, origin: b.origin, ticket_id: b.ticket_id, request_id: b.request_id });
  if (route.survivors.some((d: Body) => d.id === b.device.id)) throw Error('scope_mismatch');
  return request;
}

/** Called only for a different, genuinely admitted/validated request in the
 * frozen selection batch. Selection + all resulting seals commit together. */
export async function sealTicketRefusal(route: Body, fence: Body, entries: Body[], winnerHash: string, loserHash: string,
  ticket: Body, bootstrapSeed: Uint8Array, now: number, ephemeral = random(32)) {
  await checkTicketFence(route, fence, entries);
  if (winnerHash === loserHash || !entries.some(e => e.packet_hash === winnerHash)) throw Error('pair_used');
  const entry = entries.find(e => e.packet_hash === loserHash);
  if (!entry) throw Error('unavailable');
  const winning = entries.find(e => e.packet_hash === winnerHash)!;
  if (winning.revision === 7) await openAdmittedTicket(route, winning, ticket, bootstrapSeed, now);
  // A mixed r6 winning hash is a prevalidated coordinator input: its existing
  // r6 verifier and dual SAS state machine are outside this r7-only constructor.
  const request = await openAdmittedTicket(route, entry, ticket, bootstrapSeed, now);
  const body = { ...r7.MODE, group_id: ticket.group_id, request_id: request.body.request_id,
    ticket_hash: await r7.hash(ticket), packet_hash: loserHash, device: request.body.device, state: 'refused', reason: 'pair_used' };
  const plaintext = { body, auth: await refusalAuth(await refusalKey(bootstrapSeed, body.device.enc_key, ticket, loserHash), body) };
  checkTicketRefusal(plaintext);
  const ctx = r7.ticketHpkeContext('result', body.ticket_hash, entry.packet.header);
  const sealed = await hpkeSeal(unhex(body.device.enc_key), ctx.info, ctx.aad, padded(plaintext, 32768), ephemeral);
  const store = { type: 'add_auto_ticket_refusal', group_id: route.group_id, packet_hash: loserHash,
    packet: { header: entry.packet.header, enc: hex(sealed.enc), ciphertext: hex(sealed.ct) } };
  adapter.checkFrame(store); return { request, plaintext, store };
}

/** B does not need a winning offer, chain, nonce, Pair route or erased bearer
 * reconstruction. Authentication is relative to the ticket already selected. */
export async function openTicketRefusal(packet: Body, ticket: Body, savedRequestPacket: Body, request: Body, deviceSeed: Uint8Array) {
  r7.checkPacket(packet, 'result'); r7.checkPacket(savedRequestPacket, 'request'); r7.signedShape('ticket-request', request);
  same(hex(await publicKey('X25519', deviceSeed)), request.body.device.enc_key);
  same(packet.header, savedRequestPacket.header);
  const b = request.body;
  same(packet.header, { ...r7.MODE, group_id: b.group_id, origin: b.origin, ticket_id: b.ticket_id, request_id: b.request_id });
  same([b.group_id, b.origin, b.ticket_id, b.ticket_hash, b.issued, b.expires],
    [ticket.group_id, ticket.origin, ticket.ticket_id, await r7.hash(ticket), ticket.issued, ticket.expires]);
  const ctx = r7.ticketHpkeContext('result', await r7.hash(ticket), packet.header);
  const plain = unpad(await hpkeOpen(deviceSeed, unhex(packet.enc), ctx.info, ctx.aad, unhex(packet.ciphertext)));
  checkTicketRefusal(plain);
  const expected = { ...r7.MODE, group_id: ticket.group_id, request_id: b.request_id, ticket_hash: await r7.hash(ticket),
    packet_hash: await r7.hash(savedRequestPacket), device: b.device, state: 'refused', reason: 'pair_used' };
  same(plain.body, expected);
  const auth = await refusalAuth(await refusalKey(deviceSeed, ticket.bootstrap_enc, ticket, expected.packet_hash), plain.body);
  if (!timingSafeEqual(unhex(plain.auth), unhex(auth))) throw Error('invalid_proof');
  return plain;
}

/** R cannot decrypt/validate refusal semantics; current C is the trusted result
 * producer. This gate cannot register a losing Device as a reserved participant. */
export async function checkRefusalStore(route: Body, context: Body, fence: Body, entries: Body[], store: Body, now: number) {
  adapter.correlateSnapshots(route, context, null); adapter.checkFrame(store);
  same(store.type, 'add_auto_ticket_refusal'); same(store.group_id, route.group_id);
  await checkTicketFence(route, fence, entries);
  if (!Number.isSafeInteger(now) || now < 0 || now >= route.expires) throw Error('pair_expired');
  if (store.packet_hash === context.packet_hash) throw Error('pair_used');
  if (!entries.some(e => e.packet_hash === context.packet_hash && e.revision === context.selected_revision)) throw Error('unavailable');
  const admitted = entries.find(e => e.revision === 7 && e.packet_hash === store.packet_hash);
  if (!admitted) throw Error('unavailable');
  same(store.packet.header, admitted.packet.header);
}

/** Immutable relay cache entry. Storage commits ACK before waking waiters;
 * Close cannot delete these seals before expiry. Restoring uses saved bytes. */
export function cacheRefusal(saved: Body | null, next: Body) {
  adapter.checkFrame(next); same(next.type, 'add_auto_ticket_refusal');
  if (saved && hex(C(saved)) !== hex(C(next))) throw Error('idempotency_conflict');
  return structuredClone(next);
}

/** Pure B projection decision. The adapter commits evidence with its local
 * generation/rejection journal before ending waits or erasing provisional keys. */
export function projectTicketRefusal(verified: Body, activePacketHash: string, currentGeneration: number, responseGeneration: number) {
  checkTicketRefusal(verified);
  if (currentGeneration !== responseGeneration || verified.body.packet_hash !== activePacketHash) throw Error('receipt_mismatch');
  return { state: 'refused', reason: 'pair_used', terminal: true, member: false };
}

/** R7-only preparation cohort. A production coordinator also validates frozen
 * r6 requests with the existing r6 verifier before the same atomic transaction.
 * This returns transaction inputs, never commits a reservation or installs keys. */
export async function prepareR7TicketSelection(route: Body, fence: Body, entries: Body[], ticket: Body,
  bootstrapSeed: Uint8Array, now: number, candidateHash: string) {
  await checkTicketFence(route, fence, entries);
  r7.lifetime(ticket, now, 'self');
  same(hex(await publicKey('X25519', bootstrapSeed)), ticket.bootstrap_enc);
  const valid: Body[] = [], invalid: Body[] = [];
  for (const entry of entries) {
    if (entry.revision !== 7) throw Error('unsupported_version');
    try {
      const request = await openAdmittedTicket(route, entry, ticket, bootstrapSeed, now);
      valid.push({ entry, request });
    } catch (error) {
      // The pure verifier has no reporting side effects. Invalid dispositions
      // carry a fixed code for its owning adapter, never exception text.
      if (!(error instanceof Error)) throw error;
      invalid.push({ packet_hash: entry.packet_hash, code: 'invalid_proof' });
    }
  }
  if (!valid.length) throw Error('unavailable');
  same(candidateHash, valid[0].entry.packet_hash);
  const refusals: Body[] = [];
  for (const losing of valid.slice(1)) refusals.push((await sealTicketRefusal(route, fence, entries, candidateHash,
    losing.entry.packet_hash, ticket, bootstrapSeed, now)).store);
  return { candidate_hash: candidateHash, device: valid[0].request.body.device, fence: structuredClone(fence),
    dispositions: entries.map(entry => ({ admission: entry.admission, packet_hash: entry.packet_hash,
      state: entry.packet_hash === candidateHash ? 'winner' : invalid.some(i => i.packet_hash === entry.packet_hash) ? 'invalid' : 'refused' })),
    refusals, invalid };
}
