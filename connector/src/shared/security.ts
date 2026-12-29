// SPDX-License-Identifier: MIT
import { createHash, createHmac, randomBytes, timingSafeEqual } from "node:crypto";
import { chmodSync, closeSync, existsSync, lstatSync, mkdirSync, openSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { requireValue } from "./errors";
export const secret = () => randomBytes(32).toString("base64url");
export const hash = (value: string | Uint8Array) => createHash("sha256").update(value).digest("hex");
export function equal(a: string, b: string): boolean {
  const left = Buffer.from(a), right = Buffer.from(b);
  return left.length === right.length && timingSafeEqual(left, right);
}
export function privateDir(path: string): void {
  mkdirSync(path, { recursive: true, mode: 0o700 });
  requireValue(lstatSync(path).isDirectory() && !lstatSync(path).isSymbolicLink(), "unsafe_data_directory");
  chmodSync(path, 0o700);
}
export function privateFile(path: string): void {
  if (!existsSync(path))
    closeSync(openSync(path, "wx", 0o600));
  requireValue(lstatSync(path).isFile() && !lstatSync(path).isSymbolicLink(), "unsafe_data_file");
  chmodSync(path, 0o600);
}
export function devToken(dataDir: string): string {
  const path = join(dataDir, "dev-transport.token");
  if (!existsSync(path))
    writeFileSync(path, secret(), { flag: "wx", mode: 0o600 });
  privateFile(path);
  const value = readFileSync(path, "utf8").trim();
  requireValue(/^[A-Za-z0-9_-]{43}$/.test(value), "invalid_dev_token");
  return value;
}
/** Stock auth.py make_upgrade_token: HMAC over gatewayId:expiry, UTF-8, unpadded base64url. */
export function readUpgradeToken(header: string | null): {
  gatewayId: string;
  signed: string;
  signature: string;
  expiry: number;
} | null {
  if (!header?.startsWith("Bearer ") || header.length > 1024)
    return null;
  const token = header.slice(7);
  if (!/^[A-Za-z0-9_-]+$/.test(token))
    return null;
  const decoded = Buffer.from(token, "base64url").toString("utf8");
  const match = /^(gw-[A-Za-z0-9._-]+):([0-9]{1,10}):([a-f0-9]{64})$/.exec(decoded);
  return match ? {
    gatewayId: match[1]!, expiry: Number(match[2]), signed: `${match[1]}:${match[2]}`, signature: match[3]!
  } : null;
}
export function verifyUpgradeToken(token: NonNullable<ReturnType<typeof readUpgradeToken>>, key: string): boolean {
  const now = Math.floor(Date.now() / 1000);
  return token.expiry > now && token.expiry <= now + 300 && equal(token.signature, createHmac("sha256", key).update(token.signed).digest("hex"));
}
export function loopback(host: string): boolean {
  // No DNS resolution: aliases can be rebound to a public address.
  return host === "127.0.0.1" || host === "::1";
}
