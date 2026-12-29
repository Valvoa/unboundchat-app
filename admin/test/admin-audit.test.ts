// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { describe, test } from 'node:test';
import {
  AdminOperationAction,
  type AdminAuditClient,
  hashAdminAuditEmail,
  runAdminAuditedOperation,
} from '../lib/auth/admin-audit';

type StoredEvent = Record<string, unknown>;

function createFakeClient(options: { failInsertAt?: number; timeline?: string[] } = {}) {
  const persistedEvents: StoredEvent[] = [];
  const submittedEvents: StoredEvent[] = [];
  let insertCount = 0;

  const client: AdminAuditClient = {
    from(table) {
      if (table !== 'admin_operation_events') {
        throw new Error(`Unexpected table: ${table}`);
      }
      return {
        async insert(event) {
          insertCount += 1;
          submittedEvents.push(event);
          options.timeline?.push(`audit:${event.stage}`);
          if (insertCount === options.failInsertAt) {
            return { error: { message: 'database detail must not be logged' } };
          }
          persistedEvents.push(event);
          return { error: null };
        },
      };
    },
  };

  return { client, persistedEvents, submittedEvents };
}

async function captureConsoleErrors<T>(
  operation: () => Promise<T>
): Promise<{ result: T; calls: unknown[][] }> {
  const originalConsoleError = console.error;
  const calls: unknown[][] = [];
  console.error = (...args: unknown[]) => {
    calls.push(args);
  };

  try {
    return { result: await operation(), calls };
  } finally {
    console.error = originalConsoleError;
  }
}

const actorUserId = 'b6aa3990-c3e8-40aa-9184-17c8549d1bed';
const targetUserId = 'da4ef56c-3f3c-4558-ae5b-03480e32bfdf';


describe('runAdminAuditedOperation', () => {
  test('persists attempted before the effect and succeeded after it', async () => {
    const timeline: string[] = [];
    const { client, persistedEvents } = createFakeClient({ timeline });

    const result = await runAdminAuditedOperation(client, {
      actorUserId,
      action: AdminOperationAction.USER_DELETE,
      targetUserId,
      effect: async () => {
        timeline.push('effect');
        return { ok: true, value: { deleted: true } };
      },
    });

    assert.deepEqual(result, { ok: true, value: { deleted: true } });
    assert.deepEqual(timeline, ['audit:attempted', 'effect', 'audit:succeeded']);
    assert.deepEqual(
      persistedEvents.map((event) => event.stage),
      ['attempted', 'succeeded']
    );
    assert.equal(persistedEvents[0]?.operation_id, persistedEvents[1]?.operation_id);
  });

  test('fails closed without invoking the effect when attempted evidence cannot be inserted', async () => {
    const { client, persistedEvents, submittedEvents } = createFakeClient({ failInsertAt: 1 });
    let effectInvocations = 0;

    const { result, calls: errorLog } = await captureConsoleErrors(() =>
      runAdminAuditedOperation(client, {
        actorUserId,
        action: AdminOperationAction.USER_DELETE,
        targetUserId,
        effect: async () => {
          effectInvocations += 1;
          return { ok: true, value: null };
        },
      })
    );

    assert.deepEqual(result, {
      ok: false,
      errorCode: 'AUDIT_ATTEMPT_FAILED',
      status: 503,
    });
    assert.equal(effectInvocations, 0);
    assert.equal(submittedEvents.length, 1);
    assert.equal(persistedEvents.length, 0);
    assert.deepEqual(errorLog[0], [
      '[admin-audit]',
      {
        route: 'users/delete',
        action: 'user.delete',
        stage: 'attempted',
        error_code: 'AUDIT_ATTEMPT_FAILED',
      },
    ]);
  });

  test('persists a failed terminal event with the stable effect error', async () => {
    const { client, persistedEvents } = createFakeClient();

    const { result, calls: errorLog } = await captureConsoleErrors(() =>
      runAdminAuditedOperation(client, {
        actorUserId,
        action: AdminOperationAction.USER_DELETE,
        targetUserId,
        effect: async () => ({ ok: false, errorCode: 'RPC_FAILED', status: 500 }),
      })
    );

    assert.deepEqual(result, { ok: false, errorCode: 'RPC_FAILED', status: 500 });
    assert.deepEqual(
      persistedEvents.map((event) => event.stage),
      ['attempted', 'failed']
    );
    assert.equal(persistedEvents[1]?.error_code, 'RPC_FAILED');
    assert.deepEqual(errorLog[0], [
      '[admin-audit]',
      {
        route: 'users/delete',
        action: 'user.delete',
        stage: 'failed',
        error_code: 'RPC_FAILED',
      },
    ]);
  });

  test('preserves completed success if terminal evidence cannot be inserted', async () => {
    const { client, persistedEvents, submittedEvents } = createFakeClient({ failInsertAt: 2 });
    let effectCompleted = false;

    const { result, calls: errorLog } = await captureConsoleErrors(() =>
      runAdminAuditedOperation(client, {
        actorUserId,
        action: AdminOperationAction.USER_DELETE,
        targetUserId,
        effect: async () => {
          effectCompleted = true;
          return { ok: true, value: 'deleted' };
        },
      })
    );

    assert.equal(effectCompleted, true);
    assert.deepEqual(result, { ok: true, value: 'deleted' });
    assert.deepEqual(
      submittedEvents.map((event) => event.stage),
      ['attempted', 'succeeded']
    );
    assert.deepEqual(
      persistedEvents.map((event) => event.stage),
      ['attempted']
    );
    assert.deepEqual(errorLog[0], [
      '[admin-audit]',
      {
        route: 'users/delete',
        action: 'user.delete',
        stage: 'succeeded',
        error_code: 'AUDIT_TERMINAL_FAILED',
      },
    ]);
  });

  test('preserves the effect failure if its terminal evidence cannot be inserted', async () => {
    const { client, persistedEvents } = createFakeClient({ failInsertAt: 2 });

    const { result, calls: errorLog } = await captureConsoleErrors(() =>
      runAdminAuditedOperation(client, {
        actorUserId,
        action: AdminOperationAction.USER_DELETE,
        targetUserId,
        effect: async () => ({
          ok: false,
          errorCode: 'RPC_FAILED',
          status: 500,
        }),
      })
    );

    assert.deepEqual(result, {
      ok: false,
      errorCode: 'RPC_FAILED',
      status: 500,
    });
    assert.deepEqual(
      persistedEvents.map((event) => event.stage),
      ['attempted']
    );
    assert.deepEqual(
      errorLog.map((call) => (call[1] as { error_code: string }).error_code),
      ['AUDIT_TERMINAL_FAILED', 'RPC_FAILED']
    );
  });

  test('sanitizes invalid error codes before storing or logging them', async () => {
    const { client, persistedEvents } = createFakeClient();
    const sensitiveError = 'failed for target@example.com';

    const { result, calls: errorLog } = await captureConsoleErrors(() =>
      runAdminAuditedOperation(client, {
        actorUserId,
        action: AdminOperationAction.USER_DELETE,
        targetUserId,
        effect: async () => ({ ok: false, errorCode: sensitiveError, status: 500 }),
      })
    );

    assert.deepEqual(result, {
      ok: false,
      errorCode: 'OPERATION_FAILED',
      status: 500,
    });
    const terminal = persistedEvents[1];
    assert.deepEqual(
      {
        actor_user_id: terminal?.actor_user_id,
        action: terminal?.action,
        stage: terminal?.stage,
        target_user_id: terminal?.target_user_id,
        target_ref: terminal?.target_ref,
        error_code: terminal?.error_code,
        metadata: terminal?.metadata,
      },
      {
        actor_user_id: actorUserId,
        action: 'user.delete',
        stage: 'failed',
        target_user_id: targetUserId,
        target_ref: null,
        error_code: 'OPERATION_FAILED',
        metadata: {},
      }
    );
    assert.deepEqual(errorLog[0], [
      '[admin-audit]',
      {
        route: 'users/delete',
        action: 'user.delete',
        stage: 'failed',
        error_code: 'OPERATION_FAILED',
      },
    ]);
    assert.doesNotMatch(JSON.stringify(persistedEvents), /target@example\.com/);
    assert.doesNotMatch(JSON.stringify(errorLog), /target@example\.com/);
  });
});

describe('hashAdminAuditEmail', () => {
  test('is normalized, deterministic, and never returns the raw email', async () => {
    const rawEmail = '  Target.User+Promo@Example.COM  ';
    const first = await hashAdminAuditEmail(rawEmail);
    const second = await hashAdminAuditEmail('target.user+promo@example.com');

    assert.equal(first, second);
    assert.match(first, /^[0-9a-f]{64}$/);
    assert.doesNotMatch(first, /target\.user\+promo@example\.com/);
  });

  test('stores only the hash as a promo target reference', async () => {
    const rawEmail = 'private-target@example.com';
    const targetRef = await hashAdminAuditEmail(rawEmail);
    const { client, persistedEvents } = createFakeClient();

    const result = await runAdminAuditedOperation(client, {
      actorUserId,
      action: AdminOperationAction.PROMO_GRANT,
      targetRef,
      effect: async () => ({ ok: true, value: true }),
    });

    assert.deepEqual(result, { ok: true, value: true });
    assert.equal(persistedEvents.length, 2);
    assert.equal(
      persistedEvents.every((event) => event.target_ref === targetRef),
      true
    );
    assert.equal(
      persistedEvents.every((event) => event.target_user_id === null),
      true
    );
    assert.doesNotMatch(JSON.stringify(persistedEvents), /private-target@example\.com/);
  });
});
