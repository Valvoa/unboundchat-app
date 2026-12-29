// SPDX-License-Identifier: MIT
const SAFE_ERROR_CODE = /^[A-Z][A-Z0-9_]{0,63}$/;

const ERROR_MESSAGES: Readonly<Record<string, string>> = {
  ADMIN_NOT_CONFIGURED:
    'The admin service is not configured. Check the production environment.',
  ADMIN_ORIGIN_NOT_CONFIGURED:
    'The admin request origin is not configured. Check the production environment.',
  AUDIT_ATTEMPT_FAILED:
    'The operation was not started because the audit log is unavailable. Try again later.',
  AUTH_STATUS_UNAVAILABLE:
    'Authentication status is temporarily unavailable. Try again.',
  CANNOT_DELETE_CURRENT_ADMIN:
    'The active admin account cannot delete its own data.',
  DELETE_SAGA_AUTHORIZATION_FAILED:
    'The durable deletion service rejected this admin session. Re-authenticate with two-step verification.',
  DELETE_SAGA_CONFLICT:
    'Another deletion operation is already bound to this account. Reload and retry after checking its status.',
  DELETE_SAGA_INVALID_RESPONSE:
    'The durable deletion service returned an unreadable status. No completion was assumed.',
  DELETE_SAGA_UNAVAILABLE:
    'The durable deletion service is temporarily unavailable. The operation can be safely retried.',
  CROSS_SITE_REQUEST:
    'The request was blocked by the admin security policy. Reload this page and try again.',
  FORBIDDEN:
    'This account is not authorized to use the admin console.',
  INVALID_CONTENT_TYPE:
    'The request format was rejected. Reload this page and try again.',
  INVALID_ORIGIN:
    'The request was blocked by the admin security policy. Reload this page and try again.',
  INVALID_RESPONSE:
    'The admin service returned an unreadable response. Try again.',
  MFA_REQUIRED:
    'Two-step verification is required before this operation can continue.',
  MFA_STATUS_UNAVAILABLE:
    'Two-step verification status is temporarily unavailable. Try again.',
  NETWORK_ERROR:
    'The admin service could not be reached. Check your connection and try again.',
  RPC_FAILED:
    'The admin service could not complete the operation. Try again.',
  SENTRY_API_FAILED:
    'Crash data is temporarily unavailable. Try again.',
  SENTRY_NOT_CONFIGURED:
    'Sentry is not configured for this deployment (SENTRY_AUTH_TOKEN, SENTRY_ORG, SENTRY_PROJECT).',
  USER_NOT_FOUND:
    'No account exists with this id. It may have been deleted.',
  SUPABASE_QUERY_FAILED:
    'Admin data is temporarily unavailable. Try again.',
  UNAUTHORIZED:
    'Your admin session has expired. Sign in again.',
};

export class AdminApiError extends Error {
  readonly code: string;
  readonly status: number;

  constructor(code: string, status: number) {
    super(messageForCode(code, status));
    this.name = 'AdminApiError';
    this.code = code;
    this.status = status;
  }
}

function messageForCode(code: string, status: number): string {
  // Read deadlines and cancellation reuse existing safe copy. Mutations never
  // enter this deadline path: their transport outcome may remain unknown.
  if (code === 'READ_TIMEOUT' || code === 'REQUEST_CANCELLED') {
    return ERROR_MESSAGES.NETWORK_ERROR;
  }
  const knownMessage = ERROR_MESSAGES[code];
  if (knownMessage) return knownMessage;

  if (code.startsWith('INVALID_') || status === 400 || status === 415) {
    return 'The request was rejected. Review the input and try again.';
  }
  if (status === 401) return ERROR_MESSAGES.UNAUTHORIZED;
  if (status === 403) return ERROR_MESSAGES.FORBIDDEN;
  if (status === 404) return 'The requested admin data was not found.';
  if (status === 409) {
    return 'The admin data changed before the operation completed. Reload and try again.';
  }
  if (status === 429) {
    return 'The admin service is receiving too many requests. Wait and try again.';
  }
  if (status >= 500) {
    return 'The admin service could not complete the request. Try again.';
  }
  return 'The admin request failed. Try again.';
}

function responseErrorCode(body: unknown, status: number): string {
  if (
    body &&
    typeof body === 'object' &&
    'error' in body &&
    typeof body.error === 'string' &&
    SAFE_ERROR_CODE.test(body.error)
  ) {
    return body.error;
  }
  return `HTTP_${status}`;
}

export async function parseAdminResponse<T>(response: Response): Promise<T> {
  if (response.status === 204) {
    if (!response.ok) {
      throw new AdminApiError(`HTTP_${response.status}`, response.status);
    }
    return undefined as T;
  }

  let body: unknown;
  try {
    body = await response.json();
  } catch {
    if (!response.ok) {
      throw new AdminApiError(`HTTP_${response.status}`, response.status);
    }
    throw new AdminApiError('INVALID_RESPONSE', response.status);
  }

  if (!response.ok) {
    throw new AdminApiError(
      responseErrorCode(body, response.status),
      response.status
    );
  }

  return body as T;
}

const READ_DEADLINE_MS = 30_000;
let readSequence = 0;

// This boundary owns transport diagnostics. Never include the endpoint, body,
// native error message or caller-supplied abort reason in these records.
async function fetchAdminRead<T>(
  input: RequestInfo | URL,
  init?: RequestInit
): Promise<T> {
  const controller = new AbortController();
  const callerSignal = init?.signal ??
    (input instanceof Request ? input.signal : null);
  const operationId = ++readSequence;
  const started = performance.now();
  console.info({ event: 'admin.read.started', operationId });
  let abortError: AdminApiError | null = null;
  let rejectAbort!: (error: AdminApiError) => void;
  const aborted = new Promise<never>((_resolve, reject) => { rejectAbort = reject; });
  const abort = (code: 'READ_TIMEOUT' | 'REQUEST_CANCELLED') => {
    if (abortError) return;
    abortError = new AdminApiError(code, 0);
    rejectAbort(abortError);
    controller.abort();
  };
  const cancel = () => abort('REQUEST_CANCELLED');
  callerSignal?.addEventListener('abort', cancel, { once: true });
  const timer = setTimeout(() => abort('READ_TIMEOUT'), READ_DEADLINE_MS);
  try {
    // Race through body consumption as well as headers. The controller releases
    // native fetch resources; the race also bounds transports ignoring abort.
    if (callerSignal?.aborted) cancel();
    const operation = async () => {
      if (abortError) throw abortError;
      let response: Response;
      try {
        response = await fetch(input, { ...init, signal: controller.signal });
      } catch {
        throw new AdminApiError('NETWORK_ERROR', 0);
      }
      return parseAdminResponse<T>(response);
    };
    const value = await Promise.race([aborted, operation()]);
    console.info({ event: 'admin.read.ok', operationId,
      durationMs: Math.round(performance.now() - started) });
    return value;
  } catch (error) {
    const safeError = abortError ?? normalizeAdminApiError(error);
    const outcome = safeError.code === 'READ_TIMEOUT' ? 'timedOut'
      : safeError.code === 'REQUEST_CANCELLED' ? 'cancelled' : 'failed';
    // A syntactically valid server code can still contain arbitrary content.
    const errorCode = Object.hasOwn(ERROR_MESSAGES, safeError.code) ||
      /^HTTP_[1-5][0-9]{2}$/.test(safeError.code) ||
      safeError.code === 'READ_TIMEOUT' || safeError.code === 'REQUEST_CANCELLED'
      ? safeError.code : 'ADMIN_REQUEST_FAILED';
    console.info({ event: `admin.read.${outcome}`, operationId,
      durationMs: Math.round(performance.now() - started),
      errorCode, errorType: 'AdminApiError' });
    throw safeError;
  } finally {
    clearTimeout(timer);
    callerSignal?.removeEventListener('abort', cancel);
  }
}

export async function fetchAdminJson<T>(
  input: RequestInfo | URL,
  init?: RequestInit
): Promise<T> {
  const method = (init?.method ??
    (input instanceof Request ? input.method : 'GET')).toUpperCase();
  if (method === 'GET' || method === 'HEAD') return fetchAdminRead<T>(input, init);

  let response: Response;
  try {
    response = await fetch(input, init);
  } catch {
    throw new AdminApiError('NETWORK_ERROR', 0);
  }
  return parseAdminResponse<T>(response);
}

export function normalizeAdminApiError(error: unknown): AdminApiError {
  return error instanceof AdminApiError
    ? error
    : new AdminApiError('NETWORK_ERROR', 0);
}

export function expectAdminArray<T>(value: unknown): T[] {
  if (!Array.isArray(value)) {
    throw new AdminApiError('INVALID_RESPONSE', 200);
  }
  return value as T[];
}

export function expectAdminObject<T extends object>(value: unknown): T {
  if (!value || typeof value !== 'object' || Array.isArray(value)) {
    throw new AdminApiError('INVALID_RESPONSE', 200);
  }
  return value as T;
}

export function adminErrorRecoveryPath(error: unknown): '/login' | '/mfa' | null {
  if (!(error instanceof AdminApiError)) return null;
  if (error.status === 401 || error.code === 'UNAUTHORIZED') return '/login';
  if (error.code === 'MFA_REQUIRED') return '/mfa';
  return null;
}
