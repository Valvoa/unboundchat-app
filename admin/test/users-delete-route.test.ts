// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { beforeEach, test } from 'node:test';
import { FunctionsHttpError } from '@supabase/supabase-js';
// @ts-expect-error -- Bun supplies module mocking without @types/bun.
import { mock } from 'bun:test';

// Bun module mocks are global; keep the real guard isolated from other route mocks.
if (process.env.DELETE_ROUTE_TEST_CHILD !== '1') {
  test('users/delete route (isolated module mocks)', () => {
    const run = spawnSync(process.execPath, ['test', import.meta.filename], {
      timeout: 15_000,
      env: { ...process.env, DELETE_ROUTE_TEST_CHILD: '1' },
      encoding: 'utf8',
    });
    assert.equal(run.status, 0, run.stdout + run.stderr);
  });
} else {
  const actor = '11111111-1111-4111-8111-111111111111';
  const victim = '22222222-2222-4222-8222-222222222222';
  const operation = '33333333-3333-4333-8333-333333333333';
  const completed = {
    success: true, status: 'completed', operation_id: operation,
    idempotent: false, hermes_cleanup: 'verified',
  };
  const rows: Record<string, unknown>[] = [];
  let invocationCount = 0;
  let payload: unknown = completed;
  let invokeError: unknown = null;
  let sessionError: unknown = null;
  let accessToken: string | null = 'test-access-token';
  let auditError: unknown = null;
  const actingClient = {
    auth: {
      getUser: async () => ({ data: { user: { id: actor, email: 'admin@example.invalid' } }, error: null }),
      getSession: async () => ({ data: { session: accessToken ? { access_token: accessToken } : null }, error: sessionError }),
      mfa: { getAuthenticatorAssuranceLevel: async () => ({ data: { currentLevel: 'aal2' }, error: null }) },
    },
    functions: {
      invoke: async (name: string, options: { headers: Record<string, string>; body: Record<string, unknown> }) => {
        invocationCount += 1;
        assert.equal(name, 'delete-user');
        assert.equal(options.headers.Authorization, 'Bearer test-access-token');
        assert.equal(options.body.user_id, victim);
        assert.equal(typeof options.body.deletion_capability, 'string');
        return { data: payload, error: invokeError };
      },
    },
  };
  mock.module('@/lib/supabase/server', () => ({
    createServerSupabase: async () => actingClient,
    createAdminClient: () => ({
      from: (table: string) => {
        assert.equal(table, 'admin_operation_events');
        return { insert: async (row: Record<string, unknown>) => {
          rows.push(row);
          return { error: auditError };
        } };
      },
    }),
  }));
  const { POST } = await import('../app/api/users/delete/route');
  beforeEach(() => {
    process.env.ADMIN_EMAIL = 'admin@example.invalid';
    process.env.ADMIN_ORIGIN = 'https://admin.example.invalid';
    rows.length = 0;
    invocationCount = 0;
    payload = completed;
    invokeError = sessionError = auditError = null;
    accessToken = 'test-access-token';
  });
  function request(userId = victim) {
    return new Request('https://admin.example.invalid/api/users/delete', {
      method: 'POST',
      headers: { 'content-type': 'application/json', origin: 'https://admin.example.invalid' },
      body: JSON.stringify({ userId }),
    });
  }
  function assertAudit(stage: 'succeeded' | 'failed', errorCode: string | null = null) {
    assert.deepEqual(rows.map((row) => row.stage), ['attempted', stage]);
    for (const row of rows) {
      assert.equal(row.action, 'user.delete');
      assert.equal(row.actor_user_id, actor);
      assert.equal(row.target_user_id, victim);
    }
    assert.equal(rows[0].error_code, null);
    assert.equal(rows[1].error_code, errorCode);
    assert.equal(rows[0].operation_id, rows[1].operation_id);
  }
  test('completed deletion writes attempted and succeeded for the actor and target', async () => {
    const response = await POST(request());
    assert.equal(response.status, 200);
    assert.equal(await response.text(), JSON.stringify(completed));
    assert.equal(invocationCount, 1);
    assertAudit('succeeded');
  });
  test('self-deletion is rejected before audit or edge invocation', async () => {
    const response = await POST(request(actor));
    assert.equal(response.status, 400);
    assert.equal(await response.text(), '{"error":"CANNOT_DELETE_CURRENT_ADMIN"}');
    assert.deepEqual(rows, []);
    assert.equal(invocationCount, 0);
  });
  test('upstream 500 keeps the existing response bytes and audits its error code', async () => {
    invokeError = new FunctionsHttpError(Response.json({ error: 'internal_error' }, { status: 500 }));
    const response = await POST(request());
    assert.equal(response.status, 503);
    assert.equal(await response.text(), '{"error":"DELETE_SAGA_UNAVAILABLE"}');
    assertAudit('failed', 'DELETE_SAGA_UNAVAILABLE');
  });
  test('pending deletion keeps 202, Retry-After and every response field', async () => {
    payload = {
      success: false, pending: true, status: 'hermes', operation_id: operation,
      retry_after_seconds: 7, reason: 'cleanup_pending', retryable: true,
      hermes_cleanup: 'pending',
    };
    const response = await POST(request());
    assert.equal(response.status, 202);
    assert.equal(response.headers.get('Retry-After'), '7');
    assert.equal(response.headers.get('Cache-Control'), 'no-store, max-age=0');
    assert.equal(await response.text(), JSON.stringify(payload));
    assertAudit('succeeded');
  });
  test('session and transport errors retain their codes and are audited', async () => {
    for (const kind of ['session', 'missing', 'transport']) {
      rows.length = 0;
      sessionError = kind === 'session' ? new Error('unavailable') : null;
      accessToken = kind === 'missing' ? null : 'test-access-token';
      invokeError = kind === 'transport' ? new Error('unavailable') : null;
      const code = kind === 'session' ? 'AUTH_STATUS_UNAVAILABLE'
        : kind === 'missing' ? 'UNAUTHORIZED' : 'DELETE_SAGA_UNAVAILABLE';
      const response = await POST(request());
      assert.equal(response.status, kind === 'missing' ? 401 : 503);
      assert.deepEqual(await response.json(), { error: code });
      assertAudit('failed', code);
    }
  });
  test('failed attempted audit prevents deletion', async () => {
    auditError = new Error('audit unavailable');
    const response = await POST(request());
    assert.equal(response.status, 503);
    assert.deepEqual(await response.json(), { error: 'AUDIT_ATTEMPT_FAILED' });
    assert.equal(invocationCount, 0);
  });
}
