// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { beforeEach, test } from 'node:test';
// @ts-expect-error -- Bun provides runtime module mocks without @types/bun.
import { mock } from 'bun:test';

if (process.env.REPORT_CONTENT_TEST_CHILD !== '1') {
  test('report content route (isolated module mocks)', () => {
    const run = spawnSync(process.execPath, ['test', import.meta.filename], {
      timeout: 15_000, env: { ...process.env, REPORT_CONTENT_TEST_CHILD: '1' }, encoding: 'utf8',
    });
    assert.equal(run.status, 0, run.stdout + run.stderr);
  });
} else {
let guard: 'ok' | 'origin' | 'mfa' = 'ok';
let calls: unknown[][] = [];
let result: unknown = {
  content_excerpt: 'reply', user_note: 'note', image_url: null, content_removed: false,
};
let rpcError: { code: string } | null = null;

mock.module('@/lib/auth/admin-guard', () => ({
  requireAdminMutation: async () => guard === 'ok'
    ? { ok: true, user: { email: 'admin@example.com' } }
    : { ok: false, response: Response.json(
      { error: guard === 'origin' ? 'INVALID_ORIGIN' : 'MFA_REQUIRED' },
      { status: 403 },
    ) },
  jsonOk: (body: unknown) => Response.json(body),
  jsonError: (error: string, status: number) => Response.json({ error }, { status }),
  logAdminRouteError: () => {},
}));
mock.module('@/lib/supabase/server', () => ({
  createAdminClient: () => ({
    rpc: async (...args: unknown[]) => {
      calls.push(args);
      return { data: result, error: rpcError };
    },
  }),
}));

const ID = '00000000-0000-4000-8000-000000000001';
const request = (body: unknown) => new Request('https://admin.example.invalid/api/supabase/report-content', {
  method: 'POST', headers: { 'Content-Type': 'application/json', Origin: 'https://admin.example.invalid' },
  body: JSON.stringify(body),
});

beforeEach(() => {
  guard = 'ok'; calls = []; rpcError = null;
  result = { content_excerpt: 'reply', user_note: 'note', image_url: null, content_removed: false };
});

test('reveal requires mutation guard and a single valid report id', async () => {
  const { POST } = await import('../app/api/supabase/report-content/route');
  guard = 'origin';
  assert.equal((await POST(request({ reportId: ID }))).status, 403);
  guard = 'mfa';
  assert.equal((await POST(request({ reportId: ID }))).status, 403);
  guard = 'ok';
  for (const body of [{}, { reportId: 'bad' }, { reportId: ID, extra: true }, []]) {
    assert.equal((await POST(request(body))).status, 400);
  }
  assert.equal(calls.length, 0);
});

test('reveal calls one RPC with the admin email and returns only content fields', async () => {
  const { POST } = await import('../app/api/supabase/report-content/route');
  const response = await POST(request({ reportId: ID }));
  assert.equal(response.status, 200);
  assert.deepEqual(calls, [['admin_reveal_report_content', {
    p_report_id: ID, p_actor: 'admin@example.com',
  }]]);
  assert.deepEqual(await response.json(), result);
});

test('reveal rejects unreadable content and handles missing reports', async () => {
  const { POST } = await import('../app/api/supabase/report-content/route');
  result = { content_excerpt: 12, user_note: null, image_url: null, content_removed: false };
  assert.equal((await POST(request({ reportId: ID }))).status, 502);
  rpcError = { code: 'P0002' };
  assert.equal((await POST(request({ reportId: ID }))).status, 404);
});

}
