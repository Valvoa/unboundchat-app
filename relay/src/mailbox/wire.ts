// SPDX-License-Identifier: MIT
/** Public E2E v1 metadata only. Content encryption belongs to endpoints. */
export type NotifyClass = "silent" | "answer" | "attention";
export interface Device { id: string; key_id: string; sign_key: string; enc_key: string; admin: boolean }
export interface SignedList {
  body: { v: 1; binding: string; epoch: number; previous: string; owner_key: string; connector: Device; devices: Device[] };
  signer: "owner"; signature: string;
}
export interface Header {
  v: 1; mode: "e2e_v1"; binding: string; epoch: number; sender: string; seq: number; id: string;
  time: number; notify_class: NotifyClass; bucket: number; nonce: string; recipients: { id: string; key_id: string }[];
}
export interface Envelope { header: Header; wraps: { id: string; enc: string; ct: string }[]; ciphertext: string; signature: string }
export interface AuthChallenge { v: 1; origin: string; binding: string; endpoint: string; nonce: string; issued: number; expires: number }
export interface AuthFrame { type: "auth"; provider: "device-key" | "supabase"; challenge: AuthChallenge; signature: string; token: string | null }
export interface BlobProofBody {
  v: 1; session: string; origin: string; binding: string; endpoint: string; epoch: number;
  method: "PUT" | "GET"; file_id: string; index: number; digest: string; nonce: string; expires: number;
}
export interface BlobProof { body: BlobProofBody; signature: string }
export interface RecoveryHint { body: { v: 1; binding: string; epoch: number; list_hash: string; sender: string; id: string; code: "stream_reset_required" }; signature: string }
export const DAY = 86_400_000;
export const RETENTION = 28 * DAY;
export const ZERO = "00".repeat(32);
export class MailboxError extends Error {
  constructor(readonly code: string, readonly status = 400) { super(code); }
}
export function requireThat(value: unknown, code = "invalid_shape", status = 400): asserts value {
  if (!value) throw new MailboxError(code, status);
}
export function exact(value: unknown, keys: string[]): asserts value is Record<string, unknown> {
  requireThat(value !== null && typeof value === "object" && !Array.isArray(value));
  requireThat(Object.keys(value).sort().join(",") === [...keys].sort().join(","));
}
export function uint(value: unknown, min = 0): asserts value is number {
  requireThat(typeof value === "number" && Number.isSafeInteger(value) && value >= min);
}
export function hexField(value: unknown, bytes: number): asserts value is string {
  requireThat(typeof value === "string" && value.length === bytes * 2 && /^[0-9a-f]+$/.test(value));
}
export function gateway(value: unknown): asserts value is string {
  requireThat(typeof value === "string" && /^gw-[A-Za-z0-9_-]{1,80}$/.test(value));
}
export const utf8 = (value: string) => new TextEncoder().encode(value);
export const hex = (value: Uint8Array) => Array.from(value, b => b.toString(16).padStart(2, "0")).join("");
export const unhex = (value: string) => Uint8Array.from(value.match(/../g) ?? [], b => parseInt(b, 16));
export const randomHex = (bytes: number) => hex(crypto.getRandomValues(new Uint8Array(bytes)));
export const digest = async (bytes: Uint8Array) => hex(new Uint8Array(await crypto.subtle.digest("SHA-256", bytes)));
export function canonical(value: unknown, depth = 0): string {
  requireThat(depth <= 32, "limit_exceeded");
  if (value === null || typeof value === "boolean") return JSON.stringify(value);
  if (typeof value === "number" && Number.isSafeInteger(value) && value >= 0 && !Object.is(value, -0)) return String(value);
  if (typeof value === "string") {
    requireThat(!/[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/u.test(value), "invalid_encoding");
    return JSON.stringify(value);
  }
  if (Array.isArray(value)) {
    requireThat(depth < 32 && value.length <= 1000, "limit_exceeded");
    return `[${value.map(item => canonical(item, depth + 1)).join(",")}]`;
  }
  if (value && typeof value === "object" && Object.getPrototypeOf(value) === Object.prototype) {
    const object = value as Record<string, unknown>, keys = Object.keys(object).sort();
    requireThat(depth < 32 && keys.length <= 128, "limit_exceeded");
    return `{${keys.map(key => {
      requireThat(/^[A-Za-z][A-Za-z0-9_]*$/.test(key), "invalid_encoding");
      return `${JSON.stringify(key)}:${canonical(object[key], depth + 1)}`;
    }).join(",")}}`;
  }
  throw new MailboxError("invalid_encoding");
}
export const C = (value: unknown) => utf8(canonical(value));
export function decode(bytes: Uint8Array, max = 1_048_576): unknown {
  requireThat(bytes.length <= max, "limit_exceeded", 413);
  requireThat(!(bytes[0] === 239 && bytes[1] === 187 && bytes[2] === 191), "invalid_encoding");
  let text: string;
  try { text = new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(bytes); }
  catch (error) { throw new MailboxError("invalid_encoding", 400); }
  let nesting = 0, quoted = false, escaped = false;
  for (const ch of text) {
    if (quoted) {
      if (escaped) escaped = false;
      else if (ch === "\\") escaped = true;
      else if (ch === '"') quoted = false;
    } else if (ch === '"') quoted = true;
    else if (ch === "{" || ch === "[") requireThat(++nesting <= 32, "limit_exceeded");
    else if (ch === "}" || ch === "]") nesting--;
  }
  let value: unknown;
  try { value = JSON.parse(text); }
  catch (error) { throw new MailboxError("invalid_encoding", 400); }
  requireThat(canonical(value) === text, "invalid_encoding");
  return value;
}
export function signingBytes(label: string, value: unknown): Uint8Array {
  const prefix = utf8(`UnboundChat/e2e_v1/${label}\0`), body = C(value);
  const bytes = new Uint8Array(prefix.length + body.length); bytes.set(prefix); bytes.set(body, prefix.length); return bytes;
}
export async function verify(key: string, label: string, value: unknown, signature: string): Promise<void> {
  hexField(key, 32); hexField(signature, 64);
  try {
    const publicKey = await crypto.subtle.importKey("raw", unhex(key), "Ed25519", false, ["verify"]);
    requireThat(await crypto.subtle.verify("Ed25519", publicKey, unhex(signature), signingBytes(label, value)), "invalid_envelope");
  } catch (error) { throw new MailboxError("invalid_envelope"); }
}
export function checkDevice(value: unknown): asserts value is Device {
  exact(value, ["id", "key_id", "sign_key", "enc_key", "admin"]);
  hexField(value.id, 16); hexField(value.key_id, 16); hexField(value.sign_key, 32); hexField(value.enc_key, 32);
  requireThat(typeof value.admin === "boolean");
}
export function checkList(value: unknown): asserts value is SignedList {
  exact(value, ["body", "signer", "signature"]); hexField(value.signature, 64);
  requireThat(value.signer === "owner", "untrusted_signer");
  exact(value.body, ["v", "binding", "epoch", "previous", "owner_key", "connector", "devices"]);
  const b = value.body;
  requireThat(b.v === 1); gateway(b.binding); uint(b.epoch, 1); hexField(b.previous, 32); hexField(b.owner_key, 32);
  checkDevice(b.connector); requireThat(!b.connector.admin);
  requireThat(Array.isArray(b.devices) && b.devices.length >= 1 && b.devices.length <= 32);
  b.devices.forEach(checkDevice);
  const devices = b.devices as Device[], all = [b.connector, ...devices];
  requireThat(devices.every((d, i) => i === 0 || d.id > devices[i - 1]!.id));
  for (const field of ["id", "key_id", "sign_key", "enc_key"] as const) requireThat(new Set(all.map(d => d[field])).size === all.length);
  requireThat(C(value).length <= 32768, "limit_exceeded");
}
export const members = (list: SignedList) => [list.body.connector, ...list.body.devices];
export function recipients(list: SignedList, sender: string): Device[] {
  if (sender === list.body.connector.id) return list.body.devices;
  requireThat(list.body.devices.some(d => d.id === sender), "forbidden", 403);
  return [list.body.connector];
}
export async function checkEnvelope(value: unknown, list: SignedList, endpoint: string): Promise<Envelope> {
  exact(value, ["header", "wraps", "ciphertext", "signature"]);
  exact(value.header, ["v", "mode", "binding", "epoch", "sender", "seq", "id", "time", "notify_class", "bucket", "nonce", "recipients"]);
  const h = value.header;
  requireThat(h.mode === "e2e_v1", "downgrade_refused"); requireThat(h.v === 1);
  gateway(h.binding); uint(h.epoch, 1); hexField(h.sender, 16); uint(h.seq, 1); hexField(h.id, 16); uint(h.time); hexField(h.nonce, 12);
  requireThat(h.binding === list.body.binding && h.epoch === list.body.epoch, "stale_epoch");
  requireThat(h.sender === endpoint, "forbidden", 403);
  requireThat(h.notify_class === "silent" || h.notify_class === "answer" || h.notify_class === "attention");
  requireThat(h.sender === list.body.connector.id || h.notify_class === "silent");
  uint(h.bucket, 1024); requireThat(h.bucket <= 262144 && (h.bucket & (h.bucket - 1)) === 0, "limit_exceeded");
  const targets = recipients(list, endpoint).map(d => ({ id: d.id, key_id: d.key_id }));
  requireThat(canonical(h.recipients) === canonical(targets), "recipient_mismatch");
  requireThat(Array.isArray(value.wraps) && value.wraps.length === targets.length);
  value.wraps.forEach((wrap, i) => {
    exact(wrap, ["id", "enc", "ct"]); requireThat(wrap.id === targets[i]!.id); hexField(wrap.enc, 32); hexField(wrap.ct, 48);
  });
  hexField(value.ciphertext, h.bucket + 16); hexField(value.signature, 64);
  requireThat(C(h).length <= 8192 && C(value).length <= 600000, "limit_exceeded");
  const envelope = value as unknown as Envelope;
  await verify(members(list).find(d => d.id === endpoint)!.sign_key, "envelope", { header: h, wraps: value.wraps, ciphertext: value.ciphertext }, value.signature);
  return envelope;
}
export async function boundedBody(request: Pick<Request, "body">, max: number, timeoutMs?: number): Promise<Uint8Array> {
  const reader = request.body?.getReader(); if (!reader) return new Uint8Array();
  let length = 0, complete = false; const chunks: Uint8Array[] = [];
  let timer: ReturnType<typeof setTimeout> | undefined;
  const deadline = timeoutMs === undefined ? undefined : new Promise<never>((_, reject) => {
    timer = setTimeout(() => reject(new MailboxError("body_timed_out", 408)), timeoutMs);
  });
  try {
    for (;;) {
      const next = await (deadline ? Promise.race([reader.read(), deadline]) : reader.read());
      if (next.done) { complete = true; break; }
      length += next.value.length;
      if (length > max) throw new MailboxError("limit_exceeded", 413);
      chunks.push(next.value);
    }
  } finally {
    if (timer !== undefined) clearTimeout(timer);
    // A hostile source may never settle its cancellation promise. Report its
    // rejection without holding admission or the response waiting for it.
    if (!complete) void reader.cancel("body_rejected").catch(error => {
      console.log(JSON.stringify({ code: "mailbox.body_cancel.failed", errorType: "StreamError", errorCode: "body_cancel_failed" }));
    });
    reader.releaseLock();
  }
  const bytes = new Uint8Array(length); let offset = 0;
  for (const chunk of chunks) { bytes.set(chunk, offset); offset += chunk.length; } return bytes;
}
