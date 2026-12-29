// SPDX-License-Identifier: MIT
import { createHash, createPrivateKey, createPublicKey, generateKeyPairSync, sign } from "node:crypto";
import { chmodSync, closeSync, existsSync, lstatSync, mkdirSync, openSync, readFileSync, renameSync, unlinkSync, writeFileSync, fsyncSync } from "node:fs";
import { join } from "node:path";
import { check, object, text } from "./protocol";

export function privateDirectory(path: string) {
  mkdirSync(path, { recursive: true, mode: 0o700 });
  check(lstatSync(path).isDirectory() && !lstatSync(path).isSymbolicLink(), "openclaw_unsafe_directory");
  chmodSync(path, 0o700);
}
export function readPrivate(path: string): unknown {
  check(lstatSync(path).isFile() && !lstatSync(path).isSymbolicLink(), "openclaw_unsafe_file");
  chmodSync(path, 0o600);
  try { return JSON.parse(readFileSync(path, "utf8")); }
  catch (error) { throw new Error("openclaw_invalid_private_store"); }
}
/** Publish before any remote mutation. A crash cannot silently drop the local
 * once-only approval claim. Each binding must have its own data directory. */
export function writePrivate(path: string, value: unknown) {
  writePrivateJson(path, JSON.stringify(value));
}
export function writePrivateJson(path: string, json: string, onRename?: () => void) {
  if (existsSync(path)) check(lstatSync(path).isFile() && !lstatSync(path).isSymbolicLink(), "openclaw_unsafe_file");
  const temporary = `${path}.${crypto.randomUUID()}.tmp`;
  const fd = openSync(temporary, "wx", 0o600);
  try {
    try { writeFileSync(fd, json); fsyncSync(fd); }
    finally { closeSync(fd); }
    renameSync(temporary, path);
  } catch (error) {
    unlinkSync(temporary);
    throw error;
  }
  onRename?.();
  syncPrivateDirectory(path);
}
export function syncPrivateDirectory(path: string) {
  const dir = openSync(join(path, ".."), "r");
  try { fsyncSync(dir); } finally { closeSync(dir); }
}
export class DeviceIdentity {
  readonly id: string;
  readonly publicKey: string;
  private readonly key;
  constructor(dataDir: string) {
    privateDirectory(dataDir);
    const path = join(dataDir, "openclaw-identity.json");
    if (!existsSync(path)) {
      const pair = generateKeyPairSync("ed25519");
      const fd = openSync(path, "wx", 0o600);
      try { writeFileSync(fd, JSON.stringify({ privateKey: pair.privateKey.export({ format: "pem", type: "pkcs8" }) })); fsyncSync(fd); }
      finally { closeSync(fd); }
    }
    const saved = readPrivate(path);
    check(object(saved) && text(saved.privateKey), "openclaw_invalid_identity");
    this.key = createPrivateKey(saved.privateKey);
    check(this.key.asymmetricKeyType === "ed25519", "openclaw_invalid_identity");
    const der = createPublicKey(this.key).export({ format: "der", type: "spki" });
    const raw = der.subarray(-32);
    this.id = createHash("sha256").update(raw).digest("hex");
    this.publicKey = raw.toString("base64url");
  }
  proof(nonce: string, signedAt: number, scopes: readonly string[], token: string, platform: string) {
    // Signature payload v3 is distinct from wire protocol v4.
    // https://github.com/openclaw/openclaw/blob/main/packages/gateway-client/src/device-auth.ts#L22
    const normalized = platform.trim().replace(/[A-Z]/g, c => c.toLowerCase());
    const payload = ["v3", this.id, "gateway-client", "backend", "operator", scopes.join(","), String(signedAt), token, nonce, normalized, ""].join("|");
    return { id: this.id, publicKey: this.publicKey, signature: sign(null, Buffer.from(payload), this.key).toString("base64url"), signedAt, nonce };
  }
}
