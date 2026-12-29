// SPDX-License-Identifier: MIT
/** RFC 8291 single-record aes128gcm and RFC 8292 ES256 VAPID, using Web Crypto. */
const encoder = new TextEncoder();
export function base64url(bytes: Uint8Array): string {
  return btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}
export function decodeBase64url(value: string, length: number): Uint8Array {
  if (!/^[A-Za-z0-9_-]+$/.test(value)) throw new Error("webpush_key_invalid");
  const raw = atob(value.replace(/-/g, "+").replace(/_/g, "/").padEnd(Math.ceil(value.length / 4) * 4, "="));
  const bytes = Uint8Array.from(raw, c => c.charCodeAt(0));
  if (bytes.length !== length || base64url(bytes) !== value) throw new Error("webpush_key_invalid");
  return bytes;
}
function concat(...values: Uint8Array[]): Uint8Array {
  const out = new Uint8Array(values.reduce((n, v) => n + v.length, 0));
  let offset = 0;
  for (const value of values) { out.set(value, offset); offset += value.length; }
  return out;
}
async function hmac(key: Uint8Array, input: Uint8Array): Promise<Uint8Array> {
  const imported = await crypto.subtle.importKey("raw", key, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return new Uint8Array(await crypto.subtle.sign("HMAC", imported, input));
}
async function expand(prk: Uint8Array, info: Uint8Array, length: number): Promise<Uint8Array> {
  return (await hmac(prk, concat(info, new Uint8Array([1])))).slice(0, length);
}
export async function encryptWake(cleartext: Uint8Array, publicKey: string, auth: string): Promise<Uint8Array> {
  if (cleartext.length > 3993) throw new Error("webpush_payload_invalid");
  const ua = decodeBase64url(publicKey, 65);
  const imported = await crypto.subtle.importKey("raw", ua, { name: "ECDH", namedCurve: "P-256" }, false, []);
  const sender = await crypto.subtle.generateKey({ name: "ECDH", namedCurve: "P-256" }, true, ["deriveBits"]);
  if (!("publicKey" in sender)) throw new Error("webpush_crypto_unavailable");
  const rawSender = await crypto.subtle.exportKey("raw", sender.publicKey);
  if (!(rawSender instanceof ArrayBuffer)) throw new Error("webpush_crypto_unavailable");
  const as = new Uint8Array(rawSender);
  const algorithm = { name: "ECDH", public: imported };
  const shared = new Uint8Array(await crypto.subtle.deriveBits(algorithm, sender.privateKey, 256));
  const ikm = await expand(await hmac(decodeBase64url(auth, 16), shared), concat(encoder.encode("WebPush: info\0"), ua, as), 32);
  const salt = crypto.getRandomValues(new Uint8Array(16));
  const prk = await hmac(salt, ikm);
  const cek = await expand(prk, encoder.encode("Content-Encoding: aes128gcm\0"), 16);
  const nonce = await expand(prk, encoder.encode("Content-Encoding: nonce\0"), 12);
  const key = await crypto.subtle.importKey("raw", cek, "AES-GCM", false, ["encrypt"]);
  const encrypted = new Uint8Array(await crypto.subtle.encrypt({ name: "AES-GCM", iv: nonce }, key, concat(cleartext, new Uint8Array([2]))));
  // Salt, record size (4096), key-id length, uncompressed sender public key.
  return concat(salt, new Uint8Array([0, 0, 16, 0, 65]), as, encrypted);
}
export async function vapidAuthorization(jwk: JsonWebKey, subject: string, origin: string, now: number): Promise<string> {
  if (!/^(mailto:[^\s@]+@[^\s@]+|https:\/\/[^\s]+)$/.test(subject) || subject.length > 512 ||
      jwk.kty !== "EC" || jwk.crv !== "P-256" || !jwk.x || !jwk.y || !jwk.d) throw new Error("webpush_vapid_invalid");
  const publicKey = concat(new Uint8Array([4]), decodeBase64url(jwk.x, 32), decodeBase64url(jwk.y, 32));
  const key = await crypto.subtle.importKey("jwk", jwk, { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
  const token = base64url(encoder.encode(JSON.stringify({ typ: "JWT", alg: "ES256" }))) + "." +
    base64url(encoder.encode(JSON.stringify({ aud: origin, exp: Math.floor(now / 1000) + 12 * 3600, sub: subject })));
  const signature = new Uint8Array(await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, encoder.encode(token)));
  return `vapid t=${token}.${base64url(signature)}, k=${base64url(publicKey)}`;
}
