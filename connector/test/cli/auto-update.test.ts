// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { mkdir, mkdtemp, readFile, rm, writeFile, symlink } from "node:fs/promises";
import { join } from "node:path";
import { AUTO_SERVICE, AUTO_TIMER, autoUpdateAdvice, SYSTEM_AUTO_UPDATE_ADVICE, atomicOwnedFile, autoUpdateStatus, ensureAutoUpdate, renderAutoUpdateService, renderAutoUpdateTimer } from "../../src/cli/auto-update";
import { loadConfig, validateConfig } from "../../src/cli/config";
import { parseArgs } from "../../src/cli/args";
import { runCli } from "../../src/cli/main";
import { renderUnit, type Execute } from "../../src/cli/install";
import type { ConnectorConfig, ConnectorCore } from "../../src/core/api";
import { doctor } from "../../src/cli/doctor";

async function oldUserInstallation() {
  const home = await mkdtemp(join(import.meta.dir, ".auto-migrate-"));
  const configPath = join(home, ".config/unbound-connector/config.json");
  const unit = join(home, ".config/systemd/user/unbound-connector.service");
  const target = join(home, ".local/bin/unbound-connector");
  const config: ConnectorConfig = { dataDir: join(home, "data"), listen: { host: "127.0.0.1", port: 8787 } };
  for (const path of [join(home, ".config/unbound-connector"), join(home, ".config/systemd/user"), join(home, ".local/bin"), config.dataDir]) await mkdir(path, { recursive: true, mode: 0o700 });
  await writeFile(configPath, JSON.stringify(config));
  await writeFile(unit, renderUnit(config, configPath, target, false, false), { mode: 0o644 });
  await writeFile(target, "old-installed-binary");
  let starts = 0, stops = 0;
  const core: ConnectorCore = {
    async startConnector() { starts++; return { listenUrl: "http://127.0.0.1:8787", status: () => ({ version: "0.3.5", uptimeMs: 0, listenUrl: "http://127.0.0.1:8787", bindings: [], storage: { path: config.dataDir, bytes: 0 } }), async stop() { stops++; } }; },
    async listBindings() { return []; }, async createBinding() { throw Error("unused"); }, async removeBinding() {}, async readLog() { return []; },
  };
  const abort = new AbortController(); abort.abort();
  const lines: string[] = [];
  const serve = (execute: Execute) => runCli(["serve", "--config", configPath], { home, core, execute, shutdown: abort.signal, stdout: line => lines.push(line), stderr: line => lines.push(line) });
  return { home, configPath, config, unit, target, core, serve, lines, starts: () => starts, stops: () => stops };
}

test("old user service migrates through its manager once, repairs a missing oneshot, and keeps runtime/config", async () => {
  const f = await oldUserInstallation(), calls: string[][] = [];
  const before = await readFile(f.configPath, "utf8"), unitBefore = await readFile(f.unit, "utf8");
  let enabled = false;
  const execute: Execute = async argv => {
    calls.push([...argv]);
    if (argv[0] === "systemd-run") {
      expect(argv).toContain("--property=RuntimeMaxSec=30s");
      expect(argv).toContain("--unit=unbound-connector-update-migration");
      expect(argv[argv.indexOf("--") + 1]).toBe(f.target);
      const code = await runCli(argv.slice(argv.indexOf("--") + 2), { home: f.home, execute, stdout: line => f.lines.push(line), stderr: line => f.lines.push(line) });
      return { code, stdout: "" };
    }
    if (argv.includes("is-enabled")) return { code: enabled ? 0 : 1, stdout: "" };
    if (argv.includes("enable")) enabled = true;
    return { code: 0, stdout: "" };
  };
  try {
    expect(await f.serve(execute)).toBe(0);
    const timer = join(f.home, ".config/systemd/user", AUTO_TIMER), service = join(f.home, ".config/systemd/user", AUTO_SERVICE);
    expect(await readFile(timer, "utf8")).toBe(renderAutoUpdateTimer());
    expect(await readFile(service, "utf8")).toContain(`update --automatic --config "${f.configPath}"`);
    expect(await f.serve(execute)).toBe(0);
    expect(calls.filter(argv => argv[0] === "systemd-run")).toHaveLength(1);
    await rm(service);
    expect(await f.serve(execute)).toBe(0);
    expect(calls.filter(argv => argv[0] === "systemd-run")).toHaveLength(2);
    expect(calls.some(argv => argv.includes("restart") || argv.includes("unbound-connector.service"))).toBe(false);
    expect(await readFile(f.configPath, "utf8")).toBe(before);
    expect(await readFile(f.unit, "utf8")).toBe(unitBefore);
    expect(await readFile(f.target, "utf8")).toBe("old-installed-binary");
    expect(f.starts()).toBe(3); expect(f.stops()).toBe(3);
    expect(f.lines.join()).toContain("connector_auto_update_migration_ok");
  } finally { await rm(f.home, { recursive: true, force: true }); }
});

for (const outcome of ["failed", "timed_out", "thrown"] as const) test(`user migration ${outcome} keeps serve running and hides subprocess content`, async () => {
  const f = await oldUserInstallation();
  try {
    expect(await f.serve(async () => {
      if (outcome === "thrown") throw Error("private-migration-canary");
      return { code: 1, stdout: "private-migration-canary", timedOut: outcome === "timed_out" };
    })).toBe(0);
    expect(f.starts()).toBe(1); expect(f.stops()).toBe(1);
    expect(f.lines.join()).toContain(`connector_auto_update_migration_${outcome === "timed_out" ? "timed_out" : "degraded"}`);
    expect(f.lines.join()).toContain(`auto_update_migration_${outcome === "timed_out" ? "timed_out" : "failed"}`);
    expect(f.lines.join()).toContain("errorRuntimeType");
    expect(f.lines.join()).not.toContain("private-migration-canary");
  } finally { await rm(f.home, { recursive: true, force: true }); }
});

test("serve respects persisted opt-out and does not migrate an unrelated foreground config", async () => {
  const f = await oldUserInstallation(), calls: string[][] = [];
  const execute: Execute = async argv => { calls.push([...argv]); return { code: 0, stdout: "" }; };
  try {
    await writeFile(f.configPath, JSON.stringify({ ...f.config, autoUpdate: false }));
    expect(await f.serve(execute)).toBe(0);
    expect(calls).toEqual([]);
    expect(f.lines.join()).toContain('"enabled":false');
    await writeFile(f.configPath, JSON.stringify(f.config));
    await writeFile(f.unit, renderUnit(f.config, "/unrelated/config.json", f.target, false, false));
    expect(await f.serve(execute)).toBe(0);
    expect(calls).toEqual([]);
    expect(await runCli(["install", "--user", "--auto-update-only", "--config", f.configPath], { home: f.home, execute, stdout: () => {}, stderr: line => f.lines.push(line) })).toBe(1);
    expect(f.lines.join()).toContain("auto_update_migration_install_missing");
    for (const argv of [["serve", "--auto-update-only"], ["install", "--system", "--auto-update-only"], ["install", "--auto-update-only", "--code", "x"], ["install", "--auto-update-only", "--dry-run"]]) expect(() => parseArgs(argv)).toThrow();
  } finally { await rm(f.home, { recursive: true, force: true }); }
});

test("a failed timer activation is retried on the next serve without restarting the connector", async () => {
  const f = await oldUserInstallation();
  let migrations = 0, activations = 0;
  const execute: Execute = async argv => {
    if (argv[0] === "systemd-run") {
      migrations++;
      return { code: await runCli(argv.slice(argv.indexOf("--") + 2), { home: f.home, execute, stdout: line => f.lines.push(line), stderr: line => f.lines.push(line) }), stdout: "" };
    }
    if (argv.includes("is-enabled")) return { code: 1, stdout: "" };
    if (argv.includes("enable")) return { code: ++activations === 1 ? 1 : 0, stdout: "private-activation-canary" };
    return { code: 0, stdout: "" };
  };
  try {
    expect(await f.serve(execute)).toBe(0);
    expect(f.lines.join()).toContain("connector_auto_update_failed");
    expect(f.lines.join()).toContain("connector_auto_update_migration_degraded");
    expect(await f.serve(execute)).toBe(0);
    expect(migrations).toBe(2); expect(activations).toBe(2);
    expect(f.starts()).toBe(2); expect(f.stops()).toBe(2);
    expect(f.lines.join()).toContain("connector_auto_update_migration_ok");
    expect(f.lines.join()).not.toContain("private-activation-canary");
  } finally { await rm(f.home, { recursive: true, force: true }); }
});

test("system timer setup creates both units and enables only the timer", async () => {
  const root = await mkdtemp(join(import.meta.dir, ".auto-system-migration-")), calls: string[][] = [];
  try {
    await ensureAutoUpdate({ dataDir: root, listen: { host: "127.0.0.1", port: 8787 } }, "/etc/unbound-connector/config.json", "/usr/local/bin/unbound-connector", true, join(root, "unbound-connector.service"), async argv => { calls.push([...argv]); return { code: 0, stdout: "" }; }, () => {});
    expect(await readFile(join(root, AUTO_TIMER), "utf8")).toBe(renderAutoUpdateTimer());
    expect(await readFile(join(root, AUTO_SERVICE), "utf8")).toContain("update --automatic --system");
    expect(calls).toEqual([["systemctl", "daemon-reload"], ["systemctl", "enable", "--now", AUTO_TIMER]]);
  } finally { await rm(root, { recursive: true, force: true }); }
});

test("system migration advice is exact, opt-out aware and included in doctor", async () => {
  expect(parseArgs(["update"], 0).system).toBe(true);
  expect(parseArgs(["update"], 1000).system).toBe(false);
  expect(parseArgs(["update", "--user"], 0).system).toBe(false);
  expect(parseArgs(["update", "--config", "/custom/config.json"], 0).system).toBe(false);
  expect(autoUpdateAdvice({ enabled: true, installed: false }, true)).toBe(SYSTEM_AUTO_UPDATE_ADVICE);
  for (const [enabled, installed, system] of [[false, false, true], [true, true, true], [true, false, false]]) expect(autoUpdateAdvice({ enabled: enabled!, installed: installed! }, system!)).toBeUndefined();
  const f = await oldUserInstallation();
  try {
    const output: string[] = [];
    await doctor(f.config, line => output.push(line), () => null, async () => ({ code: 0, stdout: "yes" }), f.configPath, f.home, true);
    expect(output.filter(line => line === SYSTEM_AUTO_UPDATE_ADVICE)).toHaveLength(1);
    output.length = 0;
    await doctor({ ...f.config, autoUpdate: false }, line => output.push(line), () => null, async () => ({ code: 0, stdout: "yes" }), f.configPath, f.home, true);
    expect(output).not.toContain(SYSTEM_AUTO_UPDATE_ADVICE);
  } finally { await rm(f.home, { recursive: true, force: true }); }
});

for (const system of [false, true]) test(`automatic update unit rendering (${system ? "system" : "user"})`, () => {
  const config = { dataDir: "/home/a b$c%d/data", listen: { host: "127.0.0.1", port: 8787 }, releaseBaseUrl: "https://releases.example/connector" };
  const unit = renderAutoUpdateService(config, "/home/a b$c%d/config.json", "/home/a b$c%d/bin/connector", system, "/units/unbound-connector.service");
  expect(unit).toContain("Type=oneshot\n");
  expect(unit).toContain('ExecStart=/usr/bin/env "/home/a b$$c%%d/bin/connector" update --automatic' + (system ? " --system" : "") + ' --config "/home/a b$$c%%d/config.json" --allow-remote');
  for (const setting of ["NoNewPrivileges=true", "ProtectSystem=strict", "ProtectHome=read-only", "PrivateTmp=true", "ProtectKernelTunables=true", "ProtectControlGroups=true", "RestrictSUIDSGID=true", "RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6"])
    expect(unit).toContain(setting);
  expect(unit.includes("PrivateDevices=true")).toBe(system);
  expect(unit.includes("ProtectKernelModules=true")).toBe(system);
  expect(unit).not.toContain("User=");
  expect(unit).toContain('ReadWritePaths="/home/a b$c%%d/bin" "/units" "/home/a b$c%%d/data"');
  expect(unit).toContain('Environment="CONNECTOR_RELEASE_BASE_URL=https://releases.example/connector"');
  const timer = renderAutoUpdateTimer();
  for (const line of ["OnCalendar=daily", "OnBootSec=10min", "RandomizedDelaySec=5min", "Persistent=true", `Unit=${AUTO_SERVICE}`, "WantedBy=timers.target"]) expect(timer).toContain(line);
  expect(() => renderAutoUpdateService(config, "/config\nBad=true", "/bin/connector", system, "/unit")).toThrow();
});

test("cloud-init schedules the same sandboxed system updater and timer", async () => {
  const template = await readFile(new URL("../../../lib/services/byoc/data/cloud_init_template.dart", import.meta.url), "utf8");
  const yamlUnit = (name: string) => {
    const text = template.split(`  - path: /etc/systemd/system/${name}\n`)[1]!.split("  - path:")[0]!.split("    content: |\n")[1]!;
    return text.replace(/^ {6}/gm, "").replaceAll("{{CONNECTOR_RELEASE_BASE_URL}}", "https://releases.example/connector");
  };
  expect(yamlUnit(AUTO_TIMER)).toBe(renderAutoUpdateTimer());
  expect(yamlUnit(AUTO_SERVICE)).toBe(renderAutoUpdateService({ dataDir: "/home/unbound/.local/share/unbound-connector", listen: { host: "127.0.0.1", port: 8787 }, releaseBaseUrl: "https://releases.example/connector" }, "/home/unbound/.config/unbound-connector/config.json", "/usr/local/bin/unbound-connector", true, "/etc/systemd/system/unbound-connector.service"));
});

test("install opt-out is persisted, survives reruns and is validated", async () => {
  const root = await mkdtemp(join(import.meta.dir, ".auto-install-"));
  const lines: string[] = [];
  try {
    const run: Execute = async () => ({ code: 0, stdout: "Linger=yes" });
    expect(await runCli(["install", "--user", "--no-auto-update"], { home: root, executable: "/connector", execute: run, stdout: line => lines.push(line), stderr: line => lines.push(line) })).toBe(0);
    const config = join(root, ".config/unbound-connector/config.json");
    expect(JSON.parse(await readFile(config, "utf8")).autoUpdate).toBe(false);
    expect((await loadConfig(parseArgs(["install", "--user"]), root)).config.autoUpdate).toBe(false);
    expect(await runCli(["install", "--user", "--dry-run"], { home: root, executable: "/connector", execute: run, stdout: line => lines.push(line) })).toBe(0);
    expect(lines.join("\n")).toContain("Auto-update: off");
    expect(lines.join("\n")).toContain('"connector_auto_update_ok","enabled":false');
    // Reinstall routes through update; even a missing executable/pin must not
    // erase the persisted preference or prevent disabling a prior timer.
    await writeFile(config, JSON.stringify({ ...JSON.parse(await readFile(config, "utf8")), autoUpdate: true }));
    await runCli(["install", "--user", "--no-auto-update"], { home: root, execute: run, stdout: line => lines.push(line), stderr: line => lines.push(line) });
    expect(JSON.parse(await readFile(config, "utf8")).autoUpdate).toBe(false);
    expect(() => validateConfig({ dataDir: root, listen: { host: "127.0.0.1", port: 8787 }, autoUpdate: "false" }, false)).toThrow();
    for (const argv of [["update", "--no-auto-update"], ["serve", "--automatic"], ["update", "--automatic", "--version", "1.2.3"]]) expect(() => parseArgs(argv)).toThrow();
    const beforeMigration = { ...JSON.parse(await readFile(config, "utf8")) };
    delete beforeMigration.autoUpdate;
    await writeFile(config, JSON.stringify(beforeMigration));
    lines.length = 0;
    expect(await runCli(["install", "--user", "--no-auto-update"], { home: root, execute: async () => ({ code: 0, stdout: JSON.stringify({ version: "0.2.24", bindings: [] }) }), stdout: line => lines.push(line), stderr: line => lines.push(line) })).toBe(1);
    expect(JSON.parse(await readFile(config, "utf8"))).toEqual(beforeMigration);
    expect(lines.join()).toContain("auto_update_upgrade_required");
    lines.length = 0;
    expect(await runCli(["install", "--user", "--no-auto-update"], { home: root, execute: async () => ({ code: 1, stdout: "", timedOut: true }), stdout: line => lines.push(line), stderr: line => lines.push(line) })).toBe(1);
    expect(JSON.parse(await readFile(config, "utf8"))).toEqual(beforeMigration);
    expect(lines.join()).toContain("cli_operation_timed_out");
    expect(lines.join()).toContain("auto_update_probe_timed_out");
  } finally { await rm(root, { recursive: true, force: true }); }
});

test("default install enables the timer even while awaiting initial pairing", async () => {
  const root = await mkdtemp(join(import.meta.dir, ".auto-install-"));
  const calls: string[][] = [];
  try {
    expect(await runCli(["install", "--user"], { home: root, executable: "/connector", execute: async argv => { calls.push([...argv]); return { code: 0, stdout: "Linger=yes" }; }, stdout: () => {} })).toBe(0);
    expect(await readFile(join(root, ".config/systemd/user", AUTO_TIMER), "utf8")).toBe(renderAutoUpdateTimer());
    expect(calls).toContainEqual(["systemctl", "--user", "enable", "--now", AUTO_TIMER]);
    expect(calls.some(argv => argv.includes("enable") && argv.includes("unbound-connector.service"))).toBe(false);
  } finally { await rm(root, { recursive: true, force: true }); }
});

test("invalid installation channel is refused with content-free diagnostics before any writes", async () => {
  const previous = process.env.CONNECTOR_RELEASE_BASE_URL, errors: string[] = [];
  try {
    process.env.CONNECTOR_RELEASE_BASE_URL = "https://private-channel-canary.invalid/?secret=private-canary";
    expect(await runCli(["install", "--dry-run"], { home: "/unused-auto-update-test", stdout: () => {}, stderr: line => errors.push(line) })).toBe(2);
    expect(errors.join()).toContain("auto_update_channel_invalid");
    expect(errors.join()).not.toContain("private-canary");
  } finally {
    if (previous === undefined) delete process.env.CONNECTOR_RELEASE_BASE_URL;
    else process.env.CONNECTOR_RELEASE_BASE_URL = previous;
  }
});

for (const timedOut of [false, true]) test(`timer setup reports ${timedOut ? "timeout" : "failure"} without output content`, async () => {
  const root = await mkdtemp(join(import.meta.dir, ".auto-failure-"));
  const lines: string[] = [];
  try {
    await expect(ensureAutoUpdate({ dataDir: root, listen: { host: "127.0.0.1", port: 8787 } }, join(root, "config.json"), join(root, "connector"), false, join(root, "unit.service"), async () => ({ code: 1, timedOut, stdout: "secret-canary" }), line => lines.push(line))).rejects.toThrow();
    expect(lines.join("\n")).toContain(`connector_auto_update_${timedOut ? "timed_out" : "failed"}`);
    expect(lines.join("\n")).toContain("errorRuntimeType");
    expect(lines.join("\n")).not.toContain("secret-canary");
  } finally { await rm(root, { recursive: true, force: true }); }
});

test("opt-out disables an existing timer; status retains failed health and rollback", async () => {
  const root = await mkdtemp(join(import.meta.dir, ".auto-status-"));
  const calls: string[][] = [], lines: string[] = [];
  try {
    const units = join(root, ".config/systemd/user"), bin = join(root, ".local/bin/connector");
    await mkdir(units, { recursive: true }); await mkdir(join(root, ".local/bin"), { recursive: true });
    await writeFile(join(units, AUTO_TIMER), renderAutoUpdateTimer());
    const config = { dataDir: root, listen: { host: "127.0.0.1", port: 8787 }, autoUpdate: false };
    await ensureAutoUpdate(config, "/config", bin, false, join(units, "unit.service"), async argv => { calls.push([...argv]); return { code: 0, stdout: "" }; }, line => lines.push(line));
    expect(calls).toEqual([["systemctl", "--user", "disable", "--now", AUTO_TIMER]]);
    const lastResult = { outcome: "failed", errorCode: "update_health_unavailable", rollback: "ok", at: "2026-10-30T12:00:00.000Z", elapsedMs: 1000 } as const;
    await writeFile(bin + ".update-result.json", JSON.stringify(lastResult));
    expect(await autoUpdateStatus(config, bin, join(units, "unit.service"))).toEqual({ enabled: false, installed: true, lastResult });
    await writeFile(bin + ".update-result.json", JSON.stringify({ ...lastResult, content: "secret-canary" }));
    await expect(autoUpdateStatus(config, bin, join(units, "unit.service"))).rejects.toHaveProperty("errorCode", "auto_update_status_failed");
    expect(lines.join()).toContain('"enabled":false');
    const unrelated = join(root, "unrelated"); await writeFile(unrelated, "preserved");
    const link = join(root, "linked"); await symlink(unrelated, link);
    await expect(atomicOwnedFile(link, "changed")).rejects.toHaveProperty("errorCode", "auto_update_unsafe_file");
    expect(await readFile(unrelated, "utf8")).toBe("preserved");
    await mkdir(join(root, ".config/unbound-connector"), { recursive: true });
    await writeFile(join(root, ".config/unbound-connector/config.json"), JSON.stringify(config));
    await writeFile(join(root, ".local/bin/unbound-connector.update-result.json"), JSON.stringify(lastResult));
    const output: string[] = [];
    expect(await runCli(["status"], { home: root, execute: async () => ({ code: 0, stdout: "Linger=yes" }), stdout: line => output.push(line), stderr: line => output.push(line) })).toBe(0);
    expect(output.join()).toContain("Auto-update: off; last result: failed (update_health_unavailable); rollback ok");
    output.length = 0;
    expect(await runCli(["status", "--json"], { home: root, stdout: line => output.push(line) })).toBe(0);
    expect(JSON.parse(output[0]!).autoUpdate).toEqual({ enabled: false, installed: true, lastResult });
    await writeFile(join(root, ".config/unbound-connector/config.json"), JSON.stringify({ ...config, autoUpdate: true }));
    output.length = 0;
    const errors: string[] = [];
    expect(await runCli(["status", "--json"], { home: root, execute: async () => ({ code: 1, stdout: "secret-canary", timedOut: true }), stdout: line => output.push(line), stderr: line => errors.push(line) })).toBe(0);
    expect(JSON.parse(output[0]!).autoUpdate.active).toBeNull();
    expect(errors.join()).toContain("connector_auto_update_status_timed_out");
    expect(errors.join()).toContain("TimeoutError");
    expect(errors.join()).not.toContain("secret-canary");
    await writeFile(join(root, ".config/unbound-connector/config.json"), JSON.stringify({ ...config, autoUpdate: "secret-canary" }));
    errors.length = 0;
    expect(await runCli(["status", "--json"], { home: root, stderr: line => errors.push(line) })).toBe(2);
    expect(errors.join()).toContain("auto_update_config_invalid");
    expect(errors.join()).not.toContain("secret-canary");
    await writeFile(join(root, ".config/unbound-connector/config.json"), JSON.stringify(config));
    await writeFile(join(root, ".local/bin/unbound-connector.update-result.json"), "secret-canary");
    errors.length = 0;
    expect(await runCli(["status", "--json"], { home: root, stdout: line => output.push(line), stderr: line => errors.push(line) })).toBe(1);
    expect(errors.join()).toContain("auto_update_status_failed");
    expect(errors.join()).not.toContain("secret-canary");
  } finally { await rm(root, { recursive: true, force: true }); }
});
