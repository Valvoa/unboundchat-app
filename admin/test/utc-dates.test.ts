// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { spawnSync } from 'node:child_process';
import { utcTimestampWindow } from '../lib/api/date-window';

for (const zone of ['America/Los_Angeles', 'Pacific/Kiritimati', 'Europe/Zagreb', 'UTC']) {
  test(`UTC date labels stay on the SQL date in ${zone}`, () => {
    // Bun can cache the local zone before this test and other files share TZ.
    // Set the zone before a fresh runtime starts, without changing its peers.
    const script = `
      import assert from 'node:assert/strict';
      import { formatUtcDate, formatUtcDay } from './lib/utils/format';
      assert.equal(formatUtcDay('2026-09-24'), '9/24');
      assert.equal(formatUtcDay('2026-01-01'), '1/1');
      assert.equal(formatUtcDate('2026-09-24'), 'Sep 24, 2026');
      if (process.env.TZ === 'America/Los_Angeles') {
        const legacyFormat = d => {
          const date = new Date(d);
          return (date.getMonth() + 1) + '/' + date.getDate();
        };
        assert.equal(legacyFormat('2026-09-24'), '9/23');
      }
    `;
    const child = spawnSync(process.execPath, ['--eval', script], {
      cwd: new URL('..', import.meta.url).pathname,
      env: { ...process.env, TZ: zone },
      encoding: 'utf8',
    });
    assert.equal(child.error, undefined);
    assert.equal(child.signal, null);
    assert.equal(child.status, 0, child.stdout + child.stderr);
  });
}

test('every "last N days" route window is N whole UTC dates including today', () => {
  const late = new Date('2026-09-24T23:59:59Z');
  assert.deepEqual(utcTimestampWindow(7, late), {
    startIso: '2026-09-18T00:00:00.000Z',
    endIsoExclusive: '2026-09-25T00:00:00.000Z',
  });
  const early = new Date('2026-09-24T00:00:01Z');
  assert.deepEqual(utcTimestampWindow(7, early), utcTimestampWindow(7, late));
});
