// SPDX-License-Identifier: MIT
import { afterEach, expect, test } from "bun:test";
import { Database } from "bun:sqlite";
import { createHash, randomBytes } from "node:crypto";
import { chmod, lstat, mkdir, readFile, readdir, symlink, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { DeliveryStore } from "../../src/core/store";
import { LocalBackupStore } from "../../src/ops/backup-store";
import { TestBackupCipher } from "../../src/ops/cipher";
import { LocalSnapshots, type SnapshotScope } from "../../src/ops/snapshots";
import { line, type ByteStream } from "../../src/ops/common";
import { cleanup, temp } from "./fixtures";
afterEach(cleanup);

async function fixture() {
  const root = await temp(), connector = join(root, "profile-export"), home = join(root, "home");
  await mkdir(connector); await mkdir(home); await mkdir(join(home, "empty"));
  await writeFile(join(connector, "state"), "exported connector state");
  const canary = "PRIVATE_AGENT_HOME_CANARY";
  await writeFile(join(home, "sessions"), canary.repeat(12000)); await writeFile(join(home, "zero"), "");
  const logs: string[] = [], store = new LocalBackupStore(join(root, "backups"));
  const cipher = new TestBackupCipher(randomBytes(32));
  const snapshots = new LocalSnapshots(store, cipher, code => logs.push(code));
  const scope: SnapshotScope = { bindingId: "b1", purpose: "portable", dataFormat: 1, connectorState: connector, agentHomes: [{ id: "home", path: home }] };
  return { root, connector, home, canary, logs, store, cipher, snapshots, scope };
}
test("streamed encrypted snapshot restores onto a clean directory; logs and archive hide home content", async () => {
  const f = await fixture(); let paused = false;
  const info = await f.snapshots.capture(f.scope, { async withPaused(_id, fn) { paused = true; try { return await fn(); } finally { paused = false; } } });
  expect(paused).toBe(false);
  const encrypted = await readFile(join(f.root, "backups", info.id + ".ubbackup"));
  expect(encrypted.includes(Buffer.from(f.canary))).toBe(false);
  const target = join(f.root, "fresh"); await f.snapshots.restore(info, target);
  expect(await readFile(join(target, "home", "sessions"))).toEqual(await readFile(join(f.home, "sessions")));
  expect(await readFile(join(target, "connector", "state"), "utf8")).toBe("exported connector state");
  expect(await readdir(join(target, "home", "empty"))).toEqual([]);
  expect((await lstat(join(target, "home", "sessions"))).mode & 0o777).toBe(0o600);
  expect(f.logs.join(" ")).not.toContain(f.canary);
  await expect(f.snapshots.restore(info, target)).rejects.toThrow("restore_target_exists");
});
test("links cannot escape a profile; failures expose codes only", async () => {
  const f = await fixture(); await symlink(f.connector, join(f.home, "escape"));
  await expect(f.snapshots.capture(f.scope, { withPaused: async (_id, fn) => fn() })).rejects.toThrow("backup_failed");
  expect(await readdir(join(f.root, "backups"))).toEqual([]);
  expect(f.logs).toEqual(["backup.failed"]);
});
test("tamper, truncation and wrong key do not publish a restored directory", async () => {
  const f = await fixture(); const info = await f.snapshots.capture(f.scope, { withPaused: async (_id, fn) => fn() });
  const path = join(f.root, "backups", info.id + ".ubbackup"), bytes = await readFile(path);
  await writeFile(path, bytes.subarray(0, bytes.length - 80));
  const target = join(f.root, "fresh"); await expect(f.snapshots.restore(info, target)).rejects.toThrow("restore_failed");
  expect((await readdir(f.root)).includes("fresh")).toBe(false);
  expect((await readdir(f.root)).some(p => p.startsWith(".restore-"))).toBe(false);
  await writeFile(path, bytes);
  const wrong = new LocalSnapshots(f.store, new TestBackupCipher(randomBytes(32)));
  await expect(wrong.restore(info, target)).rejects.toThrow("restore_failed");
  const frames = bytes.toString("utf8").trim().split("\n");
  [frames[1], frames[2]] = [frames[2]!, frames[1]!]; await writeFile(path, frames.join("\n") + "\n");
  await expect(f.snapshots.restore(info, target)).rejects.toThrow("restore_failed");
});
test("even authenticated archive paths cannot traverse out of restore staging", async () => {
  const f = await fixture();
  async function* bad(): ByteStream {
    yield line({ type: "header", schema: 1, bindingId: "b1", dataFormat: 1, purpose: "portable", roots: ["connector", "home"] });
    yield line({ type: "file", root: "home", path: "../escaped", size: 0 });
  }
  const id = await f.store.put(f.cipher.encrypt(bad()));
  await expect(f.snapshots.restore({ id, bindingId: "b1", dataFormat: 1, purpose: "portable", roots: ["connector", "home"] }, join(f.root, "target"))).rejects.toThrow("restore_failed");
  expect((await readdir(f.root)).includes("escaped")).toBe(false);
});
test("backup limits refuse an oversized input and leave the last good object", async () => {
  const f = await fixture(); const info = await f.snapshots.capture(f.scope, { withPaused: async (_id, fn) => fn() });
  const limited = new LocalSnapshots(f.store, f.cipher, undefined, { bytes: 1 });
  await expect(limited.capture(f.scope, { withPaused: async (_id, fn) => fn() })).rejects.toThrow("backup_failed");
  expect(await readdir(join(f.root, "backups"))).toEqual([info.id + ".ubbackup"]);
});

for (const reserved of [false, true]) test(`WAL inspection leaves no sidecars across consecutive backups (reserved=${reserved})`, async () => {
  const f = await fixture(), path = join(f.connector, "state ?#%.sqlite");
  const db = new Database(path);
  try {
    db.exec("PRAGMA journal_mode=WAL; CREATE TABLE e2e_reservations(id TEXT PRIMARY KEY)");
    if (reserved) db.exec("INSERT INTO e2e_reservations VALUES('pending')");
    db.exec("PRAGMA wal_checkpoint(TRUNCATE)");
  } finally { db.close(); }
  const before = (await readdir(f.connector)).sort(), bytes = await readFile(path);
  for (let capture = 0; capture < 2; capture++) {
    const capturing = f.snapshots.capture(f.scope, { withPaused: async (_id, fn) => fn() });
    if (reserved) await expect(capturing).rejects.toThrow("backup_failed");
    else await expect(capturing).resolves.toHaveProperty("bindingId", "b1");
    expect((await readdir(f.connector)).sort()).toEqual(before);
    expect(await readFile(path)).toEqual(bytes);
  }
  expect(f.logs).toEqual(reserved ? ["backup.blocked", "backup.failed", "backup.blocked", "backup.failed"] : ["backup.ok", "backup.ok"]);
});

test("closed delivery stores release uncached statements before snapshot traversal", async () => {
  const f = await fixture(), core = new DeliveryStore(f.connector);
  // Exceed Bun's query-cache limit and keep the statements alive deliberately;
  // close must release SQLite independently of garbage-collection timing.
  const statements = Array.from({ length: Database.MAX_QUERY_CACHE_SIZE + 2 }, (_, n) => core.db.query(`SELECT ${n}`));
  for (const statement of statements) statement.get();
  core.db.exec("PRAGMA wal_checkpoint(TRUNCATE)");
  core.close();
  expect((await readdir(f.connector)).filter(name => /-(wal|shm|journal)$/.test(name))).toEqual([]);
  for (const statement of statements) expect(() => statement.get()).toThrow();
  for (let capture = 0; capture < 2; capture++) await expect(f.snapshots.capture(f.scope, { withPaused: async (_id, fn) => fn() })).resolves.toHaveProperty("bindingId", "b1");
});

test("regression: snapshot restores owner execution while retaining private file modes", async () => {
  const f = await fixture();
  await writeFile(join(f.home, "tool"), "#!/bin/sh\nexit 0\n");
  await chmod(join(f.home, "tool"), 0o755);
  const info = await f.snapshots.capture(f.scope, { withPaused: async (_id, fn) => fn() });
  const target = join(f.root, "executable"); await f.snapshots.restore(info, target);
  expect((await lstat(join(target, "home/tool"))).mode & 0o7777).toBe(0o700);
  expect((await lstat(join(target, "home/sessions"))).mode & 0o7777).toBe(0o600);
  expect(f.logs).toEqual(["backup.ok", "restore.ok"]);
});

test.each([0o4700, 0o2700, 0o1700])("regression: snapshot refuses special mode bits %i with a diagnostic", async mode => {
  const f = await fixture();
  // Bun 1.3 masks special bits in chmod/chmodSync; use the host fixture tool
  // so the test actually presents a special-mode file to the reader.
  expect(Bun.spawnSync(["chmod", mode.toString(8), join(f.home, "zero")]).exitCode).toBe(0);
  expect((await lstat(join(f.home, "zero"))).mode & 0o7000).toBe(mode & 0o7000);
  await expect(f.snapshots.capture(f.scope, { withPaused: async (_id, fn) => fn() })).rejects.toThrow("backup_failed");
  expect(f.logs).toContain("backup.failed");
  expect(await readdir(join(f.root, "backups"))).toEqual([]);
});

for (const flag of [undefined, true, false, "unsafe", 0o4700]) test(`snapshot execute flag validates authenticated private records (${flag})`, async () => {
  const f = await fixture();
  async function* archive(): ByteStream {
    yield line({ type: "header", schema: 1, bindingId: "b1", dataFormat: 1, purpose: "portable", roots: ["home"] });
    yield line({ type: "file", root: "home", path: "tool", size: 0, ...(flag === undefined ? {} : { ownerExecutable: flag }) });
    yield line({ type: "endFile", sha256: createHash("sha256").digest("hex") });
    yield line({ type: "complete", files: 1, bytes: 0 });
  }
  const id = await f.store.put(f.cipher.encrypt(archive()));
  const info = { id, bindingId: "b1", dataFormat: 1, purpose: "portable" as const, roots: ["home"] }, target = join(f.root, "restored-mode");
  if (flag === undefined || typeof flag === "boolean") {
    await f.snapshots.restore(info, target);
    expect((await lstat(join(target, "home/tool"))).mode & 0o7777).toBe(flag === true ? 0o700 : 0o600);
  } else {
    await expect(f.snapshots.restore(info, target)).rejects.toThrow("restore_failed");
    expect(f.logs).toContain("restore.failed");
    expect((await readdir(f.root)).includes("restored-mode")).toBe(false);
  }
});
