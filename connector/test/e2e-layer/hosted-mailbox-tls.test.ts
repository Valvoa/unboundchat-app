// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { X509Certificate } from "node:crypto";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { hostedMailbox } from "../support/hosted-mailbox";

test("hosted TLS accepts a verifier clock sampled before synchronous certificate generation", async () => {
  const scratch = join(import.meta.dir, ".scratch"); mkdirSync(scratch, { recursive: true });
  const dir = mkdtempSync(join(scratch, "tls-clock-"));
  // A loaded Bun loop can retain a TLS verification timestamp from before
  // spawnSync. Cross a whole certificate second without advancing that loop.
  const sampled = Math.floor(new Date().getTime() / 1000);
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 1100);
  const host = hostedMailbox();
  try {
    const certPath = join(dir, "cert.pem"); writeFileSync(certPath, host.cert);
    const verify = (at: number, ip = "127.0.0.1") => Bun.spawnSync(["openssl", "verify", "-CAfile", certPath, "-verify_ip", ip, "-attime", String(at), certPath], { stdout: "pipe", stderr: "pipe", timeout: 5000 });
    const verified = verify(sampled);
    expect(verified.stderr.toString()).toBe("");
    expect(verified.exitCode).toBe(0);
    // The skew allowance must preserve both validity boundaries and identity.
    const cert = new X509Certificate(host.cert);
    for (const [result, reason] of [
      [verify(Math.floor(Date.parse(cert.validFrom) / 1000) - 1), "certificate is not yet valid"],
      [verify(Math.floor(Date.parse(cert.validTo) / 1000) + 1), "certificate has expired"],
      [verify(sampled, "127.0.0.2"), "IP address mismatch"],
    ] as const) {
      expect(result.exitCode).not.toBe(0);
      expect(result.stderr.toString()).toContain(reason);
    }
    const response = await fetch(host.url.replace("wss:", "https:").replace("/e2e/v1", "/"), { tls: { ca: host.cert }, signal: AbortSignal.timeout(5000) });
    expect(response.status).toBe(404);
  } finally { await host.close(); rmSync(dir, { recursive: true, force: true }); }
}, 45000);
