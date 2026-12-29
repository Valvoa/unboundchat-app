// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { beforeEach, test } from 'node:test';
// @ts-expect-error -- Bun provides runtime module mocks without @types/bun.
import { mock } from 'bun:test';
import {
  USER_A,
  errorPayload,
  freeTierSql,
  funnelPayload,
  growthPayload,
  legacyWeeklyFunnel,
  opsHealthPayload,
  opsRecordsSql,
  revenuePayload,
  subscriptionPayload,
  supportReasonsPayload,
  userDetailPayload,
  userPagePayload,
} from './fixtures/admin-payloads';

let allowed = true;
let clients = 0;
let result: unknown = null;
let failure: 'returned' | 'thrown' | null = null;
const calls: Array<[string, Record<string, unknown>]> = [];
const anchor = '2026-09-24T12:00:00.000Z';
const RealDate = Date;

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
      rpc: async (name: string, args: Record<string, unknown>) => {
        calls.push([name, args]);
        if (failure === 'thrown') throw new Error('query failed');
        return { data: result, error: failure === 'returned' ? { code: 'failed' } : null };
      },
    };
  },
}));
beforeEach(() => {
  allowed = true; clients = 0; calls.length = 0; result = null; failure = null;
  delete process.env.FREE_TIER_GLOBAL_DAILY_COST_USD;
  delete process.env.FREE_TIER_GLOBAL_DAILY_REQUESTS;
});
async function frozen<T>(run: () => Promise<T>): Promise<T> {
  globalThis.Date = class extends RealDate {
    constructor(value?: string | number) { super(value ?? anchor); }
    static now() { return new RealDate(anchor).getTime(); }
  } as DateConstructor;
  try { return await run(); } finally { globalThis.Date = RealDate; }
}
const req = (path: string) => new Request(`https://admin.example.invalid${path}`);

type Route = { GET: (request: Request) => Promise<Response> };
interface Case {
  name: string;
  load: () => Promise<Route>;
  path: string;
  fn: string;
  args: Record<string, unknown>;
  sql: unknown;
  body: unknown;
  invalid: string[];
  malformed: unknown[];
}

const cases: Case[] = [
  {
    name: 'funnel',
    load: () => import('../app/api/supabase/funnel/route'),
    path: '/api/supabase/funnel?days=30',
    fn: 'admin_get_activation_funnel',
    args: { p_days: 30, p_now: anchor },
    sql: funnelPayload,
    body: funnelPayload,
    invalid: ['?days=0', '?days=366', '?days=x'],
    // The weekly legacy shape is exactly what crashed the page: it must be a 500.
    malformed: [legacyWeeklyFunnel, null, {}, { ...funnelPayload, steps: funnelPayload.steps.slice(1) }],
  },
  {
    name: 'subscriptions',
    load: () => import('../app/api/supabase/subscriptions/route'),
    path: '/api/supabase/subscriptions?bucket=paying&limit=10&offset=20',
    fn: 'admin_get_subscription_summary',
    args: { p_now: anchor, p_bucket: 'paying', p_limit: 10, p_offset: 20 },
    sql: subscriptionPayload,
    body: { ...subscriptionPayload, limit: 10, offset: 20 },
    invalid: ['?bucket=gold', '?limit=0', '?limit=201', '?offset=-1'],
    malformed: [
      null,
      [{ user_id: USER_A, is_pro: true }],
      { ...subscriptionPayload, total_users: 13 },
      { ...subscriptionPayload, rows: [{ ...subscriptionPayload.rows[0], bucket: 'gold' }] },
    ],
  },
  {
    name: 'revenue health',
    load: () => import('../app/api/supabase/revenue-health/route'),
    path: '/api/supabase/revenue-health?days=30&riskDays=7',
    fn: 'admin_get_revenue_health',
    args: { p_days: 30, p_risk_days: 7, p_now: anchor },
    sql: revenuePayload,
    body: revenuePayload,
    invalid: ['?days=0', '?riskDays=91'],
    malformed: [null, { ...revenuePayload, churn: {} }],
  },
  {
    name: 'free tier',
    load: () => import('../app/api/supabase/free-tier/route'),
    path: '/api/supabase/free-tier?days=3',
    fn: 'admin_get_free_tier_summary',
    args: { p_days: 3, p_now: anchor },
    sql: freeTierSql,
    body: { ...freeTierSql, caps: { daily_cost_usd: 10, daily_requests: 2000, source: 'default' } },
    invalid: ['?days=0', '?days=366'],
    malformed: [null, [], { ...freeTierSql, daily: [{ date: 'x' }] }],
  },
  {
    name: 'errors',
    load: () => import('../app/api/supabase/errors/route'),
    path: '/api/supabase/errors?days=30',
    fn: 'admin_get_error_analytics',
    args: { p_days: 30, p_now: anchor },
    sql: errorPayload,
    body: errorPayload,
    invalid: ['?days=0', '?days=91'],
    malformed: [null, [{ app_version: '1.0', error_count: 1 }], { ...errorPayload, top_groups: [{}] }],
  },
  {
    name: 'growth',
    load: () => import('../app/api/supabase/growth/route'),
    path: '/api/supabase/growth?days=3&weeks=2',
    fn: 'admin_get_growth',
    args: { p_days: 3, p_cohort_weeks: 2, p_now: anchor },
    sql: growthPayload,
    body: growthPayload,
    invalid: ['?days=181', '?weeks=0'],
    malformed: [null, { ...growthPayload, engagement: [{ date: '2026-09-24', dau: '1' }] }],
  },
  {
    name: 'ops health',
    load: () => import('../app/api/supabase/ops-health/route'),
    path: '/api/supabase/ops-health?days=2&staleDays=14',
    fn: 'admin_get_ops_health',
    args: { p_days: 2, p_stale_days: 14, p_now: anchor },
    sql: opsHealthPayload,
    body: opsHealthPayload,
    invalid: ['?days=0', '?staleDays=366'],
    malformed: [null, { ...opsHealthPayload, sync: {} }],
  },
  {
    name: 'ops records',
    load: () => import('../app/api/supabase/ops-records/route'),
    path: '/api/supabase/ops-records?kind=account_deletions&limit=5',
    fn: 'admin_get_ops_records',
    args: { p_kind: 'account_deletions', p_limit: 5, p_offset: 0 },
    sql: opsRecordsSql,
    body: { ...opsRecordsSql, kind: 'account_deletions', limit: 5, offset: 0 },
    invalid: ['', '?kind=app_logs', '?kind=account_deletions&limit=0'],
    malformed: [null, { ...opsRecordsSql, rows: [{ nested: { a: 1 } }] }],
  },
  {
    name: 'users',
    load: () => import('../app/api/supabase/users/route'),
    path: '/api/supabase/users?search=%20Payer%20&sort=email&limit=50&offset=50',
    fn: 'admin_list_users',
    args: { p_search: 'Payer', p_sort: 'email', p_limit: 50, p_offset: 50, p_now: anchor, p_bucket: null, p_recency: null },
    sql: userPagePayload,
    body: { ...userPagePayload, limit: 50, offset: 50 },
    invalid: ['?sort=message_count', '?limit=201', `?search=${'a'.repeat(255)}`, '?bucket=vip', '?recency=yesterday'],
    malformed: [
      null, [], { total: 1, rows: [{ user_id: USER_A }] },
      { total: 1, rows: [{ ...userPagePayload.rows[0], recency: 'soon' }] },
      { total: 1, rows: [{ ...userPagePayload.rows[0], minutes_30d: -1 }] },
    ],
  },
  {
    name: 'users filtered to quiet paying customers',
    load: () => import('../app/api/supabase/users/route'),
    path: '/api/supabase/users?sort=last_used&bucket=paying&recency=dormant',
    fn: 'admin_list_users',
    args: { p_search: null, p_sort: 'last_used', p_limit: 50, p_offset: 0, p_now: anchor, p_bucket: 'paying', p_recency: 'dormant' },
    sql: userPagePayload,
    body: { ...userPagePayload, limit: 50, offset: 0 },
    invalid: ['?bucket=Paying', '?recency=week'],
    malformed: [{ total: 1, rows: [{ ...userPagePayload.rows[0], last_used_at: 'yesterday' }] }],
  },
  {
    name: 'support reasons',
    load: () => import('../app/api/supabase/support-reasons/route'),
    path: '/api/supabase/support-reasons?days=30&platform=android&version=1.5.124',
    fn: 'admin_get_support_reasons',
    args: { p_days: 30, p_platform: 'android', p_version: '1.5.124', p_now: anchor },
    sql: supportReasonsPayload,
    body: supportReasonsPayload,
    invalid: ['?days=0', '?days=366', '?platform=%20android', `?version=${'9'.repeat(65)}`],
    malformed: [null, { total: 1, reasons: supportReasonsPayload.reasons }, { total: 6, reasons: [{ key: 'bug' }] }],
  },
  {
    name: 'user detail',
    load: () => import('../app/api/supabase/user-detail/route'),
    path: `/api/supabase/user-detail?userId=${USER_A}`,
    fn: 'admin_get_user_detail',
    args: { p_user_id: USER_A, p_cost_days: 90, p_now: anchor },
    sql: userDetailPayload,
    body: userDetailPayload,
    invalid: ['', '?userId=nope'],
    malformed: [
      [], { ...userDetailPayload, costs: {} }, { ...userDetailPayload, activity: {} },
      { ...userDetailPayload, devices: [{ ...userDetailPayload.devices[0], sessions_30d: 1.5 }] },
    ],
  },
];

for (const c of cases) {
  test(`${c.name}: guard first, validated params, one RPC, contract-checked body`, async () => {
    const { GET } = await c.load();
    allowed = false;
    assert.equal((await GET(req(c.path))).status, 401);
    assert.equal(clients, 0);
    allowed = true;

    for (const query of c.invalid) {
      const base = c.path.split('?')[0];
      const response = await GET(req(`${base}${query}`));
      assert.equal(response.status, 400, `${c.name} ${query}`);
    }
    assert.equal(calls.length, 0);

    result = c.sql;
    await frozen(async () => {
      const response = await GET(req(c.path));
      assert.equal(response.status, 200);
      assert.deepEqual(await response.json(), c.body);
      assert.deepEqual(calls, [[c.fn, c.args]]);
    });

    for (const bad of c.malformed) {
      result = bad;
      const response = await GET(req(c.path));
      assert.equal(response.status, 500, `${c.name} accepted ${JSON.stringify(bad).slice(0, 80)}`);
      assert.deepEqual(await response.json(), { error: 'SUPABASE_QUERY_FAILED' });
    }
    result = c.sql;
    for (const mode of ['returned', 'thrown'] as const) {
      failure = mode;
      assert.equal((await GET(req(c.path))).status, 500);
    }
  });
}

test('user detail: an unknown account is a 404, not an empty page', async () => {
  const { GET } = await import('../app/api/supabase/user-detail/route');
  result = null;
  const response = await GET(req(`/api/supabase/user-detail?userId=${USER_A}`));
  assert.equal(response.status, 404);
  assert.deepEqual(await response.json(), { error: 'USER_NOT_FOUND' });
});

test('free tier: caps come from the deployment environment when set', async () => {
  const { GET } = await import('../app/api/supabase/free-tier/route');
  process.env.FREE_TIER_GLOBAL_DAILY_COST_USD = '25';
  process.env.FREE_TIER_GLOBAL_DAILY_REQUESTS = 'not-a-number';
  result = freeTierSql;
  const body = await (await GET(req('/api/supabase/free-tier'))).json();
  assert.deepEqual(body.caps, { daily_cost_usd: 25, daily_requests: 2000, source: 'environment' });
});

test('funnel route no longer calls the weekly legacy RPC', async () => {
  const { GET } = await import('../app/api/supabase/funnel/route');
  result = funnelPayload;
  await GET(req('/api/supabase/funnel'));
  assert.deepEqual(calls.map(([name]) => name), ['admin_get_activation_funnel']);
  assert.equal(calls[0][1].p_days, 30);
});
