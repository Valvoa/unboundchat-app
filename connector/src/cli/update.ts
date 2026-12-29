// SPDX-License-Identifier: MIT
import { createHash, createPublicKey, verify, randomUUID } from "node:crypto";
import { constants } from "node:fs";
import { open, lstat, readFile, link, rename, unlink } from "node:fs/promises";
import { dirname, join } from "node:path";
import { homedir } from "node:os";
import { CliError, type Arguments } from "./args";
import { awaitingPairing, defaultPaths, validateConfig, validReleaseBase } from "./config";
import { liveStatus } from "./control";
import { atomicOwnedFile, cloudConfig, ensureAutoUpdate, type UpdateResult } from "./auto-update";
import type { ConnectorStatus } from "../core/api";
import { boundedExecute, refreshInstalledUnit, startInstalledService, InstallActionError, type Execute } from "./install";
import { classifyUpdateFailure, errorProperty, isErrorType, readUpdateDiagnostic, type UpdateFailureDiagnostic } from "./update-failure";

// The installed unit permits 30 seconds for a graceful stop. Keep the manager
// request alive long enough to observe that stop and the replacement start.
export const executeUpdate = boundedExecute(60000);
const BASE = "https://unboundchat.net/connector";
export const releaseVersion = (v: unknown): v is string => typeof v === "string" && /^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$/.test(v);
function refuse(code: string): never { throw new CliError(`Update stopped (${code}). The updater did not replace config, data or pairing.`, 1, code); }
export function checkVersion(current: string, target: string, explicit: boolean, allowDowngrade: boolean): void {
  if (!releaseVersion(current) || !releaseVersion(target)) refuse("update_version_invalid");
  const a = current.split(".").map(BigInt), b = target.split(".").map(BigInt);
  const differing = a.findIndex((v, i) => v !== b[i]);
  if (differing >= 0 && b[differing]! < a[differing]! && !(explicit && allowDowngrade)) refuse("update_downgrade_refused");
}

/** Same signed bytes and canonical nine-line format as packaging/install.sh. */
export function verifyRelease(bytes: Buffer, signature: Buffer, pem: string, version: string, artifact: string): { sha256: string; size: number } {
  const key = createPublicKey(pem);
  if (key.asymmetricKeyType !== "ed25519" || signature.length !== 64 || !verify(null, bytes, key, signature)) refuse("update_signature_invalid");
  const text = bytes.toString("utf8"), lines = (text.endsWith("\n") ? text.slice(0, -1) : text).split("\n");
  if (lines.length !== 9 || lines[0] !== "{" || lines[4] !== '  "artifacts": [' || lines[7] !== "  ]" || lines[8] !== "}" ||
      !/^  "version": "[0-9.]+",$/.test(lines[1]!) || !/^  "hermesMinVersion": "[0-9]+\.[0-9]+\.[0-9]+",$/.test(lines[2]!) ||
      !/^  "createdAt": "[0-9TZ:.-]+",$/.test(lines[3]!)) refuse("update_manifest_invalid");
  for (const [i, arch] of ["x64", "arm64"].entries()) {
    if (!new RegExp(`^    \\{"name":"unbound-connector-linux-${arch}","sha256":"[a-f0-9]{64}","size":[1-9][0-9]*\\}${i === 0 ? "," : ""}$`).test(lines[5 + i]!)) refuse("update_manifest_invalid");
  }
  const manifest = JSON.parse(text);
  if (manifest.version !== version) refuse("update_manifest_version_mismatch");
  const row = manifest.artifacts.find((r: { name: string }) => r.name === artifact);
  if (!row || !Number.isSafeInteger(row.size) || row.size > 512 * 1024 * 1024) refuse("update_manifest_invalid");
  return row;
}
interface LatestPointer { version: string; issuedAt: string }
interface UpdateAuthority { id: string; pairing?: { state: string; devices: readonly string[] } }
interface PendingUpdate { version: string; sha256: string; previousSha256: string; pointer?: LatestPointer; authority?: UpdateAuthority[] }
const sha256 = (bytes: Buffer) => createHash("sha256").update(bytes).digest("hex");
function parsePointer(bytes: Buffer): LatestPointer {
  const value = JSON.parse(bytes.toString("utf8"));
  if (!value || Object.keys(value).sort().join(",") !== "issuedAt,version" || !releaseVersion(value.version) ||
      typeof value.issuedAt !== "string" || !/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,6})?Z$/.test(value.issuedAt) || !Number.isFinite(Date.parse(value.issuedAt))) refuse("update_pointer_invalid");
  return value;
}
function pointerTime(value: string): bigint {
  // Dart release timestamps can contain microseconds; Date.parse alone would
  // silently collapse distinct signed issue times within one millisecond.
  const micros = (value.split(".")[1]?.slice(0, -1) ?? "").padEnd(6, "0");
  return BigInt(Date.parse(value)) * 1000n + BigInt(micros.slice(3) || "0");
}
function verifyPointer(bytes: Buffer, signature: Buffer, pem: string): LatestPointer {
  const key = createPublicKey(pem);
  if (key.asymmetricKeyType !== "ed25519" || signature.length !== 64 || !verify(null, bytes, key, signature)) refuse("update_pointer_signature_invalid");
  return parsePointer(bytes);
}

export function verifyBinary(bytes: Buffer, expected: { sha256: string; size: number }): void {
  if (bytes.length !== expected.size || createHash("sha256").update(bytes).digest("hex") !== expected.sha256) refuse("update_binary_invalid");
}

async function syncDirectory(path: string): Promise<void> {
  const dir = await open(dirname(path), constants.O_RDONLY | constants.O_DIRECTORY);
  try { await dir.sync(); } finally { await dir.close(); }
}
async function remove(path: string): Promise<void> {
  try { await unlink(path); } catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
}

async function acquireUpdateLock(path: string) {
  // flock belongs to this open file description, so SIGKILL/reboot releases it.
  // Keep the inode forever: unlinking would let peers lock different files.
  const file = await open(path, constants.O_CREAT | constants.O_RDWR | constants.O_NOFOLLOW, 0o600);
  try {
    const st = await file.stat(), named = await lstat(path);
    if (!st.isFile() || st.uid !== process.getuid?.() || st.mode & 0o077 || st.ino !== named.ino || st.dev !== named.dev) throw Error("unsafe_lock");
    // The Linux release already runs against glibc; call its kernel wrapper
    // directly instead of depending on a lock helper process surviving us.
    const { dlopen, FFIType } = await import("bun:ffi");
    const libc = dlopen("libc.so.6", { flock: { args: [FFIType.i32, FFIType.i32], returns: FFIType.i32 } });
    try {
      if (libc.symbols.flock(file.fd, 2 | 4) !== 0) throw Object.assign(Error("lock_busy"), { code: "EWOULDBLOCK" });
    } finally { libc.close(); }
    return file;
  } catch (error) { await file.close(); throw error; }
}

export interface UpdateOptions {
  target: string;
  system: boolean;
  config: string;
  unit: string;
  version?: string;
  allowDowngrade?: boolean;
  automatic?: boolean;
  base?: string;
  run?: Execute;
  request?: typeof fetch;
  out: (line: string) => void;
  healthAttempts?: number;
}

/** Refresh service sandboxing and code without changing config, data or pairing. */
export async function updateInstalled(options: UpdateOptions): Promise<void> {
  const { target, system, config, unit, out } = options;
  const run = options.run ?? executeUpdate, request = options.request ?? fetch;
  const operation = randomUUID(), started = performance.now();
  let outcome: UpdateResult["outcome"] = "started", errorCode: string | undefined, rollback: UpdateResult["rollback"];
  let serviceUser = "unbound-connector", resultWritable = false;
  let settings!: ReturnType<typeof validateConfig>;
  const result = (): UpdateResult => ({ outcome, at: new Date().toISOString(), elapsedMs: Math.round(performance.now() - started), ...(errorCode ? { errorCode } : {}), ...(rollback ? { rollback } : {}), ...(installedVersion ? { version: installedVersion } : {}) });
  const busy = (state: Pick<ConnectorStatus, "updateBusy" | "bindings">) => state.updateBusy === true || state.bindings.some(b =>
    b.openclawState === "pairing_pending" || (b.queuedToHermes ?? 0) > 0 ||
    b.pairing && (b.pairing.active === true || !["paired", "unpaired", "expired", "cancelled", "removed"].includes(b.pairing.state) || b.pairing.enrollment !== undefined && b.pairing.enrollment !== "ok"));
  const defer = (code = "update_activity_busy") => { outcome = "deferred"; errorCode = code; event("operation", "deferred", errorCode); };
  const event = (stage: string, outcome: string, errorCode?: string, fields: Record<string, boolean> | UpdateFailureDiagnostic = {}) => out(JSON.stringify({ code: `connector_update_${stage}_${outcome}`, operation, elapsedMs: Math.round(performance.now() - started), ...fields, ...(errorCode ? { errorCode, errorRuntimeType: outcome === "timed_out" ? "TimeoutError" : "Error" } : {}) }));
  async function stage<T>(name: string, action: () => Promise<T>): Promise<T> {
    event(name, "started");
    try { const result = await action(); event(name, "ok"); return result; }
    catch (error) {
      const timedOut = isErrorType(error, InstallActionError) && errorProperty(error, "timedOut") === true ||
        isErrorType(error, Error) && errorProperty(error, "name") === "TimeoutError";
      const cliError = isErrorType(error, CliError);
      const cliCode = cliError ? errorProperty(error, "errorCode") : undefined;
      const code = typeof cliCode === "string" && cliCode ? cliCode : `update_${name}_${timedOut ? "timed_out" : "failed"}`;
      const diagnostic = (cliError ? readUpdateDiagnostic(error) : undefined) ??
        classifyUpdateFailure(error, timedOut, name === "lock");
      event(name, timedOut ? "timed_out" : "failed", code, diagnostic);
      const exits: Record<string, number> = { download_latest: 10, download_manifest: 10, download_binary: 10, verify_manifest: 11, verify_binary: 11, prepare: 12, replace: 12, resume: 12, restart: 13, health: 14, rollback: 15, commit: 16, cleanup: 16, version: 17 };
      if (name === "rollback") rollback = timedOut ? "timed_out" : "failed";
      if (name === "rollback") throw new CliError(`Update failed and service recovery could not be confirmed (${code}). The previous binary is restored or retained as unbound-connector.update-previous. Inspect the service journal before retrying.`, 15, code, diagnostic);
      const guidance = cliError ? errorProperty(error, "message") : undefined;
      throw new CliError(typeof guidance === "string" ? guidance : `Update ${name} ${timedOut ? "timed out; its result is unknown" : "failed"} (${code}).`, exits[name] ?? 1, code, diagnostic);
    }
  }
  const ctl = system ? ["systemctl"] : ["systemctl", "--user"];
  async function checked(argv: readonly string[]) {
    const result = await run(argv);
    if (result.timedOut) { const error = new Error("action_timeout"); error.name = "TimeoutError"; throw error; }
    if (result.code !== 0) {
      if (argv.includes("doctor")) {
        // Doctor's prose may contain paths or fingerprints. Export only its
        // finite check categories, never the command output itself.
        const codes: Record<string, string> = { config: "update_doctor_config", e2e: "update_doctor_e2e", "e2e-tls": "update_doctor_tls", "hosted-pairing": "update_doctor_pairing", "data-dir": "update_doctor_data_dir", port: "update_doctor_port", "openclaw-auth": "update_doctor_auth", "openclaw-gateway": "update_doctor_gateway", mcp: "update_doctor_mcp" };
        for (const line of result.stdout.split("\n")) {
          const category = /^FAIL ([a-z-]+)(?:-[0-9]+)?:/.exec(line)?.[1];
          if (category && codes[category]) event("doctor_check", "failed", codes[category]);
        }
        refuse("update_doctor_failed");
      }
      if (argv.includes("status")) refuse("update_status_unavailable");
      if (argv.includes("restart")) refuse("update_restart_failed");
      refuse("update_service_action_failed");
    }
    return result.stdout;
  }
  const asOwner = (binary: string, args: string[]) => system ? ["runuser", "-u", serviceUser, "--", binary, ...args] : [binary, ...args];
  const configArgs = ["--config", config, "--allow-remote"];
  async function status() {
    const value = JSON.parse(await checked(asOwner(target, ["status", "--json", ...configArgs])));
    if (!releaseVersion(value.version) || !Array.isArray(value.bindings)) refuse("update_status_invalid");
    return value as ConnectorStatus;
  }
  let lock: Awaited<ReturnType<typeof open>> | undefined;
  let stagePath: string | undefined, unitStage: string | undefined, prior: string | undefined, replaced = false;
  let retainBackup = false, ownsBackup = false, succeeded = false;
  let installedVersion: string | undefined, pointer: LatestPointer | undefined;
  let alreadyCurrent = false, pointerStage: string | undefined, ownsPending = false, finalizationWarning = false;
  const pointerPath = target + ".release-latest.json";
  const pendingPath = target + ".update-pending.json", floorStage = target + ".release-latest.pending";
  const backupPath = target + ".update-previous";
  let previousPointer: LatestPointer | undefined;
  async function protectedFile(path: string): Promise<Buffer | undefined> {
    try {
      const st = await lstat(path);
      if (!st.isFile() || st.isSymbolicLink() || st.uid !== process.getuid?.() || st.mode & 0o022) refuse("update_backup_conflict");
      return await readFile(path);
    } catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
  }
  async function preparePointer() {
    if (!pointer) return; // Explicit releases never lower the freshness floor.
    const bytes = JSON.stringify(pointer) + "\n";
    const file = await open(floorStage, "wx", 0o644); pointerStage = floorStage;
    try { await file.writeFile(bytes); await file.sync(); }
    finally { await file.close(); }
    await syncDirectory(target);
  }
  async function commitPointer(wanted?: LatestPointer) {
    if (!wanted) return;
    const bytes = await protectedFile(floorStage);
    if (bytes) {
      const staged = parsePointer(bytes);
      if (staged.version !== wanted.version || staged.issuedAt !== wanted.issuedAt) refuse("update_backup_conflict");
      await rename(floorStage, pointerPath);
    } else {
      // A previous finalization may have committed the floor before failing
      // to remove the backup. Never need to allocate/write the floor again.
      const retained = parsePointer(await readFile(pointerPath));
      if (retained.version !== wanted.version || retained.issuedAt !== wanted.issuedAt) refuse("update_backup_conflict");
    }
    await syncDirectory(target);
    previousPointer = wanted;
  }
  async function finalize(pending: PendingUpdate): Promise<boolean> {
    try {
      await stage("commit", async () => {
        await commitPointer(pending.pointer);
        await remove(backupPath); await syncDirectory(target);
        await remove(pendingPath); await syncDirectory(target);
      });
      ownsPending = false; prior = undefined;
      return true;
    } catch (error) {
      // Replacement and health already succeeded. Retain the prepared floor
      // and transaction record so the next invocation can finish safely.
      finalizationWarning = true;
      event("finalization", "degraded", "update_finalization_pending");
      out("Update finalization warning (update_finalization_pending): service is healthy; run update again to finish finalization.");
      return false;
    }
  }
  async function healthy(wanted: string, authority: readonly UpdateAuthority[] = []) {
    let timedOut = false;
    const deadline = performance.now() + 60000;
    for (let attempt = 0; attempt < (options.healthAttempts ?? 20) && performance.now() < deadline; attempt++) {
      const active = await run([...ctl, "is-active", "--quiet", "unbound-connector.service"]);
      if (active.timedOut) { timedOut = true; event("health_probe", "timed_out", "update_service_probe_timed_out"); }
      if (active.code === 0 && !active.timedOut) {
        try {
          const state = await status();
          if (state.version === wanted && authority.every(b => state.bindings.some(n => n.id === b.id && (!b.pairing || n.pairing?.state === b.pairing.state && JSON.stringify(n.pairing.devices) === JSON.stringify(b.pairing.devices))))) {
            await checked(asOwner(target, ["doctor", ...configArgs])); return;
          }
        } catch (error) {
          const timeout = error instanceof Error && error.name === "TimeoutError";
          timedOut ||= timeout;
          event("health_probe", timeout ? "timed_out" : "degraded", "update_health_probe_unavailable");
        }
      }
      if (attempt + 1 < (options.healthAttempts ?? 20)) await Bun.sleep(500);
    }
    if (timedOut || performance.now() >= deadline) { const error = new Error("health_timeout"); error.name = "TimeoutError"; throw error; }
    refuse("update_health_unavailable");
  }
  out(JSON.stringify({ code: "connector_update_operation_started", operation, elapsedMs: 0, system, explicitVersion: options.version !== undefined, allowDowngrade: !!options.allowDowngrade }));
  try {
    let info = await stage("preflight", async () => {
      if (options.base && !validReleaseBase(options.base)) refuse("update_release_url_invalid");
      if (options.automatic && (options.version || options.allowDowngrade)) refuse("update_automatic_release_override_refused");
      if (process.platform !== "linux" || system && process.getuid?.() !== 0) refuse("update_service_owner_required");
      const info = await lstat(target), unitInfo = await lstat(unit);
      for (const st of [info, unitInfo]) if (!st.isFile() || st.isSymbolicLink() || st.uid !== process.getuid?.() || st.mode & 0o022) refuse("update_unsafe_install");
      resultWritable = true;
      let pinInfo;
      try { pinInfo = await lstat(target + ".release-public.pem"); }
      catch (error) {
        if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
        throw new CliError("This installation predates the updater. Re-run the trusted installer once: https://unboundchat.net/connector/install.sh . Pairing will be kept.", 1, "update_release_pin_missing");
      }
      for (const st of [info, unitInfo, pinInfo]) if (!st.isFile() || st.isSymbolicLink() || st.uid !== process.getuid?.() || st.mode & 0o022) refuse("update_unsafe_install");
      settings = validateConfig(JSON.parse(await readFile(config, "utf8")), true);
      const unitText = await readFile(unit, "utf8");
      // Cloud-init's root-owned unit runs the same connector under unbound.
      // Accept only its fixed executable/config and known service identity.
      const cloud = system && config === cloudConfig && target === "/usr/local/bin/unbound-connector" && /^User=unbound$/m.test(unitText) && /^Group=unbound$/m.test(unitText);
      if (cloud) serviceUser = "unbound";
      // Restrict to the exact unit the installer writes, allowing its optional
      // boot argument and older hardening settings. Never restart another path.
      const q = (s: string) => '"' + s.replaceAll("%", "%%").replaceAll("\\", "\\\\").replaceAll('"', '\\"').replaceAll("$", () => "$$") + '"';
      const executable = /[$'"\\]/.test(target) ? `/usr/bin/env ${q(target)}` : q(target);
      if (!unitText.split("\n").some(line => cloud && (line === `ExecStart=${target} serve --config ${config}` || line.startsWith(`ExecStart=${target} serve --config ${config} --boot-pair `)) || line === `ExecStart=${executable} serve --config ${q(config)}` || line.startsWith(`ExecStart=${executable} serve --config ${q(config)} `))) refuse("update_unit_mismatch");
      // Resolve systemd's loaded unit as well; an edited file or drop-in must
      // not redirect the restart to a different executable.
      const loaded = await checked([...ctl, "show", "--property=FragmentPath", "--value", "unbound-connector.service"]);
      if (loaded.trim() !== unit) refuse("update_unit_mismatch");
      const drops = await checked([...ctl, "show", "--property=DropInPaths", "--value", "unbound-connector.service"]);
      if (drops.trim()) refuse("update_unit_overrides");
      const reload = await checked([...ctl, "show", "--property=NeedDaemonReload", "--value", "unbound-connector.service"]);
      if (reload.trim() !== "no") refuse("update_unit_reload_required");
      return info;
    });
    lock = await stage("lock", () => acquireUpdateLock(target + ".update-lock"));
    await atomicOwnedFile(target + ".update-result.json", JSON.stringify(result()) + "\n");
    await stage("auto_update", () => ensureAutoUpdate({ ...settings, ...(options.base ? { releaseBaseUrl: options.base } : {}) }, config, target, system, unit, run, out));
    if (options.automatic && settings.autoUpdate === false) {
      outcome = "disabled"; event("operation", "disabled"); return;
    }
    // Older daemons may not report activity; use every signal they do expose.
    // Repairing a stopped user unit remains possible when no daemon answers.
    const live = await stage("activity_before", () => liveStatus(settings.dataDir));
    if (live && busy(live)) { defer(); return; }
    if (!live && options.automatic && awaitingPairing(settings)) { defer("update_waiting_for_pairing"); return; }
    // Serialize the floor read with successful updates/same-version checks.
    // A completed peer must not be forgotten while this process waited to lock.
    await stage("freshness", async () => {
      try {
        const st = await lstat(pointerPath);
        if (!st.isFile() || st.isSymbolicLink() || st.uid !== info.uid || st.mode & 0o022) refuse("update_unsafe_pointer");
        previousPointer = parsePointer(await readFile(pointerPath));
      } catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
    });
    let unitRestart = false;
    await stage("unit", async () => {
      const bytes = await protectedFile(unit);
      if (!bytes) refuse("update_unit_mismatch");
      const previous = bytes.toString("utf8"), refreshed = refreshInstalledUnit(previous, settings, config, system);
      if (refreshed === previous) return;
      // Preserve ExecStart (including an unconsumed boot input) and settings.
      // Repair before health_before so a namespace-failed daemon can recover,
      // including when the signed release pointer is already current.
      unitStage = `${unit}.update-${randomUUID()}`;
      const file = await open(unitStage, "wx", 0o644);
      try { await file.writeFile(refreshed); await file.sync(); }
      finally { await file.close(); }
      await rename(unitStage, unit); unitStage = undefined;
      await syncDirectory(unit);
      await checked([...ctl, "daemon-reload"]);
      await checked([...ctl, "reset-failed", "unbound-connector.service"]);
      unitRestart = true;
    });
    const resumed = await stage("resume", async () => {
      const bytes = await protectedFile(pendingPath), backup = await protectedFile(backupPath);
      if (!bytes) {
        if (backup) refuse("update_backup_conflict");
        // Preparation can die after staging the floor but before journaling.
        if (await protectedFile(floorStage)) { await remove(floorStage); await syncDirectory(target); }
        return true;
      }
      let pending: PendingUpdate;
      try {
        pending = JSON.parse(bytes.toString("utf8"));
        if (!pending || !releaseVersion(pending.version) || !/^[a-f0-9]{64}$/.test(pending.sha256) || !/^[a-f0-9]{64}$/.test(pending.previousSha256) ||
            Object.keys(pending).some(key => !["version", "sha256", "previousSha256", "pointer", "authority"].includes(key))) refuse("update_backup_conflict");
        if (pending.authority !== undefined && (!Array.isArray(pending.authority) || pending.authority.some(b =>
          !b || typeof b.id !== "string" || Object.keys(b).some(key => !["id", "pairing"].includes(key)) ||
          b.pairing !== undefined && (!b.pairing || typeof b.pairing.state !== "string" || !Array.isArray(b.pairing.devices) ||
            b.pairing.devices.some(device => typeof device !== "string") || Object.keys(b.pairing).some(key => !["state", "devices"].includes(key)))))) refuse("update_backup_conflict");
        if ("pointer" in pending) {
          pending.pointer = parsePointer(Buffer.from(JSON.stringify(pending.pointer)));
          if (pending.pointer.version !== pending.version) refuse("update_backup_conflict");
        }
      } catch (error) { throw new CliError("Update stopped (update_backup_conflict). Retained update files need inspection.", 12, "update_backup_conflict"); }
      const installedHash = sha256(await readFile(target));
      if (![pending.sha256, pending.previousSha256].includes(installedHash) || backup && sha256(backup) !== pending.previousSha256) refuse("update_backup_conflict");
      const stagedFloor = await protectedFile(floorStage);
      if (stagedFloor) {
        const staged = parsePointer(stagedFloor);
        if (!pending.pointer || staged.version !== pending.pointer.version || staged.issuedAt !== pending.pointer.issuedAt) refuse("update_backup_conflict");
      }
      async function abandon() {
        // Remove the record last, leaving every intermediate state recoverable.
        await remove(backupPath); await syncDirectory(target);
        await remove(floorStage); await syncDirectory(target);
        await remove(pendingPath); await syncDirectory(target);
        event("preparation", "cancelled");
      }
      const running = await liveStatus(settings.dataDir);
      // New journals retain only authority identities, so a stopped daemon is
      // checked against the same pairing baseline as a live replacement.
      const authority = pending.authority ?? running?.bindings ?? [];
      if (installedHash === pending.previousSha256) {
        const version = (await checked(asOwner(target, ["version"]))).trim().replace(/^unbound-connector /, "");
        if (!releaseVersion(version)) refuse("update_backup_conflict");
        // Covers both an uncommitted preparation and an interrupted rollback.
        if (!running || running.version !== version || unitRestart) {
          await checked([...ctl, "restart", "unbound-connector.service"]);
          await healthy(version, authority); unitRestart = false;
        }
        await abandon();
        return true;
      }
      const reported = await checked(asOwner(target, ["version"]));
      if (reported.trim() !== `unbound-connector ${pending.version}`) refuse("update_backup_conflict");
      try {
        if (!running || running.version !== pending.version || unitRestart) {
          await checked([...ctl, "restart", "unbound-connector.service"]); unitRestart = false;
        }
        await healthy(pending.version, authority);
      } catch (error) {
        if (!backup) throw error;
        await stage("rollback", async () => {
          retainBackup = true;
          await rename(backupPath, target); await syncDirectory(target);
          const version = (await checked(asOwner(target, ["version"]))).trim().replace(/^unbound-connector /, "");
          if (!releaseVersion(version)) refuse("update_backup_conflict");
          await checked([...ctl, "reset-failed", "unbound-connector.service"]);
          await checked([...ctl, "restart", "unbound-connector.service"]);
          await healthy(version, authority);
          await abandon(); retainBackup = false; rollback = "ok";
        });
        throw error;
      }
      installedVersion = pending.version;
      const complete = await finalize(pending);
      if (complete) event("finalization", "ok");
      return complete;
    });
    if (!resumed) { succeeded = true; return; }
    // Recovery may have restored a different inode than preflight inspected.
    info = await lstat(target);
    if (unitRestart) await startInstalledService(system, [...ctl, "restart", "unbound-connector.service"], run, out);
    const previous = await stage("health_before", async () => {
      const state = await status();
      const installed = await checked(asOwner(target, ["version"]));
      if (installed.trim() !== `unbound-connector ${state.version}`) refuse("update_service_version_mismatch");
      await checked(asOwner(target, ["doctor", ...configArgs]));
      return state;
    });
    if (busy(previous)) { defer(); return; }
    const base = options.base ?? settings.releaseBaseUrl ?? BASE;
    const u = new URL(base);
    if (!(u.protocol === "https:" || u.protocol === "http:" && ["127.0.0.1", "localhost", "[::1]"].includes(u.hostname)) || u.username || u.password || u.search || u.hash) refuse("update_release_url_invalid");
    async function download(path: string, max: number): Promise<Buffer> {
      const response = await request(`${base.replace(/\/$/, "")}/${path}`, { redirect: "error", signal: AbortSignal.timeout(60000) });
      if (!response.ok || !response.body) refuse("update_download_failed");
      const reader = response.body.getReader();
      const chunks: Uint8Array[] = []; let size = 0;
      try {
        for (;;) { const part = await reader.read(); if (part.done) break; size += part.value.length; if (size > max) refuse("update_download_too_large"); chunks.push(part.value); }
      } finally { await reader.cancel(); }
      return Buffer.concat(chunks);
    }
    const version = await stage("download_latest", async () => {
      if (options.version) return options.version;
      const bytes = await download("latest.json", 16384), signature = await download("latest.json.sig", 64);
      pointer = verifyPointer(bytes, signature, await readFile(target + ".release-public.pem", "utf8"));
      if (previousPointer && pointerTime(pointer.issuedAt) < pointerTime(previousPointer.issuedAt)) refuse("update_pointer_stale");
      return pointer.version;
    });
    await stage("version", async () => checkVersion(previous.version, version, !!options.version, !!options.allowDowngrade));
    if (pointer && version === previous.version) {
      await stage("prepare", preparePointer);
      await stage("commit", () => commitPointer(pointer));
      alreadyCurrent = true; succeeded = true; installedVersion = version;
      return;
    }
    const artifact = `unbound-connector-linux-${process.arch === "arm64" ? "arm64" : process.arch === "x64" ? "x64" : "unsupported"}`;
    if (artifact.endsWith("unsupported")) refuse("update_arch_unsupported");
    const metadata = await stage("download_manifest", async () => ({ bytes: await download(`v${version}/manifest.json`, 16384), signature: await download(`v${version}/manifest.json.sig`, 64) }));
    const expected = await stage("verify_manifest", async () => verifyRelease(metadata.bytes, metadata.signature, await readFile(target + ".release-public.pem", "utf8"), version, artifact));
    const binary = await stage("download_binary", () => download(`v${version}/${artifact}`, expected.size));
    await stage("verify_binary", async () => verifyBinary(binary, expected));
    const authority = previous.bindings.map(b => ({ id: b.id, ...(b.pairing ? { pairing: { state: b.pairing.state, devices: b.pairing.devices } } : {}) }));
    const pending: PendingUpdate = { version, sha256: expected.sha256, previousSha256: sha256(await readFile(target)), authority, ...(pointer ? { pointer } : {}) };
    stagePath = join(dirname(target), `.unbound-update-${randomUUID()}`);
    await stage("prepare", async () => {
      const file = await open(stagePath!, "wx", 0o700);
      try { await file.writeFile(binary); await file.chown(info.uid, info.gid); await file.chmod(info.mode & 0o777); await file.sync(); }
      finally { await file.close(); }
      const reported = await checked([stagePath!, "version"]);
      if (reported.trim() !== `unbound-connector ${version}`) refuse("update_binary_version_mismatch");
      // Run the candidate's doctor against the existing installation before
      // making any executable change. It must accept the current config/data.
      await checked(asOwner(stagePath!, ["doctor", ...configArgs]));
      await preparePointer();
      // Persist the expected installed and backup identities before replacement.
      // Neither a stale backup nor an unrelated healthy binary is recoverable
      // finalization merely because it reports the same version.
      const bytes = JSON.stringify(pending) + "\n";
      const record = await open(pendingPath, "wx", 0o600); ownsPending = true;
      try { await record.writeFile(bytes); await record.sync(); }
      finally { await record.close(); }
      await syncDirectory(target);
    });
    // Downloads and candidate checks can take minutes. Recheck immediately
    // before the swap/restart so a newly active turn/pairing defers this run.
    const latestState = await stage("activity", status);
    if (busy(latestState)) { defer(); return; }
    prior = backupPath;
    try {
      await stage("replace", async () => {
        const current = await lstat(target);
        if (current.ino !== info.ino || current.dev !== info.dev) refuse("update_install_changed");
        await link(target, prior!); ownsBackup = true;
        await syncDirectory(target);
        await rename(stagePath!, target); replaced = true;
        await syncDirectory(target);
      });
      await stage("restart", async () => { await checked([...ctl, "restart", "unbound-connector.service"]); });
      await stage("health", () => healthy(version, previous.bindings));
    } catch (error) {
      if (!replaced) throw error;
      await stage("rollback", async () => {
        retainBackup = true;
        await rename(prior!, target); replaced = false;
        await syncDirectory(target);
        await checked([...ctl, "reset-failed", "unbound-connector.service"]);
        await checked([...ctl, "restart", "unbound-connector.service"]);
        await healthy(previous.version, previous.bindings);
        retainBackup = false;
        rollback = "ok";
        out("Update failed. Previous binary restored and service is healthy. Pairing was kept.");
      });
      throw error;
    }
    await finalize(pending);
    succeeded = true; installedVersion = version;
  } catch (error) {
    const timedOut = error instanceof CliError && error.errorCode?.endsWith("_timed_out");
    outcome = timedOut ? "timed_out" : "failed";
    errorCode = error instanceof CliError ? error.errorCode ?? "update_failed" : "update_failed";
    event("operation", timedOut ? "timed_out" : "failed", error instanceof CliError ? error.errorCode ?? "update_failed" : "update_failed");
    throw error;
  } finally {
    let cleanupWarning = false;
    if (!lock && resultWritable) {
      // Preflight failures (notably a missing release pin) are status-worthy,
      // but must never overwrite a concurrent updater's result.
      try { lock = await acquireUpdateLock(target + ".update-lock"); }
      catch (error) { event("result", "degraded", (error as NodeJS.ErrnoException).code === "EWOULDBLOCK" ? "update_result_busy" : "update_result_write_failed"); }
    }
    if (succeeded) outcome = alreadyCurrent ? "already_current" : "ok";
    // Publish while still holding the lock, so an older run cannot overwrite
    // the next invocation's started/terminal result after releasing ownership.
    if (lock) {
      try { await atomicOwnedFile(target + ".update-result.json", JSON.stringify(result()) + "\n"); }
      catch (error) { event("result", "degraded", "update_result_write_failed"); }
    }
    try { await stage("cleanup", async () => {
      try {
        if (stagePath) await remove(stagePath);
        if (unitStage) await remove(unitStage);
        if (!replaced && !retainBackup) {
          if (pointerStage) await remove(pointerStage);
          if (ownsPending) await remove(pendingPath);
        }
        // A failed rollback leaves recovery material for the operator.
        if (prior && ownsBackup && !replaced && !retainBackup) await remove(prior);
      } finally { await lock?.close(); }
    }); } catch (error) {
      // The cleanup stage already reports its stable code. A healthy service
      // stays successful, and a primary failure keeps its original exit code.
      cleanupWarning = true;
      out("Update cleanup warning: inspect leftover update files before retrying.");
    }
    if (succeeded) {
      outcome = alreadyCurrent ? "already_current" : "ok";
      event("operation", alreadyCurrent ? "already_current" : "ok", undefined, { cleanupWarning, finalizationWarning });
      out(alreadyCurrent ? `already at ${installedVersion} (pointer issued ${pointer!.issuedAt})` : `Updated to ${installedVersion}. Service is healthy; config, data and pairing were kept.`);
    }
  }
}

export async function update(args: Arguments, path: string, out: (line: string) => void, home = homedir(), run: Execute = executeUpdate): Promise<void> {
  const system = args.system || path === defaultPaths(true).config || path === cloudConfig;
  const target = system ? "/usr/local/bin/unbound-connector" : join(home, ".local/bin/unbound-connector");
  await updateInstalled({ target, system, config: path, unit: defaultPaths(system, home).unit, out, run,
    automatic: !!args.automatic,
    ...(args.releaseVersion ? { version: args.releaseVersion } : {}), allowDowngrade: !!args.allowDowngrade,
    ...(process.env.CONNECTOR_RELEASE_BASE_URL ? { base: process.env.CONNECTOR_RELEASE_BASE_URL } : {}) });
}
