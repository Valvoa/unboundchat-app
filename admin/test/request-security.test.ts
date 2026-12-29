// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { describe, test } from 'node:test';
import {
  createContentSecurityPolicy,
  resolveAdminOrigin,
  validateAdminMutationRequest,
} from '../lib/auth/request-security';

function mutationRequest(
  headers: Record<string, string>,
  url = 'https://admin.example.com/api/promo/grant'
): Request {
  return new Request(url, {
    method: 'POST',
    headers,
    body: JSON.stringify({ email: 'user@example.com' }),
  });
}

describe('admin origin policy', () => {
  test('production fails closed without an explicit origin', () => {
    assert.equal(
      resolveAdminOrigin('https://admin.example.com/api', {
        configuredOrigin: '',
        isProduction: true,
      }),
      null
    );
  });

  test('development fallback accepts local hosts only', () => {
    assert.equal(
      resolveAdminOrigin('http://localhost:3001/api', {
        configuredOrigin: '',
        isProduction: false,
      }),
      'http://localhost:3001'
    );
    assert.equal(
      resolveAdminOrigin('https://admin.example.com/api', {
        configuredOrigin: '',
        isProduction: false,
      }),
      null
    );
  });

  test('production requires an exact HTTPS origin without path or credentials', () => {
    assert.equal(
      resolveAdminOrigin('https://ignored.example/api', {
        configuredOrigin: 'https://admin.example.com',
        isProduction: true,
      }),
      'https://admin.example.com'
    );
    assert.equal(
      resolveAdminOrigin('https://ignored.example/api', {
        configuredOrigin: 'http://admin.example.com',
        isProduction: true,
      }),
      null
    );
    assert.equal(
      resolveAdminOrigin('https://ignored.example/api', {
        configuredOrigin: 'https://admin.example.com/dashboard',
        isProduction: true,
      }),
      null
    );
  });
});

describe('admin mutation request policy', () => {
  const policy = {
    configuredOrigin: 'https://admin.example.com',
    isProduction: true,
  };

  test('accepts same-origin JSON requests', () => {
    assert.deepEqual(
      validateAdminMutationRequest(
        mutationRequest({
          origin: 'https://admin.example.com',
          'content-type': 'application/json; charset=utf-8',
          'sec-fetch-site': 'same-origin',
        }),
        policy
      ),
      { ok: true, allowedOrigin: 'https://admin.example.com' }
    );
  });

  test('rejects missing, mismatched, or cross-site origins', () => {
    assert.deepEqual(
      validateAdminMutationRequest(
        mutationRequest({ 'content-type': 'application/json' }),
        policy
      ),
      { ok: false, error: 'INVALID_ORIGIN', status: 403 }
    );
    assert.deepEqual(
      validateAdminMutationRequest(
        mutationRequest({
          origin: 'https://attacker.example',
          'content-type': 'application/json',
        }),
        policy
      ),
      { ok: false, error: 'INVALID_ORIGIN', status: 403 }
    );
    assert.deepEqual(
      validateAdminMutationRequest(
        mutationRequest({
          origin: 'https://admin.example.com',
          'content-type': 'application/json',
          'sec-fetch-site': 'cross-site',
        }),
        policy
      ),
      { ok: false, error: 'CROSS_SITE_REQUEST', status: 403 }
    );
  });

  test('rejects non-JSON mutation bodies', () => {
    assert.deepEqual(
      validateAdminMutationRequest(
        mutationRequest({
          origin: 'https://admin.example.com',
          'content-type': 'text/plain',
        }),
        policy
      ),
      { ok: false, error: 'INVALID_CONTENT_TYPE', status: 415 }
    );
  });
});

describe('content security policy', () => {
  test('allows only the configured Supabase origin for network calls', () => {
    const csp = createContentSecurityPolicy(
      'nonce-value',
      'https://project.supabase.co/rest/v1',
      false
    );

    assert.match(csp, /script-src 'self' 'nonce-nonce-value' 'strict-dynamic'/);
    assert.match(csp, /connect-src 'self' https:\/\/project\.supabase\.co/);
    assert.match(csp, /frame-ancestors 'none'/);
    assert.match(csp, /upgrade-insecure-requests/);
    assert.doesNotMatch(csp, /'unsafe-eval'/);
  });

  test('development enables React diagnostics without forcing HTTPS', () => {
    const csp = createContentSecurityPolicy('dev', undefined, true);
    assert.match(csp, /'unsafe-eval'/);
    assert.doesNotMatch(csp, /upgrade-insecure-requests/);
  });
});
