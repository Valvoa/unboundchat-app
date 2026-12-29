// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { utcDateWindow, utcTimestampWindow } from '../lib/api/date-window';

test('UTC calendar windows include today and cross month/year boundaries', () => {
  const originalTZ = process.env.TZ;
  try {
    for (const tz of ['UTC', 'Pacific/Kiritimati']) {
      process.env.TZ = tz;
      for (const [now, days, start, end] of [
        ['2026-01-02T23:30:00Z', 1, '2026-01-02', '2026-01-03'],
        ['2026-01-02T23:30:00Z', 7, '2025-12-27', '2026-01-03'],
        ['2026-03-02T00:30:00Z', 7, '2026-02-24', '2026-03-03'],
        ['2026-12-31T23:30:00Z', 1, '2026-12-31', '2027-01-01'],
        ['2024-03-01T00:30:00Z', 1, '2024-03-01', '2024-03-02'],
        ['2024-03-01T00:30:00Z', 7, '2024-02-24', '2024-03-02'],
        ['2024-03-01T00:30:00Z', 30, '2024-02-01', '2024-03-02'],
        ['2024-03-01T00:30:00Z', 365, '2023-03-03', '2024-03-02'],
      ] as const) {
        assert.deepEqual(utcDateWindow(days, new Date(now)), { startDate: start, endDateExclusive: end });
        assert.deepEqual(utcTimestampWindow(days, new Date(now)), {
          startIso: `${start}T00:00:00.000Z`, endIsoExclusive: `${end}T00:00:00.000Z`,
        });
        assert.equal((Date.parse(end) - Date.parse(start)) / 86400000, days);
      }
    }
  } finally {
    if (originalTZ === undefined) delete process.env.TZ;
    else process.env.TZ = originalTZ;
  }
});
