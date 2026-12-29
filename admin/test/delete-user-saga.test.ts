// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { describe, test } from 'node:test';

import {
  createDeletionCapability,
  interpretDeletionSagaResponse,
  normalizeAdminDeletionRequest,
} from '../lib/users/delete-user-saga';

const OPERATION_ID = '44444444-4444-4444-8444-444444444444';

describe('admin durable account deletion', () => {
  test('creates an opaque 32-byte capability for every invocation', () => {
    const first = createDeletionCapability();
    const second = createDeletionCapability();

    assert.equal(Uint8Array.from(atob(first), (value) => value.charCodeAt(0)).length, 32);
    assert.equal(Uint8Array.from(atob(second), (value) => value.charCodeAt(0)).length, 32);
    assert.notEqual(first, second);
  });

  test('normalizes only the two allowed admin request shapes', () => {
    const userId = '11111111-1111-4111-8111-111111111111';
    assert.deepEqual(normalizeAdminDeletionRequest({ userId }), {
      userId,
      retryHermesCleanup: false,
    });
    assert.deepEqual(
      normalizeAdminDeletionRequest({ userId, retryHermesCleanup: true }),
      { userId, retryHermesCleanup: true }
    );
    for (const malformed of [
      { userId, retryHermesCleanup: 'true' },
      { userId, retryHermesCleanup: null },
      { userId, extra: true },
      { userId: 'not-a-uuid' },
    ]) {
      assert.equal(normalizeAdminDeletionRequest(malformed), null);
    }
  });

  test('accepts only explicit terminal completion', () => {
    assert.deepEqual(
      interpretDeletionSagaResponse(
        {
          success: true,
          status: 'completed',
          operation_id: OPERATION_ID,
          idempotent: true,
          hermes_cleanup: 'verified',
        },
        200
      ),
      {
        kind: 'completed',
        body: {
          success: true,
          status: 'completed',
          operation_id: OPERATION_ID,
          idempotent: true,
          hermes_cleanup: 'verified',
        },
      }
    );

    assert.deepEqual(
      interpretDeletionSagaResponse({ success: true }, 200),
      {
        kind: 'rejected',
        errorCode: 'DELETE_SAGA_INVALID_RESPONSE',
        status: 502,
      }
    );
  });

  test('normalizes pending and retryable responses into bounded polling', () => {
    for (const payload of [
      {
        success: false,
        pending: true,
        status: 'quiescing',
        operation_id: OPERATION_ID,
        retry_after_seconds: 2,
        reason: 'quiescing',
        retryable: true,
        hermes_cleanup: 'pending',
      },
      {
        error: 'deletion_step_failed',
        retryable: true,
        status: 'external_storage',
        operation_id: OPERATION_ID,
        retry_after_seconds: 5,
        reason: 'cleanup_retry',
        hermes_cleanup: 'pending',
      },
    ]) {
      const outcome = interpretDeletionSagaResponse(payload, 503);
      assert.equal(outcome.kind, 'pending');
      if (outcome.kind === 'pending') {
        assert.equal(outcome.body.pending, true);
        assert.ok(outcome.retryAfterSeconds >= 1);
      }
    }
  });

  test('preserves paused Hermes reasons without turning retry back on', () => {
    for (const reason of [
      'inventory_unqualified',
      'automatic_retries_exhausted',
    ]) {
      const outcome = interpretDeletionSagaResponse(
        {
          success: false,
          pending: true,
          status: 'hermes',
          operation_id: OPERATION_ID,
          retry_after_seconds: 5,
          reason,
          retryable: false,
          hermes_cleanup: 'pending',
        },
        202
      );
      assert.equal(outcome.kind, 'pending');
      if (outcome.kind === 'pending') {
        assert.equal(outcome.body.reason, reason);
        assert.equal(outcome.body.retryable, false);
        assert.equal(outcome.body.hermes_cleanup, 'pending');
      }
    }
  });

  test('historical completion stays truthful', () => {
    const outcome = interpretDeletionSagaResponse(
      {
        success: true,
        status: 'completed',
        operation_id: OPERATION_ID,
        idempotent: true,
        hermes_cleanup: 'historical_unknown',
      },
      200
    );
    assert.equal(outcome.kind, 'completed');
    if (outcome.kind === 'completed') {
      assert.equal(outcome.body.hermes_cleanup, 'historical_unknown');
    }
  });

  test('keeps the route on the durable function and off the legacy RPC', () => {
    const route = readFileSync(
      new URL('../app/api/users/delete/route.ts', import.meta.url),
      'utf8'
    );
    assert.match(route, /functions\.invoke\(\s*'delete-user'/);
    assert.doesNotMatch(route, /admin_delete_user_data/);
    assert.match(route, /requireAdminMutation/);
    assert.match(route, /CANNOT_DELETE_CURRENT_ADMIN/);
    assert.match(route, /normalizeAdminDeletionRequest/);
    assert.match(route, /retry_hermes_cleanup/);

    const page = readFileSync(
      new URL('../app/dashboard/users/[userId]/page.tsx', import.meta.url),
      'utf8'
    );
    assert.match(page, /MAX_DELETION_POLLS/);
    assert.match(page, /deleteInFlightRef/);
    assert.match(page, /Verifying that no active account data remains/);
    assert.match(page, /Automatic Hermes cleanup retries are paused/);
    assert.match(page, /deletePaused/);
    assert.match(page, /retryHermesCleanup/);
    assert.match(page, /'Retry'/);
    assert.match(page, /historical operation has no Hermes cleanup proof/);
    assert.doesNotMatch(page, /profile_deleted/);
  });
});
