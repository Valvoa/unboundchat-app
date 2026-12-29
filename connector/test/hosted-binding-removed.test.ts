// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { join } from "node:path";
import { createIdentity } from "../src/e2e/pairing";
import { WssMailboxClient } from "../src/e2e/mailbox";

test("TLS HTTP 410 upgrade rejection is a distinct terminal deleted-binding error", async () => {
  const base = join(import.meta.dir, ".scratch"); mkdirSync(base, { recursive: true, mode: 0o700 });
  const dir = mkdtempSync(join(base, "removed-")), key = join(dir, "tls.key"), cert = join(dir, "tls.crt");
  const generated = Bun.spawnSync(["openssl", "req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes", "-config", "/dev/null", "-keyout", key, "-out", cert, "-days", "1", "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1"], { stdout: "ignore", stderr: "ignore" });
  expect(generated.exitCode).toBe(0);
  const tls = { key: readFileSync(key, "utf8"), cert: readFileSync(cert, "utf8") };
  let checks = 0;
  const server = Bun.serve({ hostname: "127.0.0.1", port: 0, tls,
    fetch(request) {
      checks++;
      expect(new URL(request.url).searchParams.get("binding")).toBe("gw-removed");
      return Response.json({ error: "mailbox_deleted" }, { status: 410 });
    },
  });
  try {
    await expect(WssMailboxClient.connect(`wss://127.0.0.1:${server.port}/e2e/v1`, "gw-removed", createIdentity(), undefined, tls.cert, "hosted")).rejects.toThrow("mailbox_deleted");
    expect(checks).toBe(2);
  } finally { await server.stop(true); rmSync(dir, { recursive: true, force: true }); }
});
