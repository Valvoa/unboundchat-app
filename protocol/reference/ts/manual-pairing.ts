// SPDX-License-Identifier: MIT
import { checkProtocolTime } from "./protocol-time";
import { cat, hex, sha, unhex } from "./crypto";
import { domain } from "./protocol";

/** Clipboard capability. Never include this object or its encoding in logs. */
export interface ManualPairingCode {
  origin: string; operationId: string; setupHash: string;
  secret: string; candidateToken: string; expires: number;
}
function validate(value: ManualPairingCode, now: number, receiving = false): void {
  const u = new URL(value.origin);
  if (u.protocol !== "https:" || u.origin !== value.origin || value.origin.length > 255 ||
      !/^[\x21-\x7e]+$/.test(value.origin) ||
      !/^[0-9a-f]{32}$/.test(value.operationId) ||
      ![value.setupHash, value.secret, value.candidateToken].every(v => /^[0-9a-f]{64}$/.test(v))) throw Error("invalid_shape");
  if (!Number.isSafeInteger(value.expires) || value.expires <= now) throw Error("pair_expired");
  if (receiving) checkProtocolTime(value.expires - 600000, value.expires, now, "peer");
  else if (value.expires > now + 600000) throw Error("pair_expired");
}
export async function encodeManualPairingCode(value: ManualPairingCode, now = Date.now()): Promise<string> {
  validate(value, now);
  const origin = Buffer.from(value.origin, "ascii"), expiry = Buffer.alloc(8);
  expiry.writeBigUInt64BE(BigInt(value.expires));
  const payload = cat(Uint8Array.of(origin.length), origin, expiry, unhex(value.operationId),
    unhex(value.setupHash), unhex(value.secret), unhex(value.candidateToken));
  const checksum = hex((await sha(cat(domain("manual-code-v1"), payload))).slice(0, 4));
  return `ubp1.${Buffer.from(payload).toString("base64url")}.${checksum}`;
}
export async function decodeManualPairingCode(code: string, now = Date.now()): Promise<ManualPairingCode> {
  if (typeof code !== "string" || code.length > 520 || !/^ubp1\.[A-Za-z0-9_-]+\.[0-9a-f]{8}$/.test(code)) throw Error("invalid_shape");
  const [, encoded, checksum] = code.split("."), payload = Buffer.from(encoded!, "base64url");
  if (payload.toString("base64url") !== encoded || payload.length < 122 || payload.length !== 121 + payload[0]!) throw Error("invalid_shape");
  if (hex((await sha(cat(domain("manual-code-v1"), payload))).slice(0, 4)) !== checksum) throw Error("invalid_checksum");
  const end = 1 + payload[0]!;
  if (payload.subarray(1, end).some(v => v < 0x21 || v > 0x7e)) throw Error("invalid_shape");
  const value = { origin: payload.subarray(1, end).toString("ascii"), expires: Number(payload.readBigUInt64BE(end)),
    operationId: hex(payload.subarray(end + 8, end + 24)), setupHash: hex(payload.subarray(end + 24, end + 56)),
    secret: hex(payload.subarray(end + 56, end + 88)), candidateToken: hex(payload.subarray(end + 88)) };
  validate(value, now, true); return value;
}
