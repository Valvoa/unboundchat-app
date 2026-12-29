// SPDX-License-Identifier: MIT
// E2EStore must arm its SQLite lock wait before any statement that can need a
// lock. Another process holds the lock: bun:sqlite is synchronous, so an
// in-process holder could never release while the constructor blocks. Both the
// holder and the opener are child processes driven by stdin/stdout lines.
import { afterEach, expect, test } from 'bun:test';
import { Database } from 'bun:sqlite';
import { mkdirSync, mkdtempSync, rmSync } from 'node:fs';
import { join, resolve } from 'node:path';

const scratch = resolve(import.meta.dir, '../../build/e2e-store-busy');
const storeModule = resolve(import.meta.dir, '../../src/e2e/store.ts');

// Rollback-journal file: BEGIN EXCLUSIVE blocks every reader, including the
// schema read a pragma needs. Any stdin input releases the lock.
const holderCode = `import { Database } from 'bun:sqlite';
const db = new Database(process.env.BUSY_DB);
db.exec('BEGIN EXCLUSIVE'); process.stdout.write('locked\\n');
for await (const chunk of Bun.stdin.stream()) break;
db.exec('COMMIT'); db.close(); process.stdout.write('released\\n');`;

// Proves the lock is held (a no-wait probe fails), says so, then constructs.
const openerCode = `import { Database } from 'bun:sqlite';
import { E2EStore } from ${JSON.stringify(storeModule)};
const path = process.env.BUSY_DB, probe = new Database(path);
try { probe.query('SELECT count(*) FROM sqlite_master').get(); process.stdout.write('not_locked\\n'); process.exit(0); }
catch (error) { if (error.code !== 'SQLITE_BUSY') throw error; } finally { probe.close(); }
process.stdout.write('blocked\\n');
const db = new Database(path), started = performance.now();
try { new E2EStore(db, new Uint8Array(32).fill(7)).destroy(); process.stdout.write(JSON.stringify({ ok: true }) + '\\n'); }
catch (error) { process.stdout.write(JSON.stringify({ ok: false, code: error.code, waitedMs: Math.round(performance.now() - started) }) + '\\n'); }
db.close();`;

type Child = { process: ReturnType<typeof Bun.spawn>; line(): Promise<string>; errors: Promise<string> };
const children: Child[] = [];
const roots: string[] = [];

function spawn(code: string, path: string): Child {
  const child = Bun.spawn([process.execPath, '-e', code], { env: { ...process.env, BUSY_DB: path }, stdin: 'pipe', stdout: 'pipe', stderr: 'pipe' });
  const reader = (child.stdout as ReadableStream<Uint8Array>).getReader(), decoder = new TextDecoder(), errors = new Response(child.stderr as ReadableStream).text();
  let buffered = '';
  const line = async (): Promise<string> => {
    while (!buffered.includes('\n')) {
      const next = await reader.read();
      if (next.done) throw new Error(`child closed stdout (exit code ${await child.exited}); stderr: ${JSON.stringify(await errors)}; read: ${JSON.stringify(buffered)}`);
      buffered += decoder.decode(next.value, { stream: true });
    }
    const end = buffered.indexOf('\n'), value = buffered.slice(0, end);
    buffered = buffered.slice(end + 1);
    return value;
  };
  const handle = { process: child, line, errors };
  children.push(handle);
  return handle;
}

function release(holder: Child): void {
  const stdin = holder.process.stdin as import('bun').FileSink;
  stdin.write('release\n'); stdin.end();
}

async function lockedDatabase(): Promise<{ path: string; holder: Child }> {
  mkdirSync(scratch, { recursive: true, mode: 0o700 });
  const root = mkdtempSync(join(scratch, 'case-')), path = join(root, 'delivery.sqlite');
  roots.push(root);
  const setup = new Database(path);
  setup.exec('CREATE TABLE seed(x INTEGER)'); setup.close();
  const holder = spawn(holderCode, path);
  expect(await holder.line()).toBe('locked');
  return { path, holder };
}

afterEach(async () => {
  for (const child of children.splice(0)) { child.process.kill(); await child.process.exited; }
  for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true });
});

// Old code fails this case only when the release lands after the opener's next step; the never-released case
// below is the sure proof of the old bug. On the new code this case cannot fail.
test('E2EStore waits for a lock held by another process and opens once it is released', async () => {
  const { path, holder } = await lockedDatabase();
  const opener = spawn(openerCode, path);
  expect(await opener.line()).toBe('blocked');
  release(holder);
  expect(await holder.line()).toBe('released');
  expect(JSON.parse(await opener.line())).toEqual({ ok: true });
  expect(await opener.process.exited).toBe(0);
  const check = new Database(path, { readonly: true });
  // The migrations ran (any version): the store opened past the lock. A version pin would break on the next migration.
  try { expect(check.query("SELECT count(*) AS n FROM sqlite_master WHERE type='table' AND name='e2e_migrations'").get()).toEqual({ n: 1 }); }
  finally { check.close(); }
}, 15_000);

// The constructor fixes the wait at 5000 ms with no product option to shorten
// it, so this case really waits about 5 s.
test('E2EStore fails with SQLITE_BUSY only after its 5 s wait when the lock is never released', async () => {
  const { path, holder } = await lockedDatabase();
  const opener = spawn(openerCode, path);
  expect(await opener.line()).toBe('blocked');
  const result = JSON.parse(await opener.line());
  expect(result).toMatchObject({ ok: false, code: 'SQLITE_BUSY' });
  expect(result.waitedMs).toBeGreaterThanOrEqual(4500);
  expect(await opener.process.exited).toBe(0);
  release(holder);
  expect(await holder.line()).toBe('released');
}, 20_000);
