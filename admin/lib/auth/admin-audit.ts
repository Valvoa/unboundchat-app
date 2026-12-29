// SPDX-License-Identifier: MIT
const ADMIN_OPERATION_ACTIONS = {
  PROMO_GRANT: 'promo.grant',
  PROMO_REVOKE: 'promo.revoke',
  USER_DELETE: 'user.delete',
} as const;

export const AdminOperationAction = ADMIN_OPERATION_ACTIONS;

export type AdminOperationAction =
  (typeof ADMIN_OPERATION_ACTIONS)[keyof typeof ADMIN_OPERATION_ACTIONS];

type AdminOperationStage = 'attempted' | 'succeeded' | 'failed';

type AdminOperationEventInsert = {
  operation_id: string;
  actor_user_id: string;
  action: AdminOperationAction;
  stage: AdminOperationStage;
  target_user_id: string | null;
  target_ref: string | null;
  error_code: string | null;
  metadata: Record<string, never>;
};

export type AdminAuditClient = {
  from(table: 'admin_operation_events'): {
    insert(event: AdminOperationEventInsert): PromiseLike<{ error: unknown | null }>;
  };
};

type AdminOperationTarget =
  | { targetUserId: string; targetRef?: never }
  | { targetRef: string; targetUserId?: never };

type AdminOperationEffect<T> =
  | { ok: true; value: T }
  | { ok: false; errorCode: string; status: number };

type AdminOperationResult<T> =
  | { ok: true; value: T }
  | { ok: false; errorCode: string; status: number };

type RunAdminOperationOptions<T> = AdminOperationTarget & {
  actorUserId: string;
  action: AdminOperationAction;
  effect: () => Promise<AdminOperationEffect<T>>;
};

const ACTION_ROUTES: Record<AdminOperationAction, string> = {
  [AdminOperationAction.PROMO_GRANT]: 'promo/grant',
  [AdminOperationAction.PROMO_REVOKE]: 'promo/revoke',
  [AdminOperationAction.USER_DELETE]: 'users/delete',
};

const SAFE_ERROR_CODE = /^[A-Z][A-Z0-9_]{0,63}$/;
const FALLBACK_OPERATION_ERROR = 'OPERATION_FAILED';
const AUDIT_ATTEMPT_ERROR = 'AUDIT_ATTEMPT_FAILED';
const AUDIT_TERMINAL_ERROR = 'AUDIT_TERMINAL_FAILED';

function sanitizeErrorCode(errorCode: string): string {
  return SAFE_ERROR_CODE.test(errorCode) ? errorCode : FALLBACK_OPERATION_ERROR;
}

function logSanitizedAuditError(
  action: AdminOperationAction,
  stage: AdminOperationStage,
  errorCode: string
): void {
  console.error('[admin-audit]', {
    route: ACTION_ROUTES[action],
    action,
    stage,
    error_code: sanitizeErrorCode(errorCode),
  });
}

async function insertEvent(
  client: AdminAuditClient,
  event: AdminOperationEventInsert
): Promise<boolean> {
  try {
    const { error } = await client.from('admin_operation_events').insert(event);
    return !error;
  } catch {
    return false;
  }
}

export async function hashAdminAuditEmail(email: string): Promise<string> {
  const normalizedEmail = email.trim().toLowerCase();
  const bytes = new TextEncoder().encode(normalizedEmail);
  const digest = await crypto.subtle.digest('SHA-256', bytes);
  return Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, '0')).join('');
}

export async function runAdminAuditedOperation<T>(
  client: AdminAuditClient,
  options: RunAdminOperationOptions<T>
): Promise<AdminOperationResult<T>> {
  const operationId = crypto.randomUUID();
  const target = {
    target_user_id: options.targetUserId ?? null,
    target_ref: options.targetRef ?? null,
  };
  const attempted: AdminOperationEventInsert = {
    operation_id: operationId,
    actor_user_id: options.actorUserId,
    action: options.action,
    stage: 'attempted',
    ...target,
    error_code: null,
    metadata: {},
  };

  if (!(await insertEvent(client, attempted))) {
    logSanitizedAuditError(options.action, 'attempted', AUDIT_ATTEMPT_ERROR);
    return { ok: false, errorCode: AUDIT_ATTEMPT_ERROR, status: 503 };
  }

  let effectResult: AdminOperationEffect<T>;
  try {
    effectResult = await options.effect();
  } catch {
    effectResult = { ok: false, errorCode: FALLBACK_OPERATION_ERROR, status: 500 };
  }

  const errorCode = effectResult.ok ? null : sanitizeErrorCode(effectResult.errorCode);
  const terminalStage: AdminOperationStage = effectResult.ok ? 'succeeded' : 'failed';
  const terminal: AdminOperationEventInsert = {
    operation_id: operationId,
    actor_user_id: options.actorUserId,
    action: options.action,
    stage: terminalStage,
    ...target,
    error_code: errorCode,
    metadata: {},
  };

  if (!(await insertEvent(client, terminal))) {
    logSanitizedAuditError(options.action, terminalStage, AUDIT_TERMINAL_ERROR);
  }

  if (!effectResult.ok) {
    logSanitizedAuditError(options.action, 'failed', errorCode!);
    return { ok: false, errorCode: errorCode!, status: effectResult.status };
  }

  return { ok: true, value: effectResult.value };
}
