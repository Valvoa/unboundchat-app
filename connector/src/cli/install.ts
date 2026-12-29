// SPDX-License-Identifier: MIT
import { mkdir, open, lstat, rename, unlink, readFile, chown, link } from "node:fs/promises";
import { randomUUID } from "node:crypto";
import { constants, existsSync } from "node:fs";
import { spawn } from "node:child_process";
import { ensureAutoUpdate, renderAutoUpdateService, renderAutoUpdateTimer } from "./auto-update";
import { liveStatus } from "./control";
import { prepareManualPairing } from "./manual-pairing-state";
import { dirname, join, resolve } from "node:path";
import type { BootInput } from "../e2e/boot-pairing";
import type { ConnectorConfig } from "../core/api";
import { CliError, type Arguments } from "./args";
import { awaitingPairing, defaultPaths, privateDirectory, openclawSettings, validReleaseBase } from "./config";
import { inspectUserLinger, lingerAdvice } from "./linger";

export class InstallActionError extends CliError {
  constructor(readonly timedOut: boolean, message?: string, errorCode?: string) {
    super(message ?? (timedOut ? "Install action timed out. Its result is unknown; inspect the service before retrying." : "Install action failed. Check systemd and account tools; existing files were preserved."), 1, errorCode);
  }
}

export type Execute = (argv: readonly string[], env?: Readonly<Record<string, string>>) => Promise<{ code: number; stdout: string; timedOut?: boolean }>;
export const boundedExecute = (timeoutMs: number): Execute => (argv, env) => new Promise((resolve, reject) => {
  const grouped = process.platform !== "win32";
  const child = spawn(argv[0]!, argv.slice(1), { detached: grouped, stdio: ["ignore", "pipe", "ignore"], env: { ...process.env, ...env } });
  const chunks: Buffer[] = [];
  let size = 0, code: number | undefined, drained = false, timedOut = false, settled = false;
  let escalation: ReturnType<typeof setTimeout> | undefined, deadline: ReturnType<typeof setTimeout> | undefined;
  const finish = (error?: Error) => {
    if (settled) return;
    settled = true;
    clearTimeout(timer); clearTimeout(escalation); clearTimeout(deadline);
    child.stdout!.destroy(); child.unref();
    if (error) reject(error);
    else resolve({ code: code ?? -1, stdout: Buffer.concat(chunks).toString("utf8"), timedOut });
  };
  const terminate = (signal: "SIGTERM" | "SIGKILL") => {
    try {
      if (grouped && child.pid) process.kill(-child.pid, signal);
      else child.kill(signal);
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "ESRCH") finish(error as Error);
    }
  };
  // The deadline covers both exit and EOF: descendants can retain a pipe after
  // their parent exits. Escalate for the whole process group, then stop draining
  // even if a descendant escaped it. A timeout never confirms mutation failure.
  const timer = setTimeout(() => {
    timedOut = true;
    terminate("SIGTERM");
    escalation = setTimeout(() => terminate("SIGKILL"), 100);
    deadline = setTimeout(() => finish(), 250);
  }, timeoutMs);
  child.stdout!.on("data", (chunk: Buffer) => {
    const retained = chunk.subarray(0, Math.max(0, 65536 - size));
    if (retained.length) { chunks.push(Buffer.from(retained)); size += retained.length; }
  });
  child.stdout!.on("end", () => { drained = true; if (code !== undefined && !timedOut) finish(); });
  child.stdout!.on("error", finish);
  child.on("error", finish);
  child.on("exit", value => { code = value ?? -1; if (drained && !timedOut) finish(); });
});
export const execute = boundedExecute(15000);

export function unitPath(value: string): string {
  if (/[\x00-\x1f\x7f]/.test(value)) throw new CliError("Install paths must not contain control characters.", 2);
  return value.replaceAll("%", "%%");
}

export function quote(value: string, expandEnvironment = false): string {
  const escaped = unitPath(value).replaceAll("\\", "\\\\").replaceAll('"', '\\"');
  return `"${expandEnvironment ? escaped.replaceAll("$", () => "$$") : escaped}"`;
}

export function unprivilegedUnit(unit: string): string {
  // A user manager sets these two up through an implicit user namespace, which
  // default Ubuntu 26.04 AppArmor refuses for them: the unit never starts.
  // They also protect little here, because a user service has no CAP_SYS_MODULE
  // or raw device access to give up. The filesystem sandbox below them works in
  // user managers and stays.
  return unit.replace(/^[ \t]*(?:PrivateDevices|ProtectKernelModules)[ \t]*=.*(?:\n|$)/gm, "");
}

export function hermesWritePaths(config: ConnectorConfig, system: boolean): string {
  const paths = [...new Set([config.hermes?.home, ...Object.values(config.hermes?.profileHomes ?? {})].filter((p): p is string => !!p))];
  const defaults = !system && config.engine?.kind !== "openclaw" && !config.hermes?.home ? "ReadWritePaths=-%h/.hermes\n" : "";
  return defaults + (paths.length ? `ReadWritePaths=${paths.map(path => quote("-" + path)).join(" ")}\n` : "");
}

function authEnvironmentFile(path: string): string {
  const value = unitPath(dirname(path) + "/openclaw.env");
  // EnvironmentFile is a scalar filename with glob and unit specifier expansion.
  return /[*?\[]/.test(value) ? value.replace(/[\\*?\[]/g, "\\$&") : value;
}

export function refreshInstalledUnit(unit: string, config: ConnectorConfig, path: string, system: boolean): string {
  let refreshed = system ? unit : unprivilegedUnit(unit);
  if (config.hermes?.home) refreshed = refreshed.replace(/^ReadWritePaths=-%h\/\.hermes\n/gm, "");
  // Preserve ExecStart, including an unconsumed boot input, and existing policy.
  const required = [`EnvironmentFile=-${authEnvironmentFile(path)}`, ...hermesWritePaths(config, system).trimEnd().split("\n").filter(Boolean)];
  const additions = required.filter(line => !refreshed.split("\n").includes(line));
  return additions.length ? refreshed.replace(/^\[Service\]\n/m, `[Service]\n${additions.join("\n")}\n`) : refreshed;
}

export async function startInstalledService(system: boolean, command: readonly string[], run: Execute, out: (line: string) => void): Promise<void> {
  const ctl = system ? ["systemctl"] : ["systemctl", "--user"];
  const journal = system ? "journalctl" : "journalctl --user";
  const started = performance.now();
  out(JSON.stringify({ code: "connector_install_service_started", system }));
  try {
    const result = await run(command);
    if (result.timedOut || result.code !== 0) throw new InstallActionError(!!result.timedOut);
    // Type=simple can acknowledge start before namespace setup/exec fails.
    // Require two active observations; bound retries and each subprocess.
    const deadline = performance.now() + 10000;
    let active = 0;
    for (let attempt = 0; attempt < 10 && performance.now() < deadline; attempt++) {
      await Bun.sleep(200);
      const probe = await run([...ctl, "is-active", "--quiet", "unbound-connector.service"]);
      if (probe.timedOut) throw new InstallActionError(true);
      active = probe.code === 0 ? active + 1 : 0;
      if (active === 2) {
        out(JSON.stringify({ code: "connector_install_service_ok", elapsedMs: Math.round(performance.now() - started) }));
        return;
      }
    }
    throw new InstallActionError(performance.now() >= deadline);
  } catch (error) {
    const timedOut = error instanceof InstallActionError ? error.timedOut : error instanceof Error && error.name === "TimeoutError";
    const code = timedOut ? "install_service_timed_out" : "install_service_not_active";
    out(JSON.stringify({ code: `connector_install_service_${timedOut ? "timed_out" : "failed"}`, errorCode: code, errorRuntimeType: timedOut ? "TimeoutError" : "Error", elapsedMs: Math.round(performance.now() - started) }));
    throw new InstallActionError(timedOut, `${timedOut ? "Service start timed out; its result is unknown." : "Service did not stay active."} Run: ${ctl.join(" ")} status unbound-connector.service; ${journal} -u unbound-connector.service -n 50 --no-pager`, code);
  }
}

export function renderUnit(config: ConnectorConfig, path: string, executable: string, system: boolean, allowRemote: boolean): string {
  const commandQuote = (value: string) => quote(value, true);
  // systemd neither expands dollars in argv[0] nor permits quotes/backslashes
  // there. env makes such an executable an ordinary, escaped argument.
  const command = /[$'"\\]/.test(executable) ? `/usr/bin/env ${commandQuote(executable)}` : commandQuote(executable);
  // EnvironmentFile is one literal path, not a word list: systemd retains
  // quotes as filename characters. Only unit specifiers expand here; spaces
  // and dollars stay literal. Validate controls just as for command paths.
  // EnvironmentFile also accepts globs. Escape metacharacters (and existing
  // backslashes) only when it will glob, so it cannot load a neighbour's auth.
  const environmentFile = authEnvironmentFile(path);
  // Stock enrollment and model access persist profile credentials under the
  // installing user's Hermes home. Keep the rest of home read-only; system
  // units retain their dedicated-user policy.
  const hermesWrites = hermesWritePaths(config, system);
  const unit = `[Unit]
Description=Unbound Connector
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
Type=simple
${system ? "User=unbound-connector\nGroup=unbound-connector\n" : ""}ExecStart=${command} serve --config ${commandQuote(path)}${allowRemote ? " --allow-remote" : ""}${config.bootPairFile ? ` --boot-pair ${commandQuote(config.bootPairFile)}` : ""}
${system ? "" : 'Environment="PATH=%h/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"\n'}EnvironmentFile=-${environmentFile}
UMask=0077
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
ReadWritePaths=${quote(config.dataDir)}
${hermesWrites}Restart=on-failure
RestartSec=5
TimeoutStopSec=30
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=${system ? "multi-user.target" : "default.target"}
`;
  return system ? unit : unprivilegedUnit(unit);
}

async function writeNew(path: string, contents: string, mode: number, parentMode = 0o700): Promise<void> {
  await mkdir(dirname(path), { recursive: true, mode: parentMode });
  const file = await open(path, "wx", mode);
  try { await file.writeFile(contents); } finally { await file.close(); }
}

export async function install(args: Arguments, config: ConnectorConfig, path: string,
  out: (s: string) => void, home: string | undefined, executable: string, run: Execute, bootInput?: BootInput, previousConfig: ConnectorConfig = config, publish?: () => Promise<void>): Promise<void> {
  if (process.env.CONNECTOR_RELEASE_BASE_URL && !validReleaseBase(process.env.CONNECTOR_RELEASE_BASE_URL)) throw new CliError("Invalid release channel.", 2, "auto_update_channel_invalid");
  config = { ...config, ...(args.noAutoUpdate ? { autoUpdate: false } : {}),
    ...(!config.releaseBaseUrl && process.env.CONNECTOR_RELEASE_BASE_URL ? { releaseBaseUrl: process.env.CONNECTOR_RELEASE_BASE_URL } : {}) };
  const unitPath = defaultPaths(args.system, home).unit;
  const unit = renderUnit(config, path, executable, args.system, args.allowRemote);
  const { bootPairFile, ...persisted } = config;
  const configText = JSON.stringify(persisted, null, 2) + "\n";
  const systemctl = args.system ? ["systemctl"] : ["systemctl", "--user"];
  const waiting = awaitingPairing(config);
  out(`${args.dryRun ? "DRY RUN: " : ""}Config: ${path}\n${configText}Unit: ${unitPath}\n${unit}`);
  if (args.system) out("Dedicated system user: unbound-connector (no login)");
  out(`${systemctl.join(" ")} daemon-reload`);
  if (waiting) out("Service stays disabled until pairing is configured.");
  else out(`${systemctl.join(" ")} enable --now unbound-connector.service`);
  let environment: string | undefined;
  if (config.engine?.kind === "openclaw") {
    const settings = await openclawSettings(home, { skipPort: true, skipAuth: !!args.openclawTokenFile });
    let auth = settings.auth;
    if (args.openclawTokenFile) {
      let token: string;
      try { token = (await readFile(args.openclawTokenFile, "utf8")).replace(/\r?\n$/, ""); }
      catch (error) { throw new CliError("Cannot read OpenClaw token file.", 2, "openclaw_token_file_unreadable"); }
      auth = { name: "UNBOUND_OPENCLAW_TOKEN", value: token };
    }
    if (auth) {
      if (!auth.value || auth.value.length > 16384 || /[\x00-\x1f\x7f]/.test(auth.value)) throw new CliError("OpenClaw auth must be a nonempty single-line value.", 2, "openclaw_auth_invalid");
      // EnvironmentFile uses its own quoting, not shell or unit specifiers.
      environment = `${auth.name}="${auth.value.replaceAll("\\", "\\\\").replaceAll('"', '\\"').replaceAll("`", "\\`").replaceAll("$", "\\$")}"\n`;
    }
    out(JSON.stringify({ code: auth ? "openclaw_auth_configured" : "openclaw_auth_missing" }));
    out(`OpenClaw environment: ${dirname(path)}/openclaw.env (0600).${auth ? "" : " Add UNBOUND_OPENCLAW_TOKEN or UNBOUND_OPENCLAW_PASSWORD, then restart the service."}`);
  }
  if (args.dryRun) {
    out(`Auto-update: ${config.autoUpdate === false ? "off" : "on"}`);
    if (config.autoUpdate !== false) out(renderAutoUpdateService(config, path, executable, args.system, unitPath) + renderAutoUpdateTimer());
    return;
  }
  if (!bootInput && config.e2e?.hosted) {
    out(JSON.stringify({ code: "install_hosted_pair_command_required" }));
    throw new CliError("Kept existing hosted config and pairing authority. Re-run the pair command from the app.", 1, "install_hosted_pair_command_required");
  }
  if (process.platform !== "linux") throw new CliError("systemd install requires Linux. Use serve on this platform.");
  if (args.system && process.getuid?.() !== 0) throw new CliError("System install needs root. Use sudo or install --user.");
  if (!bootInput && config.engine?.kind === "openclaw") {
    try {
      await lstat(unitPath);
      throw new CliError("Unit already exists. Review and remove it before reinstalling.", 1, "install_unit_exists");
    } catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
  }
  const checked: Execute = async command => {
    const result = await run(command);
    if (result.timedOut) throw new InstallActionError(true);
    if (result.code !== 0) throw new InstallActionError(false);
    return result;
  };
  if (!args.system) {
    const { user, state } = await inspectUserLinger(run, out);
    if (state === "no") {
      const started = performance.now();
      out(JSON.stringify({ code: "connector_linger_enable_started" }));
      try {
        await checked(["loginctl", "enable-linger", user]);
        out(JSON.stringify({ code: "connector_linger_enable_ok", elapsedMs: Math.round(performance.now() - started) }));
        out("Lingering enabled; the connector can run without a login and start after reboot.");
      } catch (error) {
        const timedOut = error instanceof InstallActionError && error.timedOut;
        const code = timedOut ? "connector_linger_enable_timed_out" : "connector_linger_enable_failed";
        out(JSON.stringify({ code, errorCode: code, errorRuntimeType: timedOut ? "TimeoutError" : "Error", elapsedMs: Math.round(performance.now() - started) }));
        out(`WARN linger: ${timedOut ? "Enabling lingering timed out; its result is unknown." : "Could not enable lingering."} To fix: ${lingerAdvice(user)}`);
      }
    } else if (state === "unknown") out(`WARN linger: Lingering could not be checked. To fix: ${lingerAdvice(user)}`);
  }
  if (args.system) {
    const existing = await run(["id", "-u", "unbound-connector"]);
    if (existing.timedOut) throw new CliError("Account lookup timed out. Its result is unknown; check the system account before retrying.");
    if (existing.code !== 0) {
      await checked(["useradd", "--system", "--user-group", "--home-dir", config.dataDir, "--no-create-home", "--shell", "/usr/sbin/nologin", "unbound-connector"]);
    }
    const owner = await checked(["id", "-u", "unbound-connector"]);
    if (!/^\d+\s*$/.test(owner.stdout)) throw new CliError("Cannot determine the dedicated service user's ID.");
    await mkdir(config.dataDir, { recursive: true, mode: 0o700 });
    const info = await lstat(config.dataDir);
    await privateDirectory(config.dataDir, info.uid === 0 ? 0 : Number(owner.stdout.trim()));
  } else await privateDirectory(config.dataDir);
  if (args.system && dirname(path) !== resolve(config.dataDir)) {
    await mkdir(dirname(path), { recursive: true, mode: 0o755 });
    const directory = await open(dirname(path), constants.O_RDONLY | constants.O_DIRECTORY | constants.O_NOFOLLOW);
    try {
      if ((await directory.stat()).uid !== process.getuid?.()) throw new InstallActionError(false);
      // mkdir's mode is filtered by umask; repair earlier 0700 publications too.
      await directory.chmod(0o755);
    } finally { await directory.close(); }
  }
  if (bootInput) {
    if (!bootPairFile) throw new CliError("Boot input path is required.");
    // Stop before inspecting authority: a live runtime could commit pairing
    // after an installer-side read. A failed/unknown stop must change nothing.
    if (previousConfig.e2e || existsSync(join(config.dataDir, "delivery.sqlite")) || existsSync(bootPairFile))
      await checked([...systemctl, "stop", "unbound-connector.service"]);
    if (await liveStatus(config.dataDir)) throw new CliError('Connector is still running. Stop it, then tap "Pair this device" again in the app for a new command.', 1, "pair_used");
    const recovery = prepareManualPairing(previousConfig, bootInput, code => out(JSON.stringify({ code })));
    const originals = new Map<string, string | undefined>();
    let starting = false, writing = false;
    const environmentPath = dirname(path) + "/openclaw.env";
    try {
      for (const file of [path, bootPairFile, unitPath, ...environment === undefined ? [] : [environmentPath]]) {
        try {
          const info = await lstat(file);
          if (!info.isFile() || info.isSymbolicLink()) throw new CliError("Unsafe install file.");
          originals.set(file, await readFile(file, "utf8"));
        } catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; originals.set(file, undefined); }
      }
      writing = true;
      if (environment !== undefined) await replacePrivate(environmentPath, environment, 0o600);
      await replacePrivate(bootPairFile, JSON.stringify(bootInput), 0o600);
      await replacePrivate(path, configText, 0o600);
      await replacePrivate(unitPath, unit, 0o644);
      if (args.system) await checked(["chown", "unbound-connector:unbound-connector", config.dataDir, path, bootPairFile]);
      await checked([...systemctl, "daemon-reload"]);
      await checked([...systemctl, "enable", "unbound-connector.service"]);
      await publish?.();
      recovery.retire();
      // From this point a start may commit authority, even when its result is
      // unknown. Never restore an older route over that possible commit.
      starting = true;
      await startInstalledService(args.system, [...systemctl, "restart", "unbound-connector.service"], run, out);
    } catch (error) {
      if (!starting && writing) {
        for (const [file, text] of originals) {
          if (text !== undefined) await replacePrivate(file, text, file === unitPath ? 0o644 : 0o600);
          else {
            try { await unlink(file); }
            catch (cleanupError) { if ((cleanupError as NodeJS.ErrnoException).code !== "ENOENT") throw cleanupError; }
          }
        }
        out(JSON.stringify({ code: "connector_install_prestart_recovered", errorCode: "install_prestart_failed", errorRuntimeType: "Error" }));
      } else if (starting) {
        // A rejected restart may never have opened the input. Only the runtime
        // owns consumption/deletion; retaining private unconsumed input permits
        // an identical retry without overwriting possibly committed authority.
        out(JSON.stringify({ code: "connector_install_start_unconfirmed", errorCode: error instanceof InstallActionError && error.timedOut ? "install_action_timed_out" : "install_action_failed", errorRuntimeType: error instanceof InstallActionError ? "InstallActionError" : "Error" }));
      }
      throw error;
    } finally { recovery.close(); }
    await ensureAutoUpdate(config, path, executable, args.system, unitPath, run, out);
    out("Hosted pairing service started.");
    return;
  }
  if (environment !== undefined) await replacePrivate(dirname(path) + "/openclaw.env", environment, 0o600);
  try {
    if (args.engine === "openclaw") await replacePrivate(path, configText, 0o600);
    else await writeNew(path, configText, 0o600, args.system ? 0o755 : 0o700);
  }
  catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "EEXIST") throw error;
    out("Kept existing config (not overwritten). Stored config must match the requested settings.");
    if (args.listen || args.dataDir) throw new CliError("Config already exists. Edit it before installing overrides.");
  }
  await writeNew(unitPath, unit, 0o644);
  if (args.system) {
    await checked(["chown", "unbound-connector:unbound-connector", config.dataDir, path]);
  }
  await checked([...systemctl, "daemon-reload"]);
  await publish?.();
  await ensureAutoUpdate(config, path, executable, args.system, unitPath, run, out);
  if (waiting) {
    // Enabling alone would recreate the crash loop at the next login/reboot.
    out(JSON.stringify({ code: "connector_install_waiting_for_pairing" }));
    out("Installed. Now tap Pair this device in the app.");
  } else {
    await startInstalledService(args.system, [...systemctl, "enable", "--now", "unbound-connector.service"], run, out);
    out("Installed and started unbound-connector.service.");
  }
}

export async function replacePrivate(path: string, text: string, mode: number): Promise<void> {
  let owner: { uid: number; gid: number } | undefined;
  try {
    const info = await lstat(path);
    if (!info.isFile() || info.isSymbolicLink()) throw new CliError("Unsafe install file.");
    owner = info;
  } catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
  const staging = `${path}.manual-pairing`;
  await writeNew(staging, text, mode);
  try {
    if (owner && process.getuid?.() === 0) await chown(staging, owner.uid, owner.gid);
    await rename(staging, path);
  }
  finally {
    try { await unlink(staging); }
    catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
  }
}

/** The signed shell bootstrap runs the candidate in its temporary directory.
 * Publish only at the service commit boundary, after config/pairing/account
 * validation and unit reload have succeeded. No pairing authority is restored
 * when a start might already have imported it.
 */
export async function installPublication(source: string, target: string, out: (line: string) => void) {
  const staged = `${target}.install-${randomUUID()}`, backup = `${target}.install-previous-${randomUUID()}`;
  let published = false, previous = false;
  const sync = async () => {
    const directory = await open(dirname(target), "r");
    try { await directory.sync(); } finally { await directory.close(); }
  };
  const remove = async (path: string) => {
    try { await unlink(path); }
    catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
  };
  return {
    async publish() {
      out(JSON.stringify({ code: "connector_install_replace_started" }));
      try {
        await mkdir(dirname(target), { recursive: true, mode: 0o755 });
        const candidate = await open(staged, "wx", 0o755);
        try { await candidate.writeFile(await readFile(source)); await candidate.chmod(0o755); await candidate.sync(); }
        finally { await candidate.close(); }
        try {
          const info = await lstat(target);
          if (!info.isFile() || info.isSymbolicLink() || info.uid !== process.getuid?.()) throw new CliError("Unsafe installed executable.", 1, "install_binary_unsafe");
          await link(target, backup); previous = true;
        } catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
        await sync();
        await rename(staged, target); published = true;
        await sync();
        out(JSON.stringify({ code: "connector_install_replace_ok" }));
      } catch (error) {
        out(JSON.stringify({ code: "connector_install_replace_failed", errorCode: "install_binary_replace_failed", errorRuntimeType: "Error" }));
        throw error;
      }
    },
    async finish(success: boolean) {
      try {
        if (!success && published && previous) {
          out(JSON.stringify({ code: "connector_install_rollback_started" }));
          await rename(backup, target); previous = false; await sync();
          out(JSON.stringify({ code: "connector_install_rollback_ok" }));
        }
        if (previous) { await remove(backup); await sync(); }
        await remove(staged);
      } catch (error) {
        out(JSON.stringify({ code: "connector_install_rollback_failed", errorCode: "install_binary_cleanup_failed", errorRuntimeType: "Error" }));
        throw error;
      }
    },
  };
}
