// SPDX-License-Identifier: MIT
const UUID_RE =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

const DELETION_STATES = new Set([
  'quiescing',
  'external_storage',
  'revenuecat',
  'relational',
  'hermes',
  'auth',
  'verifying',
  'completed',
]);

const PENDING_REASONS = new Set([
  'quiescing',
  'lease_busy',
  'storage_remaining',
  'relational_remaining',
  'revenuecat_pending',
  'verification_residual',
  'cleanup_pending',
  'cleanup_retry',
  'inventory_unqualified',
  'automatic_retries_exhausted',
]);

const HERMES_CLEANUP_STATES = new Set([
  'pending',
  'verified',
  'pre_hermes_not_applicable',
  'historical_unknown',
]);

export type HermesCleanupState =
  | 'pending'
  | 'verified'
  | 'pre_hermes_not_applicable'
  | 'historical_unknown';

export type NormalizedAdminDeletionRequest = {
  userId: string;
  retryHermesCleanup: boolean;
};

export type AdminDeletionProgress = {
  success: false;
  pending: true;
  status: string;
  operation_id: string;
  retry_after_seconds: number;
  reason: string;
  retryable: boolean;
  hermes_cleanup: HermesCleanupState;
};

export type AdminDeletionCompleted = {
  success: true;
  status: 'completed';
  operation_id: string;
  idempotent: boolean;
  hermes_cleanup: HermesCleanupState;
};

export type AdminDeletionOutcome =
  | { kind: 'completed'; body: AdminDeletionCompleted }
  | {
      kind: 'pending';
      body: AdminDeletionProgress;
      retryAfterSeconds: number;
    }
  | { kind: 'rejected'; errorCode: string; status: number };

export function createDeletionCapability(): string {
  const bytes = crypto.getRandomValues(new Uint8Array(32));
  let binary = '';
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary);
}

export function normalizeAdminDeletionRequest(
  value: unknown
): NormalizedAdminDeletionRequest | null {
  if (!isRecord(value)) return null;
  const keys = Object.keys(value);
  if (
    keys.length < 1 ||
    keys.length > 2 ||
    !Object.hasOwn(value, 'userId') ||
    (keys.length === 2 && !Object.hasOwn(value, 'retryHermesCleanup')) ||
    typeof value.userId !== 'string' ||
    !UUID_RE.test(value.userId) ||
    (Object.hasOwn(value, 'retryHermesCleanup') &&
      typeof value.retryHermesCleanup !== 'boolean')
  ) {
    return null;
  }
  return {
    userId: value.userId,
    retryHermesCleanup: value.retryHermesCleanup === true,
  };
}

export function interpretDeletionSagaResponse(
  value: unknown,
  upstreamStatus: number
): AdminDeletionOutcome {
  if (!isRecord(value)) {
    return rejectedForStatus(upstreamStatus);
  }

  const operationId = value.operation_id;
  const status = value.status;
  if (
    typeof operationId === 'string' &&
    UUID_RE.test(operationId) &&
    status === 'completed' &&
    value.success === true &&
    isHermesCleanupState(value.hermes_cleanup) &&
    value.hermes_cleanup !== 'pending'
  ) {
    return {
      kind: 'completed',
      body: {
        success: true,
        status: 'completed',
        operation_id: operationId,
        idempotent: value.idempotent === true,
        hermes_cleanup: value.hermes_cleanup,
      },
    };
  }

  const retryAfterSeconds = value.retry_after_seconds;
  const retryable = value.retryable;
  if (
    typeof operationId === 'string' &&
    UUID_RE.test(operationId) &&
    typeof status === 'string' &&
    DELETION_STATES.has(status) &&
    status !== 'completed' &&
    Number.isSafeInteger(retryAfterSeconds) &&
    typeof retryAfterSeconds === 'number' &&
    retryAfterSeconds >= 1 &&
    retryAfterSeconds <= 86_400 &&
    typeof value.reason === 'string' &&
    PENDING_REASONS.has(value.reason) &&
    typeof retryable === 'boolean' &&
    isHermesCleanupState(value.hermes_cleanup) &&
    (value.pending === true || value.retryable === true)
  ) {
    return {
      kind: 'pending',
      body: {
        success: false,
        pending: true,
        status,
        operation_id: operationId,
        retry_after_seconds: retryAfterSeconds,
        reason: value.reason,
        retryable,
        hermes_cleanup: value.hermes_cleanup,
      },
      retryAfterSeconds,
    };
  }

  if (value.error === 'operation_binding_mismatch') {
    return {
      kind: 'rejected',
      errorCode: 'DELETE_SAGA_CONFLICT',
      status: 409,
    };
  }
  if (
    value.error === 'admin_authorization_required' ||
    value.error === 'authorization_required'
  ) {
    return {
      kind: 'rejected',
      errorCode: 'DELETE_SAGA_AUTHORIZATION_FAILED',
      status: 403,
    };
  }
  return rejectedForStatus(upstreamStatus);
}

function isHermesCleanupState(value: unknown): value is HermesCleanupState {
  return typeof value === 'string' && HERMES_CLEANUP_STATES.has(value);
}

function rejectedForStatus(upstreamStatus: number): AdminDeletionOutcome {
  return {
    kind: 'rejected',
    errorCode:
      upstreamStatus >= 500
        ? 'DELETE_SAGA_UNAVAILABLE'
        : 'DELETE_SAGA_INVALID_RESPONSE',
    status: upstreamStatus >= 500 ? 503 : 502,
  };
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}
