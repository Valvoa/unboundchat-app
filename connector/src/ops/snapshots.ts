// SPDX-License-Identifier: MIT
import { Database, constants as sqlite } from "bun:sqlite";
import { createHash, randomUUID } from "node:crypto";
import { constants } from "node:fs";
import { lstat, mkdir, open, readdir, rename, rm } from "node:fs/promises";
import { pathToFileURL } from "node:url";
import { dirname, join, relative, resolve } from "node:path";
import { childPath, fileBytes, line, lines, OpsError, privateDirectory, requireOps, safePath, syncDirectory, token,
  type ByteStream, type OpsLog } from "./common";
import type { BackupCipher } from "./cipher";
import type { BackupStore } from "./backup-store";

export interface SnapshotRoot { id: string; path: string }
export interface SnapshotScope {
  /** One profile per portable backup. Multi-profile snapshots are local rollback only. */
  bindingId: string;
  dataFormat: number;
  purpose: "portable" | "rollback";
  /** A profile-only, credential-free export for portable backups; never a live shared DB. */
  connectorState: string;
  agentHomes: readonly SnapshotRoot[];
}
export interface SnapshotBoundary {
  /** Stop new writes, join outstanding writes, checkpoint/close databases and keep paused until fn settles. */
  withPaused<T>(bindingId: string, fn: () => Promise<T>): Promise<T>;
}
export interface SnapshotInfo { id: string; bindingId: string; dataFormat: number; purpose: SnapshotScope["purpose"]; roots: string[] }
export interface SnapshotLimits { bytes: number; files: number }
const defaults: SnapshotLimits = { bytes: 4 * 1024 ** 3, files: 100000 };
export function snapshotRoots(scope: SnapshotScope): SnapshotRoot[] {
  requireOps(token(scope.bindingId) && Number.isSafeInteger(scope.dataFormat) && scope.dataFormat > 0 &&
    ["portable", "rollback"].includes(scope.purpose), "snapshot_scope_invalid");
  const roots = [{ id: "connector", path: scope.connectorState }, ...scope.agentHomes];
  requireOps(roots.length <= 101 && new Set(roots.map(r => r.id)).size === roots.length && roots.every(r => token(r.id)), "snapshot_scope_invalid");
  return roots;
}
export async function validateRoots(roots: readonly SnapshotRoot[]): Promise<void> {
  const paths: string[] = [];
  for (const root of roots) {
    const path = await safePath(root.path), info = await lstat(path);
    requireOps(info.isDirectory(), "snapshot_scope_invalid");
    requireOps((info.mode & 0o7000) === 0, "snapshot_special_mode_refused");
    for (const prior of paths) {
      const a = relative(prior, path), b = relative(path, prior);
      requireOps(a !== "" && (a.startsWith("../") || a === "..") && (b.startsWith("../") || b === ".."), "snapshot_roots_overlap");
    }
    paths.push(path);
  }
}
/** The paused boundary must close/checkpoint databases before traversal. A live
 * r6 offer keeps erasure capacity reserved: refuse a recoverable copy of that
 * database rather than archiving its bearer/HPKE secrets under a backup key. */
async function checkPairingBackup(path: string): Promise<void> {
  requireOps(!/-(?:wal|shm|journal)$/.test(path), "backup_database_not_quiescent");
  const handle = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW);
  const header = Buffer.alloc(16);
  try { await handle.read(header, 0, 16, 0); } finally { await handle.close(); }
  if (!header.equals(Buffer.from("SQLite format 3\0"))) return;
  // SnapshotBoundary guarantees a closed/checkpointed source. Immutable URI
  // mode also disables WAL/SHM creation: readonly alone still creates them for
  // a WAL-mode database and poisons the next snapshot. Encode path metacharacters.
  const db = new Database(pathToFileURL(path).href + "?immutable=1",
    sqlite.SQLITE_OPEN_READONLY | sqlite.SQLITE_OPEN_URI);
  try {
    if (db.query("SELECT 1 FROM sqlite_master WHERE type='table' AND name='e2e_reservations'").get())
      requireOps(!db.query("SELECT 1 FROM e2e_reservations LIMIT 1").get(), "backup_pairing_pending");
  } finally { db.close(true); }
}
async function* archive(scope: SnapshotScope, limits: SnapshotLimits): ByteStream {
  const roots = snapshotRoots(scope); await validateRoots(roots);
  yield line({ type: "header", schema: 1, bindingId: scope.bindingId, dataFormat: scope.dataFormat, purpose: scope.purpose, roots: roots.map(r => r.id) });
  let files = 0, bytes = 0;
  async function* walk(root: string, dir: string, id: string): ByteStream {
    for (const entry of (await readdir(dir)).sort()) {
      const path = join(dir, entry), name = relative(root, path).split("\\").join("/");
      childPath(root, name);
      const stat = await lstat(path);
      requireOps(!stat.isSymbolicLink(), "snapshot_link_refused");
      requireOps((stat.mode & 0o7000) === 0, "snapshot_special_mode_refused");
      files++; requireOps(files <= limits.files, "archive_limit");
      if (stat.isDirectory()) { yield line({ type: "directory", root: id, path: name }); yield* walk(root, path, id); }
      else {
        requireOps(stat.isFile() && stat.nlink === 1, "snapshot_special_file_refused");
        if (id === "connector") await checkPairingBackup(path);
        yield line({ type: "file", root: id, path: name, size: stat.size, ownerExecutable: (stat.mode & 0o100) !== 0 });
        const hash = createHash("sha256"); let size = 0;
        for await (const data of fileBytes(path)) {
          size += data.length; bytes += data.length; requireOps(bytes <= limits.bytes && size <= stat.size, "archive_limit");
          hash.update(data); yield line({ type: "data", bytes: Buffer.from(data).toString("base64") });
        }
        requireOps(size === stat.size, "snapshot_changed");
        yield line({ type: "endFile", sha256: hash.digest("hex") });
      }
    }
  }
  for (const root of roots) yield* walk(resolve(root.path), resolve(root.path), root.id);
  yield line({ type: "complete", files, bytes });
}
export class LocalSnapshots {
  private readonly limits: SnapshotLimits;
  constructor(private readonly store: BackupStore, private readonly cipher: BackupCipher,
    private readonly log?: OpsLog, limits: Partial<SnapshotLimits> = {}) { this.limits = { ...defaults, ...limits }; }
  get localStoreDirectory(): string | undefined { return this.store.localDirectory; }
  async capture(scope: SnapshotScope, boundary: SnapshotBoundary): Promise<SnapshotInfo> {
    try {
      return await boundary.withPaused(scope.bindingId, async () => {
        if (this.store.localDirectory) {
          for (const root of snapshotRoots(scope)) {
            const rel = relative(resolve(root.path), resolve(this.store.localDirectory));
            requireOps(rel === ".." || rel.startsWith("../"), "backup_directory_overlap");
          }
        }
        const id = await this.store.put(this.cipher.encrypt(archive(scope, this.limits)));
        const info = { id, bindingId: scope.bindingId, dataFormat: scope.dataFormat, purpose: scope.purpose, roots: snapshotRoots(scope).map(r => r.id) };
        // Re-read, authenticate and parse the committed object before an update may use it.
        await this.verify(info); this.log?.("backup.ok"); return info;
      });
    } catch (error) {
      if (error instanceof OpsError && ["backup_pairing_pending", "backup_database_not_quiescent"].includes(error.code)) this.log?.("backup.blocked");
      this.log?.("backup.failed"); throw new OpsError("backup_failed");
    }
  }
  async verify(info: SnapshotInfo): Promise<void> { await this.read(info); }
  /** Target must not exist. All content stays in a private staging tree until verified. */
  async restore(info: SnapshotInfo, target: string): Promise<void> {
    const absolute = resolve(target), parent = await safePath(dirname(absolute));
    try { await lstat(absolute); throw new OpsError("restore_target_exists"); }
    catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
    const stage = join(parent, ".restore-" + randomUUID());
    await mkdir(stage, { mode: 0o700 });
    try {
      await this.read(info, stage);
      // Recheck before publish; callers own this parent and must serialize restores.
      try { await lstat(absolute); throw new OpsError("restore_target_exists"); }
      catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
      await rename(stage, absolute); await syncDirectory(parent); this.log?.("restore.ok");
    } catch { this.log?.("restore.failed"); throw new OpsError("restore_failed"); }
    finally { await rm(stage, { recursive: true, force: true }); }
  }
  private async read(info: SnapshotInfo, target?: string): Promise<void> {
    let header = false, complete = false, count = 0, total = 0;
    let current: { handle?: Awaited<ReturnType<typeof open>>; size: number; bytes: number; ownerExecutable: boolean; hash: ReturnType<typeof createHash> } | undefined;
    const seen = new Set<string>(), directories = new Set<string>();
    try {
      for await (const raw of lines(this.cipher.decrypt(this.store.get(info.id)))) {
        const record = JSON.parse(raw);
        requireOps(!complete, "archive_trailing_data");
        if (!header) {
          requireOps(record.type === "header" && record.schema === 1 && record.bindingId === info.bindingId && record.dataFormat === info.dataFormat &&
            record.purpose === info.purpose && JSON.stringify(record.roots) === JSON.stringify(info.roots) && info.roots.length > 0 &&
            info.roots.length <= 101 && new Set(info.roots).size === info.roots.length && info.roots.every(token), "archive_header_invalid");
          for (const root of info.roots) {
            if (target) await mkdir(childPath(target, root), { mode: 0o700 });
            directories.add(root);
          }
          header = true; continue;
        }
        if (record.type === "directory" || record.type === "file") {
          requireOps(!current && info.roots.includes(record.root), "archive_order_invalid");
          childPath("/", record.path);
          const key = `${record.root}/${record.path}`;
          requireOps(!seen.has(key) && directories.has(dirname(key)) && ++count <= this.limits.files, "archive_path_invalid"); seen.add(key);
          if (record.type === "directory") {
            directories.add(key); if (target) await mkdir(childPath(target, key), { mode: 0o700 });
          } else {
            requireOps(Number.isSafeInteger(record.size) && record.size >= 0 && record.size <= this.limits.bytes, "archive_limit");
            // Older private archives omit this flag and retain data-only mode.
            requireOps(record.ownerExecutable === undefined || typeof record.ownerExecutable === "boolean", "archive_mode_invalid");
            current = { size: record.size, bytes: 0, ownerExecutable: record.ownerExecutable === true, hash: createHash("sha256"),
              ...(target ? { handle: await open(childPath(target, key), constants.O_WRONLY | constants.O_CREAT | constants.O_EXCL | constants.O_NOFOLLOW, 0o600) } : {}) };
          }
        } else if (record.type === "data") {
          requireOps(current && typeof record.bytes === "string" && record.bytes.length <= 87384 && /^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/.test(record.bytes), "archive_data_invalid");
          const bytes = Buffer.from(record.bytes, "base64"); current.bytes += bytes.length; total += bytes.length;
          requireOps(current.bytes <= current.size && total <= this.limits.bytes, "archive_limit"); current.hash.update(bytes);
          if (current.handle) await current.handle.writeFile(bytes);
        } else if (record.type === "endFile") {
          requireOps(current && current.size === current.bytes && current.hash.digest("hex") === record.sha256, "archive_hash_invalid");
          if (current.handle) {
            if (current.ownerExecutable) await current.handle.chmod(0o700);
            await current.handle.sync(); await current.handle.close();
          }
          current = undefined;
        } else {
          requireOps(record.type === "complete" && !current && record.files === count && record.bytes === total, "archive_incomplete"); complete = true;
        }
      }
      requireOps(header && complete && !current, "archive_truncated");
      if (target) {
        for (const directory of [...directories].reverse()) await syncDirectory(childPath(target, directory));
        await syncDirectory(target);
      }
    } finally { if (current?.handle) await current.handle.close(); }
  }
}
