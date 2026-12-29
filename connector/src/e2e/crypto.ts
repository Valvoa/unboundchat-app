// SPDX-License-Identifier: MIT
import { createHash, createHmac, createPrivateKey, createPublicKey, diffieHellman, sign as edSign, verify as edVerify, createCipheriv, createDecipheriv, randomBytes, timingSafeEqual } from "node:crypto";
export const utf8 = (s: string): Uint8Array => new TextEncoder().encode(s);
export const hex = (b: Uint8Array): string => Buffer.from(b).toString("hex");
export function unhex(s: string): Uint8Array {
  if (typeof s !== "string" || !/^(?:[0-9a-f]{2})*$/.test(s))
    throw Error("invalid_encoding");
  return new Uint8Array(Buffer.from(s, "hex"));
}
export const random = (n: number): Uint8Array => new Uint8Array(randomBytes(n));
export const cat = (...parts: Uint8Array[]): Uint8Array => new Uint8Array(Buffer.concat(parts));
export const u16 = (n: number): Uint8Array => Uint8Array.of(n >>> 8, n);
export const u32 = (n: number): Uint8Array => Uint8Array.of(n >>> 24, n >>> 16, n >>> 8, n);
export const sha = (data: Uint8Array): Uint8Array => new Uint8Array(createHash("sha256").update(data).digest());
export const hmac = (key: Uint8Array, data: Uint8Array): Uint8Array => new Uint8Array(createHmac("sha256", key).update(data).digest());
export const equal = (a: Uint8Array, b: Uint8Array): boolean => a.length === b.length && timingSafeEqual(a, b);
export const extract = hmac;
export function expand(prk: Uint8Array, info: Uint8Array, length: number): Uint8Array {
  if (!Number.isInteger(length) || length < 0 || length > 8160)
    throw Error("limit_exceeded");
  let last: Uint8Array = new Uint8Array(), result: Uint8Array = new Uint8Array();
  for (let i = 1; result.length < length; i++) {
    last = hmac(prk, cat(last, info, Uint8Array.of(i)));
    result = cat(result, last);
  }
  return result.slice(0, length);
}
/** UCJ-1 is deliberately smaller than JSON: no floats, alternate escapes or prototypes. */
export function canonical(value: unknown, depth = 0): string {
  if (depth > 32)
    throw Error("limit_exceeded");
  if (value === null || typeof value === "boolean")
    return JSON.stringify(value);
  if (typeof value === "number" && Number.isSafeInteger(value) && value >= 0 && !Object.is(value, -0))
    return String(value);
  if (typeof value === "string") {
    if (/[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/u.test(value))
      throw Error("invalid_encoding");
    return JSON.stringify(value);
  }
  if (Array.isArray(value)) {
    if (depth >= 32 || value.length > 1000 || Object.keys(value).length !== value.length)
      throw Error("limit_exceeded");
    return `[${value.map(v => canonical(v, depth + 1)).join(",")}]`;
  }
  if (value && typeof value === "object" && Object.getPrototypeOf(value) === Object.prototype) {
    const object = value as Record<string, unknown>, keys = Object.keys(object).sort();
    if (depth >= 32 || keys.length > 128)
      throw Error("limit_exceeded");
    return `{${keys.map(key => {
      if (!/^[A-Za-z][A-Za-z0-9_]*$/.test(key))
        throw Error("invalid_encoding");
      return `${JSON.stringify(key)}:${canonical(object[key], depth + 1)}`;
    }).join(",")}}`;
  }
  throw Error("invalid_encoding");
}
export const C = (value: unknown): Uint8Array => utf8(canonical(value));
export function parseCanonical(bytes: Uint8Array, limit = 1048576): any {
  if (bytes.length > limit)
    throw Error("limit_exceeded");
  if (bytes[0] === 239 && bytes[1] === 187 && bytes[2] === 191)
    throw Error("invalid_encoding");
  const text = new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  let depth = 0, quoted = false, escaped = false;
  for (const c of text) {
    if (quoted) {
      if (escaped)
        escaped = false;
      else if (c === "\\")
        escaped = true;
      else if (c === '"')
        quoted = false;
    }
    else if (c === '"')
      quoted = true;
    else if (c === "[" || c === "{") {
      if (++depth > 32)
        throw Error("limit_exceeded");
    }
    else if (c === "]" || c === "}")
      depth--;
  }
  const value: unknown = JSON.parse(text);
  if (canonical(value) !== text)
    throw Error("invalid_encoding");
  return value;
}
type Kind = "Ed25519" | "X25519";
function privateKey(kind: Kind, seed: Uint8Array) {
  if (seed.length !== 32)
    throw Error("invalid_key");
  return createPrivateKey({ key: Buffer.from(cat(unhex(kind === "Ed25519" ? "302e020100300506032b657004220420" : "302e020100300506032b656e04220420"), seed)), format: "der", type: "pkcs8" });
}
function importedPublic(kind: Kind, bytes: Uint8Array) {
  if (bytes.length !== 32)
    throw Error("invalid_key");
  return createPublicKey({ key: Buffer.from(cat(unhex(kind === "Ed25519" ? "302a300506032b6570032100" : "302a300506032b656e032100"), bytes)), format: "der", type: "spki" });
}
export const publicKey = (kind: Kind, seed: Uint8Array): Uint8Array => new Uint8Array(createPublicKey(privateKey(kind, seed)).export({ format: "der", type: "spki" }).subarray(-32));
export const sign = (seed: Uint8Array, bytes: Uint8Array): Uint8Array => new Uint8Array(edSign(null, bytes, privateKey("Ed25519", seed)));
export const verify = (key: Uint8Array, bytes: Uint8Array, signature: Uint8Array): boolean => signature.length === 64 && edVerify(null, bytes, importedPublic("Ed25519", key), signature);
export function dh(seed: Uint8Array, key: Uint8Array): Uint8Array {
  const result = new Uint8Array(diffieHellman({ privateKey: privateKey("X25519", seed), publicKey: importedPublic("X25519", key) }));
  if (result.every(n => n === 0))
    throw Error("invalid_key");
  return result;
}
export function aesSeal(key: Uint8Array, nonce: Uint8Array, aad: Uint8Array, plain: Uint8Array): Uint8Array {
  if (key.length !== 32 || nonce.length !== 12)
    throw Error("invalid_key");
  const cipher = createCipheriv("aes-256-gcm", key, nonce);
  cipher.setAAD(aad);
  return cat(cipher.update(plain), cipher.final(), cipher.getAuthTag());
}
export function aesOpen(key: Uint8Array, nonce: Uint8Array, aad: Uint8Array, sealed: Uint8Array): Uint8Array {
  if (key.length !== 32 || nonce.length !== 12 || sealed.length < 16)
    throw Error("invalid_key");
  const cipher = createDecipheriv("aes-256-gcm", key, nonce);
  cipher.setAAD(aad);
  cipher.setAuthTag(sealed.slice(-16));
  return cat(cipher.update(sealed.slice(0, -16)), cipher.final());
}
const kem = cat(utf8("KEM"), u16(32)), suite = cat(utf8("HPKE"), u16(32), u16(1), u16(2)), empty = new Uint8Array();
const labeledExtract = (s: Uint8Array, salt: Uint8Array, label: string, input: Uint8Array) => extract(salt, cat(utf8("HPKE-v1"), s, utf8(label), input));
const labeledExpand = (s: Uint8Array, prk: Uint8Array, label: string, info: Uint8Array, n: number) => expand(prk, cat(u16(n), utf8("HPKE-v1"), s, utf8(label), info), n);
export function hpkeContext(seed: Uint8Array, peer: Uint8Array, enc: Uint8Array, recipient: Uint8Array, info: Uint8Array) {
  const eae = labeledExtract(kem, empty, "eae_prk", dh(seed, peer));
  const shared = labeledExpand(kem, eae, "shared_secret", cat(enc, recipient), 32);
  const context = cat(Uint8Array.of(0), labeledExtract(suite, empty, "psk_id_hash", empty), labeledExtract(suite, empty, "info_hash", info));
  const secret = labeledExtract(suite, shared, "secret", empty);
  return { shared, context, secret, key: labeledExpand(suite, secret, "key", context, 32), nonce: labeledExpand(suite, secret, "base_nonce", context, 12), exporter: labeledExpand(suite, secret, "exp", context, 32) };
}
/** Only vector tools use nonzero sequences. Each live wrap gets a new context. */
export function hpkeNonce(base: Uint8Array, sequence: bigint): Uint8Array {
  if (base.length !== 12 || sequence < 0n || sequence >= 1n << 96n)
    throw Error("sequence_exhausted");
  const out = base.slice();
  for (let i = 11; i >= 0; i--) {
    out[i] = out[i]! ^ Number(sequence & 255n);
    sequence >>= 8n;
  }
  return out;
}
export const hpkeExport = (exporter: Uint8Array, context: Uint8Array, n: number) => labeledExpand(suite, exporter, "sec", context, n);
export function hpkeSeal(recipient: Uint8Array, info: Uint8Array, aad: Uint8Array, plain: Uint8Array) {
  const ephemeral = random(32);
  try {
    const enc = publicKey("X25519", ephemeral), context = hpkeContext(ephemeral, recipient, enc, recipient, info);
    try {
      return { enc, ct: aesSeal(context.key, context.nonce, aad, plain) };
    }
    finally {
      context.key.fill(0);
      context.secret.fill(0);
      context.shared.fill(0);
    }
  }
  finally {
    ephemeral.fill(0);
  }
}
export function hpkeOpen(seed: Uint8Array, enc: Uint8Array, info: Uint8Array, aad: Uint8Array, sealed: Uint8Array): Uint8Array {
  const context = hpkeContext(seed, enc, enc, publicKey("X25519", seed), info);
  try {
    return aesOpen(context.key, context.nonce, aad, sealed);
  }
  finally {
    context.key.fill(0);
    context.secret.fill(0);
    context.shared.fill(0);
  }
}
