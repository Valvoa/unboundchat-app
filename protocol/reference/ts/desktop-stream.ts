// SPDX-License-Identifier: MIT
import { checkProtocolTime, type ProtocolTimestampSource } from "./protocol-time";
import { C, aesOpen, aesSeal, cat, expand, extract, hex, hpkeOpen, hpkeSeal, parseCanonical, random, sha, sign, unhex, utf8, verify } from './desktop-stream-crypto';

export const DESKTOP_CHUNK = 65536;
export const desktopDomain = (label: string) => utf8(`UnboundChat/desktop_stream_v1/${label}\0`);
export interface DesktopPeer { id: string; key_id: string; sign_key: string; enc_key: string }
/** Trusted input: verified owner-signed list and a fresh pending phone exchange.
 * The phone persists its generation floor before requesting this session epoch.
 */
export interface DesktopContext {
  binding: string; membership_epoch: number; list_hash: string;
  connector: DesktopPeer; phone: DesktopPeer;
  session_epoch: number; now: number;
}
export interface DesktopSetupBody {
  v: 1; extension: 'desktop_stream_v1'; binding: string;
  connector: string; phone: string; key_id: string;
  membership_epoch: number; list_hash: string; session_epoch: number;
  stream_id: string; issued: number; expires: number;
  mode: 'watch' | 'control'; clipboard: false;
}
export interface DesktopSetup { body: DesktopSetupBody; wrap: { enc: string; ct: string }; signature: string }
export interface DesktopAck { setup_hash: string; signature: string }
export type DesktopDirection = 'connector_to_phone' | 'phone_to_connector';
export interface DesktopHeader {
  v: 1; stream_id: string; direction: DesktopDirection; sequence: number;
  type: 'rfb' | 'close'; length: number;
}
export interface DesktopFrame { header: DesktopHeader; ciphertext: string }
const exact = (v: unknown, keys: string[]) => {
  if (!v || typeof v !== 'object' || Array.isArray(v) || Object.getPrototypeOf(v) !== Object.prototype || Object.keys(v).sort().join(',') !== keys.sort().join(',')) throw Error('invalid_shape');
};
const bytes = (v: unknown, n: number) => {
  if (typeof v !== 'string' || !new RegExp(`^[0-9a-f]{${2 * n}}$`).test(v)) throw Error('invalid_shape');
};
const uint = (v: unknown, min = 0) => {
  if (typeof v !== 'number' || !Number.isSafeInteger(v) || v < min || Object.is(v, -0)) throw Error('invalid_shape');
};
export function checkDesktopSetup(s: DesktopSetup, c: DesktopContext, source: ProtocolTimestampSource = "peer"): void {
  exact(s, ['body', 'wrap', 'signature']);
  const b = s.body;
  exact(b, ['v', 'extension', 'binding', 'connector', 'phone', 'key_id', 'membership_epoch', 'list_hash', 'session_epoch', 'stream_id', 'issued', 'expires', 'mode', 'clipboard']);
  exact(s.wrap, ['enc', 'ct']); bytes(s.wrap.enc, 32); bytes(s.wrap.ct, 48); bytes(s.signature, 64);
  for (const x of [b.connector, b.phone, b.key_id, b.stream_id]) bytes(x, 16);
  bytes(b.list_hash, 32);
  uint(b.membership_epoch, 1); uint(b.session_epoch, 1); uint(b.issued); uint(b.expires);
  if (b.v !== 1 || b.extension !== 'desktop_stream_v1') throw Error('unsupported_version');
  if (typeof b.binding !== 'string' || !/^gw-[A-Za-z0-9_-]{1,80}$/.test(b.binding) || b.binding !== c.binding || b.connector !== c.connector.id) throw Error('scope_mismatch');
  if (b.phone !== c.phone.id || b.key_id !== c.phone.key_id) throw Error('wrong_phone');
  if (b.membership_epoch !== c.membership_epoch || b.list_hash !== c.list_hash || b.session_epoch !== c.session_epoch) throw Error('stale_epoch');
  checkProtocolTime(b.issued, b.expires, c.now, source, 600000, "stream_expired");
  if (!['watch', 'control'].includes(b.mode) || b.clipboard !== false) throw Error('invalid_shape');
}
const wrapInfo = async (b: DesktopSetupBody) => cat(desktopDomain('wrap'), await sha(C(b)));
const signedBytes = (s: Pick<DesktopSetup, 'body' | 'wrap'>) => cat(desktopDomain('setup'), C(s));
export async function createDesktopSetup(body: DesktopSetupBody, context: DesktopContext, signing: Uint8Array, streamKey = random(32), ephemeral = random(32)) {
  if (streamKey.length !== 32 || ephemeral.length !== 32) throw Error('invalid_key');
  try {
    const wrapped = await hpkeSeal(unhex(context.phone.enc_key), await wrapInfo(body), C(body), streamKey, ephemeral);
    const unsigned = { body: structuredClone(body), wrap: { enc: hex(wrapped.enc), ct: hex(wrapped.ct) } };
    const setup = { ...unsigned, signature: hex(await sign(signing, signedBytes(unsigned))) };
    checkDesktopSetup(setup, context, "self");
    return { setup, streamKey: streamKey.slice() };
  } finally { streamKey.fill(0); ephemeral.fill(0); }
}
export async function openDesktopSetup(setup: DesktopSetup, c: DesktopContext, phoneSeed: Uint8Array): Promise<Uint8Array> {
  checkDesktopSetup(setup, c);
  if (!await verify(unhex(c.connector.sign_key), signedBytes({ body: setup.body, wrap: setup.wrap }), unhex(setup.signature))) throw Error('invalid_signature');
  try {
    return await hpkeOpen(phoneSeed, unhex(setup.wrap.enc), await wrapInfo(setup.body), C(setup.body), unhex(setup.wrap.ct));
  } catch (error) { throw Error('invalid_wrap'); }
}
export async function desktopAck(setup: DesktopSetup, signing: Uint8Array): Promise<DesktopAck> {
  const setup_hash = hex(await sha(C(setup)));
  return { setup_hash, signature: hex(await sign(signing, cat(desktopDomain('ack'), C({ setup_hash })))) };
}
export async function verifyDesktopAck(setup: DesktopSetup, ack: DesktopAck, phone: DesktopPeer): Promise<void> {
  exact(ack, ['setup_hash', 'signature']); bytes(ack.setup_hash, 32); bytes(ack.signature, 64);
  if (ack.setup_hash !== hex(await sha(C(setup))) || !await verify(unhex(phone.sign_key), cat(desktopDomain('ack'), C({ setup_hash: ack.setup_hash })), unhex(ack.signature))) throw Error('invalid_ack');
}
export async function desktopKeys(key: Uint8Array, body: DesktopSetupBody, direction: DesktopDirection) {
  if (key.length !== 32 || !['connector_to_phone', 'phone_to_connector'].includes(direction)) throw Error('invalid_key');
  const prk = await extract(await sha(C(body)), key);
  try { return { key: await expand(prk, desktopDomain(`key/${direction}`), 32), nonce: await expand(prk, desktopDomain(`nonce/${direction}`), 12) }; }
  finally { prk.fill(0); }
}
export function desktopNonce(base: Uint8Array, seq: number): Uint8Array {
  if (base.length !== 12) throw Error('invalid_key');
  uint(seq, 1);
  const out = base.slice(); let n = BigInt(seq);
  for (let i = 11; i >= 0; i--) { out[i] = out[i]! ^ Number(n & 255n); n >>= 8n; }
  return out;
}
/** One volatile role per setup. Failed authentication never advances sequence. */
export class DesktopCipher {
  #send = 1; #receive = 1; #closed = false; #sending = false; #receiving = false;
  private constructor(readonly setup: DesktopSetupBody, readonly role: 'connector' | 'phone', private readonly tx: { key: Uint8Array; nonce: Uint8Array }, private readonly rx: { key: Uint8Array; nonce: Uint8Array }) {}
  static async create(body: DesktopSetupBody, key: Uint8Array, role: 'connector' | 'phone') {
    const forward = await desktopKeys(key, body, 'connector_to_phone'), reverse = await desktopKeys(key, body, 'phone_to_connector');
    return new DesktopCipher(Object.freeze(structuredClone(body)), role, role === 'connector' ? forward : reverse, role === 'connector' ? reverse : forward);
  }
  private check(c: DesktopContext) {
    if (this.#closed) throw Error('stream_closed');
    const b = this.setup;
    if (c.binding !== b.binding || c.phone.id !== b.phone || c.phone.key_id !== b.key_id || c.connector.id !== b.connector) throw Error('wrong_phone');
    if (c.session_epoch !== b.session_epoch || c.membership_epoch !== b.membership_epoch || c.list_hash !== b.list_hash) throw Error('stale_epoch');
    // Setup timestamps belong to the connector throughout the session.
    checkProtocolTime(b.issued, b.expires, c.now, this.role === "connector" ? "self" : "peer", 600000, "stream_expired");
  }
  async seal(plain: Uint8Array, c: DesktopContext, type: DesktopHeader['type'] = 'rfb'): Promise<DesktopFrame> {
    this.check(c);
    if (this.#sending) throw Error('stream_busy');
    if (this.#send >= Number.MAX_SAFE_INTEGER) throw Error('sequence_exhausted');
    if (plain.length > DESKTOP_CHUNK || type === 'close' && plain.length !== 0 || !['rfb', 'close'].includes(type)) throw Error('limit_exceeded');
    this.#sending = true;
    try {
      const header: DesktopHeader = { v: 1, stream_id: this.setup.stream_id, direction: this.role === 'connector' ? 'connector_to_phone' : 'phone_to_connector', sequence: this.#send, type, length: plain.length };
      const ciphertext = hex(await aesSeal(this.tx.key, desktopNonce(this.tx.nonce, this.#send), cat(desktopDomain('frame'), C(header)), plain));
      this.check(c); this.#send++;
      if (type === 'close') this.destroy();
      return { header, ciphertext };
    } finally { this.#sending = false; }
  }
  async open(frame: DesktopFrame, c: DesktopContext): Promise<Uint8Array> {
    this.check(c);
    if (this.#receiving) throw Error('stream_busy');
    exact(frame, ['header', 'ciphertext']);
    const h = frame.header;
    exact(h, ['v', 'stream_id', 'direction', 'sequence', 'type', 'length']);
    uint(h.sequence, 1); uint(h.length); bytes(h.stream_id, 16);
    if (h.v !== 1) throw Error('unsupported_version');
    if (h.stream_id !== this.setup.stream_id) throw Error('wrong_stream');
    if (h.direction !== (this.role === 'phone' ? 'connector_to_phone' : 'phone_to_connector')) throw Error('wrong_direction');
    if (!['rfb', 'close'].includes(h.type) || h.length > DESKTOP_CHUNK || h.type === 'close' && h.length !== 0) throw Error('limit_exceeded');
    bytes(frame.ciphertext, h.length + 16);
    if (h.sequence < this.#receive) throw Error('replay_rejected');
    if (h.sequence !== this.#receive) throw Error('sequence_gap');
    this.#receiving = true;
    try {
      let plain: Uint8Array;
      try { plain = await aesOpen(this.rx.key, desktopNonce(this.rx.nonce, h.sequence), cat(desktopDomain('frame'), C(h)), unhex(frame.ciphertext)); }
      catch (error) { throw Error('invalid_frame'); }
      try { this.check(c); } catch (error) { plain.fill(0); throw error; }
      this.#receive++;
      if (h.type === 'close') this.destroy();
      return plain;
    } finally { this.#receiving = false; }
  }
  destroy(): void { this.#closed = true; this.tx.key.fill(0); this.rx.key.fill(0); this.tx.nonce.fill(0); this.rx.nonce.fill(0); }
}
/** Bound bytes before parsing. The transport may instead carry this exact UCJ-1 object. */
export function decodeDesktopFrame(bytes: Uint8Array): DesktopFrame {
  if (bytes.length > 132000) throw Error('limit_exceeded');
  return parseCanonical(bytes) as DesktopFrame;
}
export function decodeDesktopSetup(bytes: Uint8Array, context: DesktopContext): DesktopSetup {
  if (bytes.length > 8192) throw Error('limit_exceeded');
  const setup = parseCanonical(bytes) as DesktopSetup;
  checkDesktopSetup(setup, context);
  return setup;
}
