// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { beforeEach, test } from 'node:test';
// @ts-expect-error -- Bun provides runtime module mocks without @types/bun.
import { mock } from 'bun:test';

let allowed = true;
let clients = 0;
let scans = 0;
let result: unknown;
let failure: 'returned' | 'thrown' | null = null;
let funnel: unknown = null;
const calls: Array<[string, Record<string, unknown>]> = [];
const anchor = '2026-01-02T12:00:00.000Z';
const RealDate = Date;
const query = {
  select() { return query; }, gte() { return query; }, lt() { return query; },
  gt() { return query; }, eq() { return query; }, order() { return query; },
  limit() { return query; }, range() { return query; },
  then(resolve: (value: { data: unknown[]; error: null }) => unknown) {
    return Promise.resolve({ data: [], error: null }).then(resolve);
  },
};
mock.module('@/lib/auth/admin-guard', () => ({
  requireAdmin: async () => allowed ? { ok: true } : {
    ok: false, response: Response.json({ error: 'UNAUTHORIZED' }, { status: 401 }),
  },
  jsonOk: (body: unknown) => Response.json(body),
  jsonError: (error: string, status: number) => Response.json({ error }, { status }),
  logAdminRouteError: () => {},
}));
mock.module('@/lib/supabase/server', () => ({
  createAdminClient: () => {
    clients++;
    return {
      from: () => { scans++; return query; },
      rpc: async (name: string, args: Record<string, unknown>) => {
        calls.push([name, args]);
        if (name === 'admin_get_funnel_stats') return { data: funnel, error: funnel ? null : { code: 'missing' } };
        if (failure === 'thrown') throw new Error('query failed');
        return { data: result, error: failure === 'returned' ? { code: 'failed' } : null };
      },
    };
  },
}));
beforeEach(() => {
  allowed = true; clients = 0; scans = 0; calls.length = 0;
  failure = null; result = null; funnel = null;
});
async function frozen<T>(run: () => Promise<T>): Promise<T> {
  globalThis.Date = class extends RealDate {
    constructor(value?: string | number) { super(value ?? anchor); }
    static now() { return new RealDate(anchor).getTime(); }
  } as DateConstructor;
  try { return await run(); } finally { globalThis.Date = RealDate; }
}

const { GET } = await import('../app/api/supabase/device-stats/route');
const payload = {
  dau_today: 2, active_devices_7d: 2500, active_devices_30d: 3000,
  total_devices: 50001, new_installs_today: 1, new_installs_week: 3,
};
test('device cards use one aggregate RPC and one anchor for all windows', async () => {
  result = payload;
  await frozen(async () => {
    const response = await GET();
    assert.equal(response.status, 200);
    assert.deepEqual(calls, [['admin_get_analytics', { p_kind: 'device_stats', p_days: 30, p_now: anchor }]]);
    assert.deepEqual(await response.json(), payload);
    assert.equal(scans, 0);
  });
});
test('device cards deny access before service client creation', async () => {
  allowed = false;
  assert.equal((await GET()).status, 401);
  assert.equal(clients, 0); assert.equal(calls.length, 0); assert.equal(scans, 0);
});
test('device cards never turn failed or malformed RPCs into zero counts', async () => {
  for (const bad of [null, [], {}, { ...payload, total_devices: '1' }]) {
    result = bad;
    const response = await GET();
    assert.equal(response.status, 500);
    assert.deepEqual(await response.json(), { error: 'SUPABASE_QUERY_FAILED' });
  }
  result = payload;
  for (const mode of ['returned', 'thrown'] as const) {
    failure = mode;
    assert.equal((await GET()).status, 500);
  }
  assert.equal(scans, 0);
});
