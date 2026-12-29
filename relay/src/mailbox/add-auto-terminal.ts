// SPDX-License-Identifier: MIT
import { MODE, P, mode, same, windowShape, type AutoPacket, type GroupRoute } from './add-auto-wire';
import { C, digest, exact, hexField, requireThat, unhex, utf8 } from './wire';

export interface GroupTerminal {
  body: typeof MODE & { group_id: string; origin: string; ticket_id: string; ticket_hash: string; issued: number; expires: number;
    disposition: 'no_admissions'; state: 'cancelled' | 'expired'; reason: 'user_cancelled' | 'pair_expired' };
  verification_key: string; signature: string;
}
export interface TerminalFenced { type: 'add_auto_terminal_fenced'; group_id: string; route_hash: string; through: number; inbox_hash: string }
const payload = (domain: string, value: unknown) => {
  const prefix = utf8(`UnboundChat/trusted_add_auto_v1/r7/${domain}\0`), body = C(value);
  const bytes = new Uint8Array(prefix.length + body.length); bytes.set(prefix); bytes.set(body, prefix.length); return bytes;
};
export async function terminalNotice(value: unknown, route: GroupRoute): Promise<GroupTerminal> {
  exact(value, ['body', 'verification_key', 'signature']); hexField(value.verification_key, 32); hexField(value.signature, 64);
  exact(value.body, [...P, 'origin', 'ticket_id', 'ticket_hash', 'issued', 'expires', 'disposition', 'state', 'reason']);
  mode(value.body); const b = value.body; windowShape(b as GroupTerminal['body']); hexField(b.ticket_id,16); hexField(b.ticket_hash,32);
  requireThat(b.disposition === 'no_admissions' && (b.state === 'cancelled' && b.reason === 'user_cancelled' || b.state === 'expired' && b.reason === 'pair_expired'));
  same([b.group_id,b.origin,b.ticket_id,b.issued,b.expires], [route.group_id,route.r7.header.origin,route.r7.ticket_id,route.issued,route.expires], 'scope_mismatch');
  requireThat(C(value).length <= 2048, 'limit_exceeded', 413);
  const committed = await digest(payload('terminal-ticket-id', { ...MODE, group_id: b.group_id, origin: b.origin, verification_key: value.verification_key }));
  same(b.ticket_id, committed.slice(0,32), 'scope_mismatch');
  const key = await crypto.subtle.importKey('raw', unhex(value.verification_key), 'Ed25519', false, ['verify']);
  requireThat(await crypto.subtle.verify('Ed25519', key, unhex(value.signature), payload('group-terminal', b)), 'invalid_signature');
  return value as unknown as GroupTerminal;
}
export function terminalResult(notice: GroupTerminal, packet: Pick<AutoPacket,'header'>, hash: string) {
  return { type: 'add_auto_ticket_terminal', packet_hash: hash, header: packet.header, notice };
}

export interface PacketTerminal {
  type: 'add_auto_packet_terminal';
  authority: { body: Omit<GroupTerminal['body'], 'disposition'|'state'|'reason'> & { delegate_sign: string }; verification_key: string; signature: string };
  body: Omit<GroupTerminal['body'], 'disposition'> & { header: AutoPacket['header']; packet_hash: string; disposition: 'packet_noncommitted' };
  signature: string;
}
/** Verify both domain-restricted signatures before caching public evidence.
 * The caller rechecks the current lease and exact admitted association after
 * these asynchronous crypto operations. */
export async function packetTerminal(value: unknown, route: GroupRoute): Promise<PacketTerminal> {
  exact(value, ['type','authority','body','signature']); requireThat(value.type === 'add_auto_packet_terminal');
  requireThat(C(value).length <= 4096,'limit_exceeded',413); hexField(value.signature,64);
  const a = value.authority; exact(a,['body','verification_key','signature']); hexField(a.verification_key,32); hexField(a.signature,64);
  const keys = [...P,'origin','ticket_id','ticket_hash','issued','expires'];
  exact(a.body,[...keys,'delegate_sign']); hexField(a.body.delegate_sign,32); mode(a.body); hexField(a.body.ticket_hash,32);
  same([a.body.group_id,a.body.origin,a.body.ticket_id,a.body.issued,a.body.expires],
    [route.group_id,route.r7.header.origin,route.r7.ticket_id,route.issued,route.expires],'scope_mismatch');
  const commitment = await digest(payload('terminal-ticket-id',{...MODE,group_id:a.body.group_id,origin:a.body.origin,verification_key:a.verification_key}));
  same(a.body.ticket_id,commitment.slice(0,32),'scope_mismatch');
  const authorityKey = await crypto.subtle.importKey('raw',unhex(a.verification_key),'Ed25519',false,['verify']);
  requireThat(await crypto.subtle.verify('Ed25519',authorityKey,unhex(a.signature),payload('packet-authority',a.body)),'invalid_signature');
  exact(value.body,[...keys,'header','packet_hash','disposition','state','reason']); hexField(value.body.packet_hash,32);
  const {header,packet_hash,disposition,state,reason,...scope}=value.body;
  const {delegate_sign,...authorityScope}=a.body; same(scope,authorityScope,'scope_mismatch');
  exact(header,[...P,'origin','ticket_id','request_id']); mode(header); hexField(header.request_id,16);
  same([header.group_id,header.origin,header.ticket_id],[scope.group_id,scope.origin,scope.ticket_id],'scope_mismatch');
  requireThat(disposition==='packet_noncommitted' && (state==='cancelled' && reason==='user_cancelled' || state==='expired' && reason==='pair_expired'));
  const delegate = await crypto.subtle.importKey('raw',unhex(delegate_sign),'Ed25519',false,['verify']);
  requireThat(await crypto.subtle.verify('Ed25519',delegate,unhex(value.signature),payload('packet-terminal',value.body)),'invalid_signature');
  return value as unknown as PacketTerminal;
}
