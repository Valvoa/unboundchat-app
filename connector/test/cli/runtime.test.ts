// SPDX-License-Identifier: MIT
import { afterEach, expect, test } from "bun:test";
import { chmod, mkdir, mkdtemp, readdir, readFile, rm, stat, writeFile } from "node:fs/promises";
import { resolve, join } from "node:path";
import { createServer } from "node:net";
import { userInfo } from "node:os";
import type { ConnectorCore, ConnectorStatus } from "../../src/core/api";
import { DeliveryStore } from "../../src/core/store";
import { runCli, type CliDependencies } from "../../src/cli/main";
import { doctor } from "../../src/cli/doctor";
import type { GatewayRecovery } from "../../src/cli/hermes-gateway";

function enrolledGateway(restarted: (binary: string, profile: string) => void = () => {}): GatewayRecovery {
  let connected = false;
  return {
    status: async () => ({ version: "test", uptimeMs: 1, listenUrl: "http://127.0.0.1", storage: { path: "private", bytes: 0 }, bindings: [{ id: "b2", kind: "hermes", profile: "work", hermesConnected: connected, lastSeenAt: null, queuedToApp: 0, queuedToHermes: 0, conversations: 0 }] }),
    running: async () => false,
    restart: (binary, profile) => { restarted(binary, profile); connected = true; return { exited: new Promise(() => {}), stop: () => { throw Error("connected_gateway_must_survive"); } }; },
  };
}

const roots: string[] = [];
afterEach(async () => { for (const root of roots.splice(0)) await rm(root, { recursive: true, force: true }); });
async function setup() {
  const root = await mkdtemp(resolve(import.meta.dir, ".tmp-")); roots.push(root);
  const hermes = join(root, "hermes");
  await writeFile(hermes, "#!/bin/sh\nexit 0\n", { mode: 0o755 });
  const data = join(root, "data"); await mkdir(data, { mode: 0o700 });
  const port = await new Promise<number>((resolve, reject) => {
    const server = createServer(); server.once("error", reject);
    server.listen(0, "127.0.0.1", () => {
      const address = server.address();
      if (!address || typeof address === "string") { server.close(); reject(new Error("No test port")); return; }
      server.close(error => error ? reject(error) : resolve(address.port));
    });
  });
  const path = join(root, "config.json");
  await writeFile(path, JSON.stringify({ dataDir: data, listen: { host: "127.0.0.1", port } }));
  const status: ConnectorStatus = { version: "test", uptimeMs: 42, listenUrl: `http://127.0.0.1:${port}`, bindings: [], storage: { path: data, bytes: 0 } };
  let started = false, stopped = false;
  const core: ConnectorCore = {
    async startConnector(config) { started = true; return { listenUrl: `http://${config.listen.host}:${config.listen.port}`, status: () => status, async stop() { stopped = true; } }; },
    async listBindings() { return [{ id: "b1", kind: "hermes", profile: "work", createdAt: "2026-10-20T00:00:00Z" }]; },
    async createBinding() { return { binding: { id: "b2", kind: "hermes", profile: "my profile", createdAt: "2026-10-20T00:00:00Z" }, enrollmentToken: "test-one-time-secret", hermesEnrollArgs: ["-p", "my profile", "gateway", "enroll", "--token", "test-one-time-secret", "--connector-url", "http://127.0.0.1:8787"] }; },
    async removeBinding() {}, async readLog(_data, n) { return [`count=${n}`]; },
  };
  async function invoke(args: string[], deps: CliDependencies = {}) {
    const out: string[] = [], err: string[] = [];
    const code = await runCli([...args, "--config", path], { core, stdout: s => out.push(s), stderr: s => err.push(s), which: () => null, ...deps });
    return { code, out: out.join("\n"), err: err.join("\n") };
  }
  return { root, hermes, data, path, core, status, invoke, started: () => started, stopped: () => stopped };
}

test("status and doctor explain removed hosted mailbox", async () => {
  const f = await setup(), abort = new AbortController(); let ready!: () => void;
  const started = new Promise<void>(resolve => { ready = resolve; });
  (f.status.bindings as import("../../src/core/api").BindingStatus[]).push({ id: "gw-removed", profile: "work", kind: "hermes", hermesConnected: false, queuedToApp: 0, queuedToHermes: 0,
    lastSeenAt: null, conversations: 0, pairing: { state: "removed", devices: [], witness: "hosted" } });
  const serving = f.invoke(["serve"], { shutdown: abort.signal, stdout: () => ready() });
  await started;
  try {
    const message = "This server's mailbox was removed (no phone used it for 90 days, or it was deleted). Pair again from the app.";
    expect((await f.invoke(["status"])).out).toContain(message);
    expect((await f.invoke(["doctor"])).out).toContain(message);
  } finally { abort.abort(); await serving; }
});

test("non-loopback is refused before starting the core; explicit allow-remote works", async () => {
  const f = await setup();
  expect((await f.invoke(["serve", "--listen", "0.0.0.0:8787"])).code).toBe(2);
  expect(f.started()).toBe(false);
  const abort = new AbortController(); abort.abort();
  expect((await f.invoke(["serve", "--listen", "0.0.0.0:8787", "--allow-remote"], { shutdown: abort.signal })).code).toBe(0);
  expect(f.started()).toBe(true); expect(f.stopped()).toBe(true);
});

test("all core commands return expected output; errors never expose core secrets", async () => {
  const f = await setup();
  expect((await f.invoke(["bindings", "list"])).out).toContain("b1");
  expect((await f.invoke(["bindings", "remove", "b1"])).code).toBe(0);
  expect((await f.invoke(["logs", "-n", "7"])).out).toBe("count=7");
  const added = await f.invoke(["bindings", "add", "my profile"]);
  expect(added.code).toBe(0);
  expect(added.out).toContain("hermes -p 'my profile' gateway enroll --token test-one-time-secret --connector-url http://127.0.0.1:8787");
  expect(added.out).toContain("hermes -p 'my profile' gateway restart");
  for (const name of await readdir(f.data)) expect(await readFile(join(f.data, name), "utf8")).not.toContain("test-one-time-secret");
  expect((await f.invoke(["update"], { home: f.root })).code).toBe(1);
  f.core.listBindings = async () => { throw new Error("test-one-time-secret"); };
  const failed = await f.invoke(["bindings", "list"]);
  expect(failed.code).toBe(1); expect(failed.err).not.toContain("test-one-time-secret");
});

test("status JSON comes from the live connector; unavailable status returns 1", async () => {
  const f = await setup();
  const config = JSON.parse(await readFile(f.path, "utf8"));
  await writeFile(f.path, JSON.stringify({ ...config, e2e: { port: 8788, tlsKey: "/key.pem", tlsCert: "/cert.pem" } }));
  expect((await f.invoke(["status", "--json"])).code).toBe(1);
  const abort = new AbortController();
  let ready!: () => void;
  const started = new Promise<void>(resolve => { ready = resolve; });
  const serving = f.invoke(["serve"], { shutdown: abort.signal, stdout: () => ready() });
  await started;
  try {
    const result = await f.invoke(["status", "--json"]);
    expect(result.code).toBe(0); expect(JSON.parse(result.out)).toEqual({ ...f.status, autoUpdate: { enabled: true, installed: false, lastResult: null } });
    expect((await f.invoke(["status"])).out).toContain("test");
  } finally { abort.abort(); await serving; }
  expect(f.stopped()).toBe(true);
});

test("binding JSON returns exact private enrollment data without prompting or executing Hermes", async () => {
  const f = await setup();
  const created = await f.core.createBinding({ dataDir: f.data, listen: { host: "127.0.0.1", port: 8787 } }, "work");
  const enrollment = { ...created, hermesEnrollEnv: { GATEWAY_RELAY_IDP_TOKEN_URL: "http://127.0.0.1/private-canary", GATEWAY_RELAY_IDP_CLIENT_ID: "", GATEWAY_RELAY_IDP_CLIENT_SECRET: "" } };
  f.core.createBinding = async () => enrollment;
  const result = await f.invoke(["bindings", "add", "work", "--json"], {
    which: () => { throw Error("must not discover Hermes"); },
    confirm: async () => { throw Error("must not prompt"); },
    execute: async () => { throw Error("must not execute"); },
  });
  expect(result.code).toBe(0);
  expect(JSON.parse(result.out)).toEqual(enrollment);
  expect(result.err).toBe("");
  f.core.createBinding = async () => { throw Error("private-canary"); };
  const failure = await f.invoke(["bindings", "add", "work", "--json"]);
  expect(failure.code).toBe(1);
  expect(failure.out).toBe("");
  expect(failure.err).not.toContain("private-canary");
  for (const args of [["bindings", "list", "--json"], ["bindings", "remove", "b1", "--json"], ["bindings", "add", "--kind", "openclaw", "--url", "ws://127.0.0.1:1234", "--json"]]) {
    expect((await f.invoke(args)).code).toBe(2);
  }
});

test("pair uses the live provider and waits for SAS confirmation", async () => {
  const f = await setup();
  let finished = false;
  const pairing = {
    payload: async () => ({ mode: "e2e_v1", pair_id: "public-pair-id" }),
    finish: async (_data: string, confirm: (question: string) => Promise<boolean>) => { expect(await confirm("Compare SAS")).toBe(true); finished = true; },
  };
  const result = await f.invoke(["pair"], { pairing, confirm: async () => true });
  expect(result.code).toBe(0);
  expect(finished).toBe(true);
  expect(result.out).toContain("Pairing finished.");
  expect(result.out).not.toContain("not available");
  expect((await f.invoke(["pair"])).code).toBe(1);
});

test("doctor fails on world-readable data; warns when Hermes is missing", async () => {
  const f = await setup();
  await chmod(f.data, 0o755);
  const result = await f.invoke(["doctor"]);
  expect(result.code).toBe(3);
  expect(result.out).toContain("FAIL data-dir");
  expect(result.out).toContain("WARN hermes");
  expect(result.out).toContain("0700");
  expect(result.out).toContain("disk");
  expect(result.out).toContain("clock");
});

test("Hermes offer needs consent; enrollment failure never runs restart or prints child output", async () => {
  const f = await setup();
  const ran: string[][] = [];
  const result = await f.invoke(["bindings", "add", "my profile"], {
    which: () => f.hermes, confirm: async () => true,
    execute: async argv => { ran.push([...argv]); return { code: 1, stdout: "child-secret" }; },
  });
  expect(result.code).toBe(1); expect(ran).toHaveLength(1);
  expect(result.err).toContain('"errorCode":"hermes_enrollment_failed"');
  expect(ran[0]?.[0]).toBe(f.hermes);
  expect(result.out + result.err).not.toContain("child-secret");
  const success = await f.invoke(["bindings", "add", "my profile"], {
    which: () => f.hermes, confirm: async () => true,
    gatewayRecovery: enrolledGateway((binary, profile) => ran.push([binary, "--profile", profile, "gateway", "restart"])),
    execute: async argv => { ran.push([...argv]); return { code: 0, stdout: "child-secret" }; },
  });
  expect(success.code).toBe(0);
  expect(ran[2]).toEqual([f.hermes, "--profile", "my profile", "gateway", "restart"]);
  expect(success.out).not.toContain("child-secret");
  const declined = await f.invoke(["bindings", "add", "my profile"], {
    which: () => f.hermes, confirm: async () => false,
    execute: async () => { throw new Error("must not run"); },
  });
  expect(declined.code).toBe(0);
});

test("private unpaired data is valid; malformed config is a doctor failure", async () => {
  const f = await setup();
  const result = await f.invoke(["doctor"], { execute: async () => ({ code: 0, stdout: "yes\n" }) });
  expect(result.code).toBe(0);
  expect(result.out).toContain("OK data-dir"); expect(result.out).toContain("WARN hermes");
  await writeFile(f.path, "broken json");
  const invalid = await f.invoke(["doctor"]);
  expect(invalid.code).toBe(3); expect(invalid.out).toContain("FAIL config");
  expect((await f.invoke(["status"])).code).toBe(2);
});

test("pair refuses a public data directory without creating keys", async () => {
  const f = await setup(); await chmod(f.data, 0o755);
  expect((await f.invoke(["pair"])).code).toBe(1);
  expect(await readdir(f.data)).toEqual([]);
});

test("all core errors are sanitized and return operation code 1", async () => {
  const f = await setup();
  const fail = async (): Promise<never> => { throw new Error("hidden-core-secret"); };
  f.core.startConnector = fail; f.core.createBinding = fail; f.core.removeBinding = fail; f.core.readLog = fail;
  for (const args of [["serve"], ["bindings", "add", "work"], ["bindings", "remove", "b1"], ["logs"]]) {
    const result = await f.invoke(args); expect(result.code).toBe(1);
    expect(result.out + result.err).not.toContain("hidden-core-secret");
  }
});

test("doctor reports each live Hermes binding state", async () => {
  const f = await setup();
  f.core.startConnector = async () => ({ listenUrl: f.status.listenUrl, async stop() {}, status: () => ({ ...f.status,
    bindings: [true, false].map((connected, i) => ({ id: `b${i}`, profile: `p${i}`, hermesConnected: connected, lastSeenAt: null, queuedToApp: 0, queuedToHermes: 0, conversations: 0 })),
  }) });
  const abort = new AbortController(); let ready!: () => void;
  const started = new Promise<void>(resolve => { ready = resolve; });
  const serving = f.invoke(["serve"], { shutdown: abort.signal, stdout: () => ready() });
  await started;
  try {
    expect((await stat(join(f.data, "control.sock"))).mode & 0o777).toBe(0o600);
    const result = await f.invoke(["doctor"], { which: () => f.hermes, execute: async argv => ({ code: 0, stdout: argv[0] === f.hermes ? "Hermes 1.2.3" : "yes" }) });
    expect(result.code).toBe(3); expect(result.out).toContain("OK binding-1");
    expect(result.out).toContain("FAIL e2e: e2e_tls_required");
    expect(result.out).toContain("WARN binding-2"); expect(result.out).toContain("OK hermes: Version 1.2.3.");
    expect((await f.invoke(["serve"])).code).toBe(1);
  } finally { abort.abort(); await serving; }
});

test("unsafe addresses in config are refused for offline commands too", async () => {
  const f = await setup();
  for (const host of ["0.0.0.0", "::", "192.168.1.1", "127.999.0.1", "localhost.attacker.test"]) {
    await writeFile(f.path, JSON.stringify({ dataDir: f.data, listen: { host, port: 8787 } }));
    expect((await f.invoke(["bindings", "list"])).code).toBe(2);
  }
  for (const host of ["127.0.0.1", "127.1.2.3", "::1"]) {
    await writeFile(f.path, JSON.stringify({ dataDir: f.data, listen: { host, port: 8787 } }));
    expect((await f.invoke(["bindings", "list"])).code).toBe(0);
  }
});

test("custom install dry-run accepts a new config path and writes nothing", async () => {
  const f = await setup(); const out: string[] = [];
  const config = join(f.root, "custom/config.json");
  const result = await runCli(["install", "--dry-run", "--config", config], {
    home: f.root, stdout: s => out.push(s), stderr: () => {},
    execute: async () => { throw new Error("dry-run must not start processes"); },
  });
  expect(result).toBe(0); expect(out.join("\n")).toContain(config);
  expect((await readdir(f.root)).sort()).toEqual(["config.json", "data", "hermes"]);
});

test("user install enables lingering once when Linger=no", async () => {
  const f = await setup(), commands: string[][] = [];
  const result = await f.invoke(["install", "--user"], {
    home: f.root,
    execute: async argv => { commands.push([...argv]); return { code: 0, stdout: argv[0] === "loginctl" ? "Linger=no\n" : "" }; },
  });
  expect(result.code).toBe(0);
  expect(commands.filter(argv => argv[0] === "loginctl")).toEqual([
    ["loginctl", "show-user", userInfo().username, "-p", "Linger"],
    ["loginctl", "enable-linger", userInfo().username],
  ]);
  expect(result.out).toContain("Lingering enabled");
});

test("user install leaves Linger=yes unchanged", async () => {
  const f = await setup(), commands: string[][] = [];
  const result = await f.invoke(["install", "--user"], { home: f.root,
    execute: async argv => { commands.push([...argv]); return { code: 0, stdout: "Linger=yes\n" }; },
  });
  expect(result.code).toBe(0);
  expect(commands.filter(argv => argv[0] === "loginctl")).toEqual([["loginctl", "show-user", userInfo().username, "-p", "Linger"]]);
  expect(result.out).not.toContain("Lingering enabled");
});

test("system installs never call loginctl, including a failed account lookup", async () => {
  const f = await setup(), commands: string[][] = [];
  const deps = { home: f.root, execute: async (argv: readonly string[]) => {
    commands.push([...argv]); throw Error("fixture_account_lookup_refused");
  } };
  expect((await f.invoke(["install", "--system", "--dry-run"], deps)).code).toBe(0);
  expect((await f.invoke(["install", "--system"], deps)).code).toBe(1);
  expect(commands.every(argv => argv[0] === "id")).toBe(true);
});

for (const outcome of ["failed", "timed_out", "throws", "invalid"] as const) test(`unknown linger status (${outcome}) never enables it and logs recovery guidance`, async () => {
  const f = await setup(), commands: string[][] = [];
  const result = await f.invoke(["install", "--user"], { home: f.root,
    execute: async argv => {
      commands.push([...argv]);
      if (argv[0] !== "loginctl") return { code: 0, stdout: "" };
      if (outcome === "throws") throw Error("private-linger-query-error");
      return { code: outcome === "failed" ? 1 : 0, stdout: "private-linger-query-output", timedOut: outcome === "timed_out" };
    },
  });
  expect(result.code).toBe(0);
  expect(commands.filter(argv => argv[0] === "loginctl")).toEqual([["loginctl", "show-user", userInfo().username, "-p", "Linger"]]);
  expect(result.out).toContain(`"code":"connector_linger_probe_${outcome === "timed_out" ? "timed_out" : "failed"}"`);
  expect(result.out).toContain(`"errorRuntimeType":"${outcome === "timed_out" ? "TimeoutError" : "Error"}"`);
  expect(result.out).toContain(`sudo loginctl enable-linger ${userInfo().username}`);
  expect(result.out).not.toContain("private-linger-query");
});

test("doctor and status warn about Linger=no without enabling it or corrupting status JSON", async () => {
  const f = await setup();
  for (const command of ["doctor", "status"]) {
    const commands: string[][] = [];
    const result = await f.invoke([command], { home: f.root,
      execute: async argv => { commands.push([...argv]); return { code: 0, stdout: argv[0] === "loginctl" ? "Linger=no\n" : "yes" }; },
    });
    expect(result.code).toBe(0);
    expect(result.out).toContain(`WARN linger: Linger=no`);
    expect(result.out).toContain(`sudo loginctl enable-linger ${userInfo().username}`);
    expect(commands.filter(argv => argv[0] === "loginctl")).toEqual([["loginctl", "show-user", userInfo().username, "-p", "Linger"]]);
    expect(result.out).toContain('"code":"connector_linger_observed"');
  }
  const json = await f.invoke(["status", "--json"], { execute: async () => { throw Error("JSON must not probe linger"); } });
  expect(JSON.parse(json.out).code).toBe("connector_not_paired");
  const commands: string[][] = [], lines: string[] = [];
  await doctor(JSON.parse(await readFile(f.path, "utf8")), s => lines.push(s), () => null,
    async argv => { commands.push([...argv]); return { code: 0, stdout: "yes" }; }, f.path, f.root, true);
  expect(lines.join()).not.toContain("WARN linger");
  expect(commands.some(argv => argv[0] === "loginctl")).toBe(false);
});

test("doctor warns when a Hermes gateway is a plain process, but not a service", async () => {
  const f = await setup();
  for (const stdout of ["✓ Gateway is running (PID: 42)", "✓ User gateway service is running", "System gateway service is running", "Active: active (running)"]) {
    const result = await f.invoke(["doctor"], { home: f.root, which: () => f.hermes,
      execute: async argv => ({ code: 0, stdout: argv.includes("gateway") ? stdout : argv[0] === f.hermes ? "Hermes 0.22.2" : "Linger=yes" }),
    });
    expect(result.code).toBe(0);
    expect(result.out.includes("WARN hermes-service: Hermes is not installed as a service")).toBe(stdout.startsWith("✓ Gateway is running"));
  }
});

test("user install writes its unit without enabling an unpaired service and keeps existing config", async () => {
  const f = await setup(); const before = await readFile(f.path, "utf8");
  const commands: string[][] = [];
  const result = await f.invoke(["install", "--user"], {
    home: f.root, executable: "/usr/local/bin/unbound-connector",
    execute: async argv => { commands.push([...argv]); return { code: 0, stdout: argv[0] === "loginctl" ? "Linger=yes\n" : "" }; },
  });
  expect(result.code).toBe(0);
  expect(await readFile(f.path, "utf8")).toBe(before);
  const unit = await readFile(join(f.root, ".config/systemd/user/unbound-connector.service"), "utf8");
  expect(unit).toContain("NoNewPrivileges=true");
  expect(unit).toContain(`--config "${f.path}"`);
  expect(commands).toEqual([["loginctl", "show-user", userInfo().username, "-p", "Linger"], ["systemctl", "--user", "daemon-reload"], ["systemctl", "--user", "daemon-reload"], ["systemctl", "--user", "enable", "--now", "unbound-connector-update.timer"]]);
  expect(result.out).toContain("Installed. Now tap Pair this device in the app.");
});

for (const engine of ["hermes", "openclaw"] as const) test(`${engine}: an E2E-configured user install still starts normally`, async () => {
  const f = await setup();
  const config = JSON.parse(await readFile(f.path, "utf8"));
  await writeFile(f.path, JSON.stringify({ ...config,
    ...(engine === "openclaw" ? { engine: { kind: "openclaw", gatewayUrl: "ws://127.0.0.1:18789/" } } : {}),
    e2e: { port: 8788, tlsKey: "/key.pem", tlsCert: "/cert.pem" },
  }));
  const commands: string[][] = [];
  const result = await f.invoke(["install", "--user"], { home: f.root,
    execute: async argv => { commands.push([...argv]); return { code: 0, stdout: argv[0] === "loginctl" ? "Linger=yes\n" : "" }; },
  });
  expect(result.code).toBe(0);
  expect(commands).toEqual([
    ["loginctl", "show-user", userInfo().username, "-p", "Linger"],
    ["systemctl", "--user", "daemon-reload"],
    ["systemctl", "--user", "daemon-reload"],
    ["systemctl", "--user", "enable", "--now", "unbound-connector-update.timer"],
    ["systemctl", "--user", "enable", "--now", "unbound-connector.service"],
    ["systemctl", "--user", "is-active", "--quiet", "unbound-connector.service"],
    ["systemctl", "--user", "is-active", "--quiet", "unbound-connector.service"],
  ]);
  expect(result.out).toContain("Installed and started unbound-connector.service.");
  expect(result.out).not.toContain("connector_install_waiting_for_pairing");
});

test("enrollment timeouts are unknown and do not restart Hermes", async () => {
  const f = await setup(); let calls = 0;
  const result = await f.invoke(["bindings", "add", "work"], {
    which: () => f.hermes, confirm: async () => true,
    execute: async () => { calls++; return { code: 143, stdout: "", timedOut: true }; },
  });
  expect(result.code).toBe(1); expect(calls).toBe(1);
  expect(result.err).toContain("result is unknown");
  expect(result.err).toContain('"errorCode":"hermes_enrollment_timed_out"');
});

for (const outcome of ["failed", "timed_out"] as const) test(`confirmed detached restart reports ${outcome} without hiding its outcome`, async () => {
  const f = await setup(), records: string[] = [];
  const recovery = enrolledGateway();
  recovery.log = (code, fields) => records.push(JSON.stringify({ code, ...fields }));
  recovery.restartWaitMs = 10; recovery.pollMs = 1;
  recovery.restart = () => ({ exited: outcome === "failed" ? Promise.resolve(1) : new Promise(() => {}), stop: () => {} });
  const result = await f.invoke(["bindings", "add", "work"], {
    which: () => f.hermes, confirm: async () => true, gatewayRecovery: recovery,
    execute: async () => ({ code: 0, stdout: "private-enrollment-output" }),
  });
  expect(result.code).toBe(1);
  expect(records.join()).toContain(outcome === "failed" ? "hermes_gateway_restart_failed" : "hermes_gateway_recovery_timed_out");
  expect(records.join()).toContain("errorRuntimeType");
  expect(result.out + result.err + records.join()).not.toContain("private-enrollment-output");
});

test("enrollment prints its IdP env and passes it only to the confirmed enroll child", async () => {
  const f = await setup();
  const create = f.core.createBinding;
  const env = { GATEWAY_RELAY_IDP_TOKEN_URL: "http://127.0.0.1:8787/relay/idp/fixture", GATEWAY_RELAY_IDP_CLIENT_ID: "", GATEWAY_RELAY_IDP_CLIENT_SECRET: "" };
  f.core.createBinding = async (...args) => ({ ...await create(...args), hermesEnrollEnv: env });
  const commands: { argv: readonly string[]; env: unknown }[] = [];
  const result = await f.invoke(["bindings", "add", "work"], {
    which: () => f.hermes, confirm: async () => true,
    gatewayRecovery: enrolledGateway(),
    execute: async (argv, env) => { commands.push({ argv, env }); return { code: 0, stdout: "hidden" }; },
  });
  expect(result.code).toBe(0);
  expect(result.out).toContain(`GATEWAY_RELAY_IDP_TOKEN_URL=${env.GATEWAY_RELAY_IDP_TOKEN_URL}`);
  expect(result.out).toContain("GATEWAY_RELAY_IDP_CLIENT_ID=''");
  expect(commands[0]!.env).toEqual(env);
  expect(commands).toHaveLength(1);
  expect(result.out).toContain("expires in 10 minutes");
});


test("doctor reports the expected unpaired state without an E2E error", async () => {
  const f = await setup();
  const result = await f.invoke(["doctor"], { execute: async () => ({ code: 0, stdout: "yes" }) });
  expect(result.code).toBe(0);
  expect(result.out).toContain("WARN pairing: connector_not_paired: not paired yet.");
});

test("doctor explains hosted boot admission instead of promising console pairing", async () => {
  const f = await setup();
  await writeFile(f.path, JSON.stringify({ dataDir: f.data, listen: { host: "127.0.0.1", port: 8787 },
    e2e: { hosted: { url: "wss://mailbox.invalid/e2e/v1", binding: "gw-fixture", profile: "default" } } }));
  const result = await f.invoke(["doctor"], { execute: async () => ({ code: 0, stdout: "yes" }) });
  expect(result.code).toBe(3);
  expect(result.out).toContain("FAIL hosted-pairing");
  expect(result.out).toContain("boot");
});


test("doctor diagnoses unavailable local TLS material", async () => {
  const f = await setup();
  await writeFile(f.path, JSON.stringify({ dataDir: f.data, listen: { host: "127.0.0.1", port: 8787 },
    e2e: { port: 8788, tlsKey: join(f.root, "missing.key"), tlsCert: join(f.root, "missing.crt") } }));
  const result = await f.invoke(["doctor"], { execute: async () => ({ code: 0, stdout: "yes" }) });
  expect(result.code).toBe(3);
  expect(result.out).toContain("FAIL e2e-tls: e2e_tls_unavailable");
});


test("doctor does not mistake unreadable hosted admission for a ready connector", async () => {
  const f = await setup();
  await writeFile(join(f.data, "delivery.sqlite"), "private-corrupt-database");
  await writeFile(f.path, JSON.stringify({ dataDir: f.data, listen: { host: "127.0.0.1", port: 8787 },
    e2e: { hosted: { url: "wss://mailbox.invalid/e2e/v1", binding: "gw-fixture", profile: "default" } } }));
  const result = await f.invoke(["doctor"], { execute: async () => ({ code: 0, stdout: "yes" }) });
  expect(result.code).toBe(3);
  expect(result.out).toContain("FAIL hosted-pairing: boot_state_unavailable");
  expect(result.out + result.err).not.toContain("private-corrupt-database");
});

test("OpenClaw-only doctor reports auth and reachable Gateway without a Hermes warning", async () => {
  const f = await setup();
  const gateway = createServer(socket => socket.end());
  await new Promise<void>(resolve => gateway.listen(0, "127.0.0.1", resolve));
  try {
    const address = gateway.address(); if (!address || typeof address === "string") throw Error("missing_test_port");
    await writeFile(f.path, JSON.stringify({ dataDir: f.data, listen: { host: "127.0.0.1", port: 8787 }, engine: { kind: "openclaw", gatewayUrl: `ws://127.0.0.1:${address.port}/` } }));
    await writeFile(join(f.root, "openclaw.env"), 'UNBOUND_OPENCLAW_TOKEN="private-doctor-canary"\n', { mode: 0o600 });
    const result = await f.invoke(["doctor"], { execute: async () => ({ code: 0, stdout: "yes" }) });
    expect(result.out).not.toContain("WARN hermes");
    expect(result.out).toContain("Auth configured: yes");
    expect(result.out).toContain("Gateway TCP reachable");
    expect(result.out + result.err).not.toContain("private-doctor-canary");
  } finally { await new Promise<void>((resolve, reject) => gateway.close(error => error ? reject(error) : resolve())); }
});

test("OpenClaw live status and doctor retain pairing-pending guidance", async () => {
  const f = await setup();
  f.core.startConnector = async () => ({ listenUrl: f.status.listenUrl, async stop() {}, status: () => ({ ...f.status,
    bindings: [{ id: "gw-claw", profile: "openclaw", kind: "openclaw", openclawState: "pairing_pending", openclawApprovalRequestId: "exact-connector-request", openclawAuthConfigured: true, openclawReachability: "reachable", hermesConnected: false, lastSeenAt: null, queuedToApp: 0, queuedToHermes: 0, conversations: 0 }],
  }) });
  const abort = new AbortController(); let ready!: () => void;
  const started = new Promise<void>(resolve => { ready = resolve; });
  const serving = f.invoke(["serve"], { shutdown: abort.signal, stdout: () => ready() });
  await started;
  try {
    for (const command of ["status", "doctor"]) {
      const result = await f.invoke([command], { execute: async () => ({ code: 0, stdout: "yes" }) });
      expect(result.out).not.toContain("WARN hermes");
      expect(result.out.toLowerCase()).toContain("auth configured: yes");
      expect(result.out).toContain("openclaw devices approve exact-connector-request");
      expect(result.out).not.toContain("<requestId>");
    }
  } finally { abort.abort(); await serving; }
});


test("stopped manually-bound OpenClaw doctor diagnoses unreachable Gateway without Hermes", async () => {
  const f = await setup();
  const store = new DeliveryStore(f.data);
  try { store.createOpenClawBinding("openclaw", f.status.listenUrl.replace(/^http:/, "ws:")); }
  finally { store.close(); }
  const result = await f.invoke(["doctor"], { execute: async () => ({ code: 0, stdout: "yes" }) });
  expect(result.out).not.toContain("WARN hermes");
  expect(result.out).toContain("openclaw_gateway_unreachable");
  expect(result.out).toContain("Auth configured:");
});


test("install approval status selects only the configured hosted binding and validates IDs", async () => {
  const f = await setup();
  await writeFile(f.path, JSON.stringify({ dataDir: f.data, listen: { host: "127.0.0.1", port: 8787 }, engine: { kind: "openclaw", gatewayUrl: "ws://127.0.0.1:18789/" }, e2e: { hosted: { url: "wss://mailbox.invalid/e2e/v1", binding: "gw-owned", profile: "default" } } }));
  let requestId: unknown = "owned-request";
  f.core.startConnector = async () => ({ listenUrl: f.status.listenUrl, async stop() {}, status: () => ({ ...f.status,
    bindings: ["gw-other", "gw-owned"].map(id => ({ id, profile: "openclaw", kind: "openclaw" as const, openclawState: "pairing_pending" as const, openclawApprovalRequestId: id === "gw-owned" ? requestId : "other-request", hermesConnected: false, lastSeenAt: null, queuedToApp: 0, queuedToHermes: 0, conversations: 0 })),
  }) });
  const abort = new AbortController(); let ready!: () => void;
  const started = new Promise<void>(resolve => { ready = resolve; });
  const serving = f.invoke(["serve"], { shutdown: abort.signal, stdout: () => ready() });
  await started;
  try {
    const output = (await f.invoke(["status"])).out;
    expect(output.split("\n").filter(line => line.startsWith("OpenClaw install approval:"))).toEqual(["OpenClaw install approval: openclaw devices approve owned-request"]);
    for (requestId of [null, "", "PRIVATE\n", "bad;id", "x".repeat(129)]) {
      const result = await f.invoke(["status"]);
      expect(result.out).not.toContain("OpenClaw install approval:");
      expect(result.out).toContain("waiting for this connector");
      expect(result.out).not.toContain("PRIVATE");
    }
  } finally { abort.abort(); await serving; }
});

test("plain install after hosted pairing enters safe updater and preserves authority on preflight refusal", async () => {
  const f = await setup();
  const config = JSON.parse(await readFile(f.path, "utf8"));
  await writeFile(f.path, JSON.stringify({ ...config, e2e: { hosted: { url: "wss://mailbox.invalid/e2e/v1", binding: "gw-pending", profile: "default" } } }));
  const unit = join(f.root, ".config/systemd/user/unbound-connector.service");
  await mkdir(join(f.root, ".config/systemd/user"), { recursive: true });
  await writeFile(unit, "existing-unit");
  const before = await readFile(f.path, "utf8");
  const result = await f.invoke(["install", "--user"], { home: f.root, execute: async () => { throw Error("must_not_touch_service"); } });
  expect(result.code).toBe(1);
  expect(result.out).not.toContain("Stored config must match the requested settings.");
  expect(result.out).toContain("connector_update_preflight_failed");
  expect(result.out).not.toContain("install_hosted_pair_command_required");
  expect(await readFile(f.path, "utf8")).toBe(before);
  expect(await readFile(unit, "utf8")).toBe("existing-unit");
});

test("status and doctor show the service Hermes path and unknown enrollment recovery", async () => {
  const f = await setup(), abort = new AbortController(); let ready!: () => void;
  const started = new Promise<void>(resolve => { ready = resolve; });
  (f.status as any).hermesBinary = f.hermes;
  (f.status.bindings as import("../../src/core/api").BindingStatus[]).push({ id: "gw-unknown", profile: "work", kind: "hermes", hermesConnected: false, queuedToApp: 0, queuedToHermes: 0,
    lastSeenAt: null, conversations: 0, pairing: { state: "enrollment_unknown", devices: [], witness: "hosted" } });
  const serving = f.invoke(["serve"], { shutdown: abort.signal, stdout: () => ready() }); await started;
  try {
    for (const command of ["status", "doctor"]) {
      const result = await f.invoke([command], { execute: async () => ({ code: 0, stdout: "Hermes 0.22.2" }) });
      expect(result.out).toContain(f.hermes);
      expect(result.out).toContain("Hermes enrollment has an unknown result; re-run the pair command from the app.");
    }
    (f.status as any).hermesBinary = null;
    for (const command of ["status", "doctor"]) {
      const result = await f.invoke([command], { which: () => f.hermes, execute: async () => ({ code: 0, stdout: "yes" }) });
      expect(result.out).toContain("Hermes not found on the service PATH or in ~/.local/bin");
    }
  } finally { abort.abort(); await serving; }
});

test("unsafe Hermes diagnostics leave status JSON parseable", async () => {
  const f = await setup(); await chmod(f.hermes, 0o777);
  const result = await f.invoke(["status", "--json"], { which: () => f.hermes, home: f.root });
  expect(result.code).toBe(0);
  expect(JSON.parse(result.out).code).toBe("connector_not_paired");
  expect(result.err).toContain('"code":"hermes_binary_rejected_writable"');
});

test("status and doctor tell a paired disconnected Hermes owner to restart the running gateway", async () => {
  const f = await setup(), abort = new AbortController(); let ready!: () => void;
  const started = new Promise<void>(resolve => { ready = resolve; });
  (f.status as { hermesBinary?: string }).hermesBinary = f.hermes;
  const binding: import("../../src/core/api").BindingStatus = { id: "owned", kind: "hermes", profile: "default", hermesConnected: false,
    lastSeenAt: null, queuedToApp: 0, queuedToHermes: 0, conversations: 0, pairing: { state: "paired", devices: [], witness: "hosted" } };
  (f.status.bindings as import("../../src/core/api").BindingStatus[]).push(binding);
  const serving = f.invoke(["serve"], { shutdown: abort.signal, stdout: () => ready() }); await started;
  try {
    for (const command of ["status", "doctor"]) {
      const result = await f.invoke([command], { execute: async argv => ({ code: 0, stdout: argv.includes("status") ? "✓ Gateway is running (PID: 42)" : "yes" }) });
      expect(result.out).toContain("Restart Hermes so it loads the new connection: hermes gateway restart");
      const stopped = await f.invoke([command], { execute: async () => ({ code: 0, stdout: "Gateway is not running" }) });
      expect(stopped.out).not.toContain("Restart Hermes so it loads the new connection:");
    }
  } finally { abort.abort(); await serving; }
});
