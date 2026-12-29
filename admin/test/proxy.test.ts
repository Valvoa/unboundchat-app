// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { beforeEach, test } from 'node:test';
import { AuthApiError, AuthSessionMissingError } from '@supabase/supabase-js';
import { NextRequest } from 'next/server';
// @ts-expect-error -- Bun supplies module mocking without @types/bun.
import { mock } from 'bun:test';

if (process.env.ADMIN_PROXY_TEST_CHILD !== '1') {
  test('admin proxy (isolated module mocks)', () => {
    const run = spawnSync(process.execPath, ['test', import.meta.filename], {
      timeout: 15_000,
      env: { ...process.env, ADMIN_PROXY_TEST_CHILD: '1' }, encoding: 'utf8',
    });
    assert.equal(run.status, 0, run.stdout + run.stderr);
  });
} else {
  let error: unknown = null;
  let email = 'admin@example.invalid';
  let level = 'aal2';
  let mfaError: unknown = null;
  let mfaCalls = 0;
  mock.module('@supabase/ssr', () => ({ createServerClient: () => ({ auth: {
    getUser: async () => ({ data: { user: { id: 'admin', email } }, error }),
    signOut: async () => ({ error: null }),
    mfa: { getAuthenticatorAssuranceLevel: async () => {
      mfaCalls += 1;
      return { data: { currentLevel: level }, error: mfaError };
    } },
  } }) }));
  const { proxy } = await import('../proxy');
  beforeEach(() => {
    process.env.ADMIN_EMAIL = 'admin@example.invalid';
    process.env.NEXT_PUBLIC_SUPABASE_URL = 'https://project.supabase.co';
    error = mfaError = null;
    email = 'admin@example.invalid';
    level = 'aal2';
    mfaCalls = 0;
  });
  function request(path: string) {
    return new NextRequest(`https://admin.example.invalid${path}`, { headers: {
      cookie: 'sb-project-auth-token=sentinel; sb-project-auth-token.0=sentinel; sb-project-auth-token.1=sentinel; sb-project-auth-token-user.0=sentinel; preference=keep; sb-other-auth-token=keep',
    } });
  }
  for (const code of ['bad_jwt', 'no_authorization', 'unexpected_audience', 'refresh_token_not_found', 'refresh_token_already_used',
    'session_not_found', 'session_expired', 'user_not_found', 'user_banned', 'invalid_credentials']) {
    for (const path of ['/api/users', '/dashboard']) {
      test(`${code} on ${path} recovers sign-in and expires only session cookies`, async () => {
        error = new AuthApiError('secret sentinel', 401, code);
        const logs: unknown[][] = [];
        const original = console.error;
        console.error = (...args: unknown[]) => { logs.push(args); };
        let response;
        try { response = await proxy(request(path)); }
        finally { console.error = original; }
        assert.equal(response.status, path.startsWith('/api/') ? 401 : 307);
        if (path.startsWith('/api/')) assert.deepEqual(await response.json(), { error: 'UNAUTHORIZED' });
        else assert.equal(response.headers.get('location'), 'https://admin.example.invalid/login');
        assert.deepEqual(response.cookies.getAll().map(c => c.name).sort(), [
          'sb-project-auth-token', 'sb-project-auth-token.0', 'sb-project-auth-token.1', 'sb-project-auth-token-user.0',
        ].sort());
        for (const cookie of response.cookies.getAll()) {
          assert.equal(cookie.maxAge, 0);
          assert.equal(cookie.value, '');
          assert.equal(cookie.path, '/');
        }
        assert.equal(response.headers.get('cache-control'), 'no-store, max-age=0');
        assert.ok(response.headers.get('content-security-policy'));
        assert.equal(mfaCalls, 0);
        assert.ok(JSON.stringify(logs).includes('UNAUTHORIZED'));
        assert.ok(!JSON.stringify(logs).includes('secret sentinel'));
      });
    }
  }
  for (const [code, status] of [['unexpected_failure', 500], ['request_timeout', 504],
    ['over_request_rate_limit', 429], ['future_error', 401], ['bad_jwt', 503], ['bad_jwt', 429]] as const) {
    test(`${code}/${status} remains an outage without clearing cookies`, async () => {
      error = new AuthApiError('unavailable', status, code);
      for (const path of ['/api/users', '/dashboard']) {
        const response = await proxy(request(path));
        assert.equal(response.status, 503);
        assert.equal(response.cookies.getAll().length, 0);
      }
    });
  }
  test('missing sessions recover sign-in', async () => {
    error = new AuthSessionMissingError();
    assert.equal((await proxy(request('/api/users'))).status, 401);
    assert.equal((await proxy(request('/dashboard'))).status, 307);
  });
  test('email and MFA enforcement remain mandatory', async () => {
    email = 'other@example.invalid';
    assert.deepEqual(await (await proxy(request('/api/users'))).json(), { error: 'FORBIDDEN' });
    email = 'admin@example.invalid';
    level = 'aal1';
    assert.deepEqual(await (await proxy(request('/api/users'))).json(), { error: 'MFA_REQUIRED' });
    assert.equal((await proxy(request('/dashboard'))).headers.get('location'), 'https://admin.example.invalid/mfa');
    assert.equal((await proxy(request('/mfa'))).status, 200);
    mfaError = new Error('unavailable');
    assert.equal((await proxy(request('/dashboard'))).status, 503);
    mfaError = null;
    level = 'aal2';
    assert.equal((await proxy(request('/dashboard'))).status, 200);
  });
}
