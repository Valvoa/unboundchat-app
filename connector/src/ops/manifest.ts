// SPDX-License-Identifier: MIT
import { verify, type KeyObject } from "node:crypto";
import { requireOps, token } from "./common";

export interface TestedPair {
  id: string;
  connectorVersion: string;
  agentKind: "hermes" | "openclaw";
  agentVersion: string;
  os: string;
  arch: string;
  fromDataFormats: number[];
  dataFormat: number;
  /** The rollback binary MUST understand all post-check delivery/dedup writes. */
  deliveryFormat: number;
  artifactBytes: number;
  artifactSha256: string;
}
export interface VersionManifest {
  schema: 1; revision: number; issuedAt: number; expiresAt: number; pairs: TestedPair[];
}
export interface SignedManifest { manifest: VersionManifest; signature: string }
const integer = (n: unknown) => Number.isSafeInteger(n) && (n as number) > 0;
const pinnedVersion = (n: unknown): n is string => typeof n === "string" && n.length <= 128 &&
  /^(?:v?\d+\.\d+\.\d+(?:-[A-Za-z0-9.-]+)?(?:\+[A-Za-z0-9.-]+)?|[a-f0-9]{7,64})$/.test(n) &&
  !/(?:^|[._+-])latest(?:$|[._+-])/i.test(n);
function canonical(m: VersionManifest): VersionManifest {
  requireOps(m?.schema === 1 && integer(m.revision) && integer(m.issuedAt) && integer(m.expiresAt) &&
    Array.isArray(m.pairs) && m.pairs.length > 0 && m.pairs.length <= 1000, "manifest_invalid");
  const ids = new Set<string>();
  const pairs = m.pairs.map(p => {
    requireOps(p && token(p.id) && !ids.has(p.id) && pinnedVersion(p.connectorVersion) && pinnedVersion(p.agentVersion) &&
      ["hermes", "openclaw"].includes(p.agentKind) && token(p.os) && token(p.arch) &&
      Array.isArray(p.fromDataFormats) && p.fromDataFormats.length > 0 && p.fromDataFormats.length <= 100 &&
      p.fromDataFormats.every(integer) && integer(p.dataFormat) && integer(p.deliveryFormat) &&
      integer(p.artifactBytes) && /^[a-f0-9]{64}$/.test(p.artifactSha256), "manifest_invalid");
    ids.add(p.id);
    return { id: p.id, connectorVersion: p.connectorVersion, agentKind: p.agentKind, agentVersion: p.agentVersion,
      os: p.os, arch: p.arch, fromDataFormats: [...p.fromDataFormats], dataFormat: p.dataFormat,
      deliveryFormat: p.deliveryFormat, artifactBytes: p.artifactBytes, artifactSha256: p.artifactSha256 };
  });
  return { schema: 1, revision: m.revision, issuedAt: m.issuedAt, expiresAt: m.expiresAt, pairs };
}
export function manifestBytes(manifest: VersionManifest): Buffer {
  return Buffer.from("unbound-tested-pairs-v1\n" + JSON.stringify(canonical(manifest)));
}
export function verifyManifest(signed: SignedManifest, publicKey: KeyObject, now = Date.now(), minimumRevision = 0): VersionManifest {
  const manifest = canonical(signed.manifest);
  requireOps(publicKey.asymmetricKeyType === "ed25519" && /^[A-Za-z0-9_-]{86}$/.test(signed.signature) &&
    verify(null, manifestBytes(manifest), publicKey, Buffer.from(signed.signature, "base64url")), "manifest_signature");
  requireOps(manifest.issuedAt <= now && manifest.expiresAt > now && manifest.expiresAt > manifest.issuedAt &&
    manifest.expiresAt - manifest.issuedAt <= 7 * 86400000 && manifest.revision >= minimumRevision, "manifest_stale");
  return manifest;
}
