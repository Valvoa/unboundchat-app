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

import { utcDateWindow } from '../lib/api/date-window';
const { GET: dau } = await import('../app/api/supabase/dau/route');
const { GET: features } = await import('../app/api/supabase/feature-usage/route');
for (const [kind, get, payload] of [
  ['dau', dau, [
    { date: '2026-01-01', dau: 2500, sessions: 50001, messages: 3126250, avg_duration_min: 1 },
    { date: '2026-01-02', dau: 1, sessions: 0, messages: 0, avg_duration_min: 0 },
  ]],
  ['feature_usage', features, [
    { feature: 'alpha', unique_users: 2500, total_usage: 50001 },
    { feature: 'zeta', unique_users: 2500, total_usage: 60000 },
  ]],
] as const) {
  test(`${kind}: one RPC, exact counts and stable order, one UTC anchor`, async () => {
    result = payload;
    await frozen(async () => {
      const response = await get(new Request('https://example.invalid?days=7'));
      assert.equal(response.status, 200);
      assert.deepEqual(calls, [['admin_get_analytics', { p_kind: kind, p_days: 7, p_now: anchor }]]);
      assert.equal(scans, 0);
      assert.deepEqual(await response.json(), payload);
      assert.deepEqual(utcDateWindow(7, new Date(String(calls[0][1].p_now))), {
        startDate: '2025-12-27', endDateExclusive: '2026-01-03',
      });
    });
  });
  test(`${kind}: guard and validation run before client access`, async () => {
    allowed = false;
    assert.equal((await get(new Request('https://example.invalid?days=0'))).status, 401);
    allowed = true;
    for (const days of ['0', '366', '-1', '1.5', 'bad']) {
      assert.equal((await get(new Request(`https://example.invalid?days=${days}`))).status, 400);
    }
    assert.equal(clients, 0); assert.equal(calls.length, 0); assert.equal(scans, 0);
  });
  test(`${kind}: accepts default and boundary days`, async () => {
    result = [];
    for (const [suffix, days] of [['', 30], ['?days=1', 1], ['?days=365', 365]] as const) {
      assert.equal((await get(new Request(`https://example.invalid${suffix}`))).status, 200);
      assert.equal(calls.at(-1)?.[1].p_days, days);
    }
  });
  test(`${kind}: query errors and malformed results stay visible`, async () => {
    for (const bad of [null, {}, [null], [{}], [{ ...payload[0], [kind === 'dau' ? 'dau' : 'unique_users']: '1' }]]) {
      result = bad;
      const response = await get(new Request('https://example.invalid'));
      assert.equal(response.status, 500);
      assert.deepEqual(await response.json(), { error: 'SUPABASE_QUERY_FAILED' });
    }
    result = payload;
    for (const mode of ['returned', 'thrown'] as const) {
      failure = mode;
      assert.equal((await get(new Request('https://example.invalid'))).status, 500);
    }
    assert.equal(scans, 0);
  });
}
