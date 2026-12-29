// SPDX-License-Identifier: MIT
// @ts-nocheck -- frozen app-side interoperability fixture, not production code.
// Executable, dependency-free RFC 9180 base-mode reference. Never use fixture keys.
export const utf8 = (s: string) => new TextEncoder().encode(s);
export const hex = (b: Uint8Array) => Array.from(b, x => x.toString(16).padStart(2, '0')).join('');
export function unhex(s: string): Uint8Array {
  if (!/^(?:[0-9a-f]{2})*$/.test(s)) throw Error('invalid_encoding');
  return Uint8Array.from(s.match(/../g) ?? [], x => parseInt(x, 16));
}
export const cat = (...a: Uint8Array[]) => {
  const out = new Uint8Array(a.reduce((n, b) => n + b.length, 0));
  let p = 0; for (const b of a) { out.set(b, p); p += b.length; } return out;
};
export const u16 = (n: number) => Uint8Array.of(n >>> 8, n & 255);
export const u32 = (n: number) => Uint8Array.of(n >>> 24, n >>> 16, n >>> 8, n);
export const random = (n: number) => crypto.getRandomValues(new Uint8Array(n));
export function canonical(value: unknown, depth = 0): string {
  if (depth > 32) throw Error('limit_exceeded');
  if (value === null || typeof value === 'boolean') return JSON.stringify(value);
  if (typeof value === 'number' && Number.isSafeInteger(value) && value >= 0 && !Object.is(value, -0)) return String(value);
  if (typeof value === 'string') {
    if (/[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/u.test(value)) throw Error('invalid_encoding');
    return JSON.stringify(value);
  }
  if (Array.isArray(value)) {
    if (depth >= 32) throw Error('limit_exceeded');
    if (value.length > 1000) throw Error('limit_exceeded');
    return '[' + value.map(v => canonical(v, depth + 1)).join(',') + ']';
  }
  if (typeof value === 'object' && value && Object.getPrototypeOf(value) === Object.prototype) {
    if (depth >= 32) throw Error('limit_exceeded');
    const o = value as Record<string, unknown>;
    if (Object.keys(o).length > 128) throw Error('limit_exceeded');
    return '{' + Object.keys(o).sort().map(k => {
      if (!/^[a-zA-Z][a-zA-Z0-9_]*$/.test(k)) throw Error('invalid_encoding');
      return JSON.stringify(k) + ':' + canonical(o[k], depth + 1);
    }).join(',') + '}';
  }
  throw Error('invalid_encoding');
}
export const C = (v: unknown) => utf8(canonical(v));
export function parseCanonical(b: Uint8Array): any {
  if (b.length > 1048576) throw Error('limit_exceeded');
  if (b[0]===0xef && b[1]===0xbb && b[2]===0xbf) throw Error('invalid_encoding');
  const s = new TextDecoder('utf-8', {fatal: true}).decode(b);
  let nesting = 0, quoted = false, escaped = false;
  for (const ch of s) {
    if (quoted) {
      if (escaped) escaped = false;
      else if (ch === '\\') escaped = true;
      else if (ch === '"') quoted = false;
    } else if (ch === '"') quoted = true;
    else if (ch === '{' || ch === '[') {
      if (++nesting > 32) throw Error('limit_exceeded');
    } else if (ch === '}' || ch === ']') nesting--;
  }
  const v = JSON.parse(s); if (canonical(v) !== s) throw Error('invalid_encoding'); return v;
}
export const sha = async (b: Uint8Array) => new Uint8Array(await crypto.subtle.digest('SHA-256', b));
export async function hmac(key: Uint8Array, b: Uint8Array) {
  const k = await crypto.subtle.importKey('raw', key.length ? key : new Uint8Array(32), {name: 'HMAC', hash: 'SHA-256'}, false, ['sign']);
  return new Uint8Array(await crypto.subtle.sign('HMAC', k, b));
}
export const extract = (salt: Uint8Array, ikm: Uint8Array) => hmac(salt, ikm);
export async function expand(prk: Uint8Array, info: Uint8Array, length: number) {
  if (length > 8160 || length < 0) throw Error('limit_exceeded');
  let last = new Uint8Array(0), out = new Uint8Array(0);
  for (let i = 1; out.length < length; i++) { last = await hmac(prk, cat(last, info, Uint8Array.of(i))); out = cat(out, last); }
  return out.slice(0, length);
}
const kemSuite = cat(utf8('KEM'), u16(32));
const suite = cat(utf8('HPKE'), u16(32), u16(1), u16(2));
const le = (s: Uint8Array, salt: Uint8Array, label: string, ikm: Uint8Array) => extract(salt, cat(utf8('HPKE-v1'), s, utf8(label), ikm));
const lx = (s: Uint8Array, prk: Uint8Array, label: string, info: Uint8Array, n: number) => expand(prk, cat(u16(n), utf8('HPKE-v1'), s, utf8(label), info), n);
const empty = new Uint8Array(0);
const pkcs8 = (kind: 'X25519' | 'Ed25519', sk: Uint8Array) => cat(unhex(kind === 'X25519' ? '302e020100300506032b656e04220420' : '302e020100300506032b657004220420'), sk);
export async function privateKey(kind: 'X25519' | 'Ed25519', sk: Uint8Array) {
  if (sk.length !== 32) throw Error('invalid_key');
  return crypto.subtle.importKey('pkcs8', pkcs8(kind, sk), kind, true, kind === 'X25519' ? ['deriveBits'] : ['sign']);
}
export async function publicKey(kind: 'X25519' | 'Ed25519', sk: Uint8Array) {
  const j = await crypto.subtle.exportKey('jwk', await privateKey(kind, sk));
  return Uint8Array.from(atob(j.x!.replace(/-/g, '+').replace(/_/g, '/')), c => c.charCodeAt(0));
}
export async function dh(sk: Uint8Array, pk: Uint8Array) {
  const p = await crypto.subtle.importKey('raw', pk, 'X25519', false, []);
  const b = new Uint8Array(await crypto.subtle.deriveBits({name: 'X25519', public: p}, await privateKey('X25519', sk), 256));
  if (b.every(x => x === 0)) throw Error('invalid_key'); return b;
}
export const sign = async (sk: Uint8Array, bytes: Uint8Array) => new Uint8Array(await crypto.subtle.sign('Ed25519', await privateKey('Ed25519', sk), bytes));
export async function verify(pk: Uint8Array, bytes: Uint8Array, signature: Uint8Array) {
  return crypto.subtle.verify('Ed25519', await crypto.subtle.importKey('raw', pk, 'Ed25519', false, ['verify']), signature, bytes);
}
export async function aesSeal(key: Uint8Array, nonce: Uint8Array, aad: Uint8Array, plain: Uint8Array) {
  const k = await crypto.subtle.importKey('raw', key, 'AES-GCM', false, ['encrypt']);
  return new Uint8Array(await crypto.subtle.encrypt({name: 'AES-GCM', iv: nonce, additionalData: aad, tagLength: 128}, k, plain));
}
export async function aesOpen(key: Uint8Array, nonce: Uint8Array, aad: Uint8Array, ct: Uint8Array) {
  const k = await crypto.subtle.importKey('raw', key, 'AES-GCM', false, ['decrypt']);
  return new Uint8Array(await crypto.subtle.decrypt({name: 'AES-GCM', iv: nonce, additionalData: aad, tagLength: 128}, k, ct));
}
export async function hpkeContext(sk: Uint8Array, pk: Uint8Array, enc: Uint8Array, recipient: Uint8Array, info: Uint8Array) {
  const eae = await le(kemSuite, empty, 'eae_prk', await dh(sk, pk));
  const shared = await lx(kemSuite, eae, 'shared_secret', cat(enc, recipient), 32);
  const pskIdHash = await le(suite, empty, 'psk_id_hash', empty);
  const infoHash = await le(suite, empty, 'info_hash', info);
  const context = cat(Uint8Array.of(0), pskIdHash, infoHash);
  const secret = await le(suite, shared, 'secret', empty);
  return {shared, context, secret,
    key: await lx(suite, secret, 'key', context, 32),
    nonce: await lx(suite, secret, 'base_nonce', context, 12),
    exporter: await lx(suite, secret, 'exp', context, 32)};
}
export function hpkeNonce(base: Uint8Array, seq: bigint) {
  if (seq < 0n || seq >= (1n << 96n)) throw Error('sequence_exhausted');
  const n = base.slice(); for (let i = 11; i >= 0; i--) { n[i] ^= Number(seq & 255n); seq >>= 8n; } return n;
}
export async function hpkeSeal(pk: Uint8Array, info: Uint8Array, aad: Uint8Array, plain: Uint8Array, ephemeral = random(32)) {
  const enc = await publicKey('X25519', ephemeral);
  const c = await hpkeContext(ephemeral, pk, enc, pk, info);
  return {enc, ct: await aesSeal(c.key, c.nonce, aad, plain)};
}
export async function hpkeOpen(sk: Uint8Array, enc: Uint8Array, info: Uint8Array, aad: Uint8Array, ct: Uint8Array) {
  const pk = await publicKey('X25519', sk);
  const c = await hpkeContext(sk, enc, enc, pk, info);
  return aesOpen(c.key, c.nonce, aad, ct);
}
export const hpkeExport = (exporter: Uint8Array, context: Uint8Array, n: number) => lx(suite, exporter, 'sec', context, n);
