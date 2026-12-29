// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import type { BindingStatus, ConnectorStatus } from "../../src/core/api";
import { HERMES_RESTART_HINT, HERMES_SERVICE_HINT, assertOutsideConnectorUnit, gatewayRunning, hermesRestartHint, hermesServiceHint, recoverHermesGateway, type GatewayRecovery, type GatewayLogFields } from "../../src/cli/hermes-gateway";

function fixture(options: { running?: boolean; connected?: boolean; enrollment?: string; exit?: number; hang?: boolean } = {}) {
  const binding = { id: "owned", kind: "hermes" as "hermes" | "openclaw", profile: "default", hermesConnected: options.connected ?? false,
    lastSeenAt: null, queuedToApp: 0, queuedToHermes: 0, conversations: 0,
    pairing: { state: "paired", enrollment: options.enrollment ?? "ok", devices: [], witness: "hosted" } } satisfies BindingStatus;
  const status: ConnectorStatus = { version: "test", uptimeMs: 1, listenUrl: "http://127.0.0.1", storage: { path: "private", bytes: 0 }, bindings: [binding] };
  const lines: string[] = [], events: string[] = [], commands: string[][] = [];
  const records: { code: string; fields?: GatewayLogFields }[] = [];
  let probes = 0, stops = 0, reads = 0;
  const deps: GatewayRecovery = {
    status: async () => { reads++; return status; },
    running: async () => { probes++; return options.running ?? true; },
    restart: (binary, profile) => {
      commands.push([binary, "--profile", profile, "gateway", "restart"]);
      if (!options.hang && options.exit === undefined) binding.hermesConnected = true;
      return { exited: options.hang ? new Promise(() => {}) : Promise.resolve(options.exit ?? 0), stop: () => { stops++; } };
    },
    log: (code, fields) => { events.push(code); records.push({ code, ...fields ? { fields } : {} }); },
    enrollmentWaitMs: 40, restartWaitMs: 40, pollMs: 1,
  };
  return { binding, status, lines, events, records, commands, deps, probes: () => probes, stops: () => stops, reads: () => reads,
    run: (binary: string | null = "/safe/hermes") => recoverHermesGateway("owned", "default", binary, s => lines.push(s), deps) };
}

test("no running gateway does not start one", async () => {
  const f = fixture({ running: false }); await f.run();
  expect(f.commands).toHaveLength(0); expect(f.lines).toHaveLength(1); expect(f.lines[0]).toContain("not running");
});
test("already connected does not restart", async () => {
  const f = fixture({ connected: true }); await f.run();
  expect(f.commands).toHaveLength(0); expect(f.probes()).toBe(0); expect(f.lines).toHaveLength(1);
});
test("waits for enrollment, then restarts a disconnected running gateway exactly once", async () => {
  const f = fixture({ enrollment: "started" });
  const status = f.deps.status;
  f.deps.status = async () => { const s = await status(); if (f.reads() >= 3) f.binding.pairing.enrollment = "ok"; return s; };
  await f.run();
  expect(f.reads()).toBeGreaterThanOrEqual(3);
  expect(f.commands).toEqual([["/safe/hermes", "--profile", "default", "gateway", "restart"]]);
  expect(f.binding.hermesConnected).toBe(true); expect(f.lines).toHaveLength(1); expect(f.lines[0]).toContain("connected");
});
test("restart failure gives exactly one sanitized guidance line", async () => {
  const f = fixture({ exit: 1 }); await f.run();
  expect(f.events).toContain("hermes_gateway_restart_failed");
  expect(f.records.at(-1)?.fields).toMatchObject({ errorCode: "hermes_gateway_restart_failed", errorRuntimeType: "Error" });
  expect(f.commands).toHaveLength(1);
  expect(f.lines).toEqual(["Hermes did not restart. It may be busy with a task. When the task is finished, run: hermes gateway restart"]);
});
test("a start error, a killed restart and a failed status check still say the restart failed", async () => {
  for (const mode of ["start", "killed", "status"]) {
    const f = fixture();
    if (mode === "status") f.deps.status = async () => { throw Error("private-canary"); };
    else f.deps.restart = () => ({ exited: mode === "start" ? Promise.reject(Error("private-canary")) : Promise.resolve(null), stop: () => {} });
    expect(await f.run()).toBe(false);
    expect(f.records.at(-1)).toMatchObject({ code: "hermes_gateway_restart_failed", fields: { errorCode: "hermes_gateway_restart_failed" } });
    expect(f.lines).toEqual([`Hermes restart failed. ${HERMES_RESTART_HINT}`]);
  }
});
test("enrollment wait is bounded and never restarts on an unknown result", async () => {
  const f = fixture({ enrollment: "started" }); f.deps.status = () => new Promise(() => {});
  const start = performance.now(); await f.run();
  expect(performance.now() - start).toBeLessThan(500);
  expect(f.events).toContain("hermes_gateway_recovery_timed_out");
  expect(f.records.at(-1)?.fields).toMatchObject({ errorCode: "hermes_gateway_recovery_timed_out", errorRuntimeType: "TimeoutError" });
  expect(f.commands).toHaveLength(0); expect(f.lines).toHaveLength(1); expect(f.lines[0]).toContain("unknown"); expect(f.lines[0]).toContain(HERMES_RESTART_HINT);
});
test("restart timeout stops only the attempted command and reports unknown", async () => {
  const f = fixture({ hang: true }); const start = performance.now(); await f.run();
  expect(performance.now() - start).toBeLessThan(500);
  expect(f.events).toContain("hermes_gateway_recovery_timed_out");
  expect(f.commands).toHaveLength(1); expect(f.stops()).toBe(1); expect(f.lines).toHaveLength(1); expect(f.lines[0]).toContain("unknown"); expect(f.lines[0]).toContain(HERMES_RESTART_HINT);
});
test("missing binary, failed process probe and spawn errors give guidance without leaking details", async () => {
  for (const mode of ["binary", "probe", "spawn"]) {
    const f = fixture();
    if (mode === "probe") f.deps.running = async () => { throw Error("private-canary"); };
    if (mode === "spawn") f.deps.restart = () => { throw Error("private-canary"); };
    await f.run(mode === "binary" ? null : "/safe/hermes");
    expect(f.events).toContain(mode === "binary" ? "hermes_gateway_restart_unavailable" : "hermes_gateway_restart_failed");
    expect(f.lines).toHaveLength(1); expect(f.lines[0]).toContain(HERMES_RESTART_HINT); expect(f.lines.join()).not.toContain("private-canary");
  }
});
test("unrelated and OpenClaw bindings never trigger a Hermes restart", async () => {
  for (const kind of ["unrelated", "openclaw"]) {
    const f = fixture();
    if (kind === "unrelated") f.binding.id = "other";
    else f.binding.kind = "openclaw";
    // One cheap read-only status probe may run; a restart never does.
    await f.run(); expect(f.commands).toHaveLength(0); expect(f.probes()).toBeLessThanOrEqual(1);
  }
});

test("no running gateway returns at once without waiting for enrollment", async () => {
  const f = fixture({ enrollment: "started" });
  f.deps.running = async () => false;
  const started = performance.now(); await f.run();
  expect(performance.now() - started).toBeLessThan(1000);
  expect(f.events).toContain("hermes_gateway_not_running"); expect(f.commands).toHaveLength(0);
});
test("a connection established during the process probe avoids a disruptive restart", async () => {
  const f = fixture();
  f.deps.running = async () => { f.binding.hermesConnected = true; return true; };
  await f.run(); expect(f.commands).toHaveLength(0); expect(f.lines).toHaveLength(1);
});
test("unmanaged foreground restart is left alive when connected", async () => {
  const f = fixture();
  f.deps.restart = () => { f.commands.push(["restart"]); f.binding.hermesConnected = true;
    return { exited: new Promise(() => {}), stop: () => { throw Error("must_keep_gateway_alive"); } }; };
  await f.run(); expect(f.commands).toHaveLength(1); expect(f.events).toContain("hermes_gateway_restart_ok");
});
test("exit zero alone is not evidence that the gateway connected", async () => {
  const f = fixture({ exit: 0 }); await f.run();
  expect(f.commands).toHaveLength(1); expect(f.events).toContain("hermes_gateway_recovery_timed_out");
});
test("stock manual and systemd gateway probes are recognized without forwarding output", async () => {
  for (const stdout of ["✓ Gateway is running (PID: 42)", "✓ User gateway service is running", "✓ System gateway service is running", "Active: active (running)"]) {
    expect(await gatewayRunning("/hermes", "default", async argv => {
      expect(argv).toEqual(["/hermes", "--profile", "default", "gateway", "status"]); return { code: 0, stdout };
    })).toBe(true);
  }
  for (const stdout of ["Gateway is not running", "Oct 28 host hermes[123]: Gateway is running (PID: 123)", "Oct 28 host hermes[123]: ✓ Gateway is running (PID: 123)"]) {
    expect(await gatewayRunning("/hermes", "default", async () => ({ code: 0, stdout }))).toBe(false);
  }
});
test("failed and timed out hint probes log distinct fixed codes", async () => {
  const f = fixture(), logs: string[] = [];
  for (const timedOut of [false, true]) {
    expect(await hermesRestartHint(f.binding, "/hermes", async () => ({ code: 1, stdout: "private-canary", timedOut }), code => logs.push(code))).toBeNull();
  }
  expect(logs).toEqual(["hermes_gateway_probe_failed", "hermes_gateway_probe_timed_out"]);
});

test("service hint distinguishes stock process output from services and journal excerpts", async () => {
  for (const [stdout, unmanaged] of [
    ["\x1b[32m✓ Gateway is running (PID: 42)\x1b[0m", true],
    ["✓ User gateway service is running\nOct 28 host hermes[123]: ✓ Gateway is running", false],
    ["✓ Gateway is running\n  Active: active (running)", false],
    ["Oct 28 host hermes[123]: ✓ Gateway is running (PID: 42)", false],
    ["Gateway is not running", false],
  ] as const) {
    const records: { code: string; fields?: GatewayLogFields }[] = [];
    const hint = await hermesServiceHint("work", "/hermes", async argv => {
      expect(argv).toEqual(["/hermes", "--profile", "work", "gateway", "status"]);
      return { code: 0, stdout };
    }, (code, fields) => records.push({ code, ...fields ? { fields } : {} }));
    expect(hint).toBe(unmanaged ? HERMES_SERVICE_HINT : null);
    expect(records[0]?.code).toBe("hermes_gateway_service_probe_started");
    if (unmanaged) expect(records.at(-1)).toMatchObject({ code: "hermes_gateway_service_unmanaged", fields: { gatewayState: "process" } });
    expect(records.at(-1)?.fields?.elapsedMs).toBeGreaterThanOrEqual(0);
  }
});

test("failed, thrown and timed out service probes log safe distinct outcomes without a service claim", async () => {
  for (const outcome of ["failed", "throws", "timed_out"]) {
    const records: { code: string; fields?: GatewayLogFields }[] = [];
    expect(await hermesServiceHint("default", "/hermes", async () => {
      if (outcome === "throws") throw Error("private-service-error");
      return { code: 1, stdout: "private-service-output", timedOut: outcome === "timed_out" };
    }, (code, fields) => records.push({ code, ...fields ? { fields } : {} }))).toBeNull();
    const code = outcome === "timed_out" ? "hermes_gateway_service_probe_timed_out" : "hermes_gateway_service_probe_failed";
    expect(records.at(-1)).toMatchObject({ code, fields: { errorCode: code, errorRuntimeType: outcome === "timed_out" ? "TimeoutError" : "Error" } });
    expect(records.at(-1)?.fields?.elapsedMs).toBeGreaterThanOrEqual(0);
    expect(JSON.stringify(records)).not.toContain("private-service");
  }
});
test("restart refuses the connector service cgroup, including delegated subgroups", () => {
  for (const cgroup of ["0::/system.slice/unbound-connector.service\n", "0::/user.slice/user@0.service/app.slice/unbound-connector.service/workers\n", "1:name=systemd:/unbound-connector@owner.service\n"]) {
    expect(() => assertOutsideConnectorUnit(cgroup)).toThrow("connector_cgroup");
  }
  expect(() => assertOutsideConnectorUnit("0::/user.slice/session-123.scope\n")).not.toThrow();
});
