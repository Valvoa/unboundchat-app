// SPDX-License-Identifier: MIT
import { afterEach, expect, test } from "bun:test";
import { sign } from "node:crypto";
import { manifestBytes, verifyManifest } from "../../src/ops/manifest";
import { cleanup, signedManifest } from "./fixtures";
afterEach(cleanup);

test("bad manifest signature and stale manifests are refused", () => {
  const now = Date.now(); const f = signedManifest(now);
  expect(verifyManifest(f.signed, f.keys.publicKey, now, 1)).toEqual(f.manifest);
  expect(() => verifyManifest({ ...f.signed, signature: Buffer.alloc(64).toString("base64url") }, f.keys.publicKey, now, 1)).toThrow("manifest_signature");
  expect(() => verifyManifest(f.signed, f.keys.publicKey, now + 60001, 1)).toThrow("manifest_stale");
  expect(() => verifyManifest(f.signed, f.keys.publicKey, now, 3)).toThrow("manifest_stale");
  expect(() => verifyManifest(f.signed, f.keys.publicKey, now - 60000, 1)).toThrow("manifest_stale");
});
test("the tested matrix rejects latest and data tampering", () => {
  const f = signedManifest(); f.manifest.pairs[0]!.agentVersion = "latest";
  expect(() => manifestBytes(f.manifest)).toThrow("manifest_invalid");
  f.manifest.pairs[0]!.agentVersion = "3.0.0";
  expect(() => verifyManifest(f.signed, f.keys.publicKey)).toThrow("manifest_signature");
  f.manifest.expiresAt = f.manifest.issuedAt + 8 * 86400000;
  const signed = { manifest: f.manifest, signature: sign(null, manifestBytes(f.manifest), f.keys.privateKey).toString("base64url") };
  expect(() => verifyManifest(signed, f.keys.publicKey)).toThrow("manifest_stale");
});
