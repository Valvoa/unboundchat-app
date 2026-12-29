// SPDX-License-Identifier: MIT
import { randomUUID, type KeyObject } from "node:crypto";
import { constants } from "node:fs";
import { cp, lstat, open, readFile, readdir, rename, rm, statfs } from "node:fs/promises";
import { dirname, join, relative, resolve } from "node:path";
import { atomicJson, childPath, fileBytes, OpsError, privateDirectory, requireOps, safePath, syncDirectory, syncTree, type OpsLog } from "./common";
import { verifyManifest, type SignedManifest, type TestedPair } from "./manifest";
import { LocalSlots, type InstalledSlot } from "./slots";
import { LocalSnapshots, snapshotRoots, validateRoots, type SnapshotInfo, type SnapshotScope } from "./snapshots";

export type PostCheck = "handshake" | "profile_routing" | "media" | "durable_delivery";
export type CheckResult = "ok" | "failed" | "unknown";
export interface UpdateRuntime {
  /** Must cover EVERY profile sharing the process, not just the requester's binding. */
  authorizeMaintenance(bindings: readonly string[]): Promise<boolean>;
  /** Close admission, drain/join work, checkpoint and close connector AND agent writers. Do not erase queues/ACKs. */
  drain(): Promise<void>;
  /** Start the exact local slot, under maintenance admission, including any local data migration. */
  start(slot: InstalledSlot): Promise<void>;
  check(check: PostCheck): Promise<CheckResult>;
  /** Must join all work and prove all file/database handles closed, including unknown probes. */
  stop(): Promise<void>;
  /** Idempotently release maintenance admission after a successful start or completed rollback. */
  resume(): Promise<void>;
}
export interface SafetyFile { root: string; path: string }
export interface UpdatePlan {
  scope: SnapshotScope;
  /** All profiles sharing connector/agent roots, taken from trusted local config. */
  affectedBindings: readonly string[];
  /** Byte-preserved across rollback: delivery.sqlite and each agent's action/dedup ledger.
   * The runtime must close/checkpoint these; the signed pair must retain their format.
   */
  safetyFiles: readonly SafetyFile[];
}
interface Swap { root: string; live: string; stage: string; prior: string }
interface Journal {
  schema: 1; phase: "prepared" | "checking" | "rollback" | "commit_resume" | "rollback_resume" | "committed" | "rolled_back";
  previous: InstalledSlot; candidate?: InstalledSlot; snapshot: SnapshotInfo; plan: UpdatePlan; swaps: Swap[];
}
export interface UpdateOutcome { outcome: "updated" | "rolled_back"; reason?: "postcheck_failed" | "postcheck_unknown" | "update_failed" }
export class SafeUpdateEngine {
  private busy = false;
  constructor(private readonly options: {
    directory: string; slots: LocalSlots; snapshots: LocalSnapshots; runtime: UpdateRuntime; publicKey: KeyObject; plan: UpdatePlan;
    platform?: { os: string; arch: string }; availableBytes?: (path: string) => Promise<number>; now?: () => number; log?: OpsLog;
  }) {}
  async apply(request: { ownerOptIn: boolean; manifest: SignedManifest; pairId: string; artifact: string }): Promise<UpdateOutcome> {
    return this.exclusive(async root => {
      let journal: Journal | undefined;
      let drained = false;
      let previous: InstalledSlot | undefined;
      try {
        requireOps(request.ownerOptIn === true, "update_opt_in_required");
        await this.noPending(root);
        const minimum = await this.revision(root);
        const manifest = verifyManifest(request.manifest, this.options.publicKey, this.options.now?.() ?? Date.now(), minimum);
        // Freeze a fresh canonical copy. Callers cannot mutate the authorized pair while we await I/O.
        const pair = manifest.pairs.find(p => p.id === request.pairId); requireOps(pair, "update_pair_not_tested");
        await atomicJson(join(root, "manifest-revision.json"), manifest.revision);
        previous = await this.options.slots.active();
        const plan = structuredClone(this.options.plan);
        await this.preflight(root, previous.pair, pair, plan);
        requireOps(await this.options.runtime.authorizeMaintenance(plan.affectedBindings), "update_maintenance_rights");
        // Persisting a prepared journal comes before candidate startup or any data migration.
        await this.options.runtime.drain();
        drained = true;
        await this.closedSafetyFiles(plan);
        const snapshot = await this.options.snapshots.capture(plan.scope, { withPaused: async (_binding, fn) => fn() });
        journal = { schema: 1, phase: "prepared", previous, snapshot, plan, swaps: [] };
        await this.save(root, journal);
        journal.candidate = await this.options.slots.install(pair, request.artifact);
        journal.phase = "checking"; await this.save(root, journal);
        await this.options.slots.switchTo(journal.candidate);
        await this.options.runtime.start(journal.candidate);
        for (const check of ["handshake", "profile_routing", "media", "durable_delivery"] as const) {
          const result = await this.options.runtime.check(check);
          if (result !== "ok") {
            await this.rollback(root, journal);
            return { outcome: "rolled_back", reason: result === "unknown" ? "postcheck_unknown" : "postcheck_failed" };
          }
        }
        journal.phase = "commit_resume"; await this.save(root, journal);
        await this.release(root, journal); return { outcome: "updated" };
      } catch (error) {
        // Checked/restored data is already authoritative. A failed release must
        // never rerun migrations or restore an older snapshot over that data.
        if (journal && ["commit_resume", "rollback_resume"].includes(journal.phase)) {
          this.options.log?.("update.recovery_required"); throw new OpsError("update_recovery_required");
        }
        if (journal && !["committed", "rolled_back"].includes(journal.phase)) {
          try { await this.rollback(root, journal); return { outcome: "rolled_back", reason: "update_failed" }; }
          catch { this.options.log?.("update.recovery_required"); throw new OpsError("update_recovery_required"); }
        }
        if (drained && !journal && previous) {
          // Capture failed before any candidate could run. Re-open the unchanged old slot.
          try { await this.options.runtime.start(previous); await this.options.runtime.resume(); }
          catch { this.options.log?.("update.recovery_required"); throw new OpsError("update_recovery_required"); }
        }
        this.options.log?.("update.blocked");
        throw error instanceof OpsError ? error : new OpsError("update_blocked");
      }
    });
  }
  /** Call before normal startup. A leftover lock is deliberately NOT stolen. */
  async recover(): Promise<"none" | "updated" | "rolled_back"> {
    return this.exclusive(async root => {
      const journal = await this.load(root);
      if (!journal || ["committed", "rolled_back"].includes(journal.phase)) return "none";
      try {
        requireOps(await this.options.runtime.authorizeMaintenance(journal.plan.affectedBindings), "update_maintenance_rights");
        if (["commit_resume", "rollback_resume"].includes(journal.phase)) {
          const outcome = journal.phase === "commit_resume" ? "updated" : "rolled_back";
          await this.release(root, journal); return outcome;
        }
        await this.options.runtime.drain(); await this.rollback(root, journal); return "rolled_back";
      } catch { this.options.log?.("update.recovery_required"); throw new OpsError("update_recovery_required"); }
    });
  }
  private async preflight(root: string, previous: TestedPair, pair: TestedPair, plan: UpdatePlan): Promise<void> {
    const platform = this.options.platform ?? { os: process.platform, arch: process.arch };
    requireOps(pair.os === platform.os && pair.arch === platform.arch, "update_platform");
    requireOps(pair.agentKind === previous.agentKind && pair.fromDataFormats.includes(plan.scope.dataFormat) &&
      previous.dataFormat === plan.scope.dataFormat && pair.deliveryFormat === previous.deliveryFormat, "update_data_format");
    requireOps(plan.scope.purpose === "rollback" && plan.affectedBindings.length > 0 && plan.affectedBindings.includes(plan.scope.bindingId), "update_scope_invalid");
    const roots = snapshotRoots(plan.scope); await validateRoots(roots);
    // The ops journal, slots and ciphertext store must live outside snapshotted roots.
    for (const source of roots) {
      for (const dir of [root, resolve(this.options.slots.directory), ...(this.options.snapshots.localStoreDirectory ? [resolve(this.options.snapshots.localStoreDirectory)] : [])]) {
        const rel = relative(resolve(source.path), dir); requireOps(rel === ".." || rel.startsWith("../"), "update_directory_overlap");
        const inverse = relative(dir, resolve(source.path)); requireOps(inverse === ".." || inverse.startsWith("../"), "update_directory_overlap");
      }
    }
    requireOps(plan.safetyFiles.some(f => f.root === "connector" && f.path === "delivery.sqlite") &&
      roots.every(r => plan.safetyFiles.some(f => f.root === r.id)), "update_safety_state_required");
    for (const file of plan.safetyFiles) {
      const source = roots.find(r => r.id === file.root); requireOps(source, "update_safety_state_required");
      const path = childPath(source.path, file.path); await safePath(path);
      const stat = await lstat(path); requireOps(stat.isFile() && stat.nlink === 1, "update_safety_state_required");
    }
    let bytes = pair.artifactBytes;
    const size = async (path: string): Promise<number> => {
      const info = await lstat(path); requireOps(!info.isSymbolicLink(), "unsafe_path");
      if (info.isDirectory()) {
        let n = 0;
        for (const entry of await readdir(path)) n += await size(join(path, entry));
        return n;
      }
      // The local control socket is removed by drain. Capture still refuses any
      // socket left behind; it must never be silently omitted from a snapshot.
      if (info.isSocket()) return 0;
      requireOps(info.isFile() && info.nlink === 1, "snapshot_special_file_refused"); return info.size;
    };
    for (const source of roots) bytes += await size(source.path);
    // Capture + verified staging + old tree + safety copies, with encryption overhead and reserve.
    const needed = bytes * 5 + 16 * 1024 * 1024;
    const available = this.options.availableBytes ?? (async (path: string) => { const fs = await statfs(path); return fs.bavail * fs.bsize; });
    const storage = this.options.snapshots.localStoreDirectory;
    const backupDisk = storage ? await this.exists(storage) ? storage : dirname(resolve(storage)) : undefined;
    for (const path of [root, this.options.slots.directory, ...roots.map(r => r.path), ...(backupDisk ? [backupDisk] : [])]) requireOps(await available(path) >= needed, "update_disk_space");
  }
  private async rollback(root: string, journal: Journal): Promise<void> {
    // Stop/join FIRST. A timed-out probe is unknown, never permission to rename live data.
    await this.options.runtime.stop();
    // In a partially completed swap, a root may temporarily live at its prior path.
    if (!journal.swaps.length) await this.closedSafetyFiles(journal.plan);
    journal.phase = "rollback"; await this.save(root, journal);
    if (!journal.swaps.length) {
      const restored = join(root, "restore-" + randomUUID());
      await this.options.snapshots.restore(journal.snapshot, restored);
      const roots = snapshotRoots(journal.plan.scope), swaps: Swap[] = [];
      for (const source of roots) {
        const parent = dirname(resolve(source.path)); await safePath(parent);
        const suffix = randomUUID();
        const swap = { root: source.id, live: resolve(source.path), stage: join(parent, ".update-stage-" + suffix), prior: join(parent, ".update-prior-" + suffix) };
        await cp(join(restored, source.id), swap.stage, { recursive: true, errorOnExist: true, force: false });
        // Keep the complete latest delivery DB (receipts, events, ACKs, counters), plus agent dedup journals.
        for (const file of journal.plan.safetyFiles.filter(f => f.root === source.id)) {
          const live = childPath(source.path, file.path), target = childPath(swap.stage, file.path);
          const output = await open(target, constants.O_WRONLY | constants.O_TRUNC | constants.O_NOFOLLOW);
          try { for await (const bytes of fileBytes(live)) await output.writeFile(bytes); await output.sync(); }
          finally { await output.close(); }
        }
        await syncTree(swap.stage); await syncDirectory(parent);
        swaps.push(swap);
      }
      journal.swaps = swaps; await this.save(root, journal);
      await rm(restored, { recursive: true });
    }
    // Persist all paths before the first rename. Recovery can finish any partial multi-root swap.
    for (const swap of journal.swaps) {
      if (await this.exists(swap.stage)) {
        if (await this.exists(swap.live)) {
          requireOps(!await this.exists(swap.prior), "update_recovery_conflict"); await rename(swap.live, swap.prior); await syncDirectory(dirname(swap.live));
        }
        await rename(swap.stage, swap.live); await syncDirectory(dirname(swap.live));
      } else requireOps(await this.exists(swap.live) && await this.exists(swap.prior), "update_recovery_conflict");
    }
    await this.options.slots.switchTo(journal.previous); await this.options.runtime.start(journal.previous);
    journal.phase = "rollback_resume"; await this.save(root, journal);
    await this.release(root, journal);
    // Prior trees and the encrypted snapshot stay until explicit owner cleanup.
  }
  private async release(root: string, journal: Journal): Promise<void> {
    const committed = journal.phase === "commit_resume";
    // resume is an idempotent admission release, including after a crash between
    // its ACK and this save. The pending phase retains the selected slot/data.
    this.options.log?.(committed ? "update.commit_resume" : "update.rollback_resume");
    await this.options.runtime.resume();
    const phase = committed ? "committed" : "rolled_back";
    await this.save(root, { ...journal, phase }); journal.phase = phase;
    this.options.log?.(committed ? "update.ok" : "update.rolled_back");
  }
  private async closedSafetyFiles(plan: UpdatePlan): Promise<void> {
    const roots = snapshotRoots(plan.scope);
    for (const file of plan.safetyFiles) {
      const root = roots.find(r => r.id === file.root); requireOps(root, "update_safety_state_required");
      const path = childPath(root.path, file.path); await safePath(path);
      // Never pair a post-check main database with a snapshot's older WAL.
      if (path.endsWith(".sqlite") || path.endsWith(".db")) {
        for (const suffix of ["-wal", "-journal"]) {
          if (await this.exists(path + suffix)) requireOps((await lstat(path + suffix)).size === 0, "update_database_not_closed");
        }
      }
    }
  }
  private async exists(path: string): Promise<boolean> {
    try { await lstat(path); return true; } catch (error) { if ((error as NodeJS.ErrnoException).code === "ENOENT") return false; throw error; }
  }
  private async save(root: string, journal: Journal): Promise<void> { await atomicJson(join(root, "update.json"), journal); }
  private async load(root: string): Promise<Journal | undefined> {
    const path = join(root, "update.json");
    if (!await this.exists(path)) return undefined;
    await safePath(path); const journal = JSON.parse(await readFile(path, "utf8")) as Journal;
    requireOps(journal.schema === 1 && ["prepared", "checking", "rollback", "commit_resume", "rollback_resume", "committed", "rolled_back"].includes(journal.phase), "update_journal_invalid");
    // This is a local private journal, never input from a manifest or remote request.
    requireOps(JSON.stringify(journal.plan) === JSON.stringify(this.options.plan), "update_journal_scope");
    const roots = snapshotRoots(journal.plan.scope);
    requireOps(journal.snapshot.purpose === "rollback" && journal.snapshot.bindingId === journal.plan.scope.bindingId &&
      journal.snapshot.dataFormat === journal.plan.scope.dataFormat && Array.isArray(journal.swaps) &&
      (journal.swaps.length === 0 || journal.swaps.length === roots.length) && new Set(journal.swaps.map(s => s.root)).size === journal.swaps.length, "update_journal_invalid");
    for (const swap of journal.swaps) {
      const source = roots.find(r => r.id === swap.root); requireOps(source && swap.live === resolve(source.path), "update_journal_invalid");
      const parent = dirname(swap.live);
      requireOps(dirname(swap.stage) === parent && dirname(swap.prior) === parent &&
        /^\.update-stage-[a-f0-9-]{36}$/.test(relative(parent, swap.stage)) &&
        /^\.update-prior-[a-f0-9-]{36}$/.test(relative(parent, swap.prior)), "update_journal_invalid");
    }
    return journal;
  }
  private async noPending(root: string): Promise<void> {
    const journal = await this.load(root); requireOps(!journal || ["committed", "rolled_back"].includes(journal.phase), "update_recovery_required");
  }
  private async revision(root: string): Promise<number> {
    const path = join(root, "manifest-revision.json"); if (!await this.exists(path)) return 0;
    await safePath(path); const value = JSON.parse(await readFile(path, "utf8"));
    requireOps(Number.isSafeInteger(value) && value > 0, "manifest_revision_invalid"); return value;
  }
  private async exclusive<T>(fn: (root: string) => Promise<T>): Promise<T> {
    requireOps(!this.busy, "update_busy"); this.busy = true;
    let lock: Awaited<ReturnType<typeof open>> | undefined;
    let root: string | undefined;
    try {
      root = await privateDirectory(this.options.directory);
      // Cross-process lock. On process death, operator proves it is stopped before removing the lock.
      lock = await open(join(root, "update.lock"), constants.O_WRONLY | constants.O_CREAT | constants.O_EXCL | constants.O_NOFOLLOW, 0o600);
      await lock.writeFile(String(process.pid)); await lock.sync(); return await fn(root);
    } finally {
      if (lock) { await lock.close(); await rm(join(root!, "update.lock")); }
      this.busy = false;
    }
  }
}
