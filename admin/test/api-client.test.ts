// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { describe, test } from 'node:test';
import {
  AdminApiError,
  adminErrorRecoveryPath,
  normalizeAdminApiError,
  expectAdminArray,
  expectAdminObject,
  parseAdminResponse,
} from '../lib/api/client';

async function rejection<T>(promise: Promise<T>): Promise<AdminApiError> {
  try {
    await promise;
  } catch (error) {
    assert.ok(error instanceof AdminApiError);
    return error;
  }
  throw new Error('Expected AdminApiError');
}

describe('parseAdminResponse', () => {
  test('returns a successful JSON body', async () => {
    const body = await parseAdminResponse<{ total: number }>(
      Response.json({ total: 42 })
    );
    assert.deepEqual(body, { total: 42 });
  });

  test('preserves safe server codes but never exposes server detail', async () => {
    const error = await rejection(
      parseAdminResponse(
        Response.json(
          {
            error: 'SUPABASE_QUERY_FAILED',
            detail: 'select failed for private-user@example.com',
          },
          { status: 503 }
        )
      )
    );

    assert.equal(error.code, 'SUPABASE_QUERY_FAILED');
    assert.equal(error.status, 503);
    assert.equal(error.message, 'Admin data is temporarily unavailable. Try again.');
    assert.doesNotMatch(error.message, /private-user|select failed/);
  });

  test('rejects unsafe error values with a sanitized status message', async () => {
    const error = await rejection(
      parseAdminResponse(
        Response.json(
          { error: 'database failed for target@example.com' },
          { status: 500 }
        )
      )
    );

    assert.equal(error.code, 'HTTP_500');
    assert.equal(
      error.message,
      'The admin service could not complete the request. Try again.'
    );
    assert.doesNotMatch(error.message, /target@example\.com/);
  });

  test('rejects unreadable successful bodies instead of treating them as data', async () => {
    const error = await rejection(
      parseAdminResponse(new Response('<html>not json</html>', { status: 200 }))
    );
    assert.equal(error.code, 'INVALID_RESPONSE');
    assert.equal(error.status, 200);
  });

  test('accepts an empty successful response only for 204', async () => {
    const result = await parseAdminResponse<void>(new Response(null, { status: 204 }));
    assert.equal(result, undefined);
  });
});

describe('admin error recovery', () => {
  test('routes expired sessions to sign-in and AAL failures to verification', () => {
    assert.equal(
      adminErrorRecoveryPath(new AdminApiError('UNAUTHORIZED', 401)),
      '/login'
    );
    assert.equal(
      adminErrorRecoveryPath(new AdminApiError('MFA_REQUIRED', 403)),
      '/mfa'
    );
    assert.equal(
      adminErrorRecoveryPath(new AdminApiError('RPC_FAILED', 500)),
      null
    );
  });

  test('normalizes unknown failures without exposing their messages', () => {
    const normalized = normalizeAdminApiError(
      new Error('secret database hostname and credentials')
    );
    assert.equal(normalized.code, 'NETWORK_ERROR');
    assert.doesNotMatch(normalized.message, /secret|hostname|credentials/);
  });
});

describe('admin response shapes', () => {
  test('accepts expected collection and object shapes', () => {
    assert.deepEqual(expectAdminArray<number>([1, 2]), [1, 2]);
    assert.deepEqual(expectAdminObject<{ total: number }>({ total: 2 }), {
      total: 2,
    });
  });

  test('rejects wrong successful response shapes as observable failures', () => {
    assert.throws(
      () => expectAdminArray({ data: [] }),
      (error) =>
        error instanceof AdminApiError && error.code === 'INVALID_RESPONSE'
    );
    assert.throws(
      () => expectAdminObject([]),
      (error) =>
        error instanceof AdminApiError && error.code === 'INVALID_RESPONSE'
    );
  });
});
