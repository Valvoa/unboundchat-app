// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { test } from 'node:test';
// @ts-expect-error -- Bun provides runtime module mocks without @types/bun.
import { mock } from 'bun:test';

const calls: Array<{ name: string; args: { p_after_device_id: string | null; p_limit: number } }> = [];
let isAdmin = true;
let rows: Record<string, unknown>[] = [];
let rpcError: Error | null = null;

mock.module('@/lib/auth/admin-guard', () => ({
  requireAdmin: async () => isAdmin
    ? { ok: true }
    : { ok: false, response: Response.json({ error: 'FORBIDDEN' }, { status: 403 }) },
  jsonOk: (body: unknown) => Response.json(body),
  jsonError: (error: string, status: number) => Response.json({ error }, { status }),
  logAdminRouteError: () => {},
}));
mock.module('@/lib/supabase/server', () => ({
  createAdminClient: () => ({
    rpc: async (name: string, args: { p_after_device_id: string | null; p_limit: number }) => {
      calls.push({ name, args });
      return {
        data: rows.filter(row => args.p_after_device_id === null ||
          String(row.device_id) > args.p_after_device_id!).slice(0, args.p_limit),
        error: rpcError,
      };
    },
  }),
}));

const { GET } = await import('../app/api/supabase/device-users/route');

const url = (query = '') => new Request(`https://admin.example.invalid/api/supabase/device-users${query}`);
const device = (id: string) => ({
  device_id: id, last_active: '2026-01-02T12:00:00Z',
  first_seen: '2026-01-01', total_sessions: 3, total_messages: 4,
  total_duration_seconds: 60, active_days: 2, latest_version: 'new',
  platform: 'android', installed_at: '2026-01-02T00:00:00Z',
  install_version: 'first', sessions_30d: 2, minutes_30d: 1, signed_in: false,
});

test('device details come from one bounded aggregate page per request', async () => {
  calls.length = 0;
  rows = [device('a')];
  const response = await GET(url());
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { rows, next_after: null });
  assert.deepEqual(calls, [{ name: 'admin_get_device_users', args: {
    p_after_device_id: null, p_limit: 200,
  } }]);
});

test('a full page returns a cursor and the next request resumes after it', async () => {
  calls.length = 0;
  rows = Array.from({ length: 5 }, (_, i) => device(`device-${i}`));
  const first = await (await GET(url('?limit=2'))).json();
  assert.deepEqual(first.rows.map((r: { device_id: string }) => r.device_id), ['device-0', 'device-1']);
  assert.equal(first.next_after, 'device-1');
  const second = await (await GET(url('?limit=2&after=device-1'))).json();
  assert.deepEqual(second.rows.map((r: { device_id: string }) => r.device_id), ['device-2', 'device-3']);
  const last = await (await GET(url('?limit=2&after=device-3'))).json();
  assert.equal(last.next_after, null);
  assert.deepEqual(calls.map((c) => c.args.p_after_device_id), [null, 'device-1', 'device-3']);
});

test('invalid cursors and limits are rejected before the RPC', async () => {
  calls.length = 0;
  for (const query of ['?limit=0', '?limit=1001', `?after=${'x'.repeat(129)}`]) {
    assert.equal((await GET(url(query))).status, 400);
  }
  assert.deepEqual(calls, []);
});

test('non-admin is refused before the RPC', async () => {
  calls.length = 0;
  isAdmin = false;
  try {
    const response = await GET(url());
    assert.equal(response.status, 403);
    assert.deepEqual(calls, []);
  } finally {
    isAdmin = true;
  }
});

test('RPC errors remain visible as a server error', async () => {
  rpcError = new Error('database unavailable');
  try {
    const response = await GET(url());
    assert.equal(response.status, 500);
    assert.deepEqual(await response.json(), { error: 'SUPABASE_QUERY_FAILED' });
  } finally {
    rpcError = null;
  }
});
