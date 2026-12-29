// SPDX-License-Identifier: MIT
import { afterEach, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, existsSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { createServer } from "node:net";
import { userInfo } from "node:os";
import { openControl } from "../src/cli/control";
import { runCli } from "../src/cli/main";
import { type ManualPairingFetch } from "../src/cli/manual-pairing";
import { assertManualPairingUncommitted, prepareManualPairing } from "../src/cli/manual-pairing-state";
import { loadConfig } from "../src/cli/config";
import { lingerAdvice } from "../src/cli/linger";
import { parseArgs } from "../src/cli/args";
import { encodeManualPairingCode, decodeManualPairingCode } from "../src/e2e/manual-code";
import { C, cat, hex, sha, sign, unhex } from "../src/e2e/crypto";
import { bootstrapEnvelope, domain, openBootstrap, signList } from "../src/e2e/wire";
import { HostedE2ERuntime } from "../src/e2e/hosted-runtime";
import { E2EStore } from "../src/e2e/store";
import { loadIdentity } from "../src/e2e/pairing";
import { BootPairingSession } from "../src/e2e/boot-pairing";
import { bootProofs } from "../src/e2e/boot-protocol";
import { DeliveryStore } from "../src/core/store";
const vector = await Bun.file(new URL("../../protocol/vectors/boot-pairing-v1.json", import.meta.url)).json();
const manual = await Bun.file(new URL("../../protocol/vectors/manual-pairing-v1.json", import.meta.url)).json();
const roots: string[] = [];
afterEach(() => { for (const dir of roots.splice(0)) rmSync(dir, { recursive: true, force: true }); });
async function fixture(operation = "ab") {
  const base = new URL("./.scratch/manual-pairing/", import.meta.url).pathname;
  mkdirSync(base, { recursive: true });
  const home = mkdtempSync(join(base, "case-")); roots.push(home);
  const issued = Date.now();
  const setup = { ...structuredClone(vector.commit.transcript.setup), provider: "manual", operation_id: operation.repeat(16), binding: `gw-byoc-${operation.repeat(16)}`, issued, expires: issued + 600000 };
  const input = { setup, secret: vector.secret, candidate_token: "33".repeat(32), setup_signature: hex(sign(unhex(vector.fixture_seeds.device), cat(domain("boot-setup"), C(setup)))) };
  const code = await encodeManualPairingCode({ origin: new URL(setup.url).origin.replace(/^wss:/, "https:"), operationId: setup.operation_id, setupHash: hex(sha(C(setup))), secret: input.secret, candidateToken: input.candidate_token, expires: setup.expires }, issued);
  const request = (async (url, options) => {
    expect(String(url)).toBe(`${new URL(setup.url).origin.replace(/^wss:/, "https:")}/e2e/v1?binding=${setup.binding}`);
    expect(options?.redirect).toBe("error");
    expect(Buffer.from(options!.body as Uint8Array).toString()).not.toContain(input.secret);
    expect(Buffer.from(options!.body as Uint8Array).toString()).not.toContain(input.candidate_token);
    return Response.json({ type: "boot_challenge", setup, setup_signature: input.setup_signature, server: null });
  }) as ManualPairingFetch;
  return { home, input, code, request };
}
async function committedManualPairing() {
  const a = await fixture(), b = await fixture("cd"), logs: string[] = [];
  const deps = { home: a.home, request: a.request, stdout: (s: string) => logs.push(s), stderr: (s: string) => logs.push(s),
    execute: async () => ({ code: 0, stdout: "" }) };
  expect(await runCli(["pair", "--code", a.code], deps)).toBe(0);
  const path = join(a.home, ".config/unbound-connector/config.json"), boot = join(a.home, ".local/share/unbound-connector/boot-pair.json");
  const { config } = await loadConfig(parseArgs(["serve", "--config", path, "--boot-pair", boot]));
  const core = new DeliveryStore(config.dataDir), runtime = await HostedE2ERuntime.start(config, core);
  clearInterval((runtime as any).timer);
  const key = readFileSync(join(core.dataDir, "e2e-wrapping.key")), store = new E2EStore(core.db, key); key.fill(0);
  try {
    const self = loadIdentity(store, a.input.setup.binding);
    const phone = { device: a.input.setup.device, signing: unhex(vector.fixture_seeds.device), encryption: unhex(vector.fixture_seeds.device) };
    const session = new BootPairingSession(store, self, a.input.setup.binding, code => core.log(code));
    const body = { setup_hash: hex(sha(C(a.input.setup))), server_id: `manual-${a.input.setup.operation_id}` };
    const announcement = session.announce({ ...body, signature: hex(sign(phone.signing, cat(domain("boot-server"), C(body)))) });
    const proof = openBootstrap(announcement, a.input.setup.binding, phone, self.device).body;
    const list = signList({ v: 1, binding: a.input.setup.binding, epoch: 1, previous: "00".repeat(32), owner_key: a.input.setup.owner_key,
      connector: self.device, devices: [phone.device] }, "owner", unhex(vector.fixture_seeds.owner));
    session.receive(bootstrapEnvelope(a.input.setup.binding, { kind: "boot_pairing_v1", operation: "commit", body: {
      ...proof, device_proof: bootProofs(proof.transcript, unhex(a.input.secret), Date.now()).device_proof,
      device_signature: hex(sign(phone.signing, cat(domain("boot-transcript"), C(proof.transcript)))), list,
    } }, phone, self.device));
    expect(runtime.pairingStatus(a.input.setup.binding).state).toBe("paired");
  } finally { store.destroy(); }
  return { a, b, logs, deps, path, boot, config, core, runtime };
}

test("fresh manual code replaces a committed binding after relay mailbox_deleted", async () => {
  const f = await committedManualPairing();
  try {
    const r = f.runtime as any; let attempts = 0;
    r.pump = async () => { attempts++; throw Error("mailbox_deleted"); };
    r.schedule(); await r.chain;
    r.schedule(); await r.chain;
    expect(attempts).toBe(1);
    expect(f.runtime.pairingStatus(f.a.input.setup.binding).state).toBe("removed");
    expect(f.core.logs(100).join()).toContain("hosted_binding_removed");
  } finally { await f.runtime.close(); f.core.close(); }
  const commands: string[][] = [];
  expect(await runCli(["pair", "--code", f.b.code], { ...f.deps, request: f.b.request, execute: async argv => {
    commands.push([...argv]); return { code: 0, stdout: "" };
  } })).toBe(0);
  expect(commands.slice(0, 2)).toEqual([["loginctl", "show-user", userInfo().username, "-p", "Linger"], ["systemctl", "--user", "stop", "unbound-connector.service"]]);
  expect(commands.slice(-4)).toEqual([
    ["systemctl", "--user", "restart", "unbound-connector.service"],
    ["systemctl", "--user", "is-active", "--quiet", "unbound-connector.service"],
    ["systemctl", "--user", "is-active", "--quiet", "unbound-connector.service"],
    ["systemctl", "--user", "enable", "--now", "unbound-connector-update.timer"],
  ]);
  const { config } = await loadConfig(parseArgs(["serve", "--config", f.path, "--boot-pair", f.boot]));
  expect(config.e2e!.hosted!.binding).toBe(f.b.input.setup.binding);
  const core = new DeliveryStore(config.dataDir);
  try {
    expect(core.bindings().some(row => row.id === f.a.input.setup.binding)).toBe(false);
    for (const table of ["e2e_state", "e2e_streams", "e2e_envelopes", "e2e_ids", "e2e_acks"])
      expect(core.db.query(`SELECT 1 FROM ${table} WHERE binding=?`).get(f.a.input.setup.binding)).toBeNull();
    const started = await HostedE2ERuntime.start(config, core);
    try { expect(started.pairingStatus(f.b.input.setup.binding).state).toBe("pending"); }
    finally { await started.close(); }
  } finally { core.close(); }
  expect(f.logs.join()).toContain('"code":"manual_pairing_replaced_removed"');
  for (const input of [f.a, f.b]) for (const secret of [input.code, input.input.secret, input.input.candidate_token]) expect(f.logs.join()).not.toContain(secret);
});

for (const marker of ["absent", "other_binding", "other_id"] as const) test(`committed manual binding still refuses fresh code with removal marker ${marker}`, async () => {
  const f = await committedManualPairing();
  await f.runtime.close();
  try {
    const key = readFileSync(join(f.core.dataDir, "e2e-wrapping.key")), store = new E2EStore(f.core.db, key); key.fill(0);
    try {
      if (marker !== "absent") store.put(marker === "other_binding" ? f.b.input.setup.binding : f.a.input.setup.binding,
        "hosted_binding_removed", marker === "other_id" ? "other" : "current", true);
    } finally { store.destroy(); }
    const before = readFileSync(f.path, "utf8");
    expect(await runCli(["pair", "--code", f.b.code], { ...f.deps, request: f.b.request,
      execute: async () => { throw Error("must_not_stop_paired_service"); } })).toBe(1);
    const message = "This server is already paired. Use its existing paired device to manage it.";
    expect(f.logs).toContain(message);
    expect(f.logs.join()).toContain('"code":"manual_pairing_failed"');
    expect(f.logs.join()).toContain('"errorCode":"pair_used"');
    expect(() => prepareManualPairing(f.config, f.b.input, code => f.logs.push(code))).toThrow(message);
    expect(readFileSync(f.path, "utf8")).toBe(before);
    expect(f.core.bindings().some(row => row.id === f.a.input.setup.binding)).toBe(true);
  } finally { f.core.close(); }
});

test("confirmed removed binding can be inspected and retired without a wrapping key", async () => {
  const f = await committedManualPairing();
  const r = f.runtime as any;
  r.pump = async () => { throw Error("mailbox_deleted"); };
  r.schedule(); await r.chain;
  await f.runtime.close();
  try {
    rmSync(join(f.core.dataDir, "e2e-wrapping.key"));
    expect(() => assertManualPairingUncommitted(f.config)).not.toThrow();
    const recovery = prepareManualPairing(f.config, f.b.input, code => f.logs.push(code));
    try { recovery.retire(); } finally { recovery.close(); }
    expect(f.core.bindings().some(row => row.id === f.a.input.setup.binding)).toBe(false);
    expect(f.logs).toContain("manual_pairing_replaced_removed");
  } finally { f.core.close(); }
});

test("removed binding replacement rechecks its marker at retirement and rolls back install files", async () => {
  const f = await committedManualPairing();
  const r = f.runtime as any;
  r.pump = async () => { throw Error("mailbox_deleted"); };
  r.schedule(); await r.chain;
  await f.runtime.close();
  try {
    const before = readFileSync(f.path, "utf8"), commands: string[][] = [];
    expect(await runCli(["pair", "--code", f.b.code], { ...f.deps, request: f.b.request, execute: async argv => {
      commands.push([...argv]);
      if (argv.includes("enable")) f.core.db.query("DELETE FROM e2e_state WHERE binding=? AND kind='hosted_binding_removed'").run(f.a.input.setup.binding);
      return { code: 0, stdout: "" };
    } })).toBe(1);
    expect(commands.some(argv => argv.includes("restart"))).toBe(false);
    expect(readFileSync(f.path, "utf8")).toBe(before);
    expect(existsSync(f.boot)).toBe(false);
    expect(f.core.bindings().some(row => row.id === f.a.input.setup.binding)).toBe(true);
    expect(f.core.db.query("SELECT 1 FROM e2e_state WHERE binding=? AND kind='list'").get(f.a.input.setup.binding)).not.toBeNull();
    expect(f.logs.join()).toContain('"code":"manual_pairing_failed"');
    expect(f.logs.join()).toContain('"errorCode":"pair_used"');
    expect(f.logs.join()).not.toContain("manual_pairing_replaced_removed");
  } finally { f.core.close(); }
});

test("a paired boot state without a list and a non-hosted config still refuse replacement", async () => {
  const f = await committedManualPairing();
  await f.runtime.close();
  try {
    const message = "This server is already paired. Use its existing paired device to manage it.";
    const local = { ...f.config, e2e: { port: 8443, tlsKey: "local.key", tlsCert: "local.crt" } };
    expect(() => assertManualPairingUncommitted(local)).toThrow(message);
    expect(() => prepareManualPairing(local, f.b.input, code => f.logs.push(code))).toThrow(message);
    f.core.db.query("DELETE FROM e2e_state WHERE binding=? AND kind='list'").run(f.a.input.setup.binding);
    expect(() => prepareManualPairing(f.config, f.b.input, code => f.logs.push(code))).toThrow(message);
  } finally { f.core.close(); }
});
for (const engine of ["hermes", "openclaw"]) test(`${engine}: install without pairing stays disabled, reports not paired, then --code starts it`, async () => {
  const f = await fixture(), logs: string[] = [], commands: string[][] = [];
  const port = await new Promise<number>((resolve, reject) => {
    const server = createServer(); server.once("error", reject);
    server.listen(0, "127.0.0.1", () => {
      const address = server.address();
      if (!address || typeof address === "string") { server.close(); reject(Error("fixture_port_unavailable")); return; }
      server.close(error => error ? reject(error) : resolve(address.port));
    });
  });
  const deps = { home: f.home, request: f.request, executable: "/local/unbound-connector",
    stdout: (s: string) => logs.push(s), stderr: (s: string) => logs.push(s), which: () => null,
    execute: async (argv: readonly string[]) => { commands.push([...argv]); return { code: 0, stdout: argv[0] === "loginctl" ? "Linger=yes\n" : "yes" }; },
  };
  expect(await runCli(["install", "--user", "--engine", engine, "--listen", `127.0.0.1:${port}`], deps)).toBe(0);
  expect(commands).toEqual([
    ["loginctl", "show-user", userInfo().username, "-p", "Linger"],
    ["systemctl", "--user", "daemon-reload"],
    ["systemctl", "--user", "daemon-reload"],
    ["systemctl", "--user", "enable", "--now", "unbound-connector-update.timer"],
  ]);
  expect(logs).toContain("Installed. Now tap Pair this device in the app.");
  expect(logs).toContain('{"code":"connector_install_waiting_for_pairing"}');
  const unit = join(f.home, ".config/systemd/user/unbound-connector.service");
  expect(existsSync(unit)).toBe(true);
  expect(readFileSync(unit, "utf8")).not.toContain("--boot-pair");
  logs.length = 0;
  expect(await runCli(["status"], deps)).toBe(0);
  expect(logs.join()).toContain("not paired yet");
  logs.length = 0;
  expect(await runCli(["status", "--json"], deps)).toBe(0);
  expect(JSON.parse(logs.join())).toEqual({ code: "connector_not_paired", running: false, pairing: "not_paired",
    autoUpdate: { active: true, enabled: true, installed: true, lastResult: null },
  });
  logs.length = 0;
  const doctorResult = await runCli(["doctor"], deps);
  expect(logs.filter(line => line.startsWith("FAIL"))).toEqual([]);
  expect(doctorResult).toBe(0);
  expect(logs.join()).toContain("not paired yet");
  expect(logs.join()).not.toContain("FAIL e2e");
  logs.length = 0; commands.length = 0;
  expect(await runCli(["install", "--user", "--engine", engine, "--code", f.code], deps)).toBe(0);
  expect(commands).toEqual([
    ["loginctl", "show-user", userInfo().username, "-p", "Linger"],
    ["systemctl", "--user", "daemon-reload"],
    ["systemctl", "--user", "enable", "unbound-connector.service"],
    ["systemctl", "--user", "restart", "unbound-connector.service"],
    ["systemctl", "--user", "is-active", "--quiet", "unbound-connector.service"],
    ["systemctl", "--user", "is-active", "--quiet", "unbound-connector.service"],
    ["systemctl", "--user", "enable", "--now", "unbound-connector-update.timer"],
  ]);
  expect(readFileSync(unit, "utf8")).toContain("--boot-pair");
  expect(logs.join()).toContain('"code":"manual_pairing_waiting"');
  expect(logs.join()).not.toContain(f.code);
  // Configured services that unexpectedly stop must still be reported as errors.
  logs.length = 0;
  expect(await runCli(["status"], deps)).toBe(1);
  expect(logs.join()).toContain("Connector is not running");
});
for (const outcome of ["failed", "timed_out", "throws", "no_logind"] as const) test(`linger ${outcome} prints recovery guidance and pairing still starts`, async () => {
  const f = await fixture(), logs: string[] = [], commands: string[][] = [];
  const result = await runCli(["install", "--user", "--code", f.code], {
    home: f.home, request: f.request, which: () => null, stdout: s => logs.push(s), stderr: s => logs.push(s),
    execute: async argv => {
      commands.push([...argv]);
      if (argv[0] !== "loginctl") return { code: 0, stdout: "" };
      if (argv[1] === "show-user" && outcome !== "no_logind") return { code: 0, stdout: "Linger=no\n" };
      if (outcome === "throws" || outcome === "no_logind") throw Error("private-linger-error");
      return { code: 1, stdout: "private-linger-output", timedOut: outcome === "timed_out" };
    },
  });
  expect(result).toBe(0);
  expect(logs.join()).toContain(`sudo loginctl enable-linger ${userInfo().username}`);
  expect(logs.join()).toContain(`"code":"connector_linger_${outcome === "no_logind" ? "probe_failed" : outcome === "timed_out" ? "enable_timed_out" : "enable_failed"}"`);
  expect(logs.join()).toContain('"errorRuntimeType":');
  expect(logs.join()).toContain('"code":"manual_pairing_waiting"');
  expect(commands.filter(argv => argv[1] === "enable-linger")).toHaveLength(outcome === "no_logind" ? 0 : 1);
  expect(commands.slice(-5)).toEqual([
    ["systemctl", "--user", "restart", "unbound-connector.service"],
    ["systemctl", "--user", "is-active", "--quiet", "unbound-connector.service"],
    ["systemctl", "--user", "is-active", "--quiet", "unbound-connector.service"],
    ["systemctl", "--user", "daemon-reload"],
    ["systemctl", "--user", "enable", "--now", "unbound-connector-update.timer"],
  ]);
  expect(logs.join()).not.toContain("private-linger");
});

for (const stdout of ["✓ Gateway is running (PID: 42)", "✓ User gateway service is running", "System gateway service is running", "  Active: active (running)"]) test(`paired Hermes service hint: ${stdout}`, async () => {
  const f = await fixture(), lines: string[] = [], commands: string[][] = [];
  const binary = join(f.home, "hermes"); writeFileSync(binary, "#!/bin/sh\nexit 0\n", { mode: 0o700 });
  const code = await runCli(["install", "--user", "--code", f.code], {
    home: f.home, request: f.request, which: () => binary, stdout: s => lines.push(s), stderr: s => lines.push(s),
    execute: async argv => { commands.push([...argv]); return { code: 0, stdout: argv[0] === binary ? stdout : "Linger=yes\n" }; },
    gatewayRecovery: {
      status: async () => ({ version: "test", uptimeMs: 1, listenUrl: "http://127.0.0.1", storage: { path: "private", bytes: 0 }, bindings: [
        { id: f.input.setup.binding, kind: "hermes", profile: "default", hermesConnected: true, lastSeenAt: null, queuedToApp: 0, queuedToHermes: 0, conversations: 0 },
      ] }),
      running: async () => { throw Error("already_connected"); }, restart() { throw Error("already_connected"); },
    },
  });
  expect(code).toBe(0);
  const hint = "Hermes is not installed as a service and will not start after a reboot. To fix: hermes gateway install";
  expect(lines.filter(line => line === hint)).toHaveLength(stdout.startsWith("✓ Gateway is running") ? 1 : 0);
  expect(commands.some(argv => argv.includes("install"))).toBe(false);
});

test("manual codec matches frozen reference bytes", async () => {
  expect(await decodeManualPairingCode(manual.code, manual.now)).toEqual(manual.value);
  expect(await encodeManualPairingCode(manual.value, manual.now)).toBe(manual.code);
});
test("pair --code writes hosted config, a private input and a service boot flag; hosted startup consumes it", async () => {
  const f = await fixture(), logs: string[] = [], calls: readonly string[][] = [];
  const code = await runCli(["pair", "--code", f.code], { home: f.home, stdout: s => logs.push(s), stderr: s => logs.push(s), request: f.request, executable: "/local/unbound-connector", execute: async argv => { (calls as string[][]).push([...argv]); return { code: 0, stdout: "" }; } });
  expect(code).toBe(0);
  const bootPath = join(f.home, ".local/share/unbound-connector/boot-pair.json");
  expect(statSync(bootPath).mode & 0o777).toBe(0o600);
  expect(JSON.parse(readFileSync(bootPath, "utf8"))).toEqual(f.input);
  const path = join(f.home, ".config/unbound-connector/config.json");
  const configText = readFileSync(path, "utf8");
  expect(configText).not.toContain(f.input.secret);
  expect(configText).not.toContain("bootPairFile");
  const unit = readFileSync(join(f.home, ".config/systemd/user/unbound-connector.service"), "utf8");
  expect(unit).toContain(`--boot-pair "${bootPath}"`);
  expect(unit).not.toContain(f.code);
  expect(calls.slice(-5)).toEqual([
    ["systemctl", "--user", "restart", "unbound-connector.service"],
    ["systemctl", "--user", "is-active", "--quiet", "unbound-connector.service"],
    ["systemctl", "--user", "is-active", "--quiet", "unbound-connector.service"],
    ["systemctl", "--user", "daemon-reload"],
    ["systemctl", "--user", "enable", "--now", "unbound-connector-update.timer"],
  ]);
  const doctorLogs: string[] = [];
  await runCli(["doctor"], { home: f.home, stdout: s => doctorLogs.push(s), stderr: s => doctorLogs.push(s), which: () => null, execute: async () => ({ code: 0, stdout: "yes" }) });
  expect(doctorLogs.join()).toContain("Pending private boot input");
  expect(doctorLogs.join()).not.toContain(f.input.secret);
  const loaded = await loadConfig(parseArgs(["serve", "--config", path, "--boot-pair", bootPath]));
  const core = new DeliveryStore(loaded.config.dataDir);
  try {
    const runtime = await HostedE2ERuntime.start(loaded.config, core);
    expect(runtime.pairingStatus(f.input.setup.binding).state).toBe("pending");
    expect(existsSync(bootPath)).toBe(false);
    await runtime.close();
    const repeated = await runCli(["pair", "--code", f.code], { home: f.home, request: f.request, stdout: s => logs.push(s), stderr: s => logs.push(s), execute: async () => ({ code: 0, stdout: "" }) });
    // A stored pending import is resumable; existence alone never proves pairing.
    expect(repeated).toBe(0);
    const resumed = await HostedE2ERuntime.start(loaded.config, core);
    expect(resumed.pairingStatus(f.input.setup.binding).state).toBe("pending");
    await resumed.close();
  } finally { core.close(); }
  for (const secret of [f.code, f.input.secret, f.input.candidate_token]) expect(logs.join()).not.toContain(secret);
});
test("expired, malformed, wrong-origin and relay rejection codes fail before writing and log a fixed category", async () => {
  for (const kind of ["expired", "malformed", "origin", "used", "timeout"]) {
    const f = await fixture(), logs: string[] = [];
    let code = f.code, request = f.request;
    if (kind === "expired") code = manual.code;
    if (kind === "malformed") code = "bad-private-code";
    if (kind === "origin") request = (async () => Response.json({ type: "boot_challenge", setup: { ...f.input.setup, url: "wss://wrong.example/e2e/v1" }, setup_signature: f.input.setup_signature })) as ManualPairingFetch;
    if (kind === "used") request = (async () => Response.json({ error: "pair_used" }, { status: 400 })) as ManualPairingFetch;
    if (kind === "timeout") request = (async () => { throw new DOMException("private timeout detail", "TimeoutError"); }) as ManualPairingFetch;
    expect(await runCli(["pair", "--code", code], { home: f.home, request, stdout: s => logs.push(s), stderr: s => logs.push(s) })).toBe(1);
    expect(existsSync(join(f.home, ".config/unbound-connector/config.json"))).toBe(false);
    expect(logs.join()).toContain(kind === "timeout" ? "manual_pairing_timed_out" : "manual_pairing_failed");
    expect(logs.join()).toContain("errorRuntimeType");
    expect(logs.join()).toContain('Tap "Pair this device" again');
    expect(logs.join()).not.toContain(code);
    expect(logs.join()).not.toContain(f.input.secret);
    expect(logs.join()).not.toContain("private timeout detail");
  }
});
test("hosted startup refuses a boot input for another relay and erases it", async () => {
  const f = await fixture();
  expect(await runCli(["install", "--user", "--code", f.code], { home: f.home, request: f.request, stdout: () => {}, stderr: () => {}, execute: async () => ({ code: 0, stdout: "" }) })).toBe(0);
  const boot = join(f.home, ".local/share/unbound-connector/boot-pair.json");
  const path = join(f.home, ".config/unbound-connector/config.json");
  const { config } = await loadConfig(parseArgs(["serve", "--config", path, "--boot-pair", boot]));
  const core = new DeliveryStore(config.dataDir);
  try {
    await expect(HostedE2ERuntime.start({ ...config, e2e: { hosted: { ...config.e2e!.hosted!, url: "wss://wrong.example/e2e/v1" } } }, core)).rejects.toThrow("wrong_origin");
    expect(existsSync(boot)).toBe(false);
    expect(core.logs(100).join()).toContain("boot_error_wrong_origin");
    expect(core.logs(100).join()).not.toContain(f.input.secret);
  } finally { core.close(); }
});

test("service failure and unknown timeout clear raw input and have distinct fixed logs", async () => {
  for (const timedOut of [false, true]) {
    const f = await fixture(), logs: string[] = [];
    expect(await runCli(["pair", "--code", f.code], { home: f.home, request: f.request, stdout: s => logs.push(s), stderr: s => logs.push(s), execute: async () => ({ code: 1, stdout: "", timedOut }) })).toBe(1);
    expect(existsSync(join(f.home, ".local/share/unbound-connector/boot-pair.json"))).toBe(false);
    expect(logs.join()).toContain(timedOut ? '"code":"manual_pairing_timed_out"' : '"code":"manual_pairing_failed"');
    expect(logs.join()).toContain(timedOut ? '"errorCode":"install_action_timed_out"' : '"errorCode":"install_action_failed"');
    expect(logs.join()).toContain('"errorRuntimeType":"InstallActionError"');
    expect(logs.join()).not.toContain(f.code);
    expect(logs.join()).not.toContain(f.input.secret);
  }
});

test("OpenClaw manual installation keeps the reserved route and prints owner approval guidance", async () => {
  const f = await fixture(), logs: string[] = [], commands: readonly string[][] = [];
  const result = await runCli(["install", "--user", "--code", f.code, "--engine", "openclaw"], {
    home: f.home, request: f.request, stdout: s => logs.push(s), stderr: s => logs.push(s),
    execute: async argv => { (commands as string[][]).push([...argv]); return { code: 0, stdout: "" }; },
  });
  expect(result).toBe(0);
  const config = JSON.parse(readFileSync(join(f.home, ".config/unbound-connector/config.json"), "utf8"));
  expect(config.e2e.hosted).toMatchObject({ binding: f.input.setup.binding, profile: "openclaw" });
  expect(config.engine).toEqual({ kind: "openclaw", gatewayUrl: "ws://127.0.0.1:18789/" });
  expect(logs).toContain("If OpenClaw asks to approve this connector, run: openclaw devices list, then openclaw devices approve <requestId>. The app shows the exact command too.");
  expect(commands).toEqual([
    ["loginctl", "show-user", userInfo().username, "-p", "Linger"],
    ["systemctl", "--user", "daemon-reload"],
    ["systemctl", "--user", "enable", "unbound-connector.service"],
    ["systemctl", "--user", "restart", "unbound-connector.service"],
    ["systemctl", "--user", "is-active", "--quiet", "unbound-connector.service"],
    ["systemctl", "--user", "is-active", "--quiet", "unbound-connector.service"],
    ["systemctl", "--user", "daemon-reload"],
    ["systemctl", "--user", "enable", "--now", "unbound-connector-update.timer"],
  ]);
  expect(logs.join()).not.toContain(f.input.secret);
});


test("OpenClaw pairing preserves the specific private auth-file failure code", async () => {
  const f = await fixture(), logs: string[] = [];
  const result = await runCli(["install", "--user", "--code", f.code, "--engine", "openclaw", "--openclaw-token-file", join(f.home, "missing-token")], {
    home: f.home, request: f.request, stdout: s => logs.push(s), stderr: s => logs.push(s),
    execute: async () => { throw Error("must_not_start_service"); },
  });
  expect(result).toBe(1);
  expect(logs.join()).toContain('"errorCode":"openclaw_token_file_unreadable"');
  expect(logs.join()).not.toContain(f.code);
});

for (const state of ["pending", "cancelled", "expired"] as const) test(`fresh manual code replaces an abandoned ${state} bootstrap`, async () => {
  const a = await fixture(), b = await fixture("cd"), logs: string[] = [];
  const deps = { home: a.home, request: a.request, stdout: (s: string) => logs.push(s), stderr: (s: string) => logs.push(s),
    execute: async () => ({ code: 0, stdout: "" }) };
  expect(await runCli(["pair", "--code", a.code], deps)).toBe(0);
  const path = join(a.home, ".config/unbound-connector/config.json"), boot = join(a.home, ".local/share/unbound-connector/boot-pair.json");
  const loaded = await loadConfig(parseArgs(["serve", "--config", path, "--boot-pair", boot]));
  const core = new DeliveryStore(loaded.config.dataDir);
  const runtime = await HostedE2ERuntime.start(loaded.config, core);
  const key = readFileSync(join(core.dataDir, "e2e-wrapping.key"));
  const store = new E2EStore(core.db, key); key.fill(0);
  const session = new BootPairingSession(store, loadIdentity(store, a.input.setup.binding), a.input.setup.binding, code => core.log(code),
    () => state === "expired" ? a.input.setup.expires : Date.now());
  if (state === "cancelled") session.cancel();
  const unrelated = core.createBinding("other").binding.id;
  store.put(unrelated, "test_state", "current", { retained: true });
  store.destroy();
  await runtime.close(); core.close();
  const commands: string[][] = [];
  expect(await runCli(["pair", "--code", b.code], { ...deps, request: b.request, execute: async argv => {
    commands.push([...argv]); return { code: 0, stdout: "" };
  } })).toBe(0);
  expect(commands.slice(0, 2)).toEqual([["loginctl", "show-user", userInfo().username, "-p", "Linger"], ["systemctl", "--user", "stop", "unbound-connector.service"]]);
  const fresh = await loadConfig(parseArgs(["serve", "--config", path, "--boot-pair", boot]));
  const reopened = new DeliveryStore(fresh.config.dataDir);
  try {
    expect(reopened.bindings().some(row => row.id === a.input.setup.binding)).toBe(false);
    expect(reopened.bindings().some(row => row.id === unrelated)).toBe(true);
    expect(reopened.db.query("SELECT 1 FROM e2e_state WHERE binding=?").get(unrelated)).not.toBeNull();
    expect(reopened.db.query("SELECT 1 FROM e2e_state WHERE binding=?").get(a.input.setup.binding)).toBeNull();
    const started = await HostedE2ERuntime.start(fresh.config, reopened);
    expect(started.pairingStatus(b.input.setup.binding).state).toBe("pending");
    await started.close();
  } finally { reopened.close(); }
  expect(logs.join()).toContain("manual_pairing_replaced");
  for (const f of [a, b]) for (const secret of [f.code, f.input.secret, f.input.candidate_token]) expect(logs.join()).not.toContain(secret);
});

test("unconsumed manual input resumes exactly and can be replaced without importing the old route", async () => {
  const a = await fixture(), b = await fixture("cd"), logs: string[] = [];
  const deps = { home: a.home, request: a.request, stdout: (s: string) => logs.push(s), stderr: (s: string) => logs.push(s),
    execute: async () => ({ code: 0, stdout: "" }) };
  expect(await runCli(["pair", "--code", a.code], deps)).toBe(0);
  expect(await runCli(["pair", "--code", a.code], deps)).toBe(0);
  expect(logs.join()).toContain("manual_pairing_resumed");
  expect(await runCli(["pair", "--code", b.code], { ...deps, request: b.request })).toBe(0);
  const path = join(a.home, ".config/unbound-connector/config.json"), boot = join(a.home, ".local/share/unbound-connector/boot-pair.json");
  const { config } = await loadConfig(parseArgs(["serve", "--config", path, "--boot-pair", boot]));
  const core = new DeliveryStore(config.dataDir);
  try {
    const runtime = await HostedE2ERuntime.start(config, core);
    expect(runtime.pairingStatus(b.input.setup.binding).state).toBe("pending");
    await runtime.close();
  } finally { core.close(); }
});

for (const failure of ["stop", "timeout", "files"] as const) test(`replacement preserves both old files on ${failure} refusal`, async () => {
  const a = await fixture(), b = await fixture("cd"), logs: string[] = [];
  const deps = { home: a.home, request: a.request, stdout: (s: string) => logs.push(s), stderr: (s: string) => logs.push(s),
    execute: async () => ({ code: 0, stdout: "" }) };
  expect(await runCli(["pair", "--code", a.code], deps)).toBe(0);
  const path = join(a.home, ".config/unbound-connector/config.json"), boot = join(a.home, ".local/share/unbound-connector/boot-pair.json");
  const beforeConfig = readFileSync(path, "utf8"), beforeBoot = readFileSync(boot, "utf8");
  expect(await runCli(["pair", "--code", b.code], { ...deps, request: b.request, execute: async argv => {
    const fails = argv.includes(failure === "files" ? "daemon-reload" : "stop");
    return { code: fails ? 1 : 0, stdout: "", timedOut: fails && failure === "timeout" };
  } })).toBe(1);
  expect(readFileSync(path, "utf8")).toBe(beforeConfig);
  expect(readFileSync(boot, "utf8")).toBe(beforeBoot);
  expect(logs.join()).toContain(failure === "timeout" ? "manual_pairing_timed_out" : "manual_pairing_failed");
  if (failure === "timeout") {
    expect(logs).toContain('Pairing did not start. Tap "Pair this device" again in the app for a new command.');
    expect(logs.join()).not.toContain("systemd could not set up the user service");
  } else {
    // A new code fails the same way while systemd refuses, so the line names the cause first.
    // Lingering alone is not enough in a su / sudo -u shell: systemctl --user also needs XDG_RUNTIME_DIR.
    expect(logs.join()).toContain('"errorCode":"install_action_failed"');
    expect(logs.join()).toContain("enable-linger");
    expect(logs.join()).toContain('"export XDG_RUNTIME_DIR=/run/user/$(id -u)"');
    expect(logs).toContain(`Pairing did not start: systemd could not set up the user service for this account. Log in as this user directly (not through su or sudo -u) or run "${lingerAdvice(userInfo().username)}" and "export XDG_RUNTIME_DIR=/run/user/$(id -u)" first. Without systemd (a container or WSL), use the Docker image or "unbound-connector serve". Then tap "Pair this device" again in the app for a new command.`);
  }
});

test("authority committed during service shutdown refuses replacement after the stopped-state recheck", async () => {
  const a = await fixture(), b = await fixture("cd"), logs: string[] = [], commands: string[][] = [];
  const deps = { home: a.home, request: a.request, stdout: (s: string) => logs.push(s), stderr: (s: string) => logs.push(s),
    execute: async () => ({ code: 0, stdout: "" }) };
  expect(await runCli(["pair", "--code", a.code], deps)).toBe(0);
  const path = join(a.home, ".config/unbound-connector/config.json"), boot = join(a.home, ".local/share/unbound-connector/boot-pair.json");
  const { config } = await loadConfig(parseArgs(["serve", "--config", path, "--boot-pair", boot]));
  const core = new DeliveryStore(config.dataDir), runtime = await HostedE2ERuntime.start(config, core);
  await runtime.close();
  const before = readFileSync(path, "utf8");
  try {
    expect(await runCli(["pair", "--code", b.code], { ...deps, request: b.request, execute: async argv => {
      commands.push([...argv]);
      if (argv.includes("stop")) {
        const key = readFileSync(join(core.dataDir, "e2e-wrapping.key")), store = new E2EStore(core.db, key); key.fill(0);
        // The boot-pairing tests exercise an actual signed commit and restart.
        store.put(a.input.setup.binding, "list", "current", vector.commit.list); store.destroy();
      }
      return { code: 0, stdout: "" };
    } })).toBe(1);
    expect(commands).toEqual([["loginctl", "show-user", userInfo().username, "-p", "Linger"], ["systemctl", "--user", "stop", "unbound-connector.service"]]);
    expect(readFileSync(path, "utf8")).toBe(before);
    expect(existsSync(boot)).toBe(false);
    expect(core.bindings().some(row => row.id === a.input.setup.binding)).toBe(true);
    expect(logs.join()).toContain('"errorCode":"pair_used"');
    expect(logs.join()).toContain("already paired");
    // Early refusal protects the already paired service from even a stop.
    expect(await runCli(["pair", "--code", b.code], { ...deps, request: b.request, execute: async () => { throw Error("must_not_stop_paired_service"); } })).toBe(1);
    expect(logs.join()).not.toContain(b.code);
  } finally { core.close(); }
});

test("a foreground connector surviving systemd stop refuses replacement with guidance and fixed diagnostics", async () => {
  const a = await fixture(), b = await fixture("cd"), logs: string[] = [];
  const deps = { home: a.home, request: a.request, stdout: (s: string) => logs.push(s), stderr: (s: string) => logs.push(s),
    execute: async () => ({ code: 0, stdout: "" }) };
  expect(await runCli(["pair", "--code", a.code], deps)).toBe(0);
  const path = join(a.home, ".config/unbound-connector/config.json"), data = join(a.home, ".local/share/unbound-connector");
  const before = readFileSync(path, "utf8");
  const close = await openControl(data, () => ({ version: "test", uptimeMs: 1, listenUrl: "http://127.0.0.1:8787",
    bindings: [], storage: { path: data, bytes: 0 } }));
  try {
    expect(await runCli(["pair", "--code", b.code], { ...deps, request: b.request })).toBe(1);
    expect(readFileSync(path, "utf8")).toBe(before);
    expect(logs.join()).toContain('"code":"manual_pairing_failed"');
    expect(logs.join()).toContain('"errorCode":"pair_used"');
    expect(logs.join()).toContain("Connector is still running");
    expect(logs.join()).toContain('tap "Pair this device" again');
    expect(logs.join()).not.toContain(b.code);
  } finally { await close(); }
});

test("manual install recovers Hermes only after starting the connector, and OpenClaw never enters recovery", async () => {
  for (const engine of ["hermes", "openclaw"] as const) {
    const f = await fixture(), lines: string[] = [], commands: string[] = [];
    const binary = join(f.home, "hermes"); writeFileSync(binary, "#!/bin/sh\nexit 0\n", { mode: 0o700 });
    let connected = false, attempts = 0;
    const code = await runCli(["install", "--user", "--engine", engine, "--code", f.code], {
      home: f.home, which: () => binary, request: f.request, stdout: s => lines.push(s), stderr: s => lines.push(s),
      execute: async argv => { commands.push(argv.join(" ")); return { code: 0, stdout: "" }; },
      gatewayRecovery: {
        status: async () => {
          expect(commands.slice(-5)).toEqual([
            "systemctl --user restart unbound-connector.service",
            "systemctl --user is-active --quiet unbound-connector.service",
            "systemctl --user is-active --quiet unbound-connector.service",
            "systemctl --user daemon-reload",
            "systemctl --user enable --now unbound-connector-update.timer",
          ]);
          return { version: "test", uptimeMs: 1, listenUrl: "http://127.0.0.1", storage: { path: "private", bytes: 0 }, bindings: [
            { id: f.input.setup.binding, profile: "default", kind: "hermes", hermesConnected: connected, lastSeenAt: null, queuedToApp: 0, queuedToHermes: 0, conversations: 0,
              pairing: { state: "pending", enrollment: "ok", devices: [], witness: "hosted" } },
          ] };
        },
        running: async () => true,
        restart: (_binary, profile) => { expect(profile).toBe("default"); attempts++; connected = true; return { exited: new Promise(() => {}), stop() {} }; },
      },
    });
    expect(code).toBe(0); expect(attempts).toBe(engine === "hermes" ? 1 : 0);
    expect(lines.join()).not.toContain(f.input.secret); expect(lines.join()).not.toContain(f.code);
  }
});

test("first pairing publication failure restores install files and the identical command can retry", async () => {
  const { install } = await import("../src/cli/install");
  const f = await fixture(), logs: string[] = [], calls: string[][] = [];
  const previous = { dataDir: join(f.home, "data"), listen: { host: "127.0.0.1", port: 8787 } };
  const path = join(f.home, "config.json"), boot = join(previous.dataDir, "boot-pair.json");
  const unit = join(f.home, ".config/systemd/user/unbound-connector.service");
  mkdirSync(join(f.home, ".config/systemd/user"), { recursive: true });
  const originalConfig = JSON.stringify(previous) + "\n";
  writeFileSync(path, originalConfig, { mode: 0o600 }); writeFileSync(unit, "original-unit");
  const config = { ...previous, bootPairFile: boot, e2e: { hosted: { url: f.input.setup.url, binding: f.input.setup.binding, profile: "default" } } };
  const run = async (argv: readonly string[]) => { calls.push([...argv]); return { code: 0, stdout: "Linger=yes" }; };
  const invoke = (publish: () => Promise<void>) => install(parseArgs(["install", "--user"]), config, path, s => logs.push(s), f.home, "/connector", run, f.input, previous, publish);
  await expect(invoke(async () => { throw Object.assign(Error("disk_full"), { code: "ENOSPC" }); })).rejects.toThrow("disk_full");
  expect(calls.some(argv => argv.includes("restart"))).toBe(false);
  expect(readFileSync(path, "utf8")).toBe(originalConfig);
  expect(readFileSync(unit, "utf8")).toBe("original-unit");
  expect(existsSync(boot)).toBe(false);
  expect(logs.join()).toContain("connector_install_prestart_recovered");
  await invoke(async () => {});
  expect(calls.slice(-5)).toEqual([
    ["systemctl", "--user", "restart", "unbound-connector.service"],
    ["systemctl", "--user", "is-active", "--quiet", "unbound-connector.service"],
    ["systemctl", "--user", "is-active", "--quiet", "unbound-connector.service"],
    ["systemctl", "--user", "daemon-reload"],
    ["systemctl", "--user", "enable", "--now", "unbound-connector-update.timer"],
  ]);
  expect(JSON.parse(readFileSync(boot, "utf8"))).toEqual(f.input);
});

for (const timedOut of [false, true]) test(`an unconsumed boot input survives a ${timedOut ? "timed out" : "failed"} restart and the identical pairing command retries`, async () => {
  const f = await fixture(), logs: string[] = [];
  const deps = { home: f.home, request: f.request, stdout: (s: string) => logs.push(s), stderr: (s: string) => logs.push(s) };
  const boot = join(f.home, ".local/share/unbound-connector/boot-pair.json");
  expect(await runCli(["pair", "--code", f.code], { ...deps, execute: async argv => ({ code: argv.includes("restart") ? 1 : 0, stdout: "Linger=yes", timedOut: argv.includes("restart") && timedOut }) })).toBe(1);
  expect(existsSync(boot)).toBe(true);
  expect(JSON.parse(readFileSync(boot, "utf8"))).toEqual(f.input);
  expect(logs.join()).toContain("connector_install_start_unconfirmed");
  expect(await runCli(["pair", "--code", f.code], { ...deps, execute: async () => ({ code: 0, stdout: "Linger=yes" }) })).toBe(0);
});

for (const timedOut of [false, true]) test(`manual pairing reports an ${timedOut ? "unknown" : "inactive"} service with systemd recovery commands`, async () => {
  const f = await fixture(), logs: string[] = [];
  const code = await runCli(["pair", "--code", f.code], {
    home: f.home, request: f.request, stdout: s => logs.push(s), stderr: s => logs.push(s),
    execute: async argv => ({ code: argv.includes("is-active") ? 3 : 0, stdout: "Linger=yes", timedOut: argv.includes("is-active") && timedOut }),
  });
  expect(code).toBe(1);
  expect(logs.join()).toContain(`connector_install_service_${timedOut ? "timed_out" : "failed"}`);
  expect(logs.join()).toContain("systemctl --user status unbound-connector.service");
  expect(logs.join()).toContain("journalctl --user -u unbound-connector.service");
  expect(logs.join()).not.toContain("Hosted pairing service started");
  expect(logs.join()).not.toContain("manual_pairing_waiting");
  const boot = join(f.home, ".local/share/unbound-connector/boot-pair.json");
  expect(JSON.parse(readFileSync(boot, "utf8"))).toEqual(f.input);
  expect(logs.join()).not.toContain(f.code);
  expect(logs.join()).not.toContain(f.input.secret);
});
