// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { Database } from 'bun:sqlite';
import { mkdtempSync, rmSync } from 'node:fs';
import { join } from 'node:path';

test('startup waits for an existing database lock before opening WAL', async () => {
  const dir = mkdtempSync(join(import.meta.dir, '.startup-lock-'));
  const db = new Database(join(dir, 'delivery.sqlite'));
  db.exec('PRAGMA journal_mode=DELETE; CREATE TABLE sentinel(value INTEGER); BEGIN EXCLUSIVE; INSERT INTO sentinel VALUES(7);');
  let locked = true, release: ReturnType<typeof setTimeout> | undefined;
  const script = `import { DeliveryStore } from ${JSON.stringify(new URL('../../src/core/store.ts', import.meta.url).pathname)};
    process.send('opening');
    const store = new DeliveryStore(process.env.CREDENTIALS_WAL_DIR!);
    store.close();`;
  const child = Bun.spawn([process.execPath, '--eval', script], {
    env: { ...process.env, CREDENTIALS_WAL_DIR: dir }, stdout: 'ignore', stderr: 'ignore',
    ipc(message) {
      if (message === 'opening') release = setTimeout(() => { db.exec('COMMIT'); locked = false; }, 150);
    },
  });
  const deadline = setTimeout(() => child.kill('SIGKILL'), 7000);
  try {
    expect(await child.exited).toBe(0);
    expect(locked).toBe(false);
    expect(db.query<{ value: number }, []>('SELECT value FROM sentinel').get()?.value).toBe(7);
  } finally {
    clearTimeout(deadline); clearTimeout(release);
    if (locked) db.exec('ROLLBACK');
    db.close(); rmSync(dir, { recursive: true, force: true });
  }
}, 10000);
