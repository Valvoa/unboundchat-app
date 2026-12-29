// SPDX-License-Identifier: MIT
import { checkProtocolTime } from "./protocol-time";
import { C, canonical, parseCanonical, utf8, hex, unhex, cat, u32, random, sha, hmac, extract, expand, sign, verify, hpkeSeal, hpkeOpen, aesSeal, aesOpen } from "./crypto";
export const domain = (label: string) => utf8(`UnboundChat/e2e_v1/${label}\0`);
export function exact(value: any, keys: readonly string[]): void {
  if (!value || typeof value !== "object" || Array.isArray(value) || Object.keys(value).sort().join(",") !== [...keys].sort().join(","))
    throw Error("invalid_shape");
}
export function bytes(value: unknown, n: number): asserts value is string {
  if (typeof value !== "string" || !new RegExp(`^[0-9a-f]{${n * 2}}$`).test(value))
    throw Error("invalid_shape");
}
export function integer(value: unknown, min = 0): asserts value is number {
  if (!Number.isSafeInteger(value) || (value as number) < min)
    throw Error("invalid_shape");
}
export function binding(value: unknown): asserts value is string {
  if (typeof value !== "string" || !/^gw-[A-Za-z0-9_-]{1,80}$/.test(value))
    throw Error("invalid_shape");
}
export function checkMode(pinned: string, offered: string): void {
  if (pinned !== "e2e_v1" || offered !== pinned)
    throw Error("downgrade_refused");
}
export interface Device {
  id: string;
  key_id: string;
  sign_key: string;
  enc_key: string;
  admin: boolean;
}
export interface DeviceList {
  body: {
    v: 1;
    binding: string;
    epoch: number;
    previous: string;
    owner_key: string;
    connector: Device;
    devices: Device[];
  };
  signer: string;
  signature: string;
}
export interface Header {
  v: 1;
  mode: "e2e_v1";
  binding: string;
  epoch: number;
  sender: string;
  seq: number;
  id: string;
  time: number;
  notify_class: "silent" | "answer" | "attention";
  bucket: number;
  nonce: string;
  recipients: {
    id: string;
    key_id: string;
  }[];
}
export interface Envelope {
  header: Header;
  wraps: {
    id: string;
    enc: string;
    ct: string;
  }[];
  ciphertext: string;
  signature: string;
}
export interface Identity {
  device: Device;
  signing: Uint8Array;
  encryption: Uint8Array;
}
export function device(d: Device): void {
  exact(d, ["id", "key_id", "sign_key", "enc_key", "admin"]);
  bytes(d.id, 16);
  bytes(d.key_id, 16);
  bytes(d.sign_key, 32);
  bytes(d.enc_key, 32);
  if (typeof d.admin !== "boolean")
    throw Error("invalid_shape");
}
function listBody(b: DeviceList["body"]): void {
  exact(b, ["v", "binding", "epoch", "previous", "owner_key", "connector", "devices"]);
  if (b.v !== 1)
    throw Error("unsupported_version");
  binding(b.binding);
  integer(b.epoch, 1);
  bytes(b.previous, 32);
  bytes(b.owner_key, 32);
  device(b.connector);
  if (b.connector.admin)
    throw Error("invalid_shape");
  if (!Array.isArray(b.devices) || b.devices.length < 1 || b.devices.length > 32)
    throw Error("limit_exceeded");
  b.devices.forEach(device);
  const all = [b.connector, ...b.devices];
  for (const key of ["id", "key_id", "sign_key", "enc_key"] as const)
    if (new Set(all.map(d => d[key])).size !== all.length)
      throw Error("invalid_shape");
  if (b.devices.some((d, i) => i > 0 && d.id <= b.devices[i - 1]!.id))
    throw Error("invalid_encoding");
  if (C(b).length > 32768)
    throw Error("limit_exceeded");
}
export function signList(body: DeviceList["body"], signer: string, seed: Uint8Array): DeviceList {
  listBody(body);
  return { body, signer, signature: hex(sign(seed, cat(domain("device-list"), C({ body, signer })))) };
}
export function verifyList(list: DeviceList, owner: string, previous?: DeviceList): void {
  exact(list, ["body", "signer", "signature"]);
  listBody(list.body);
  bytes(list.signature, 64);
  if (C(list).length > 32768)
    throw Error("limit_exceeded");
  const b = list.body;
  if (b.owner_key !== owner)
    throw Error("untrusted_signer");
  if (!previous) {
    if (b.epoch !== 1 || b.previous !== "00".repeat(32) || list.signer !== "owner")
      throw Error("list_rollback");
  }
  else {
    if (b.binding !== previous.body.binding || b.epoch !== previous.body.epoch + 1 || b.previous !== hex(sha(C(previous))))
      throw Error("list_rollback");
    if (b.connector.id !== previous.body.connector.id || b.connector.sign_key !== previous.body.connector.sign_key)
      throw Error("untrusted_signer");
    for (const old of [previous.body.connector, ...previous.body.devices]) {
      const next = [b.connector, ...b.devices].find(d => d.id === old.id);
      if (next && next.sign_key !== old.sign_key)
        throw Error("untrusted_signer");
      if (next && (next.enc_key === old.enc_key || next.key_id === old.key_id))
        throw Error("rotation_required");
    }
    if (list.signer !== "owner")
      throw Error("untrusted_signer");
  }
  if (!verify(unhex(owner), cat(domain("device-list"), C({ body: b, signer: list.signer })), unhex(list.signature)))
    throw Error("invalid_signature");
}
export function validateHeader(h: Header): void {
  exact(h, ["v", "mode", "binding", "epoch", "sender", "seq", "id", "time", "notify_class", "bucket", "nonce", "recipients"]);
  checkMode("e2e_v1", h.mode);
  if (h.v !== 1)
    throw Error("unsupported_version");
  binding(h.binding);
  integer(h.epoch, 1);
  bytes(h.sender, 16);
  integer(h.seq, 1);
  bytes(h.id, 16);
  integer(h.time);
  bytes(h.nonce, 12);
  if (!["silent", "answer", "attention"].includes(h.notify_class))
    throw Error("invalid_shape");
  if (!Number.isInteger(h.bucket) || h.bucket < 1024 || h.bucket > 262144 || (h.bucket & (h.bucket - 1)) !== 0)
    throw Error("limit_exceeded");
  if (!Array.isArray(h.recipients) || h.recipients.length < 1 || h.recipients.length > 32 || C(h).length > 8192)
    throw Error("limit_exceeded");
  let last = "";
  for (const r of h.recipients) {
    exact(r, ["id", "key_id"]);
    bytes(r.id, 16);
    bytes(r.key_id, 16);
    if (r.id <= last)
      throw Error("invalid_shape");
    last = r.id;
  }
}
export function recipients(list: DeviceList, sender: string): Device[] {
  if (sender === list.body.connector.id)
    return list.body.devices;
  if (!list.body.devices.some(d => d.id === sender))
    throw Error("untrusted_signer");
  return [list.body.connector];
}
export function authorizeHeader(h: Header, list: DeviceList): void {
  validateHeader(h);
  if (h.binding !== list.body.binding || h.epoch !== list.body.epoch)
    throw Error("stale_epoch");
  if (canonical(h.recipients) !== canonical(recipients(list, h.sender).map(d => ({ id: d.id, key_id: d.key_id }))))
    throw Error("recipient_mismatch");
  if (h.sender !== list.body.connector.id && h.notify_class !== "silent")
    throw Error("invalid_shape");
}
export function padded(payload: unknown, bucket: number): Uint8Array {
  const encoded = C(payload);
  try {
    if (encoded.length + 4 > bucket)
      throw Error("limit_exceeded");
    const out = new Uint8Array(bucket);
    out.set(u32(encoded.length));
    out.set(encoded, 4);
    return out;
  } finally { encoded.fill(0); }
}
export function unpad(plain: Uint8Array): any {
  if (plain.length < 4)
    throw Error("invalid_shape");
  const n = new DataView(plain.buffer, plain.byteOffset, 4).getUint32(0);
  if (n > plain.length - 4 || plain.subarray(4 + n).some(x => x !== 0))
    throw Error("invalid_shape");
  return parseCanonical(plain.subarray(4, 4 + n));
}
function seal(h: Header, payload: unknown, targets: Device[], signing: Uint8Array): Envelope {
  const key = random(32), info = cat(domain("wrap"), sha(C(h)));
  let plain: Uint8Array | undefined;
  try {
    const wraps = targets.map(r => { const w = hpkeSeal(unhex(r.enc_key), info, C({ header: h, recipient: r.id }), key); return { id: r.id, enc: hex(w.enc), ct: hex(w.ct) }; });
    plain = padded(payload, h.bucket);
    const unsigned = { header: h, wraps, ciphertext: hex(aesSeal(key, unhex(h.nonce), C(h), plain)) };
    return { ...unsigned, signature: hex(sign(signing, cat(domain("envelope"), C(unsigned)))) };
  }
  finally {
    plain?.fill(0);
    key.fill(0);
  }
}
export function buildEnvelope(h: Header, payload: unknown, list: DeviceList, signing: Uint8Array): Envelope {
  authorizeHeader(h, list);
  return seal(h, payload, recipients(list, h.sender), signing);
}
function verifyEnvelope(e: Envelope, sender: Device): void {
  exact(e, ["header", "wraps", "ciphertext", "signature"]);
  if (C(e).length > 600000)
    throw Error("limit_exceeded");
  if (!Array.isArray(e.wraps) || e.wraps.length !== e.header.recipients.length)
    throw Error("recipient_mismatch");
  bytes(e.ciphertext, e.header.bucket + 16);
  bytes(e.signature, 64);
  e.wraps.forEach((w, i) => {
    exact(w, ["id", "enc", "ct"]);
    if (w.id !== e.header.recipients[i]!.id)
      throw Error("recipient_mismatch");
    bytes(w.enc, 32);
    bytes(w.ct, 48);
  });
  const { signature, ...unsigned } = e;
  if (!verify(unhex(sender.sign_key), cat(domain("envelope"), C(unsigned)), unhex(signature)))
    throw Error("invalid_signature");
}
function open(e: Envelope, recipient: string, seed: Uint8Array, sender: Device): any {
  verifyEnvelope(e, sender);
  const wrap = e.wraps.find(w => w.id === recipient);
  if (!wrap)
    throw Error("recipient_mismatch");
  const key = hpkeOpen(seed, unhex(wrap.enc), cat(domain("wrap"), sha(C(e.header))), C({ header: e.header, recipient }), unhex(wrap.ct));
  let plain: Uint8Array | undefined;
  try {
    if (key.length !== 32)
      throw Error("invalid_key");
    plain = aesOpen(key, unhex(e.header.nonce), C(e.header), unhex(e.ciphertext));
    return unpad(plain);
  }
  finally {
    plain?.fill(0);
    key.fill(0);
  }
}
export function openEnvelope(e: Envelope, recipient: string, seed: Uint8Array, list: DeviceList): any {
  exact(e, ["header", "wraps", "ciphertext", "signature"]);
  authorizeHeader(e.header, list);
  return open(e, recipient, seed, [list.body.connector, ...list.body.devices].find(d => d.id === e.header.sender)!);
}
export function newHeader(list: DeviceList, sender: string, seq: number, payload: unknown, notify: Header["notify_class"] = "silent"): Header {
  let bucket = 1024;
  while (bucket < C(payload).length + 4)
    bucket *= 2;
  const h: Header = { v: 1, mode: "e2e_v1", binding: list.body.binding, epoch: list.body.epoch, sender, seq, id: hex(random(16)), time: Date.now(), notify_class: notify, bucket, nonce: hex(random(12)), recipients: recipients(list, sender).map(d => ({ id: d.id, key_id: d.key_id })) };
  authorizeHeader(h, list);
  return h;
}
export function bootstrapEnvelope(bindingId: string, payload: unknown, sender: Identity, target: Device, envelopeId?: string): Envelope {
  const h: Header = { v: 1, mode: "e2e_v1", binding: bindingId, epoch: 1, sender: sender.device.id, seq: 1, id: envelopeId ?? hex(random(16)), time: Date.now(), notify_class: "silent", bucket: 1024, nonce: hex(random(12)), recipients: [{ id: target.id, key_id: target.key_id }] };
  while (h.bucket < C(payload).length + 4)
    h.bucket *= 2;
  if (h.bucket > 65536)
    throw Error("limit_exceeded");
  validateHeader(h);
  return seal(h, payload, [target], sender.signing);
}
function bootstrapHeader(e: Envelope, bindingId: string, target: Device, sender: Device): void {
  validateHeader(e.header);
  if (e.header.binding !== bindingId || e.header.epoch !== 1 || e.header.seq !== 1 || e.header.sender !== sender.id || e.header.notify_class !== "silent" || e.header.bucket > 65536 || C(e).length > 150000 || canonical(e.header.recipients) !== canonical([{ id: target.id, key_id: target.key_id }]))
    throw Error("invalid_shape");
}
/** Authenticate a read-only terminal retry without a retired decryption key. */
export function verifyBootstrap(e: Envelope, bindingId: string, target: Device, sender: Device): void {
  bootstrapHeader(e, bindingId, target, sender);
  verifyEnvelope(e, sender);
}
export function openBootstrap(e: Envelope, bindingId: string, self: Identity, sender: Device): any {
  bootstrapHeader(e, bindingId, self.device, sender);
  return open(e, self.device.id, self.encryption, sender);
}
export interface QR {
  v: 1;
  url: string;
  binding: string;
  mode: "e2e_v1";
  pair_id: string;
  secret: string;
  issued: number;
  expires: number;
  connector_id: string;
  connector_key_id: string;
  connector_sign: string;
  connector_enc: string;
}
export interface PairTranscript extends Omit<QR, "secret"> {
  owner_key: string;
  device: Device;
  device_nonce: string;
  connector_nonce: string;
}
export function pairing(t: PairTranscript, secret: Uint8Array, now: number) {
  exact(t, ["v", "url", "binding", "mode", "pair_id", "issued", "expires", "connector_id", "connector_key_id", "connector_sign", "connector_enc", "owner_key", "device", "device_nonce", "connector_nonce"]);
  checkMode("e2e_v1", t.mode);
  if (t.v !== 1)
    throw Error("unsupported_version");
  binding(t.binding);
  bytes(t.pair_id, 16);
  integer(t.issued);
  integer(t.expires);
  integer(now);
  // The connector issued the QR times, even when the phone returns them.
  checkProtocolTime(t.issued, t.expires, now, "self");
  const url = new URL(t.url);
  if (!["https:", "wss:"].includes(url.protocol) || url.username || url.password || url.search || url.hash || url.href !== t.url || utf8(t.url).length > 2048)
    throw Error("invalid_shape");
  bytes(t.connector_id, 16);
  bytes(t.connector_key_id, 16);
  device(t.device);
  if (t.connector_id === t.device.id || t.connector_key_id === t.device.key_id)
    throw Error("invalid_shape");
  for (const key of [t.connector_sign, t.connector_enc, t.owner_key, t.device_nonce, t.connector_nonce])
    bytes(key, 32);
  if (secret.length !== 32)
    throw Error("invalid_key");
  if (C(t).length > 8192)
    throw Error("limit_exceeded");
  const digest = sha(C(t)), prk = extract(digest, secret);
  try {
    return { hash: hex(digest), device_proof: hex(hmac(secret, cat(domain("pair-device"), digest))), connector_proof: hex(hmac(secret, cat(domain("pair-connector"), digest))), sas: hex(expand(prk, cat(domain("sas"), digest), 6)).match(/.{4}/g)!.join("-") };
  }
  finally {
    prk.fill(0);
  }
}
export interface MediaManifest {
  v: 1;
  binding: string;
  epoch: number;
  file_id: string;
  key: string;
  nonce_prefix: string;
  size: number;
  chunk_size: 65536;
  chunks: number;
  sha256: string;
  filename: string;
  mime: string;
}
export function manifest(m: MediaManifest): void {
  exact(m, ["v", "binding", "epoch", "file_id", "key", "nonce_prefix", "size", "chunk_size", "chunks", "sha256", "filename", "mime"]);
  if (m.v !== 1 || m.chunk_size !== 65536)
    throw Error("invalid_shape");
  binding(m.binding);
  integer(m.epoch, 1);
  bytes(m.file_id, 16);
  bytes(m.key, 32);
  bytes(m.nonce_prefix, 8);
  integer(m.size);
  bytes(m.sha256, 32);
  if (m.size > 104857600 || m.chunks !== Math.max(1, Math.ceil(m.size / 65536)))
    throw Error("limit_exceeded");
  if (typeof m.filename !== "string" || utf8(m.filename).length > 1024 || typeof m.mime !== "string" || utf8(m.mime).length > 255 || !/^[\x20-\x7e]+$/.test(m.mime))
    throw Error("invalid_shape");
}
function mediaAAD(m: MediaManifest, index: number): Uint8Array {
  manifest(m);
  integer(index);
  if (index >= m.chunks)
    throw Error("invalid_shape");
  return cat(domain("media"), C({ binding: m.binding, epoch: m.epoch, file_id: m.file_id, index, chunks: m.chunks, size: m.size }));
}
export function mediaSeal(m: MediaManifest, index: number, plain: Uint8Array): Uint8Array {
  const aad = mediaAAD(m, index), n = index === m.chunks - 1 ? m.size - index * 65536 : 65536;
  if (plain.length !== n)
    throw Error("invalid_shape");
  const padded = new Uint8Array(65536);
  padded.set(plain);
  return aesSeal(unhex(m.key), cat(unhex(m.nonce_prefix), u32(index)), aad, padded);
}
export function mediaOpen(m: MediaManifest, index: number, sealed: Uint8Array): Uint8Array {
  const aad = mediaAAD(m, index);
  if (sealed.length !== 65552)
    throw Error("invalid_shape");
  const plain = aesOpen(unhex(m.key), cat(unhex(m.nonce_prefix), u32(index)), aad, sealed), n = index === m.chunks - 1 ? m.size - index * 65536 : 65536;
  if (plain.subarray(n).some(x => x !== 0))
    throw Error("invalid_shape");
  return plain.slice(0, n);
}
/** No chunk is released to a caller before whole-file verification. */
export function mediaFile(m: MediaManifest, chunks: readonly Uint8Array[]): Uint8Array {
  manifest(m);
  if (chunks.length !== m.chunks)
    throw Error("media_incomplete");
  const plain = cat(...chunks.map((chunk, index) => mediaOpen(m, index, chunk)));
  if (plain.length !== m.size || hex(sha(plain)) !== m.sha256)
    throw Error("media_hash_mismatch");
  return plain;
}
