// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { mkdtempSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { DeliveryStore } from '../../src/core/store';

test('log insertion and bounded retention commit atomically', () => {
  const dir = mkdtempSync(join(import.meta.dir, '.log-atomic-'));
  const store = new DeliveryStore(dir);
  try {
    store.transaction(() => { for (let i = 0; i < 1000; i++) store.log('retained'); });
    store.db.exec("CREATE TEMP TRIGGER reject_prune BEFORE DELETE ON ops BEGIN SELECT RAISE(ABORT, 'synthetic_prune_failure'); END");
    expect(() => store.log('must_rollback')).toThrow('synthetic_prune_failure');
    expect(store.db.query<{ n: number }, []>('SELECT COUNT(*) AS n FROM ops').get()?.n).toBe(1000);
    expect(store.logs(1000).some(row => JSON.parse(row).code === 'must_rollback')).toBe(false);
    store.db.exec('DROP TRIGGER reject_prune');
    store.log('committed');
    expect(store.logs(1000)).toHaveLength(1000);
    expect(JSON.parse(store.logs(1)[0]!).code).toBe('committed');
  } finally { store.close(); rmSync(dir, { recursive: true, force: true }); }
});
