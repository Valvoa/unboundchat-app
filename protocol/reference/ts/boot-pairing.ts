// SPDX-License-Identifier: MIT
import { checkProtocolTime, type ProtocolTimestampSource } from "./protocol-time";
import { C, cat, hex, hmac, sha, sign, unhex, verify } from "./crypto";
import { domain, exact, type Device, type DeviceList, verifyList } from "./protocol";
function bytes(v: unknown, n: number) { if (typeof v !== "string" || !new RegExp(`^[0-9a-f]{${n * 2}}$`).test(v)) throw Error("invalid_shape"); }
function integer(v: unknown) { if (!Number.isSafeInteger(v) || (v as number) < 0) throw Error("invalid_shape"); }
function binding(v: unknown) { if (typeof v !== "string" || !/^gw-[A-Za-z0-9_-]{1,80}$/.test(v)) throw Error("invalid_shape"); }
function device(d: Device) { exact(d, ["id", "key_id", "sign_key", "enc_key", "admin"]); bytes(d.id, 16); bytes(d.key_id, 16); bytes(d.sign_key, 32); bytes(d.enc_key, 32); if (typeof d.admin !== "boolean") throw Error("invalid_shape"); }
function equal(a: Uint8Array, b: Uint8Array) { return a.length === b.length && a.reduce((n, v, i) => n | (v ^ b[i]!), 0) === 0; }

export interface BootSetup {
  extension: "boot_pairing_v1"; mode: "e2e_v1"; url: string;
  operation_id: string; binding: string; pair_id: string; issued: number; expires: number;
  owner_key: string; device: Device; device_nonce: string; provider: "hetzner" | "digitalOcean" | "manual";
}
export interface BootTranscript { setup: BootSetup; server_id: string; connector: Device; connector_nonce: string }
export interface BootProof { transcript: BootTranscript; connector_proof: string; connector_signature: string }
export interface BootCommit extends BootProof { device_proof: string; device_signature: string; list: DeviceList }
export function checkSetup(s: BootSetup, now: number, source: ProtocolTimestampSource = "peer"): void {
  exact(s, ["extension", "mode", "url", "operation_id", "binding", "pair_id", "issued", "expires", "owner_key", "device", "device_nonce", "provider"]);
  if (s.extension !== "boot_pairing_v1" || s.mode !== "e2e_v1") throw Error("downgrade_refused");
  binding(s.binding); bytes(s.operation_id, 16); bytes(s.pair_id, 16); bytes(s.owner_key, 32); bytes(s.device_nonce, 32); device(s.device);
  integer(s.issued); integer(s.expires); integer(now);
  checkProtocolTime(s.issued, s.expires, now, source, 600000, "pair_expired");
  if (!s.device.admin || !["hetzner", "digitalOcean", "manual"].includes(s.provider) || typeof s.url !== "string" || s.url.length > 2048) throw Error("invalid_shape");
  if (s.provider === "manual" && s.binding !== `gw-byoc-${s.operation_id}`) throw Error("invalid_shape");
  const u = new URL(s.url);
  if (!["https:", "wss:"].includes(u.protocol) || u.href !== s.url || u.pathname !== "/e2e/v1" || u.username || u.password || u.search || u.hash) throw Error("invalid_shape");
}
export function checkTranscript(t: BootTranscript, now: number, source: ProtocolTimestampSource = "peer"): void {
  exact(t, ["setup", "server_id", "connector", "connector_nonce"]); checkSetup(t.setup, now, source); device(t.connector); bytes(t.connector_nonce, 32);
  if (t.connector.admin || typeof t.server_id !== "string" || !/^[A-Za-z0-9_-]{1,80}$/.test(t.server_id)) throw Error("invalid_shape");
  if (t.setup.provider === "manual" && t.server_id !== `manual-${t.setup.operation_id}`) throw Error("invalid_shape");
  for (const k of ["id", "key_id", "sign_key", "enc_key"] as const) if (t.connector[k] === t.setup.device[k]) throw Error("invalid_shape");
  if (C(t).length > 8192) throw Error("limit_exceeded");
}
export async function bootProofs(t: BootTranscript, secret: Uint8Array, now: number, source: ProtocolTimestampSource = "peer") {
  checkTranscript(t, now, source); if (secret.length !== 32) throw Error("invalid_key");
  const hash = await sha(C(t));
  return { hash: hex(hash), connector_proof: hex(await hmac(secret, cat(domain("boot-connector"), hash))), device_proof: hex(await hmac(secret, cat(domain("boot-device"), hash))) };
}
export async function bootSignature(t: BootTranscript, seed: Uint8Array): Promise<string> { return hex(await sign(seed, cat(domain("boot-transcript"), C(t)))); }
/** The phone checks its own setup even though the connector supplied the proof. */
export async function verifyBootProof(p: BootProof, secret: Uint8Array, now: number, source: ProtocolTimestampSource = "self"): Promise<void> {
  const d = await bootProofs(p.transcript, secret, now, source); bytes(p.connector_proof, 32); bytes(p.connector_signature, 64);
  if (!equal(unhex(p.connector_proof), unhex(d.connector_proof)) || !await verify(unhex(p.transcript.connector.sign_key), cat(domain("boot-transcript"), C(p.transcript)), unhex(p.connector_signature))) throw Error("invalid_signature");
}
export async function verifyBootCommit(p: BootCommit, secret: Uint8Array, now: number): Promise<void> {
  exact(p, ["transcript", "connector_proof", "connector_signature", "device_proof", "device_signature", "list"]);
  // The connector receives the phone-issued setup back in the commit.
  await verifyBootProof(p, secret, now, "peer"); bytes(p.device_proof, 32); bytes(p.device_signature, 64);
  const t = p.transcript, d = await bootProofs(t, secret, now);
  if (!equal(unhex(p.device_proof), unhex(d.device_proof)) || !await verify(unhex(t.setup.device.sign_key), cat(domain("boot-transcript"), C(t)), unhex(p.device_signature))) throw Error("invalid_signature");
  await verifyList(p.list, t.setup.owner_key);
  const expected = { v: 1, binding: t.setup.binding, epoch: 1, previous: "00".repeat(32), owner_key: t.setup.owner_key, connector: t.connector, devices: [t.setup.device] };
  if (hex(await sha(C(p.list.body))) !== hex(await sha(C(expected)))) throw Error("untrusted_signer");
}
