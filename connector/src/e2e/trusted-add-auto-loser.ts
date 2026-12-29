// SPDX-License-Identifier: MIT
// Pure round-8 bytes. Durable selection, deadlines and diagnostics belong to
// TrustedAddAutoSessions; no crypto completion chooses a reservation here.
import { C, cat, dh, equal, expand, extract, hex, hmac, hpkeOpen, hpkeSeal, publicKey, sha, unhex } from './crypto';
import { exact, padded, unpad } from './wire';
import * as r7 from './trusted-add-auto-wire';
import * as adapter from './trusted-add-auto-adapter-wire';
import { codeHash as hash } from './trusted-add-code-wire';
import type { Body } from './trusted-add-auto-wire';
const same = (a: unknown, b: unknown) => { if (!equal(C(a), C(b))) throw Error('scope_mismatch'); };

export function ticketFence(route: Body, entries: Body[]) {
  adapter.checkGroupRoute(route);
  if (entries.length > 30) throw Error('limit_exceeded');
  const identities = new Set<string>(), hashes = new Set<string>();
  for (const [i, entry] of entries.entries()) {
    adapter.checkFrame({ type: 'add_auto_ticket_packets', group_id: route.group_id, after: i, next: i + 1, more: false, packets: [entry] });
    same(entry.admission, i + 1); same(entry.packet_hash, hash(entry.packet));
    const slot = entry.revision === 7 ? route.r7 : route.r6;
    same([entry.packet.header.ticket_id, entry.packet.header.origin], [slot.ticket_id, slot.header.origin]);
    const identity = `${entry.packet.header.ticket_id}:${entry.packet.header.request_id}`;
    if (identities.has(identity) || hashes.has(entry.packet_hash)) throw Error('idempotency_conflict');
    identities.add(identity); hashes.add(entry.packet_hash);
  }
  return { type: 'add_auto_ticket_fenced', group_id: route.group_id, route_hash: hash(route), through: entries.length,
    inbox_hash: hash(entries.map(({ admission, revision, packet_hash }) => ({ admission, revision, packet_hash }))) };
}
export function checkTicketFence(route: Body, fence: Body, entries: Body[]) {
  adapter.checkFrame(fence); same(fence, ticketFence(route, entries));
}
export function checkTicketRefusal(value: Body) {
  exact(value, ['body', 'auth']); r7.bytes(value.auth, 32);
  exact(value.body, [...Object.keys(r7.MODE), 'group_id', 'request_id', 'ticket_hash', 'packet_hash', 'device', 'state', 'reason']);
  const { packet_hash, state, reason, ...scope } = value.body;
  r7.checkBody('ticket-request', { ...scope, origin: 'https://refusal.invalid', ticket_id: '00'.repeat(16), issued: 1, expires: 2 });
  r7.bytes(packet_hash, 32);
  if (state !== 'refused' || reason !== 'pair_used') throw Error('invalid_shape');
  if (C(value).length > 2048) throw Error('limit_exceeded');
}
export function refusalKey(seed: Uint8Array, peerKey: string, ticket: Body, packetHash: string) {
  r7.bytes(peerKey, 32); r7.bytes(packetHash, 32); r7.checkBody('ticket', ticket);
  const z = dh(seed, unhex(peerKey)); let prk: Uint8Array | undefined;
  try {
    prk = extract(sha(cat(r7.A7('ticket-refusal-salt'), unhex(hash(ticket)))), z);
    return expand(prk, cat(r7.A7('ticket-refusal-key'), unhex(packetHash)), 32);
  } finally { z.fill(0); prk?.fill(0); }
}
export function ticketRefusal(ticket: Body, packetHash: string, request: Body, bootstrapSeed: Uint8Array) {
  same(hex(publicKey('X25519', bootstrapSeed)), ticket.bootstrap_enc);
  const body = { ...r7.MODE, group_id: ticket.group_id, request_id: request.body.request_id, ticket_hash: hash(ticket),
    packet_hash: packetHash, device: request.body.device, state: 'refused', reason: 'pair_used' };
  const key = refusalKey(bootstrapSeed, body.device.enc_key, ticket, packetHash);
  try { const value = { body, auth: hex(hmac(key, cat(r7.A7('ticket-refusal-auth'), C(body)))) }; checkTicketRefusal(value); return value; }
  finally { key.fill(0); }
}
export function sealTicketRefusal(group: string, entry: Body, ticket: Body, request: Body, seed: Uint8Array) {
  const plain = padded(ticketRefusal(ticket, entry.packet_hash, request, seed), 32768);
  const ctx = r7.ticketHpkeContext('result', hash(ticket), entry.packet.header);
  try {
    const seal = hpkeSeal(unhex(request.body.device.enc_key), ctx.info, ctx.aad, plain);
    const frame = { type: 'add_auto_ticket_refusal', group_id: group, packet_hash: entry.packet_hash,
      packet: { header: entry.packet.header, enc: hex(seal.enc), ciphertext: hex(seal.ct) } };
    adapter.checkFrame(frame); return frame;
  } finally { plain.fill(0); }
}
// A caller must durably fence its local operation generation before projecting
// this verified value as terminal or erasing provisional authority.
export function openTicketRefusal(packet: Body, ticket: Body, savedPacket: Body, request: { body: Body; signature: string }, deviceSeed: Uint8Array) {
  r7.checkPacket(packet, 'result'); r7.checkPacket(savedPacket, 'request'); r7.signedShape('ticket-request', request);
  same(hex(publicKey('X25519', deviceSeed)), request.body.device.enc_key); same(packet.header, savedPacket.header);
  const b = request.body;
  same(packet.header, { ...r7.MODE, group_id: b.group_id, origin: b.origin, ticket_id: b.ticket_id, request_id: b.request_id });
  same([b.group_id, b.origin, b.ticket_id, b.ticket_hash, b.issued, b.expires], [ticket.group_id, ticket.origin, ticket.ticket_id, hash(ticket), ticket.issued, ticket.expires]);
  const ctx = r7.ticketHpkeContext('result', hash(ticket), packet.header);
  const bytes = hpkeOpen(deviceSeed, unhex(packet.enc), ctx.info, ctx.aad, unhex(packet.ciphertext));
  let value: Body;
  try { value = unpad(bytes); } finally { bytes.fill(0); }
  checkTicketRefusal(value);
  same(value.body, { ...r7.MODE, group_id: ticket.group_id, request_id: b.request_id, ticket_hash: hash(ticket), packet_hash: hash(savedPacket), device: b.device, state: 'refused', reason: 'pair_used' });
  const key = refusalKey(deviceSeed, ticket.bootstrap_enc, ticket, hash(savedPacket));
  try { if (!equal(unhex(value.auth), hmac(key, cat(r7.A7('ticket-refusal-auth'), C(value.body))))) throw Error('invalid_proof'); }
  finally { key.fill(0); }
  return value;
}
