// SPDX-License-Identifier: MIT
import { assertReleased, rebind } from "../support/ports";
import { expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { join, resolve } from "node:path";
import { createConnectorCore } from "../../src/core/index";

const python = process.env.UNBOUND_E2E_HERMES_PYTHON;
const source = process.env.UNBOUND_E2E_HERMES_SRC;

// No concurrent workers. All Python homes, temp files and bytecode
// stay in build/e2e; upstream and the user's real Hermes home are read-only.
for (const enrollment of ["ambient-cli", "direct-helper"]) {
  test.skipIf(!python || !source)(`stock Hermes (${enrollment}): sessions, controls, media and restart`, async () => {
    const gitDir = resolve(source!, ".git");
    const head = readFileSync(join(gitDir, "HEAD"), "utf8").trim();
    const commit = head.startsWith("ref: ") ? readFileSync(join(gitDir, head.slice(5)), "utf8").trim() : head;
    expect(commit).toBe("91483c6294d6e4cfc28ea18bf97badff33eb82e0");
    const scratch = resolve(import.meta.dir, "../../build/e2e");
    mkdirSync(scratch, { recursive: true, mode: 0o700 });
    const root = mkdtempSync(join(scratch, "stock-"));
    for (const name of ["home", "tmp", "hermes", "config", "cache"])
      mkdirSync(join(root, name), { mode: 0o700 });
    const core = createConnectorCore();
    const config = { devPlaintext: true, dataDir: join(root, "connector"), listen: { host: "127.0.0.1", port: 0 } };
    const binding = await core.createBinding(config, "default");
    let running = await core.startConnector(config);
    const identityUrl = running.listenUrl + new URL(binding.hermesEnrollEnv!.GATEWAY_RELAY_IDP_TOKEN_URL!).pathname;
    const child = Bun.spawn([python!, resolve(import.meta.dir, "stock-hermes.fixture.py")], {
      cwd: root, stdin: "pipe", stdout: "pipe", stderr: "pipe",
      env: {
        PATH: "/usr/bin:/bin", HOME: join(root, "home"), TMPDIR: join(root, "tmp"),
        XDG_CONFIG_HOME: join(root, "config"), XDG_CACHE_HOME: join(root, "cache"),
        HERMES_HOME: join(root, "hermes"), PYTHONPATH: resolve(source!),
        PYTHONDONTWRITEBYTECODE: "1", PYTHONUNBUFFERED: "1", NO_PROXY: "*",
      },
    });
    const stderr = new Response(child.stderr).text();
    const timeout = setTimeout(() => child.kill(), 90_000);
    let complete = false, restarts = 0;
    try {
      child.stdin.write(JSON.stringify({
        base: running.listenUrl, gatewayId: binding.binding.id, enrollmentToken: binding.enrollmentToken,
        devToken: readFileSync(join(config.dataDir, "dev-transport.token"), "utf8"),
        identityUrl, enrollment,
      }) + "\n");
      let pending = "";
      for await (const chunk of child.stdout) {
        pending += new TextDecoder().decode(chunk);
        while (pending.includes("\n")) {
          const end = pending.indexOf("\n"), line = pending.slice(0, end);
          pending = pending.slice(end + 1);
          const frame = JSON.parse(line);
          if (frame.control === "restart") {
            expect(running.status().bindings[0]!.queuedToHermes).toBe(2);
            const endpoints = [running.listenUrl, ...running.status().bindings.flatMap(b => b.mcpUrl ? [b.mcpUrl] : [])];
            const port = new URL(running.listenUrl).port;
            await running.stop();
            assertReleased(endpoints);
            running = await rebind(() => core.startConnector({ ...config, listen: { host: "127.0.0.1", port: Number(port) } }));
            restarts++;
            child.stdin.write('{"control":"restarted"}\n');
          } else {
            expect(frame).toEqual({ result: "PASS", sessions: 2, restart: true, media: true, prompt: true, stop: true });
            complete = true;
          }
        }
      }
      const exitCode = await child.exited;
      expect(await stderr, "stock fixture diagnostics (codes and locations only)").toBe("");
      expect(exitCode, "stock fixture exit").toBe(0);
      expect(pending).toBe("");
      expect(complete).toBe(true);
      expect(restarts).toBe(1);
      expect((await fetch(identityUrl)).status).toBe(403);
      const issued = (await core.readLog(config.dataDir, 1000)).filter(line => JSON.parse(line).code === "enrollment_identity_issued");
      expect(issued).toHaveLength(enrollment === "ambient-cli" ? 1 : 0);
      expect(running.status().bindings[0]).toMatchObject({ queuedToHermes: 0, queuedToApp: 0, conversations: 3 });
      const log = await core.readLog(config.dataDir, 1000);
      expect(log.length).toBeGreaterThan(0);
      for (const line of log) {
        const value = JSON.parse(line);
        expect(Object.keys(value).sort()).toEqual(["at", "code", "count"]);
        expect(typeof value.code === "string" && /^[a-z_]+$/.test(value.code)).toBe(true);
        expect(Number.isSafeInteger(value.at)).toBe(true);
        expect(Number.isSafeInteger(value.count)).toBe(true);
      }
      expect(/e2e-private|local-fixture-identity|GATEWAY_RELAY|Bearer|https?:|\.txt/.test(log.join("\n"))).toBe(false);
      expect(log.join("\n").includes(binding.enrollmentToken)).toBe(false);
      expect(log.join("\n").includes(readFileSync(join(config.dataDir, "dev-transport.token"), "utf8"))).toBe(false);
    } finally {
      clearTimeout(timeout);
      child.stdin.end();
      if (child.exitCode === null) child.kill();
      await child.exited;
      await stderr;
      await running.stop();
      rmSync(root, { recursive: true, force: true });
    }
  }, 100_000);
}
