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

import { readFileSync } from 'node:fs';
const payload = {
  event_count: 1200, total_cost: 0, total_search_cost: 0.5, total_tokens: 3600,
  unique_users: 20, unique_models: 20,
  by_model: [{ model: 'alpha', cost: 0, search_cost: 0.5, count: 1200 }],
  daily_cost: [{ date: '2026-01-02', cost: 0, search_cost: 0.5, events: 1200 }],
  by_user: [{ user_id: '00000000-0000-4000-8000-000000000001', cost: 0, search_cost: 0.5, events: 1200 }],
};
test('cost summary route: guards, validated days, one RPC and visible errors', async () => {
  const { GET } = await import('../app/api/supabase/cost-analytics/route');
  allowed = false;
  assert.equal((await GET(new Request('https://example.invalid?days=0'))).status, 401);
  assert.equal(clients, 0);
  allowed = true;
  for (const days of ['0', '366', '-1', 'bad', '1.5']) {
    assert.equal((await GET(new Request(`https://example.invalid?days=${days}`))).status, 400);
  }
  assert.equal(clients, 0); assert.equal(calls.length, 0);
  result = payload;
  await frozen(async () => {
    const response = await GET(new Request('https://example.invalid?days=7'));
    assert.deepEqual(await response.json(), payload);
    assert.deepEqual(calls, [['admin_get_analytics', { p_kind: 'costs', p_days: 7, p_now: anchor }]]);
  });
  for (const [suffix, days] of [['', 30], ['?days=1', 1], ['?days=365', 365]] as const) {
    assert.equal((await GET(new Request(`https://example.invalid${suffix}`))).status, 200);
    assert.equal(calls.at(-1)?.[1].p_days, days);
  }
  for (const bad of [null, [], {}, { ...payload, total_cost: '0' }, { ...payload, by_model: [{}] },
    { ...payload, total_search_cost: undefined }]) {
    result = bad;
    const response = await GET(new Request('https://example.invalid'));
    assert.equal(response.status, 500);
    assert.deepEqual(await response.json(), { error: 'SUPABASE_QUERY_FAILED' });
  }
  result = payload;
  for (const mode of ['returned', 'thrown'] as const) {
    failure = mode;
    assert.equal((await GET(new Request('https://example.invalid'))).status, 500);
  }
  assert.equal(scans, 0);
});
test('cost reader checks every numeric and nested field, preserving nonempty zero cost', async () => {
  const { readCostAnalytics } = await import('../lib/api/admin-data');
  assert.deepEqual(readCostAnalytics(payload), payload);
  const empty = {
    event_count: 0, total_cost: 0, total_search_cost: 0, total_tokens: 0, unique_users: 0, unique_models: 0,
    by_model: [], daily_cost: [], by_user: [],
  };
  assert.deepEqual(readCostAnalytics(empty), empty);
  for (const key of ['event_count', 'total_cost', 'total_search_cost', 'total_tokens', 'unique_users', 'unique_models']) {
    for (const value of [undefined, null, '0', NaN, Infinity]) {
      assert.throws(() => readCostAnalytics({ ...payload, [key]: value }));
    }
  }
  for (const [key, bad] of [
    ['by_model', [{ model: 1, cost: 0, search_cost: 0, count: 1 }]],
    ['by_model', [{ model: 'a', cost: 0, search_cost: 0, count: '1' }]],
    ['by_model', [{ model: 'a', cost: 0, count: 1 }]],
    ['daily_cost', [{ date: 'bad', cost: 0, search_cost: 0, events: 1 }]],
    ['daily_cost', [{ date: '2026-01-02', cost: 0, search_cost: 0, events: null }]],
    ['by_user', [{ user_id: null, cost: 0, search_cost: 0, events: 1 }]],
    ['by_user', [{ user_id: 'a', cost: '0', search_cost: 0, events: 1 }]],
  ]) assert.throws(() => readCostAnalytics({ ...payload, [key as string]: bad }));
});
test('cost page reads both sources through validated, independent queries', () => {
  const source = readFileSync(new URL('../app/dashboard/costs/page.tsx', import.meta.url), 'utf8');
  assert.match(source, /useAdminQuery\(`\/api\/supabase\/cost-analytics\?days=\$\{days\}`, readCostAnalytics\)/);
  assert.match(source, /useAdminQuery\(`\/api\/supabase\/free-tier\?days=\$\{days\}`, readFreeTierSummary\)/);
  assert.doesNotMatch(source, /cost-events|\.reduce\(/);
});
