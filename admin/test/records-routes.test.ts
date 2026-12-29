// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { beforeEach, test } from 'node:test';
// @ts-expect-error -- Bun provides runtime module mocks without @types/bun.
import { mock } from 'bun:test';

const USER = '00000000-0000-4000-8000-000000000001';
const anchor = '2026-09-24T23:30:00.000Z';
const RealDate = Date;
let allowed = true;
let clients = 0;
let rows: unknown[] = [];
let count: number | null = 0;
let failed = false;
let evaluateFilters = false;
const ops: Array<[string, ...unknown[]]> = [];

function builder() {
  const query: Record<string, unknown> = {};
  for (const name of ['select', 'gte', 'lt', 'order', 'eq', 'in', 'is', 'range']) {
    query[name] = (...args: unknown[]) => { ops.push([name, ...args]); return query; };
  }
  query.then = (resolve: (value: unknown) => unknown) => {
    const matched = evaluateFilters ? rows.filter(value => {
      const row = value as Record<string, unknown>;
      return ops.every(([name, column, target]) => {
        if (name === 'eq' || name === 'is') return row[column as string] === target;
        if (name === 'in') return (target as unknown[]).includes(row[column as string]);
        if (name === 'gte') return String(row[column as string]) >= String(target);
        if (name === 'lt') return String(row[column as string]) < String(target);
        return true;
      });
    }) : rows;
    return Promise.resolve(failed ? { data: null, error: { code: 'x' }, count: null }
      : { data: matched, error: null, count: evaluateFilters ? matched.length : count }).then(resolve);
  };
  return query;
}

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
      from: (table: string) => { ops.push(['from', table]); return builder(); },
      rpc: (name: string, args: unknown, options: unknown) => {
        ops.push(['rpc', name, args, options]);
        return builder();
      },
    };
  },
}));
beforeEach(() => {
  allowed = true; clients = 0; rows = []; count = 0; failed = false; evaluateFilters = false; ops.length = 0;
});
async function frozen<T>(run: () => Promise<T>): Promise<T> {
  globalThis.Date = class extends RealDate {
    constructor(value?: string | number) { super(value ?? anchor); }
    static now() { return new RealDate(anchor).getTime(); }
  } as DateConstructor;
  try { return await run(); } finally { globalThis.Date = RealDate; }
}
const req = (path: string) => new Request(`https://admin.example.invalid${path}`);

test('app logs: whole-UTC-day window, exact filters, server page with total', async () => {
  const { GET } = await import('../app/api/supabase/app-logs/route');
  rows = [{ id: 'l1', level: 'error', message: '', event: 'sync_failed', error_code: 'E1', created_at: anchor }];
  count = 321;
  await frozen(async () => {
    const response = await GET(req('/api/supabase/app-logs?days=7&level=error&event=sync_failed&errorCode=E1&stackDigest=dg1&version=1.0&limit=100&offset=200'));
    assert.equal(response.status, 200);
    assert.deepEqual(await response.json(), { rows, total: 321, limit: 100, offset: 200 });
  });
  // 7 whole UTC dates ending today (Sep 24, even at 23:30 UTC), not "now minus 7 days".
  assert.deepEqual(ops.find(([name]) => name === 'gte'), ['gte', 'created_at', '2026-09-18T00:00:00.000Z']);
  assert.deepEqual(ops.find(([name]) => name === 'lt'), ['lt', 'created_at', '2026-09-25T00:00:00.000Z']);
  assert.deepEqual(ops.find(([name]) => name === 'range'), ['range', 200, 299]);
  assert.deepEqual(ops.filter(([name]) => name === 'eq'), [
    ['eq', 'level', 'error'], ['eq', 'app_version', '1.0'], ['eq', 'event', 'sync_failed'],
    ['eq', 'error_code', 'E1'], ['eq', 'stack_digest', 'dg1'],
  ]);
});

test('app logs: guard first, bad filters rejected, missing count is an error', async () => {
  const { GET } = await import('../app/api/supabase/app-logs/route');
  allowed = false;
  assert.equal((await GET(req('/api/supabase/app-logs'))).status, 401);
  allowed = true;
  for (const query of ['level=trace', 'limit=501', `event=${'e'.repeat(129)}`, 'errorCode=%20E1', 'offset=100001']) {
    assert.equal((await GET(req(`/api/supabase/app-logs?${query}`))).status, 400, query);
  }
  assert.equal(clients, 0);
  count = null;
  assert.equal((await GET(req('/api/supabase/app-logs'))).status, 500);
  failed = true;
  assert.equal((await GET(req('/api/supabase/app-logs'))).status, 500);
});

test('error group drilldown carries fatal severity and every nullable dimension', async () => {
  const { GET } = await import('../app/api/supabase/app-logs/route');
  const params = new URLSearchParams({ days: '7', level: 'error-or-fatal', group: JSON.stringify({ event: null, error_code: '', stack_digest: 'digest' }) });
  await frozen(async () => {
    assert.equal((await GET(req(`/api/supabase/app-logs?${params}`))).status, 200);
  });
  assert.deepEqual(ops.find(([name]) => name === 'in'), ['in', 'level', ['error', 'fatal']]);
  assert.deepEqual(ops.find(([name]) => name === 'is'), ['is', 'event', null]);
  assert.deepEqual(ops.filter(([name]) => name === 'eq'), [['eq', 'error_code', ''], ['eq', 'stack_digest', 'digest']]);
  assert.deepEqual(ops.find(([name]) => name === 'gte'), ['gte', 'created_at', '2026-09-18T00:00:00.000Z']);
  assert.deepEqual(ops.find(([name]) => name === 'lt'), ['lt', 'created_at', '2026-09-25T00:00:00.000Z']);
});

test('cost events: paged with a total and the same UTC window as the aggregates', async () => {
  const { GET } = await import('../app/api/supabase/cost-events/route');
  rows = [{ model_id: 'm', cost: 0.1, search_cost: null, prompt_tokens: 1, completion_tokens: 1, event_created_at: anchor }];
  count = 1205;
  await frozen(async () => {
    const response = await GET(req(`/api/supabase/cost-events?userId=${USER}&days=90&limit=50&offset=50`));
    assert.deepEqual(await response.json(), { rows, total: 1205, limit: 50, offset: 50 });
  });
  assert.deepEqual(ops.find(([name]) => name === 'gte'), ['gte', 'event_created_at', '2026-06-27T00:00:00.000Z']);
  assert.deepEqual(ops.find(([name]) => name === 'range'), ['range', 50, 99]);
  assert.deepEqual(ops.find(([name]) => name === 'eq'), ['eq', 'user_id', USER]);
  assert.equal((await GET(req('/api/supabase/cost-events?userId=nope'))).status, 400);
  assert.equal((await GET(req('/api/supabase/cost-events?limit=201'))).status, 400);
});

test('inactive users: bounded RPC page with an exact total', async () => {
  const { GET } = await import('../app/api/supabase/inactive-users/route');
  rows = [{
    user_id: USER, email: 'a@example.com', last_sync_at: null, last_sign_in_at: null,
    days_inactive: 120, conversation_count: 1, message_count: 2, storage_bytes: 0,
  }];
  count = 77;
  const response = await GET(req('/api/supabase/inactive-users?days=90&limit=10&offset=20'));
  assert.deepEqual(await response.json(), { rows, total: 77, limit: 10, offset: 20 });
  assert.deepEqual(ops.find(([name]) => name === 'rpc'), [
    'rpc', 'admin_get_inactive_users', { inactive_days: 90 }, { count: 'exact' },
  ]);
  assert.deepEqual(ops.find(([name]) => name === 'range'), ['range', 20, 29]);
  rows = [{ user_id: USER }];
  assert.equal((await GET(req('/api/supabase/inactive-users'))).status, 500);
});


test('aggregate group URL reaches exactly fatal+error nullable rows with a pinned UTC window', async () => {
  const { GET } = await import('../app/api/supabase/app-logs/route');
  const { errorGroupParams } = await import('../lib/api/log-filters');
  const tuple = { event: null, error_code: null, stack_digest: null };
  const params = errorGroupParams(tuple, { days: 7, start_date: '2026-09-01', end_date_exclusive: '2026-09-08' });
  const base = { ...tuple, created_at: '2026-09-07T23:59:59Z' };
  rows = [{ ...base, id: 'fatal', level: 'fatal' }, { ...base, id: 'error', level: 'error' },
    { ...base, id: 'warning', level: 'warning' }, { ...base, id: 'other', level: 'fatal', event: 'other' },
    { ...base, id: 'empty', level: 'fatal', error_code: '' },
    { ...base, id: 'outside', level: 'fatal', created_at: '2026-09-08T00:00:00.000Z' }];
  evaluateFilters = true;
  const result = await frozen(async () => (await GET(req(`/api/supabase/app-logs?${params}`))).json());
  assert.deepEqual(result.rows.map((row: { id: string }) => row.id), ['fatal', 'error']);
  assert.equal(result.total, 2);
  assert.deepEqual(ops.find(([name]) => name === 'gte'), ['gte', 'created_at', '2026-09-01T00:00:00.000Z']);
});

test('group predicates are closed, unambiguous and authenticated before query construction', async () => {
  const { GET } = await import('../app/api/supabase/app-logs/route');
  const group = JSON.stringify({ event: null, error_code: null, stack_digest: null });
  for (const query of [
    new URLSearchParams({ level: 'error', group }),
    new URLSearchParams({ level: 'error-or-fatal', group, event: 'x' }),
    new URLSearchParams({ level: 'error-or-fatal', group: '{"event":null}' }),
    new URLSearchParams({ level: 'error-or-fatal', group: JSON.stringify({ event: null, error_code: null, stack_digest: null, sql: 'x' }) }),
    new URLSearchParams({ level: 'error-or-fatal', group, days: '7', startDate: '2026-02-30', endDate: '2026-03-09' }),
    new URLSearchParams({ level: 'error-or-fatal', group, days: '7', startDate: '2026-09-01', endDate: '2026-09-09' }),
    new URLSearchParams({ startDate: '2026-09-01', endDate: '2026-09-08' }),
  ]) assert.equal((await GET(req(`/api/supabase/app-logs?${query}`))).status, 400);
  assert.equal(clients, 0);
  allowed = false;
  assert.equal((await GET(req(`/api/supabase/app-logs?group=${encodeURIComponent(group)}`))).status, 401);
  assert.equal(clients, 0);
});

test('each nullable group tuple selects only its own fatal/error logs, including fatal-only groups', async () => {
  const { GET } = await import('../app/api/supabase/app-logs/route');
  const { errorGroupParams } = await import('../lib/api/log-filters');
  const groups = Array.from({ length: 8 }, (_, mask) => ({ event: mask & 1 ? 'event' : null,
    error_code: mask & 2 ? 'code' : null, stack_digest: mask & 4 ? 'digest' : null }));
  rows = groups.flatMap((group, index) => (index === 7 ? ['fatal', 'warning'] : ['fatal', 'error', 'warning'])
    .map(level => ({ ...group, level, id: `${index}-${level}`, created_at: '2026-09-07T12:00:00.000Z' })));
  evaluateFilters = true;
  for (const [index, group] of groups.entries()) {
    ops.length = 0;
    const params = errorGroupParams(group, { days: 7, start_date: '2026-09-01', end_date_exclusive: '2026-09-08' });
    const response = await GET(req(`/api/supabase/app-logs?${params}`));
    assert.equal(response.status, 200);
    const result = await response.json();
    assert.deepEqual(result.rows.map((row: { id: string }) => row.id), index === 7 ? ['7-fatal'] : [`${index}-fatal`, `${index}-error`]);
    assert.equal(result.total, index === 7 ? 1 : 2);
  }
});
