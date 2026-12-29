// SPDX-License-Identifier: MIT
import { lstat, readFile, mkdir, open, rename, unlink } from "node:fs/promises";
import { randomUUID } from "node:crypto";
import { dirname, join } from "node:path";
import { homedir } from "node:os";
import type { ConnectorConfig } from "../core/api";
import { CliError } from "./args";
import { quote, unitPath, unprivilegedUnit, renderUnit, hermesWritePaths, InstallActionError, type Execute } from "./install";
import { defaultPaths } from "./config";

export const AUTO_SERVICE = "unbound-connector-update.service";
export const AUTO_TIMER = "unbound-connector-update.timer";
export const cloudConfig = "/home/unbound/.config/unbound-connector/config.json";
export const SYSTEM_AUTO_UPDATE_ADVICE = "Automatic updates are not enabled yet. Run once: sudo unbound-connector update";

export function autoUpdateAdvice(status: { enabled: boolean; installed: boolean }, system: boolean): string | undefined {
  return system && status.enabled && !status.installed ? SYSTEM_AUTO_UPDATE_ADVICE : undefined;
}

/** Only migrate a user unit that actually serves this config and binary. */
export async function userAutoUpdateInstallation(config: ConnectorConfig, path: string, home = homedir()) {
  if (process.platform !== "linux" || path === cloudConfig || path === defaultPaths(true).config) return;
  const unit = defaultPaths(false, home).unit, target = join(home, ".local/bin/unbound-connector");
  let text: string;
  try {
    const info = await lstat(unit);
    if (!info.isFile() || info.isSymbolicLink() || info.uid !== process.getuid?.() || info.mode & 0o022) throw new CliError("Unsafe user service file.", 1, "auto_update_unsafe_file");
    text = await readFile(unit, "utf8");
  } catch (error) { if ((error as NodeJS.ErrnoException).code === "ENOENT") return; throw error; }
  const { bootPairFile, ...stored } = config;
  const command = renderUnit(stored, path, target, false, false).split("\n").find(line => line.startsWith("ExecStart="))!;
  if (!text.split("\n").some(line => line === command || line.startsWith(command + " "))) return;
  return { unit, target };
}

/** The user manager writes outside the running service's read-only home. */
export async function migrateUserAutoUpdate(config: ConnectorConfig, path: string, home: string | undefined, run: Execute, out: (line: string) => void): Promise<void> {
  const started = performance.now(), enabled = config.autoUpdate !== false;
  const event = (outcome: string, errorCode?: string) => out(JSON.stringify({ code: `connector_auto_update_migration_${outcome}`, enabled, elapsedMs: Math.round(performance.now() - started), ...(errorCode ? { errorCode, errorRuntimeType: outcome === "timed_out" ? "TimeoutError" : "Error" } : {}) }));
  try {
    const installation = await userAutoUpdateInstallation(config, path, home);
    if (!installation) return;
    event("started");
    if (enabled) {
      let complete = true;
      for (const name of [AUTO_SERVICE, AUTO_TIMER]) {
        try { const info = await lstat(join(dirname(installation.unit), name)); complete &&= info.isFile() && !info.isSymbolicLink(); }
        catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; complete = false; }
      }
      if (complete) {
        const state = await run(["systemctl", "--user", "is-enabled", "--quiet", AUTO_TIMER]);
        if (state.timedOut) throw new InstallActionError(true);
        if (state.code === 0) { event("ok"); return; }
      }
      // A fixed name coalesces simultaneous starts; runtime is bounded even if
      // the waiting client times out. This helper never restarts serve.
      const result = await run(["systemd-run", "--user", "--wait", "--collect", "--quiet", "--unit=unbound-connector-update-migration", "--property=RuntimeMaxSec=30s", "--", installation.target, "install", "--user", "--auto-update-only", "--config", path, "--allow-remote"]);
      if (result.timedOut || result.code !== 0) throw new InstallActionError(!!result.timedOut);
    }
    event("ok");
  } catch (error) {
    const timedOut = error instanceof InstallActionError && error.timedOut;
    event(timedOut ? "timed_out" : "degraded", error instanceof CliError && error.errorCode || `auto_update_migration_${timedOut ? "timed_out" : "failed"}`);
    // Timer setup is best-effort at startup: preserve the running connector.
  }
}

export function renderAutoUpdateTimer(): string {
  return `[Unit]
Description=Keep Unbound Connector on the latest signed release

[Timer]
OnCalendar=daily
OnBootSec=10min
RandomizedDelaySec=5min
Persistent=true
Unit=${AUTO_SERVICE}

[Install]
WantedBy=timers.target
`;
}

export function renderAutoUpdateService(config: ConnectorConfig, path: string, executable: string, system: boolean, unit: string): string {
  const q = (value: string) => quote(value, true);
  const command = /[$'"\\]/.test(executable) ? `/usr/bin/env ${q(executable)}` : q(executable);
  // System updates run as root to replace the root-owned binary and units.
  // The updater runs all runtime/config probes as the main service's user.
  const text = `[Unit]
Description=Update Unbound Connector from signed releases
After=network-online.target
Wants=network-online.target
ConditionPathExists=${unitPath(path)}

[Service]
Type=oneshot
ExecStart=${command} update --automatic${system ? " --system" : ""} --config ${q(path)} --allow-remote
${config.releaseBaseUrl ? `Environment=${quote(`CONNECTOR_RELEASE_BASE_URL=${config.releaseBaseUrl}`)}\n` : ""}UMask=0077
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=read-only
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
ReadWritePaths=${quote(dirname(executable))} ${quote(dirname(unit))} ${quote(config.dataDir)}
${hermesWritePaths(config, system)}TimeoutStartSec=15min
StandardOutput=journal
StandardError=journal
`;
  return system ? text : unprivilegedUnit(text);
}

/** Refuse links/unrelated files; publish complete files before daemon-reload. */
export async function atomicOwnedFile(path: string, text: string): Promise<void> {
  try {
    const info = await lstat(path);
    if (!info.isFile() || info.isSymbolicLink() || info.uid !== process.getuid?.() || info.mode & 0o022)
      throw new CliError("Unsafe automatic update file.", 1, "auto_update_unsafe_file");
  } catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
  const staging = `${path}.${randomUUID()}`;
  const file = await open(staging, "wx", 0o644);
  try {
    await file.writeFile(text); await file.chmod(0o644); await file.sync();
    await rename(staging, path);
  } finally {
    await file.close();
    try { await unlink(staging); }
    catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
  }
}

export async function ensureAutoUpdate(config: ConnectorConfig, path: string, executable: string, system: boolean, unit: string, run: Execute, out: (line: string) => void): Promise<void> {
  const started = performance.now(), enabled = config.autoUpdate !== false;
  const ctl = system ? ["systemctl"] : ["systemctl", "--user"];
  const event = (outcome: string, errorCode?: string, timedOut = false) => out(JSON.stringify({ code: `connector_auto_update_${outcome}`, enabled, elapsedMs: Math.round(performance.now() - started), ...(errorCode ? { errorCode, errorRuntimeType: timedOut ? "TimeoutError" : "Error" } : {}) }));
  const checked = async (args: string[]) => {
    const result = await run(args);
    if (result.timedOut || result.code !== 0) throw new InstallActionError(!!result.timedOut);
  };
  event("started");
  try {
    if (!enabled) {
      // Do not stop the oneshot: this may be that very process.
      try { await lstat(join(dirname(unit), AUTO_TIMER)); }
      catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; event("ok"); return; }
      await checked([...ctl, "disable", "--now", AUTO_TIMER]);
    } else {
      await mkdir(dirname(unit), { recursive: true, mode: system ? 0o755 : 0o700 });
      const files: [string, string][] = [[AUTO_SERVICE, renderAutoUpdateService(config, path, executable, system, unit)], [AUTO_TIMER, renderAutoUpdateTimer()]];
      let changed = false;
      for (const [name, text] of files) {
        const file = join(dirname(unit), name);
        let previous: string | undefined;
        try {
          const info = await lstat(file);
          if (!info.isFile() || info.isSymbolicLink() || info.uid !== process.getuid?.() || info.mode & 0o022)
            throw new CliError("Unsafe automatic update file.", 1, "auto_update_unsafe_file");
          previous = await readFile(file, "utf8");
        }
        catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
        if (previous === text) continue;
        await atomicOwnedFile(file, text); changed = true;
      }
      if (changed) await checked([...ctl, "daemon-reload"]);
      await checked([...ctl, "enable", "--now", AUTO_TIMER]);
    }
    event("ok");
  } catch (error) {
    const timedOut = error instanceof InstallActionError && error.timedOut;
    const code = error instanceof CliError && error.errorCode || `auto_update_${timedOut ? "timed_out" : "failed"}`;
    event(timedOut ? "timed_out" : "failed", code, timedOut);
    throw new CliError("Automatic update setup could not be confirmed. Check the systemd journal.", 1, code);
  }
}

export interface UpdateResult {
  outcome: "started" | "ok" | "already_current" | "failed" | "timed_out" | "deferred" | "disabled";
  at: string;
  elapsedMs: number;
  errorCode?: string;
  rollback?: "ok" | "failed" | "timed_out";
  version?: string;
}

export async function autoUpdateStatus(config: ConnectorConfig, target: string, unit: string, probe?: { run: Execute; system: boolean }) {
  let installed = false, lastResult: UpdateResult | null = null;
  try { installed = (await lstat(join(dirname(unit), AUTO_TIMER))).isFile(); }
  catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw new CliError("Cannot inspect automatic update timer.", 1, "auto_update_status_failed"); }
  try {
    const value = JSON.parse(await readFile(target + ".update-result.json", "utf8"));
    // Results are content-free; reject edited/unrecognized fields before display.
    if (!value || !["started", "ok", "already_current", "failed", "timed_out", "deferred", "disabled"].includes(value.outcome) ||
        typeof value.at !== "string" || !/^\d{4}-\d\d-\d\dT[0-9:.]+Z$/.test(value.at) ||
        typeof value.elapsedMs !== "number" || !Number.isFinite(value.elapsedMs) || value.elapsedMs < 0 ||
        value.errorCode !== undefined && (typeof value.errorCode !== "string" || !/^[a-z][a-z0-9_]{0,63}$/.test(value.errorCode)) ||
        value.version !== undefined && (typeof value.version !== "string" || !/^\d+\.\d+\.\d+$/.test(value.version)) ||
        value.rollback !== undefined && !["ok", "failed", "timed_out"].includes(value.rollback) ||
        Object.keys(value).some(key => !["outcome", "at", "elapsedMs", "errorCode", "rollback", "version"].includes(key))) throw Error("invalid_result");
    lastResult = value;
  } catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw new CliError("Cannot inspect automatic update result.", 1, "auto_update_status_failed"); }
  let active: boolean | null | undefined, probeTimedOut = false;
  if (probe && installed && config.autoUpdate !== false) {
    const ctl = probe.system ? ["systemctl"] : ["systemctl", "--user"];
    try {
      const result = await probe.run([...ctl, "is-active", "--quiet", AUTO_TIMER]);
      probeTimedOut = !!result.timedOut;
      active = result.timedOut || ![0, 3].includes(result.code) ? null : result.code === 0;
    } catch (error) { throw new CliError("Cannot inspect automatic update timer state.", 1, "auto_update_status_failed"); }
  }
  return { enabled: config.autoUpdate !== false, installed, lastResult, ...(active === undefined ? {} : { active }), ...(probeTimedOut ? { probeTimedOut } : {}) };
}
