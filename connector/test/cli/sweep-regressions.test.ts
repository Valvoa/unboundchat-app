// SPDX-License-Identifier: MIT
import { expect, mock, spyOn, test } from "bun:test";
import { chmod, lstat, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { dirname, join } from "node:path";
import * as configModule from "../../src/cli/config";
import { parseArgs } from "../../src/cli/args";
import { boundedExecute, install, renderUnit } from "../../src/cli/install";
import { renderAutoUpdateService } from "../../src/cli/auto-update";
import { runCli } from "../../src/cli/main";
import type { BootInput } from "../../src/e2e/boot-pairing";

for (const configInData of [false, true]) test(`47qu7: system Hermes pairing retains private data and accessible config (configInData=${configInData})`, async () => {
  const root = await mkdtemp(join(import.meta.dir, ".system-pair-"));
  const dataDir = join(root, "data"), path = configInData ? join(dataDir, "config.json") : join(root, "etc/connector/config.json");
  const unit = join(root, "units/connector.service"), bootPairFile = join(dataDir, "boot-pair.json");
  const uid = process.getuid!(), umask = process.umask(0o077);
  const paths = spyOn(configModule, "defaultPaths").mockReturnValue({ config: path, data: dataDir, unit });
  const args = parseArgs(["install", "--system"]);
  const getuid = spyOn(process, "getuid").mockReturnValueOnce(0).mockReturnValue(uid);
  const lines: string[] = [];
  try {
    const vector = await Bun.file(new URL("../../../protocol/vectors/boot-pairing-v1.json", import.meta.url)).json();
    const input: BootInput = { setup: vector.commit.transcript.setup, setup_signature: "00".repeat(64), secret: vector.secret };
    const previous = { dataDir, listen: { host: "127.0.0.1", port: 8787 }, autoUpdate: false };
    const config = { ...previous, bootPairFile, e2e: { hosted: { url: "wss://mailbox.invalid/e2e/v1", binding: input.setup.binding, profile: "default" } } };
    await install(args, config, path, s => lines.push(s), root, "/connector", async argv => {
      if (argv[0] === "id") return { code: 0, stdout: String(uid) };
      if (argv.includes("restart")) {
        expect((await lstat(dirname(path))).mode & 0o777).toBe(configInData ? 0o700 : 0o755);
        for (const file of [path, bootPairFile]) expect((await lstat(file)).mode & 0o777).toBe(0o600);
        expect((await lstat(dataDir)).mode & 0o777).toBe(0o700);
      }
      return { code: 0, stdout: "" };
    }, input, previous);
    expect(lines.join()).toContain("connector_install_service_ok");
  } finally { process.umask(umask); getuid.mockRestore(); paths.mockRestore(); await rm(root, { recursive: true, force: true }); }
});

test("6u898: Hermes units load optional OpenClaw authentication for mixed bindings", () => {
  const unit = renderUnit({ dataDir: "/data", listen: { host: "127.0.0.1", port: 8787 } }, "/config/config.json", "/connector", false, false);
  expect(unit).toContain("EnvironmentFile=-/config/openclaw.env\n");
  expect(unit).not.toContain("UNBOUND_OPENCLAW_TOKEN=");
});

for (const system of [false, true]) test(`xnt1j: configured Hermes homes are writable in both units (system=${system})`, () => {
  const config = { dataDir: "/data", listen: { host: "127.0.0.1", port: 8787 }, hermes: { home: "/srv/hermes root%", profileHomes: { work: "/srv/isolated$work", shared: "/srv/isolated$work" } } };
  for (const unit of [renderUnit(config, "/config/config.json", "/bin/connector", system, false), renderAutoUpdateService(config, "/config/config.json", "/bin/connector", system, "/units/connector.service")]) {
    expect(unit).toContain('ReadWritePaths="-/srv/hermes root%%" "-/srv/isolated$work"\n');
    expect(unit).not.toContain("ReadWritePaths=-%h/.hermes");
    expect(unit).toContain("ProtectSystem=strict\nProtectHome=read-only");
    expect(unit).not.toContain('ReadWritePaths="/srv"');
  }
});

// Pid files are written by child processes and can be empty or half-written. Only whole decimal
// numbers above 1 are ever signalled: 0 and -1 address whole process groups or sessions.
function killRecordedPids(text: string, kill: (pid: number, signal: NodeJS.Signals) => unknown): void {
  for (const piece of text.split(" ")) {
    if (!/^[0-9]+$/.test(piece)) continue;
    const pid = Number(piece);
    if (!Number.isSafeInteger(pid) || pid <= 1) continue;
    try { kill(pid, "SIGKILL"); }
    catch (error) { if ((error as NodeJS.ErrnoException).code !== "ESRCH") throw error; }
  }
}

test("recorded pid cleanup never signals group or malformed targets", () => {
  const kill = mock((_pid: number, _signal: NodeJS.Signals) => true);
  for (const text of ["", " ", "0", "1", "-1", "abc", "12abc", "1.5", "1e3", "0x10", "99999999999999999999", " 0 -1 1 "]) killRecordedPids(text, kill);
  expect(kill).not.toHaveBeenCalled();
  killRecordedPids("4242 4343", kill);
  expect(kill.mock.calls).toEqual([[4242, "SIGKILL"], [4343, "SIGKILL"]]);
});

for (const mode of ["resists", "inherited", "output"] as const) test(`s0mih: executor bounds ${mode}`, async () => {
  const root = await mkdtemp(join(import.meta.dir, ".bounded-")), pidPath = join(root, "pid");
  try {
    const resistant = 'process.on("SIGTERM", () => {}); setInterval(() => {}, 1000);';
    const body = mode === "output" ? 'process.stdout.write("x".repeat(200000));' : mode === "resists" ? resistant
      : `const c = require("node:child_process").spawn(process.execPath, ["-e", ${JSON.stringify(resistant)}], {stdio:["ignore",1,2]}); require("node:fs").appendFileSync(process.argv[1], " " + c.pid); c.unref();`;
    const action = boundedExecute(120)([Bun.which("node")!, "-e", 'require("node:fs").writeFileSync(process.argv[1], String(process.pid));' + body, pidPath]);
    const result = await Promise.race([action, Bun.sleep(1200).then(() => undefined)]);
    expect(result).toBeDefined();
    if (mode === "output") { expect(result!.code).toBe(0); expect(Buffer.byteLength(result!.stdout)).toBeLessThanOrEqual(65536); }
    else expect(result!.timedOut).toBe(true);
  } finally {
    try { killRecordedPids(await readFile(pidPath, "utf8"), process.kill); }
    catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
    await rm(root, { recursive: true, force: true });
  }
});

test("ojp0k: confirmed binding enrollment leaves a connected foreground gateway alive", async () => {
  const root = await mkdtemp(join(import.meta.dir, ".binding-restart-"));
  const path = join(root, "config.json"), binary = join(root, "hermes"), lines: string[] = [], calls: string[][] = [];
  let connected = false, restarts = 0, confirms = 0;
  try {
    await writeFile(path, JSON.stringify({ dataDir: join(root, "data"), listen: { host: "127.0.0.1", port: 8787 } }));
    await writeFile(binary, "#!/bin/sh\nexit 0\n"); await chmod(binary, 0o755);
    const code = await runCli(["bindings", "add", "work", "--config", path], {
      which: () => binary, confirm: async () => { confirms++; return true; }, stdout: s => lines.push(s), stderr: s => lines.push(s),
      core: { createBinding: async () => ({ binding: { id: "gw-work", kind: "hermes", profile: "work", createdAt: "2026-11-06" }, enrollmentToken: "private-token", hermesEnrollArgs: ["--profile", "work", "gateway", "enroll"] }) } as any,
      execute: async argv => { calls.push([...argv]); return { code: argv.includes("restart") ? 1 : 0, timedOut: argv.includes("restart"), stdout: "" }; },
      gatewayRecovery: {
        status: async () => ({ version: "test", uptimeMs: 1, listenUrl: "http://127.0.0.1", storage: { path: "private", bytes: 0 }, bindings: [{ id: "gw-work", kind: "hermes", profile: "work", hermesConnected: connected, queuedToApp: 0, queuedToHermes: 0, lastSeenAt: null, conversations: 0 }] }),
        running: async () => false,
        restart: (actualBinary, profile) => { expect(actualBinary).toBe(binary); expect(profile).toBe("work"); restarts++; connected = true; return { exited: new Promise(() => {}), stop: () => { throw Error("must_keep_connected_gateway_alive"); } }; },
        log: code => lines.push(code), pollMs: 1, enrollmentWaitMs: 100, restartWaitMs: 100,
      },
    });
    expect(code).toBe(0); expect(confirms).toBe(1); expect(restarts).toBe(1);
    expect(calls).toEqual([[binary, "--profile", "work", "gateway", "enroll"]]);
    expect(lines.join()).toContain("hermes_gateway_restart_ok");
  } finally { await rm(root, { recursive: true, force: true }); }
});
