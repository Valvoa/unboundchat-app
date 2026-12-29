// SPDX-License-Identifier: MIT
// Independent asynchronous reference verifier for Round 11. Runtime adapters
// own membership serialization, generation checks, budgets and erasure journals.
import { C, cat, hex, unhex, verify } from './crypto';
import { exact } from './protocol';
import * as r7 from './trusted-add-auto';
import { terminalTicketId } from './trusted-add-auto-terminal';
import type { Body } from './trusted-add-auto';
const same = (a: unknown,b: unknown) => {if(hex(C(a))!==hex(C(b)))throw Error('scope_mismatch');};
const scopeKeys=[...Object.keys(r7.MODE),'group_id','origin','ticket_id','ticket_hash','issued','expires'];
export function checkPacketAuthority(value: Body) {
  exact(value,['body','verification_key','signature']); exact(value.body,[...scopeKeys,'delegate_sign']);
  r7.bytes(value.verification_key,32);r7.bytes(value.signature,64);r7.bytes(value.body.delegate_sign,32);
  const {delegate_sign,ticket_hash,issued,expires,...header}=value.body;
  r7.checkBody('hpke-header',{...header,request_id:'00'.repeat(16)});
  r7.bytes(ticket_hash,32);r7.lifetime({issued,expires});
}
export function checkPacketTerminal(value: Body) {
  exact(value,['type','authority','body','signature']);same(value.type,'add_auto_packet_terminal');
  checkPacketAuthority(value.authority); r7.bytes(value.signature,64);
  const a=value.authority,b=value.body;
  exact(b,[...scopeKeys,'header','packet_hash','disposition','state','reason']);
  const {delegate_sign,...scope}=a.body;
  const {header,packet_hash,disposition,state,reason,...resultScope}=b;
  same(scope,resultScope);r7.bytes(packet_hash,32);r7.bytes(scope.ticket_hash,32);r7.lifetime(scope);
  r7.checkBody('hpke-header',header);
  same([header.group_id,header.origin,header.ticket_id],[scope.group_id,scope.origin,scope.ticket_id]);
  same(disposition,'packet_noncommitted');
  if(!(state==='cancelled'&&reason==='user_cancelled'||state==='expired'&&reason==='pair_expired'))throw Error('invalid_shape');
  if(C(value).length>4096)throw Error('limit_exceeded');
}
export async function verifyPacketTerminal(value: Body, anchor: Body) {
  checkPacketTerminal(value);
  exact(value,['type','authority','body','signature']);same(value.type,'add_auto_packet_terminal');
  const a=value.authority,b=value.body;
  exact(a,['body','verification_key','signature']);exact(a.body,[...scopeKeys,'delegate_sign']);
  exact(b,[...scopeKeys,'header','packet_hash','disposition','state','reason']);
  const {delegate_sign,...scope}=a.body;
  const {header,packet_hash,disposition,state,reason,...resultScope}=b;
  same(scope,resultScope);r7.checkBody('hpke-header',header);r7.bytes(scope.ticket_hash,32);r7.lifetime(scope);
  r7.bytes(a.verification_key,32);r7.bytes(delegate_sign,32);r7.bytes(a.signature,64);r7.bytes(value.signature,64);
  same([header.group_id,header.origin,header.ticket_id],[scope.group_id,scope.origin,scope.ticket_id]);
  same(disposition,'packet_noncommitted');
  if(!(state==='cancelled'&&reason==='user_cancelled'||state==='expired'&&reason==='pair_expired'))throw Error('invalid_shape');
  if(C(value).length>4096)throw Error('limit_exceeded');
  same(scope.ticket_id,await terminalTicketId(scope.group_id,scope.origin,a.verification_key));
  if(!await verify(unhex(a.verification_key),cat(r7.A7('packet-authority'),C(a.body)),unhex(a.signature)) ||
     !await verify(unhex(delegate_sign),cat(r7.A7('packet-terminal'),C(b)),unhex(value.signature)))throw Error('invalid_signature');
  exact(anchor,['packet','packet_hash','ticket_hash','issued','expires']);r7.checkPacket(anchor.packet,'request');
  same(packet_hash,await r7.hash(anchor.packet));same(header,anchor.packet.header);
  for(const key of ['packet_hash','ticket_hash','issued','expires'])same(b[key],anchor[key]);
  return b;
}
export async function verifyWithdrawal(value: Body, signer: string) {
  exact(value,['packet','signature']);r7.checkPacket(value.packet,'request');r7.bytes(value.signature,64);r7.bytes(signer,32);
  const body={header:value.packet.header,packet_hash:await r7.hash(value.packet)};
  if(!await verify(unhex(signer),cat(r7.A7('packet-withdrawal'),C(body)),unhex(value.signature)))throw Error('invalid_signature');
}
