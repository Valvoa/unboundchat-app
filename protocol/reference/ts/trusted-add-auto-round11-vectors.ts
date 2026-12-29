// SPDX-License-Identifier: MIT
// Public deterministic additions only; earlier fixture entries stay unchanged.
import { C, cat, hex, unhex, hmac, publicKey, sign } from './crypto';
import * as r7 from './trusted-add-auto';
import type { Body } from './trusted-add-auto';
export async function buildPacketTerminalVectors(t: Body, core: Body) {
  const { group_id, origin, ticket_id, issued, expires } = t.ticket;
  const scope = { ...r7.MODE, group_id, origin, ticket_id, ticket_hash: await r7.hash(t.ticket), issued, expires };
  const identity_seed = 'b1'.repeat(32);
  const delegate_seed = hex(await hmac(unhex(identity_seed),cat(r7.A7('packet-terminal-key'),C(scope))));
  const delegate_sign = hex(await publicKey('Ed25519', unhex(delegate_seed)));
  const body = { ...scope, delegate_sign };
  const authority = { body, verification_key: t.verification_key,
    signature: hex(await sign(unhex(t.seed), cat(r7.A7('packet-authority'), C(body)))) };
  const withdrawal_body = { header: t.anchor.packet.header, packet_hash: t.anchor.packet_hash };
  const withdrawal = { packet: t.anchor.packet,
    signature: hex(await sign(unhex(core.seeds.device), cat(r7.A7('packet-withdrawal'), C(withdrawal_body)))) };
  const encoded = async (value: Body) => ({ value, canonical: hex(C(value)), hash: await r7.hash(value) });
  const results = [];
  for (const state of ['cancelled', 'expired']) {
    const body = { ...scope, ...withdrawal_body, disposition: 'packet_noncommitted', state,
      reason: state === 'cancelled' ? 'user_cancelled' : 'pair_expired' };
    results.push(await encoded({ type: 'add_auto_packet_terminal', authority, body,
      signature: hex(await sign(unhex(delegate_seed), cat(r7.A7('packet-terminal'), C(body)))) }));
  }
  const frames = await Promise.all([
    {type:'add_auto_packet_probe',revision:7}, {type:'add_auto_packet_ready',revision:7},
    {type:'add_auto_packet_poll',group_id,after:0,limit:8},
    {type:'add_auto_packet_jobs',group_id,after:0,next:1,more:false,jobs:[{admission:1,revision:7,
      packet_hash:t.anchor.packet_hash,header:t.anchor.packet.header,packet:t.anchor.packet,withdrawal:withdrawal.signature}]},
    {type:'add_auto_packet_terminal_store',group_id,route_hash:t.fence.value.route_hash,result:results[0]!.value},
    {type:'add_auto_packet_terminal_stored',group_id,packet_hash:t.anchor.packet_hash},
    {type:'add_auto_packet_withdraw',...withdrawal,wait_ms:0}, results[0]!.value,
  ].map(encoded));
  return {identity_seed,delegate_seed,authority,withdrawal,results,frames};
}
if (import.meta.main) {
  const file=Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7-adapter.json',import.meta.url));
  const original=await file.text(),v=JSON.parse(original);
  const core=await Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7.json',import.meta.url)).json();
  const addition=await buildPacketTerminalVectors(v.group_terminal,core);
  // Replace only this round's new tail. Every preexisting round stays byte exact.
  const start=original.indexOf('  "packet_terminal":');
  const prefix=start<0 ? original.slice(0,original.lastIndexOf('\n}'))+',\n' : original.slice(0,start);
  await Bun.write(file,prefix+JSON.stringify({packet_terminal:addition},null,2).slice(2,-2)+'\n}\n');
}
