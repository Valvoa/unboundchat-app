// SPDX-License-Identifier: MIT
import { C, canonical, cat, hex, hpkeOpen, hpkeSeal, parseCanonical, sign, unhex, utf8, verify } from '../e2e/crypto';
import { bytes, exact, integer, type Device, type Identity } from '../e2e/wire';
export const rpcDomain = (label: string) => utf8(`UnboundChat/desktop_stream_v1/${label}\0`);
export interface LivePins { binding: string; epoch: number; list_hash: string; self: Device; peer: Device }
export interface DesktopRpc { channel: string; sequence: number; id: string; operation: string; body: any }
export function sealRpc(p: LivePins, self: Identity, payload: DesktopRpc): string {
  const header = { v: 1, extension: 'desktop_stream_v1', binding: p.binding, epoch: p.epoch, list_hash: p.list_hash, sender: p.self.id, recipient: p.peer.id };
  const plain = C(payload);
  try {
    const sealed = hpkeSeal(unhex(p.peer.enc_key), rpcDomain('rpc'), C(header), plain);
    const unsigned = { header, enc: hex(sealed.enc), ciphertext: hex(sealed.ct) };
    return canonical({ ...unsigned, signature: hex(sign(self.signing, cat(rpcDomain('rpc-sign'), C(unsigned)))) });
  } finally { plain.fill(0); }
}
export function openRpc(p: LivePins, self: Identity, packet: string): DesktopRpc {
  const value = parseCanonical(utf8(packet), 300000);
  exact(value, ['header', 'enc', 'ciphertext', 'signature']);
  const h = value.header;
  exact(h, ['v', 'extension', 'binding', 'epoch', 'list_hash', 'sender', 'recipient']);
  if (h.v !== 1 || h.extension !== 'desktop_stream_v1' || h.binding !== p.binding || h.epoch !== p.epoch || h.list_hash !== p.list_hash || h.sender !== p.peer.id || h.recipient !== p.self.id) throw Error('desktop_scope_rejected');
  bytes(value.enc, 32); bytes(value.signature, 64);
  const { signature, ...unsigned } = value;
  if (!verify(unhex(p.peer.sign_key), cat(rpcDomain('rpc-sign'), C(unsigned)), unhex(signature))) throw Error('invalid_signature');
  const plain = hpkeOpen(self.encryption, unhex(value.enc), rpcDomain('rpc'), C(h), unhex(value.ciphertext));
  try {
    const body = parseCanonical(plain, 150000);
    exact(body, ['channel', 'sequence', 'id', 'operation', 'body']); bytes(body.channel, 16); bytes(body.id, 16); integer(body.sequence, 1);
    return body;
  } finally { plain.fill(0); }
}
