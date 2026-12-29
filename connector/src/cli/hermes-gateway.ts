// SPDX-License-Identifier: MIT
import { spawn } from "node:child_process";
import { readFileSync } from "node:fs";
import type { BindingStatus, ConnectorStatus } from "../core/api";
import type { Execute } from "./install";
import { liveStatus } from "./control";

export const HERMES_RESTART_HINT = "Restart Hermes so it loads the new connection: hermes gateway restart";
export const HERMES_SERVICE_HINT = "Hermes is not installed as a service and will not start after a reboot. To fix: hermes gateway install";
export interface RestartProcess {
  exited: Promise<number | null>;
  stop(): void;
}
export interface GatewayLogFields {
  elapsedMs?: number;
  gatewayState?: "process" | "service" | "stopped";
  errorCode?: string;
  errorRuntimeType?: "Error" | "TimeoutError";
}
export type GatewayLog = (code: string, fields?: GatewayLogFields) => void;
export interface GatewayRecovery {
  status(): Promise<ConnectorStatus | null>;
  running(binary: string, profile: string): Promise<boolean>;
  restart(binary: string, profile: string): RestartProcess;
  log?: GatewayLog;
  enrollmentWaitMs?: number;
  restartWaitMs?: number;
  pollMs?: number;
}
const pause = (ms: number) => new Promise<void>(resolve => setTimeout(resolve, ms));
class GatewayWaitTimeout extends Error {}
async function before<T>(deadline: number, action: () => Promise<T>): Promise<T> {
  const remaining = deadline - performance.now();
  if (remaining <= 0) throw new GatewayWaitTimeout();
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    return await Promise.race([action(), new Promise<never>((_, reject) => {
      timer = setTimeout(() => reject(new GatewayWaitTimeout()), remaining);
    })]);
  } finally { clearTimeout(timer); }
}
export function needsHermesRestart(binding: BindingStatus): boolean {
  return binding.kind !== "openclaw" && binding.pairing?.state === "paired" && !binding.hermesConnected;
}

/** Ask stock Hermes to do its own profile-aware process/service detection. Do
 * not print its output: systemctl status can contain arbitrary gateway logs. */
async function gatewayState(binary: string, profile: string, run: Execute): Promise<"process" | "service" | "stopped"> {
  const result = await run([binary, "--profile", profile, "gateway", "status"]);
  if (result.timedOut) throw new GatewayWaitTimeout();
  if (result.code !== 0) throw Error("gateway_probe_failed");
  const plain = result.stdout.replace(/\x1b\[[0-9;]*m/g, "");
  if (/^\s*(?:(?:✓\s+)?(?:User|System) gateway service is running\b|Active:\s+active\s+\(running\))/m.test(plain)) return "service";
  return /^✓\s+Gateway is running\b/m.test(plain) ? "process" : "stopped";
}

export async function gatewayRunning(binary: string, profile: string, run: Execute): Promise<boolean> {
  return await gatewayState(binary, profile, run) !== "stopped";
}

export async function hermesServiceHint(profile: string, binary: string | null, run: Execute, log: GatewayLog): Promise<string | null> {
  if (!binary) return null;
  const started = performance.now();
  log("hermes_gateway_service_probe_started");
  try {
    const state = await gatewayState(binary, profile, run);
    log(state === "process" ? "hermes_gateway_service_unmanaged" : "hermes_gateway_service_observed", { gatewayState: state, elapsedMs: Math.round(performance.now() - started) });
    return state === "process" ? HERMES_SERVICE_HINT : null;
  } catch (error) {
    const timedOut = error instanceof GatewayWaitTimeout;
    const code = timedOut ? "hermes_gateway_service_probe_timed_out" : "hermes_gateway_service_probe_failed";
    log(code, { errorCode: code, errorRuntimeType: timedOut ? "TimeoutError" : "Error", elapsedMs: Math.round(performance.now() - started) });
    return null;
  }
}

export async function hermesRestartHint(binding: BindingStatus, binary: string | null, run: Execute,
  log: GatewayLog): Promise<string | null> {
  if (!needsHermesRestart(binding) || !binary) return null;
  try { return await gatewayRunning(binary, binding.profile, run) ? HERMES_RESTART_HINT : null; }
  catch (error) {
    const code = error instanceof GatewayWaitTimeout ? "hermes_gateway_probe_timed_out" : "hermes_gateway_probe_failed";
    log(code, { errorCode: code, errorRuntimeType: error instanceof GatewayWaitTimeout ? "TimeoutError" : "Error" });
    return null;
  }
}

/** Only called by install/pair in the owner's shell, never by serve. setsid
 * detaches the unmanaged foreground fallback; it does NOT escape a cgroup. */
export function assertOutsideConnectorUnit(cgroup: string): void {
  if (/(?:^|\/)unbound-connector(?:@[^/]+)?\.service(?:\/|$)/m.test(cgroup)) throw Error("connector_cgroup");
}
export function launchGatewayRestart(binary: string, profile: string): RestartProcess {
  // setsid alone is not a sandbox escape. Check at the actual spawn boundary.
  assertOutsideConnectorUnit(readFileSync("/proc/self/cgroup", "utf8"));
  const child = spawn(binary, ["--profile", profile, "gateway", "restart"], {
    detached: true, stdio: "ignore", env: process.env,
  });
  const exited = new Promise<number | null>((resolve, reject) => {
    child.once("error", reject); child.once("exit", code => resolve(code));
  });
  child.unref();
  return { exited, stop: () => { child.kill("SIGTERM"); } };
}

export function installerGatewayRecovery(dataDir: string, run: Execute,
  log: GatewayLog): GatewayRecovery {
  return {
    status: () => liveStatus(dataDir), log,
    running: (binary, profile) => gatewayRunning(binary, profile, run),
    restart: launchGatewayRestart,
  };
}

export async function recoverHermesGateway(binding: string, profile: string, binary: string | null,
  out: (line: string) => void, deps: GatewayRecovery, enrolled = false): Promise<boolean> {
  const log = deps.log ?? (() => {});
  const started = performance.now();
  const finish = (code: string, line: string) => {
    const problem = /(?:failed|timed_out|unavailable|unknown)$/.test(code);
    log(code, { elapsedMs: Math.round(performance.now() - started), ...(problem ? {
      errorCode: code, errorRuntimeType: code.endsWith("timed_out") ? "TimeoutError" as const : "Error" as const,
    } : {}) });
    out(line);
    return !problem;
  };
  log("hermes_gateway_recovery_started");
  if (!binary) { return finish("hermes_gateway_restart_unavailable", `Hermes could not be found. ${HERMES_RESTART_HINT}`); }
  const enrollmentDeadline = performance.now() + Math.min(60000, deps.enrollmentWaitMs ?? 60000);
  const pollMs = Math.max(1, deps.pollMs ?? 1000);
  let command: RestartProcess | undefined;
  try {
    const initial = (await before(enrollmentDeadline, deps.status))?.bindings.find(b => b.id === binding && b.kind !== "openclaw");
    if (initial?.hermesConnected) { return finish("hermes_gateway_already_connected", "Hermes is already connected; no restart needed."); }
    // Probe next: with no gateway running there is nothing to restart, and a
    // gateway started later loads the enrolled relay config at its own start.
    // Never block the installer on enrollment for a gateway that is not there.
    if (!enrolled && !await before(enrollmentDeadline, () => deps.running(binary, profile))) {
      return finish("hermes_gateway_not_running", "Hermes gateway is not running; no restart attempted.");
    }
    for (;;) {
      const status = await before(enrollmentDeadline, deps.status);
      const current = status?.bindings.find(b => b.id === binding && b.kind !== "openclaw");
      if (current?.hermesConnected) { return finish("hermes_gateway_already_connected", "Hermes is already connected; no restart needed."); }
      if (current?.pairing?.state === "removed" || current?.pairing?.state === "enrollment_unknown") {
        return finish("hermes_gateway_enrollment_unknown", `Hermes enrollment is unknown; re-run the pair command from the app. ${HERMES_RESTART_HINT}`);
      }
      // Enrollment completes before the phone commits pairing. Do not make a
      // gateway restart depend on the phone finishing that separate exchange.
      if (current && (enrolled || current.pairing?.enrollment === "ok")) break;
      await before(enrollmentDeadline, () => pause(pollMs));
    }
    // A previously configured transport can reconnect while enrollment runs.
    const latest = await before(enrollmentDeadline, deps.status);
    const current = latest?.bindings.find(b => b.id === binding && b.kind !== "openclaw");
    if (!current || !enrolled && current.pairing?.enrollment !== "ok" || current.pairing?.state === "removed" || current.pairing?.state === "enrollment_unknown") throw Error("enrollment_changed");
    if (current.hermesConnected) { return finish("hermes_gateway_already_connected", "Hermes is already connected; no restart needed."); }
    const deadline = performance.now() + Math.min(30000, deps.restartWaitMs ?? 30000);
    command = deps.restart(binary, profile);
    // On Linux without an installed unit the official restart BECOMES the
    // gateway. A live connection is success even though that process never exits.
    let exit: number | null | undefined, spawnFailed = false;
    void command.exited.then(code => { exit = code; }, () => { spawnFailed = true; });
    for (;;) {
      if (spawnFailed || exit === null) throw Error("restart_failed");
      // Without a terminal Hermes refuses to interrupt live work with the same
      // exit code as other failures, so the line must be true for both.
      if (exit !== undefined && exit !== 0) {
        return finish("hermes_gateway_restart_failed", "Hermes did not restart. It may be busy with a task. When the task is finished, run: hermes gateway restart");
      }
      const status = await before(deadline, deps.status);
      if (status?.bindings.some(b => b.id === binding && b.kind !== "openclaw" && b.hermesConnected)) {
        return finish("hermes_gateway_restart_ok", "Hermes restarted and connected.");
      }
      await before(deadline, () => pause(pollMs));
    }
  } catch (error) {
    if (command) command.stop();
    const timedOut = error instanceof GatewayWaitTimeout;
    return finish(timedOut ? "hermes_gateway_recovery_timed_out" : "hermes_gateway_restart_failed",
      `${timedOut ? "Hermes connection timed out; the result is unknown." : "Hermes restart failed."} ${HERMES_RESTART_HINT}`);
  }
}
