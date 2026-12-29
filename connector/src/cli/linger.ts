// SPDX-License-Identifier: MIT
import { userInfo } from "node:os";
import type { Execute } from "./install";

export async function inspectUserLinger(run: Execute, out: (line: string) => void): Promise<{ user: string; state: "yes" | "no" | "unknown" }> {
  const user = userInfo().username;
  const started = performance.now();
  out(JSON.stringify({ code: "connector_linger_probe_started" }));
  try {
    const result = await run(["loginctl", "show-user", user, "-p", "Linger"]);
    if (result.timedOut || result.code !== 0) {
      const code = result.timedOut ? "connector_linger_probe_timed_out" : "connector_linger_probe_failed";
      out(JSON.stringify({ code, errorCode: code, errorRuntimeType: result.timedOut ? "TimeoutError" : "Error", elapsedMs: Math.round(performance.now() - started) }));
      return { user, state: "unknown" };
    }
    const state = /^Linger=(yes|no)$/.exec(result.stdout.trim())?.[1];
    if (state === "yes" || state === "no") {
      out(JSON.stringify({ code: "connector_linger_observed", enabled: state === "yes", elapsedMs: Math.round(performance.now() - started) }));
      return { user, state };
    }
    out(JSON.stringify({ code: "connector_linger_probe_failed", errorCode: "linger_status_invalid", errorRuntimeType: "Error", elapsedMs: Math.round(performance.now() - started) }));
  } catch (error) {
    out(JSON.stringify({ code: "connector_linger_probe_failed", errorCode: "linger_status_unavailable", errorRuntimeType: "Error", elapsedMs: Math.round(performance.now() - started) }));
  }
  return { user, state: "unknown" };
}

export function lingerAdvice(user: string): string {
  const quoted = /^[a-zA-Z0-9_.-]+$/.test(user) ? user : `'${user.replaceAll("'", "'\\''")}'`;
  return `sudo loginctl enable-linger ${quoted}`;
}

export async function warnUserLinger(run: Execute, out: (line: string) => void): Promise<void> {
  const { user, state } = await inspectUserLinger(run, out);
  if (state !== "yes") out(`WARN linger: Linger=${state}; the user service may stop after logout and not start after reboot. To fix: ${lingerAdvice(user)}`);
}
