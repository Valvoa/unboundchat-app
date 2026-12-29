// SPDX-License-Identifier: MIT
import { connectorReleaseResponse, type ConnectorReleaseBucket } from './connector-releases';
import { AUTH_CALLBACK_PATH, isAuthCallbackPath } from '../lib/authCallback';

const SUPPORT_PATH = '/api/support';
const ACCOUNT_DELETION_PATH = '/api/account-deletion';
const PUBLIC_HOSTNAME = 'unboundchat.net';
const LEGACY_PUBLIC_HOSTNAME = 'www.unboundchat.net';
const TURNSTILE_ENDPOINT =
  'https://challenges.cloudflare.com/turnstile/v0/siteverify';
const MAX_REQUEST_BYTES = 128 * 1024;
const MAX_UPSTREAM_RESPONSE_BYTES = 16 * 1024;
const SUPPORT_FROM = 'support@unboundchat.net';
const SUPPORT_TO = 'support@example.org';
const WEBSITE_ORIGINS = new Map([
  ['https://unboundchat.net', 'unboundchat.net'],
  ['http://localhost:3000', 'localhost'],
]);
const NATIVE_CHANNEL_HEADER = 'x-unbound-support-channel';
const NATIVE_CHANNEL = 'native';
const SUPPORT_TURNSTILE_ACTION = 'support';
const ACCOUNT_DELETION_TURNSTILE_ACTION = 'account_deletion';
const DEVELOPER_CONTACT_INSERT_TIMEOUT_MILLISECONDS = 1500;
const DEVELOPER_CONTACT_UNKNOWN_REASON = 'unknown';
const NATIVE_CONTEXT_KEYS = [
  'device_id',
  'session_id',
  'app_version',
  'platform',
  'os_version',
  'locale',
  'reason',
  'provider',
  'model_id',
  'message_role',
  'message_status',
] as const;

const CONTENT_SECURITY_POLICY = [
  "default-src 'self'",
  "base-uri 'none'",
  "object-src 'none'",
  "frame-ancestors 'none'",
  "form-action 'self'",
  "script-src 'self' 'unsafe-inline' https://www.redditstatic.com https://challenges.cloudflare.com",
  "style-src 'self' 'unsafe-inline'",
  "font-src 'self'",
  "img-src 'self' data: https://alb.reddit.com",
  "connect-src 'self' https://pixel-config.reddit.com https://ads.reddit.com https://alb.reddit.com",
  "frame-src https://challenges.cloudflare.com",
  "manifest-src 'self'",
  "media-src 'none'",
  'upgrade-insecure-requests',
].join('; ');

export const WEBSITE_SECURITY_HEADERS = {
  'X-Content-Type-Options': 'nosniff',
  'X-Frame-Options': 'DENY',
  'Referrer-Policy': 'strict-origin-when-cross-origin',
  'Permissions-Policy':
    'camera=(), geolocation=(), microphone=(), payment=(), usb=()',
  'Content-Security-Policy': CONTENT_SECURITY_POLICY,
} as const;

export const AUTH_CALLBACK_SECURITY_HEADERS = {
  ...WEBSITE_SECURITY_HEADERS,
  'Cache-Control': 'no-store',
  'Referrer-Policy': 'no-referrer',
  'X-Robots-Tag': 'noindex, nofollow, noarchive',
  'Content-Security-Policy': [
    "default-src 'none'", "base-uri 'none'", "object-src 'none'",
    "frame-ancestors 'none'", "form-action 'none'",
    "script-src 'self' 'unsafe-inline'", "style-src 'self' 'unsafe-inline'",
    "font-src 'self'", "img-src 'self'", "connect-src 'none'",
    "frame-src 'none'", "manifest-src 'none'", "media-src 'none'",
    'upgrade-insecure-requests',
  ].join('; '),
} as const;

interface RateLimitBinding {
  limit(options: { key: string }): Promise<{ success: boolean }>;
}

interface AssetsBinding {
  fetch(request: Request): Promise<Response>;
}

export type SupportEmailMessage = {
  to: string;
  from: string;
  subject: string;
  text: string;
  // The live binding requires name on structured addresses.
  replyTo?: { email: string; name: string };
};

interface EmailBinding {
  send(message: SupportEmailMessage): Promise<{ messageId: string }>;
}

export interface Env {
  CONNECTOR_RELEASES: ConnectorReleaseBucket;
  ASSETS: AssetsBinding;
  SUPPORT_ORIGIN_LIMITER: RateLimitBinding;
  SUPPORT_CHANNEL_LIMITER: RateLimitBinding;
  SUPPORT_EMAIL: EmailBinding;
  SUPABASE_URL: string;
  SUPABASE_ANON_KEY: string;
  TURNSTILE_SECRET_KEY: string;
}

export interface WorkerDependencies {
  fetch: typeof fetch;
  supabaseTimeoutMilliseconds?: number;
  turnstileTimeoutMilliseconds?: number;
  emailTimeoutMilliseconds?: number;
}

type WebsitePayload = {
  name: string;
  email: string;
  subject: string;
  message: string;
  turnstileToken: string;
};

type NativePayload = {
  subject: string;
  message: string;
  // Optional only for already-shipped clients. New app forms require it.
  replyEmail?: string;
  context?: NativeContext;
};

const ACCOUNT_TYPES = [
  'email',
  'google',
  'apple',
  'recovery_phrase',
] as const;
type AccountType = (typeof ACCOUNT_TYPES)[number];

type AccountDeletionPayload = {
  accountIdentifier: string;
  replyEmail: string;
  accountType: AccountType;
  confirmed: true;
  turnstileToken: string;
};

type NativeContextKey = (typeof NATIVE_CONTEXT_KEYS)[number];
type NativeContext = Partial<Record<NativeContextKey, string | null>>;

type SupportChannel =
  | { kind: 'website'; expectedHostname: string }
  | { kind: 'native' };

class RequestFailure extends Error {
  readonly status: number;
  readonly code: string;
  readonly headers?: HeadersInit;

  constructor(
    status: number,
    code: string,
    headers?: HeadersInit,
  ) {
    super(code);
    this.status = status;
    this.code = code;
    this.headers = headers;
  }
}

// Wrapped, not `{ fetch }`. A bare reference to the global loses its `this`,
// and the Workers runtime rejects an unbound fetch invoked as a method of
// another object — `dependencies.fetch(url, init)` throws "Illegal
// invocation". Turnstile verification never hit this because it passes the
// function down to fetchJsonWithTimeout and calls it detached; the
// developer_contacts insert calls it as a method and failed in production
// with reason=request_failed while still returning 200, exactly as designed.
export const defaultDependencies: WorkerDependencies = {
  fetch: (input, init) => fetch(input, init),
};

export async function handleRequest(
  request: Request,
  env: Env,
  dependencies: WorkerDependencies = defaultDependencies,
): Promise<Response> {
  return withSecurityHeaders(
    await routeRequest(request, env, dependencies),
    isAuthCallbackPath(new URL(request.url).pathname),
  );
}

async function routeRequest(
  request: Request,
  env: Env,
  dependencies: WorkerDependencies,
): Promise<Response> {
  const url = new URL(request.url);
  if (isAuthCallbackPath(url.pathname)) {
    // Never forward credentials to asset lookup, cache keys or redirect headers.
    const clean = new URL(url.origin + AUTH_CALLBACK_PATH);
    const canonical = canonicalRedirectFor(clean);
    if (canonical !== null) {
      return new Response(null, { status: 308, headers: { Location: canonical } });
    }
    if (request.method !== 'GET' && request.method !== 'HEAD') {
      return new Response(null, { status: 405, headers: { Allow: 'GET, HEAD' } });
    }
    const headers = new Headers(request.headers);
    headers.delete('Referer');
    return env.ASSETS.fetch(new Request(clean, {
      method: request.method,
      headers,
      redirect: 'manual',
      referrerPolicy: 'no-referrer',
    }));
  }
  const canonicalRedirect = canonicalRedirectFor(url);
  if (canonicalRedirect !== null) {
    return new Response(null, {
      status: 308,
      headers: {
        Location: canonicalRedirect,
        'Cache-Control': 'public, max-age=3600',
      },
    });
  }
  if (url.pathname === '/connector' || url.pathname === '/connector/') {
    if (request.method !== 'GET' && request.method !== 'HEAD') {
      return new Response(null, { status: 405, headers: { Allow: 'GET, HEAD', 'Cache-Control': 'no-cache' } });
    }
    // Asset HTML handling serves index.html through the directory path. Asking
    // for index.html itself redirects, including a loop on /connector/.
    const assetUrl = new URL(request.url);
    assetUrl.pathname = '/connector/';
    const asset = await env.ASSETS.fetch(new Request(assetUrl, request));
    const headers = new Headers(asset.headers);
    headers.set('Content-Type', 'text/html; charset=utf-8');
    headers.set('Cache-Control', 'no-cache');
    return new Response(request.method === 'HEAD' ? null : asset.body, { status: asset.status, headers });
  }
  if (url.pathname.startsWith('/connector/')) {
    return connectorReleaseResponse(request, env.CONNECTOR_RELEASES);
  }
  const isSupportRequest = url.pathname === SUPPORT_PATH;
  const isAccountDeletionRequest = url.pathname === ACCOUNT_DELETION_PATH;
  if (!isSupportRequest && !isAccountDeletionRequest) {
    return env.ASSETS.fetch(request);
  }

  let infrastructureStage = 'origin_limiter';
  const requestOperationId = crypto.randomUUID();
  const requestStarted = performance.now();
  try {
    if (request.method !== 'POST') {
      throw new RequestFailure(405, 'method_not_allowed', { Allow: 'POST' });
    }
    requireJsonContentType(request.headers.get('content-type'));
    const channel = classifyChannel(request, url);
    if (isAccountDeletionRequest && channel.kind !== 'website') {
      throw new RequestFailure(403, 'forbidden_origin');
    }

    // Workers Rate Limiting is local to a Cloudflare location and eventually
    // consistent. These bindings bound abuse; they are not precise accounting.
    // The provider-inserted address is used only as an opaque limiter key.
    const originKey = request.headers.get('cf-connecting-ip') ?? 'missing';
    const originLimit = await env.SUPPORT_ORIGIN_LIMITER.limit({
      key: originKey,
    });
    if (!originLimit.success) {
      throw new RequestFailure(429, 'rate_limited', { 'Retry-After': '60' });
    }

    infrastructureStage = 'request_processing';
    const parsed = await readBoundedJson(request);
    let email: SupportEmailMessage;
    let nativePayload: NativePayload | null = null;
    let channelLimitKey: string;
    if (isAccountDeletionRequest && channel.kind === 'website') {
      const payload = validateAccountDeletionPayload(parsed);
      const verified = await verifyTurnstile(
        payload.turnstileToken,
        channel.expectedHostname,
        ACCOUNT_DELETION_TURNSTILE_ACTION,
        env,
        dependencies,
      );
      if (!verified) {
        throw new RequestFailure(403, 'verification_failed');
      }
      email = {
        to: SUPPORT_TO,
        from: SUPPORT_FROM,
        subject: '[UnboundChat account deletion request]',
        text: [
          'Request: account deletion',
          `Account type: ${payload.accountType}`,
          `Account identifier: ${payload.accountIdentifier}`,
          `Reply email: ${payload.replyEmail}`,
          'Permanent deletion confirmed: yes',
          '',
          'Verify account ownership before starting the durable deletion process.',
        ].join('\n'),
        replyTo: {
          email: payload.replyEmail,
          name: 'Account deletion requester',
        },
      };
      channelLimitKey = 'account-deletion-website';
    } else if (channel.kind === 'website') {
      const payload = validateWebsitePayload(parsed);
      const verified = await verifyTurnstile(
        payload.turnstileToken,
        channel.expectedHostname,
        SUPPORT_TURNSTILE_ACTION,
        env,
        dependencies,
      );
      if (!verified) {
        throw new RequestFailure(403, 'verification_failed');
      }
      email = {
        to: SUPPORT_TO,
        from: SUPPORT_FROM,
        subject: `[UnboundChat website] ${payload.subject}`,
        text: [
          'Channel: website',
          `Name: ${payload.name}`,
          `Reply email: ${payload.email}`,
          '',
          payload.message,
        ].join('\n'),
        replyTo: { email: payload.email, name: payload.name },
      };
      channelLimitKey = 'support-website';
    } else {
      const payload = validateNativePayload(parsed);
      nativePayload = payload;
      email = {
        to: SUPPORT_TO,
        from: SUPPORT_FROM,
        subject: payload.subject,
        text: ['Channel: native app', '', payload.message].join('\n'),
        ...(payload.replyEmail
          ? { replyTo: { email: payload.replyEmail, name: 'App support requester' } }
          : {}),
      };
      channelLimitKey = 'support-native';
    }

    // Charge the shared budget only after this source, schema, and (for web)
    // Turnstile token have been admitted. Channel-specific keys reserve web
    // capacity so distributed native abuse cannot starve verified web users.
    infrastructureStage = 'channel_limiter';
    const channelLimit = await env.SUPPORT_CHANNEL_LIMITER.limit({
      key: channelLimitKey,
    });
    if (!channelLimit.success) {
      throw new RequestFailure(429, 'rate_limited', { 'Retry-After': '60' });
    }

    infrastructureStage = 'email_delivery';
    const delivered = await deliverSupportEmail(email, env, dependencies);
    if (delivered === 'unknown') {
      throw new RequestFailure(504, 'delivery_unknown');
    }
    if (delivered === 'unavailable') {
      throw new RequestFailure(502, 'delivery_unavailable');
    }
    if (nativePayload !== null) {
      infrastructureStage = 'contact_recording';
      await insertDeveloperContact(nativePayload, env, dependencies);
    }
    return jsonResponse(200, { ok: true });
  } catch (error) {
    if (error instanceof RequestFailure) {
      return jsonResponse(
        error.status,
        { ok: false, code: error.code },
        error.headers,
      );
    }
    console.error(JSON.stringify({
      event: 'support.request.failed',
      operationId: requestOperationId,
      elapsedMs: Math.round(performance.now() - requestStarted),
      reason: infrastructureStage,
      errorCode: 'internal_error',
      errorType: 'InfrastructureError',
    }));
    return jsonResponse(500, { ok: false, code: 'internal_error' });
  }
}

function withSecurityHeaders(response: Response, authCallback = false): Response {
  const headers = new Headers(response.headers);
  const policy = authCallback ? AUTH_CALLBACK_SECURITY_HEADERS : WEBSITE_SECURITY_HEADERS;
  for (const [name, value] of Object.entries(policy)) {
    headers.set(name, value);
  }
  return new Response(response.body, {
    status: response.status,
    statusText: response.statusText,
    headers,
  });
}

function canonicalRedirectFor(url: URL): string | null {
  const isPublicHost =
    url.hostname === PUBLIC_HOSTNAME ||
    url.hostname === LEGACY_PUBLIC_HOSTNAME;
  if (
    !isPublicHost ||
    (url.protocol === 'https:' && url.hostname === PUBLIC_HOSTNAME)
  ) {
    return null;
  }

  const canonical = new URL(url);
  canonical.protocol = 'https:';
  canonical.hostname = PUBLIC_HOSTNAME;
  canonical.port = '';
  return canonical.toString();
}

function classifyChannel(request: Request, requestUrl: URL): SupportChannel {
  const origin = request.headers.get('origin');
  const channel = request.headers.get(NATIVE_CHANNEL_HEADER);

  if (origin !== null) {
    const expectedHostname = WEBSITE_ORIGINS.get(origin);
    if (
      expectedHostname === undefined ||
      requestUrl.origin !== origin ||
      channel !== null
    ) {
      throw new RequestFailure(403, 'forbidden_origin');
    }
    return { kind: 'website', expectedHostname };
  }

  // This is classification, not authentication. A caller can replay this
  // public value, so native traffic receives no authority and remains subject
  // to the same strict validation and both provider-edge limits.
  if (channel === NATIVE_CHANNEL) {
    return { kind: 'native' };
  }
  throw new RequestFailure(403, 'forbidden_origin');
}

function requireJsonContentType(contentType: string | null): void {
  if (
    contentType === null ||
    !/^application\/json(?:\s*;\s*charset=utf-8)?$/i.test(contentType)
  ) {
    throw new RequestFailure(415, 'unsupported_media_type');
  }
}

async function readBoundedJson(request: Request): Promise<unknown> {
  const declaredLength = request.headers.get('content-length');
  if (declaredLength !== null) {
    if (!/^\d+$/.test(declaredLength)) {
      throw new RequestFailure(400, 'invalid_request');
    }
    if (Number(declaredLength) > MAX_REQUEST_BYTES) {
      throw new RequestFailure(413, 'payload_too_large');
    }
  }

  if (request.body === null) {
    throw new RequestFailure(400, 'invalid_request');
  }
  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > MAX_REQUEST_BYTES) {
      await reader.cancel();
      throw new RequestFailure(413, 'payload_too_large');
    }
    chunks.push(value);
  }

  const bytes = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }

  try {
    const text = new TextDecoder('utf-8', { fatal: true }).decode(bytes);
    return JSON.parse(text);
  } catch {
    throw new RequestFailure(400, 'invalid_request');
  }
}

function validateWebsitePayload(value: unknown): WebsitePayload {
  const object = exactObject(value, [
    'name',
    'email',
    'subject',
    'message',
    'turnstileToken',
  ]);
  const payload = {
    name: boundedText(object.name, 1, 120, false),
    email: boundedText(object.email, 3, 254, false),
    subject: boundedText(object.subject, 1, 200, false),
    message: boundedText(object.message, 1, 8000, true),
    turnstileToken: boundedText(object.turnstileToken, 1, 2048, false),
  };
  if (
    !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(payload.email) ||
    textLength(payload) > 10600
  ) {
    throw new RequestFailure(400, 'invalid_request');
  }
  return payload;
}

function validateNativePayload(value: unknown): NativePayload {
  const object = exactObjectWithOptionalKeys(
    value,
    ['subject', 'message'],
    ['context', 'replyEmail'],
  );
  const payload = {
    subject: boundedText(object.subject, 1, 240, false),
    message: boundedText(object.message, 1, 30000, true),
    ...(Object.hasOwn(object, 'replyEmail')
      ? { replyEmail: validateNativeReplyEmail(object.replyEmail) }
      : {}),
    ...(Object.hasOwn(object, 'context')
      ? { context: validateNativeContext(object.context) }
      : {}),
  };
  if (
    textLength({ subject: payload.subject, message: payload.message }) > 30240
  ) {
    throw new RequestFailure(400, 'invalid_request');
  }
  return payload;
}

function validateNativeReplyEmail(value: unknown): string {
  // Check before trimming so even trailing CR/LF cannot enter mail headers.
  if (typeof value !== 'string' || /[\x00-\x1f\x7f]/.test(value)) {
    throw new RequestFailure(400, 'invalid_request');
  }
  const email = boundedText(value, 3, 254, false);
  if (!/^[^\s@<>(),;:"\\]+@[^\s@<>(),;:"\\]+\.[^\s@<>(),;:"\\]+$/.test(email)) {
    throw new RequestFailure(400, 'invalid_request');
  }
  return email;
}

function validateAccountDeletionPayload(
  value: unknown,
): AccountDeletionPayload {
  const object = exactObject(value, [
    'accountIdentifier',
    'replyEmail',
    'accountType',
    'confirmed',
    'turnstileToken',
  ]);
  const accountIdentifier = boundedText(
    object.accountIdentifier,
    3,
    254,
    false,
  );
  const replyEmail = boundedText(object.replyEmail, 3, 254, false);
  const accountType = boundedText(object.accountType, 3, 32, false);
  const turnstileToken = boundedText(
    object.turnstileToken,
    1,
    2048,
    false,
  );
  if (
    !ACCOUNT_TYPES.includes(accountType as AccountType) ||
    object.confirmed !== true ||
    !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(replyEmail) ||
    textLength({
      accountIdentifier,
      replyEmail,
      accountType,
      turnstileToken,
    }) > 2588
  ) {
    throw new RequestFailure(400, 'invalid_request');
  }
  return {
    accountIdentifier,
    replyEmail,
    accountType: accountType as AccountType,
    confirmed: true,
    turnstileToken,
  };
}

function validateNativeContext(value: unknown): NativeContext {
  if (
    value === null ||
    typeof value !== 'object' ||
    Array.isArray(value) ||
    Object.getPrototypeOf(value) !== Object.prototype
  ) {
    throw new RequestFailure(400, 'invalid_request');
  }

  const object = value as Record<string, unknown>;
  const keys = Object.keys(object);
  if (
    keys.length > 16 ||
    keys.some(
      (key) =>
        !NATIVE_CONTEXT_KEYS.includes(key as NativeContextKey) ||
        ['__proto__', 'prototype', 'constructor'].includes(key),
    )
  ) {
    throw new RequestFailure(400, 'invalid_request');
  }

  const limits: Record<NativeContextKey, number> = {
    device_id: 128,
    session_id: 128,
    app_version: 64,
    platform: 64,
    os_version: 200,
    locale: 32,
    reason: 64,
    provider: 120,
    model_id: 200,
    message_role: 32,
    message_status: 32,
  };
  const context: NativeContext = {};
  for (const key of keys as NativeContextKey[]) {
    const field = object[key];
    context[key] =
      field === null ? null : boundedText(field, 1, limits[key], false);
  }
  return context;
}

function exactObjectWithOptionalKeys(
  value: unknown,
  requiredKeys: readonly string[],
  optionalKeys: readonly string[],
): Record<string, unknown> {
  if (
    value === null ||
    typeof value !== 'object' ||
    Array.isArray(value) ||
    Object.getPrototypeOf(value) !== Object.prototype
  ) {
    throw new RequestFailure(400, 'invalid_request');
  }
  const keys = Object.keys(value);
  const allowedKeys = new Set([...requiredKeys, ...optionalKeys]);
  if (
    keys.some(
      (key) =>
        ['__proto__', 'prototype', 'constructor'].includes(key) ||
        !allowedKeys.has(key),
    ) ||
    requiredKeys.some((key) => !Object.hasOwn(value, key))
  ) {
    throw new RequestFailure(400, 'invalid_request');
  }
  return value as Record<string, unknown>;
}

function exactObject(
  value: unknown,
  expectedKeys: readonly string[],
): Record<string, unknown> {
  if (
    value === null ||
    typeof value !== 'object' ||
    Array.isArray(value) ||
    Object.getPrototypeOf(value) !== Object.prototype
  ) {
    throw new RequestFailure(400, 'invalid_request');
  }
  const keys = Object.keys(value);
  if (
    keys.some((key) =>
      ['__proto__', 'prototype', 'constructor'].includes(key),
    ) ||
    keys.length !== expectedKeys.length ||
    expectedKeys.some((key) => !Object.hasOwn(value, key))
  ) {
    throw new RequestFailure(400, 'invalid_request');
  }
  return value as Record<string, unknown>;
}

function boundedText(
  value: unknown,
  minimum: number,
  maximum: number,
  multiline: boolean,
): string {
  if (typeof value !== 'string') {
    throw new RequestFailure(400, 'invalid_request');
  }
  const normalized = value.trim();
  const invalidControl = multiline
    ? /[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f]/
    : /[\u0000-\u001f\u007f]/;
  if (
    normalized.length < minimum ||
    normalized.length > maximum ||
    invalidControl.test(normalized)
  ) {
    throw new RequestFailure(400, 'invalid_request');
  }
  return normalized;
}

function textLength(value: Record<string, string>): number {
  return Object.values(value).reduce((total, field) => total + field.length, 0);
}

async function verifyTurnstile(
  token: string,
  expectedHostname: string,
  expectedAction: string,
  env: Env,
  dependencies: WorkerDependencies,
): Promise<boolean> {
  const operationId = crypto.randomUUID();
  const started = performance.now();
  console.info(JSON.stringify({ event: 'support.verification.started', operationId }));
  const unavailable = (reason: 'timed_out' | 'configuration_missing' | 'request_failed' | 'http_error' | 'invalid_response'): never => {
    const timedOut = reason === 'timed_out';
    const code = timedOut ? 'verification_timeout' : 'verification_unavailable';
    const event = JSON.stringify({
      event: `support.verification.${timedOut ? 'timedOut' : 'failed'}`,
      operationId,
      elapsedMs: Math.round(performance.now() - started),
      errorCode: code,
      reason,
      errorType: timedOut ? 'TimeoutError' : 'VerificationInfrastructureError',
    });
    if (timedOut) console.warn(event);
    else console.error(event);
    throw new RequestFailure(timedOut ? 504 : 503, code);
  };
  if (!env.TURNSTILE_SECRET_KEY) unavailable('configuration_missing');
  const body = new URLSearchParams({
    secret: env.TURNSTILE_SECRET_KEY,
    response: token,
  });
  const result = await fetchJsonWithTimeout(
    dependencies.fetch,
    TURNSTILE_ENDPOINT,
    {
      method: 'POST',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
      body,
    },
    dependencies.turnstileTimeoutMilliseconds ?? 5000,
  );
  if ('failure' in result) unavailable(result.failure === 'timedOut' ? 'timed_out' : 'request_failed');
  if ('ok' in result && !result.ok) unavailable('http_error');
  if (!('value' in result) || !result.ok || !isRecord(result.value) || typeof result.value.success !== 'boolean') {
    unavailable('invalid_response');
  }
  const verified = 'value' in result && isRecord(result.value) &&
    result.value.success === true &&
    result.value.hostname === expectedHostname &&
    result.value.action === expectedAction;
  console.info(JSON.stringify({
    event: `support.verification.${verified ? 'ok' : 'blocked'}`,
    operationId,
    elapsedMs: Math.round(performance.now() - started),
    ...(!verified ? { errorCode: 'verification_failed', errorType: 'VerificationRejection' } : {}),
  }));
  return verified;
}

async function deliverSupportEmail(
  message: SupportEmailMessage,
  env: Env,
  dependencies: WorkerDependencies,
): Promise<'delivered' | 'unavailable' | 'unknown'> {
  const operationId = crypto.randomUUID();
  const started = performance.now();
  const observe = (outcome: 'started' | 'ok' | 'failed' | 'timedOut') => {
    const event = JSON.stringify({
      event: `support.email_delivery.${outcome}`,
      operationId,
      elapsedMs: Math.round(performance.now() - started),
      ...(outcome === 'timedOut' ? { errorCode: 'delivery_unknown', errorType: 'TimeoutError' }
        : outcome === 'failed' ? { errorCode: 'delivery_unavailable', errorType: 'DeliveryError' } : {}),
    });
    if (outcome === 'timedOut') console.warn(event);
    else if (outcome === 'failed') console.error(event);
    else console.info(event);
  };
  observe('started');
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    // The email binding cannot be cancelled. Racing it bounds the response,
    // but a timeout must never authorize an automatic resend.
    const result = await Promise.race([
      env.SUPPORT_EMAIL.send(message),
      new Promise<null>((resolve) => {
        timer = setTimeout(() => resolve(null), dependencies.emailTimeoutMilliseconds ?? 10_000);
      }),
    ]);
    if (result === null) {
      observe('timedOut');
      return 'unknown';
    }
    const delivered = typeof result.messageId === 'string' && result.messageId.length > 0;
    observe(delivered ? 'ok' : 'failed');
    return delivered ? 'delivered' : 'unavailable';
  } catch {
    observe('failed');
    return 'unavailable';
  } finally {
    clearTimeout(timer);
  }
}

async function insertDeveloperContact(
  payload: NativePayload,
  env: Env,
  dependencies: WorkerDependencies,
): Promise<void> {
  if (!env.SUPABASE_URL || !env.SUPABASE_ANON_KEY) {
    observeDeveloperContactInsertFailure('bindings_missing');
    return;
  }

  const row: Record<string, string | null> = {
    p_user_note: payload.message,
    // developer_contacts.reason is NOT NULL. Clients that predate the
    // structured context send no reason, so name that state rather than
    // making the column nullable for a transient rollout gap.
    p_reason: DEVELOPER_CONTACT_UNKNOWN_REASON,
  };
  if (payload.context) {
    for (const key of NATIVE_CONTEXT_KEYS) {
      if (Object.hasOwn(payload.context, key)) {
        row[`p_${key}`] = payload.context[key] ?? null;
      }
    }
    if (row.p_reason === null || row.p_reason === undefined) {
      row.p_reason = DEVELOPER_CONTACT_UNKNOWN_REASON;
    }
  }
  const controller = new AbortController();
  const timer = setTimeout(
    () => controller.abort(),
    dependencies.supabaseTimeoutMilliseconds ??
      DEVELOPER_CONTACT_INSERT_TIMEOUT_MILLISECONDS,
  );
  try {
    const response = await dependencies.fetch(
      `${env.SUPABASE_URL.replace(/\/$/, '')}/rest/v1/rpc/record_developer_contact`,
      {
        method: 'POST',
        headers: {
          apikey: env.SUPABASE_ANON_KEY,
          Authorization: `Bearer ${env.SUPABASE_ANON_KEY}`,
          'Content-Type': 'application/json',
          Prefer: 'return=minimal',
        },
        body: JSON.stringify(row),
        signal: controller.signal,
      },
    );
    if (!response.ok) {
      observeDeveloperContactInsertFailure('upstream_rejected');
    } else if (await readBoundedResponseJson(response) === 'quota_exceeded') {
      observeDeveloperContactInsertFailure('quota_exceeded');
    }
  } catch {
    observeDeveloperContactInsertFailure(
      controller.signal.aborted ? 'timed_out' : 'request_failed',
    );
  } finally {
    clearTimeout(timer);
  }
}

function observeDeveloperContactInsertFailure(reason: string): void {
  console.error(
    JSON.stringify({
      event: 'support.developer_contact_insert.failed',
      reason,
    }),
  );
}

async function fetchJsonWithTimeout(
  fetchImpl: typeof fetch,
  input: string,
  init: RequestInit,
  timeoutMilliseconds: number,
): Promise<{ ok: boolean; value: unknown } | { failure: 'timedOut' | 'unavailable' }> {
  const controller = new AbortController();
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    // Bound headers AND body, including transports that ignore abort.
    return await Promise.race([
      (async () => {
        const response = await fetchImpl(input, { ...init, signal: controller.signal });
        if (!response.ok) return { ok: false, value: null };
        return { ok: true, value: await readBoundedResponseJson(response) };
      })(),
      new Promise<{ failure: 'timedOut' }>((resolve) => {
        timer = setTimeout(() => {
          resolve({ failure: 'timedOut' });
          controller.abort();
        }, timeoutMilliseconds);
      }),
    ]);
  } catch {
    // The verification boundary reports the sanitized failure exactly once.
    return { failure: controller.signal.aborted ? 'timedOut' : 'unavailable' };
  } finally {
    clearTimeout(timer);
  }
}

async function readBoundedResponseJson(response: Response): Promise<unknown> {
  const declaredLength = response.headers.get('content-length');
  if (
    declaredLength !== null &&
    (/^\d+$/.test(declaredLength) === false ||
      Number(declaredLength) > MAX_UPSTREAM_RESPONSE_BYTES)
  ) {
    return null;
  }

  if (response.body === null) return null;
  const reader = response.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > MAX_UPSTREAM_RESPONSE_BYTES) {
      await reader.cancel();
      return null;
    }
    chunks.push(value);
  }

  const bytes = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  try {
    const text = new TextDecoder('utf-8', { fatal: true }).decode(bytes);
    return JSON.parse(text);
  } catch {
    return null;
  }
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function jsonResponse(
  status: number,
  body: Record<string, unknown>,
  extraHeaders?: HeadersInit,
): Response {
  const headers = new Headers(extraHeaders);
  headers.set('Content-Type', 'application/json; charset=utf-8');
  headers.set('Cache-Control', 'no-store');
  headers.set('X-Content-Type-Options', 'nosniff');
  return new Response(JSON.stringify(body), { status, headers });
}

const worker = {
  fetch(request: Request, env: Env): Promise<Response> {
    return handleRequest(request, env);
  },
};

export default worker;
