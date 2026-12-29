// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { beforeEach, test } from 'node:test';
import { AuthApiError, AuthSessionMissingError } from '@supabase/supabase-js';
// @ts-expect-error -- Bun supplies module mocking without @types/bun.
import { mock } from 'bun:test';

// Other route tests replace the guard itself; test the real module in a fresh process.
if (process.env.ADMIN_GUARD_TEST_CHILD !== '1') {
  test('admin guard (isolated module mocks)', () => {
    const run = spawnSync(process.execPath, ['test', import.meta.filename], {
      timeout: 15_000,
      env: { ...process.env, ADMIN_GUARD_TEST_CHILD: '1' }, encoding: 'utf8',
    });
    assert.equal(run.status, 0, run.stdout + run.stderr);
  });
} else {
  const cookieValues = new Map<string, string>();
  mock.module('next/headers', () => ({ cookies: async () => ({
    getAll: () => [...cookieValues].map(([name, value]) => ({ name, value })),
    set: (name: string, value: string, options: { maxAge?: number }) => {
      if (options.maxAge === 0) cookieValues.delete(name);
      else cookieValues.set(name, value);
    },
  }) }));
  let creations = 0;
  let mfaCalls = 0;
  let user: { id: string; email: string } | null = null;
  let authError: unknown = null;
  let mfaError: unknown = null;
  let level = 'aal2';
  mock.module('@/lib/supabase/server', () => ({
    createServerSupabase: async () => {
      creations += 1;
      return { auth: {
        getUser: async () => ({ data: { user }, error: authError }),
        mfa: { getAuthenticatorAssuranceLevel: async () => {
          mfaCalls += 1;
          return { data: { currentLevel: level }, error: mfaError };
        } },
      } };
    },
  }));
  const { requireAdmin, requireAdminMutation } = await import('../lib/auth/admin-guard');
  beforeEach(() => {
    process.env.ADMIN_EMAIL = 'admin@example.invalid';
    process.env.ADMIN_ORIGIN = 'https://admin.example.invalid';
    Object.assign(process.env, { NODE_ENV: 'production' });
    process.env.NEXT_PUBLIC_SUPABASE_URL = 'https://project.supabase.co';
    cookieValues.clear();
    creations = mfaCalls = 0;
    user = { id: 'admin', email: 'admin@example.invalid' };
    authError = mfaError = null;
    level = 'aal2';
  });
  async function expectError(result: Awaited<ReturnType<typeof requireAdmin>>, code: string, status: number) {
    assert.equal(result.ok, false);
    if (result.ok) throw new Error('Expected guard failure');
    assert.equal(result.response.status, status);
    assert.deepEqual(await result.response.json(), { error: code });
    assert.equal(result.response.headers.get('Cache-Control'), 'no-store, max-age=0');
  }
  function request(headers: Record<string, string> = {}) {
    return new Request('https://admin.example.invalid/api/users/delete', {
      method: 'POST', headers: {
        'content-type': 'application/json', origin: 'https://admin.example.invalid',
        'sec-fetch-site': 'same-origin', ...headers,
      },
    });
  }
  test('unset or blank ADMIN_EMAIL fails before creating a client', async () => {
    for (const value of [undefined, '', '   ']) {
      if (value === undefined) delete process.env.ADMIN_EMAIL;
      else process.env.ADMIN_EMAIL = value;
      await expectError(await requireAdmin(), 'ADMIN_NOT_CONFIGURED', 503);
      assert.equal(creations, 0);
    }
  });
  test('missing user or session is unauthorized', async () => {
    user = null;
    await expectError(await requireAdmin(), 'UNAUTHORIZED', 401);
    authError = new AuthSessionMissingError();
    await expectError(await requireAdmin(), 'UNAUTHORIZED', 401);
  });
  test('other auth errors fail with unavailable status', async () => {
    authError = new Error('unavailable');
    await expectError(await requireAdmin(), 'AUTH_STATUS_UNAVAILABLE', 503);
  });
  for (const code of ['bad_jwt', 'no_authorization', 'unexpected_audience', 'refresh_token_not_found', 'refresh_token_already_used',
    'session_not_found', 'session_expired', 'user_not_found', 'user_banned', 'invalid_credentials']) {
    test(`credential rejection ${code} clears only this session and returns 401`, async () => {
      for (const name of ['sb-project-auth-token', 'sb-project-auth-token.0', 'sb-project-auth-token.1',
        'sb-project-auth-token-user.0', 'preference', 'sb-other-auth-token']) cookieValues.set(name, 'sentinel');
      authError = new AuthApiError('secret sentinel', 401, code);
      const logs: unknown[][] = [];
      const original = console.error;
      console.error = (...args: unknown[]) => { logs.push(args); };
      try {
        await expectError(await requireAdmin(), 'UNAUTHORIZED', 401);
        await expectError(await requireAdminMutation(request()), 'UNAUTHORIZED', 401);
      } finally { console.error = original; }
      assert.deepEqual([...cookieValues.keys()], ['preference', 'sb-other-auth-token']);
      assert.equal(mfaCalls, 0);
      assert.ok(JSON.stringify(logs).includes('UNAUTHORIZED'));
      assert.ok(!JSON.stringify(logs).includes('secret sentinel'));
    });
  }
  for (const [code, status] of [['unexpected_failure', 500], ['request_timeout', 504],
    ['over_request_rate_limit', 429], ['future_error', 401], ['bad_jwt', 503], ['bad_jwt', 429]] as const) {
    test(`upstream ${code}/${status} keeps cookies and returns 503`, async () => {
      cookieValues.set('sb-project-auth-token.0', 'sentinel');
      authError = new AuthApiError('unavailable', status, code);
      await expectError(await requireAdmin(), 'AUTH_STATUS_UNAVAILABLE', 503);
      assert.equal(cookieValues.size, 1);
      assert.equal(mfaCalls, 0);
    });
  }
  test('non-admin email is forbidden', async () => {
    user!.email = 'other@example.invalid';
    await expectError(await requireAdmin(), 'FORBIDDEN', 403);
  });
  test('admin email matches ignoring case and whitespace', async () => {
    process.env.ADMIN_EMAIL = ' Admin@Example.Invalid ';
    user!.email = ' ADMIN@example.invalid ';
    const result = await requireAdmin();
    assert.equal(result.ok, true);
    if (result.ok) assert.equal(result.adminEmail, 'admin@example.invalid');
  });
  for (const [headers, code, status] of [
    [{ 'content-type': 'text/plain' }, 'INVALID_CONTENT_TYPE', 415],
    [{ origin: 'https://other.example.invalid' }, 'INVALID_ORIGIN', 403],
    [{ 'sec-fetch-site': 'cross-site' }, 'CROSS_SITE_REQUEST', 403],
  ] as const) {
    test(`mutation rejects ${code} before MFA lookup`, async () => {
      await expectError(await requireAdminMutation(request(headers)), code, status);
      assert.equal(mfaCalls, 0);
    });
  }
  test('production mutations require configured ADMIN_ORIGIN', async () => {
    delete process.env.ADMIN_ORIGIN;
    await expectError(await requireAdminMutation(request()), 'ADMIN_ORIGIN_NOT_CONFIGURED', 503);
    assert.equal(mfaCalls, 0);
  });
  test('MFA errors fail with unavailable status', async () => {
    mfaError = new Error('unavailable');
    await expectError(await requireAdminMutation(request()), 'MFA_STATUS_UNAVAILABLE', 503);
  });
  test('aal1 cannot mutate', async () => {
    level = 'aal1';
    await expectError(await requireAdminMutation(request()), 'MFA_REQUIRED', 403);
  });
  test('admin reads require a verified second factor, not only the proxy', async () => {
    level = 'aal1';
    await expectError(await requireAdmin(), 'MFA_REQUIRED', 403);
    mfaError = new Error('unavailable');
    await expectError(await requireAdmin(), 'MFA_STATUS_UNAVAILABLE', 503);
  });
  test('aal2 admin read succeeds after one MFA lookup', async () => {
    assert.equal((await requireAdmin()).ok, true);
    assert.equal(mfaCalls, 1);
  });
  test('aal2 same-origin JSON mutation succeeds', async () => {
    assert.equal((await requireAdminMutation(request())).ok, true);
    assert.equal(mfaCalls, 1);
  });
}
