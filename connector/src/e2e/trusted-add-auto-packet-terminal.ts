// SPDX-License-Identifier: MIT
// Round-11 negative-only bytes. Callers own atomic winner/withdrawal checks,
// durable bounds, erasure and diagnostics. No frozen constructor is changed.
import { C, cat, hex, unhex, sha, hmac, publicKey, sign, verify } from './crypto';
import { exact } from './wire';
import * as r7 from './trusted-add-auto-wire';
import { terminalTicketId } from './trusted-add-auto-terminal';
import type { Body } from './trusted-add-auto-wire';
const hash = (v: unknown) => hex(sha(C(v)));
const same = (a: unknown, b: unknown) => { if (hex(C(a)) !== hex(C(b))) throw Error('scope_mismatch'); };
const scopeKeys = [...Object.keys(r7.MODE), 'group_id', 'origin', 'ticket_id', 'ticket_hash', 'issued', 'expires'];
function scope(b: Body) {
  const { ticket_hash, issued, expires, ...header } = b;
  r7.bytes(ticket_hash, 32); r7.lifetime({ issued, expires });
  r7.checkBody('hpke-header', { ...header, request_id: '00'.repeat(16) });
}
export function checkPacketAuthority(value: Body) {
  exact(value, ['body', 'verification_key', 'signature']); exact(value.body, [...scopeKeys, 'delegate_sign']);
  const { delegate_sign, ...b } = value.body; scope(b);
  r7.bytes(delegate_sign, 32); r7.bytes(value.verification_key, 32); r7.bytes(value.signature, 64);
}
export function verifyPacketAuthority(value: Body) {
  checkPacketAuthority(value); const b = value.body;
  same(b.ticket_id, terminalTicketId(b.group_id, b.origin, value.verification_key));
  if (!verify(unhex(value.verification_key), cat(r7.A7('packet-authority'), C(b)), unhex(value.signature))) throw Error('invalid_signature');
}
export function packetSigningSeed(fields: Body, identitySeed: Uint8Array) {
  exact(fields, scopeKeys); scope(fields);
  return hmac(identitySeed, cat(r7.A7('packet-terminal-key'), C(fields)));
}
export function packetAuthority(ticket: Body, seed: Uint8Array, identitySeed: Uint8Array) {
  r7.checkBody('ticket', ticket);
  const { group_id, origin, ticket_id, issued, expires } = ticket;
  const fields = { ...r7.MODE, group_id, origin, ticket_id, ticket_hash: hash(ticket), issued, expires };
  const scopedSeed = packetSigningSeed(fields, identitySeed);
  try {
    const body = { ...fields, delegate_sign: hex(publicKey('Ed25519', scopedSeed)) };
    const value = { body, verification_key: hex(publicKey('Ed25519', seed)), signature: hex(sign(seed, cat(r7.A7('packet-authority'), C(body)))) };
    verifyPacketAuthority(value); return value;
  } finally { scopedSeed.fill(0); }
}
export function withdrawalBody(packet: Body) {
  r7.checkPacket(packet, 'request'); return { header: packet.header, packet_hash: hash(packet) };
}
export function withdrawal(packet: Body, seed: Uint8Array) {
  return { packet, signature: hex(sign(seed, cat(r7.A7('packet-withdrawal'), C(withdrawalBody(packet))))) };
}
export function verifyWithdrawal(value: Body, key: string) {
  exact(value, ['packet', 'signature']); r7.bytes(value.signature, 64); r7.bytes(key, 32);
  if (!verify(unhex(key), cat(r7.A7('packet-withdrawal'), C(withdrawalBody(value.packet))), unhex(value.signature))) throw Error('invalid_signature');
}
export function checkPacketTerminal(value: Body) {
  exact(value, ['type', 'authority', 'body', 'signature']); same(value.type, 'add_auto_packet_terminal');
  checkPacketAuthority(value.authority); r7.bytes(value.signature, 64);
  exact(value.body, [...scopeKeys, 'header', 'packet_hash', 'disposition', 'state', 'reason']);
  const { header, packet_hash, disposition, state, reason, ...b } = value.body;
  scope(b); r7.checkBody('hpke-header', header); r7.bytes(packet_hash, 32); same(disposition, 'packet_noncommitted');
  const { delegate_sign, ...authorityScope } = value.authority.body; same(b, authorityScope);
  same([header.group_id, header.origin, header.ticket_id], [b.group_id, b.origin, b.ticket_id]);
  if (!(state === 'cancelled' && reason === 'user_cancelled' || state === 'expired' && reason === 'pair_expired')) throw Error('invalid_shape');
  if (C(value).length > 4096) throw Error('limit_exceeded');
}
export function packetTerminal(authority: Body, header: Body, packet_hash: string, state: 'cancelled'|'expired', seed: Uint8Array) {
  verifyPacketAuthority(authority); same(hex(publicKey('Ed25519', seed)), authority.body.delegate_sign);
  const { delegate_sign, ...scope } = authority.body;
  const body = { ...scope, header, packet_hash, disposition: 'packet_noncommitted', state, reason: state === 'cancelled' ? 'user_cancelled' : 'pair_expired' };
  const value = { type: 'add_auto_packet_terminal', authority, body, signature: hex(sign(seed, cat(r7.A7('packet-terminal'), C(body)))) };
  checkPacketTerminal(value); return value;
}
export function verifyPacketTerminal(value: Body, anchor?: Body) {
  checkPacketTerminal(value); verifyPacketAuthority(value.authority);
  if (!verify(unhex(value.authority.body.delegate_sign), cat(r7.A7('packet-terminal'), C(value.body)), unhex(value.signature))) throw Error('invalid_signature');
  if (anchor) {
    exact(anchor, ['packet', 'packet_hash', 'ticket_hash', 'issued', 'expires']);
    same(withdrawalBody(anchor.packet), { header: value.body.header, packet_hash: value.body.packet_hash });
    for (const k of ['packet_hash', 'ticket_hash', 'issued', 'expires']) same(value.body[k], anchor[k]);
  }
  return value.body;
}
