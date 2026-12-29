// SPDX-License-Identifier: MIT
const LOCAL_HOSTS = new Set(['localhost', '127.0.0.1', '[::1]']);

export type AdminRequestSecurityError =
  | 'ADMIN_ORIGIN_NOT_CONFIGURED'
  | 'INVALID_CONTENT_TYPE'
  | 'INVALID_ORIGIN'
  | 'CROSS_SITE_REQUEST';

export type AdminRequestSecurityResult =
  | { ok: true; allowedOrigin: string }
  | { ok: false; error: AdminRequestSecurityError; status: 403 | 415 | 503 };

type AdminOriginOptions = {
  configuredOrigin?: string;
  isProduction?: boolean;
};

export function resolveAdminOrigin(
  requestUrl: string,
  options: AdminOriginOptions = {}
): string | null {
  const configuredOrigin = options.configuredOrigin ?? process.env.ADMIN_ORIGIN;
  const isProduction = options.isProduction ?? process.env.NODE_ENV === 'production';

  if (configuredOrigin?.trim()) {
    try {
      const parsed = new URL(configuredOrigin.trim());
      if (
        !['http:', 'https:'].includes(parsed.protocol) ||
        parsed.username ||
        parsed.password ||
        parsed.pathname !== '/' ||
        parsed.search ||
        parsed.hash
      ) {
        return null;
      }
      if (isProduction && parsed.protocol !== 'https:') {
        return null;
      }
      return parsed.origin;
    } catch {
      return null;
    }
  }

  if (isProduction) {
    return null;
  }

  try {
    const requestOrigin = new URL(requestUrl);
    return LOCAL_HOSTS.has(requestOrigin.hostname) ? requestOrigin.origin : null;
  } catch {
    return null;
  }
}

export function validateAdminMutationRequest(
  request: Request,
  options: AdminOriginOptions = {}
): AdminRequestSecurityResult {
  const allowedOrigin = resolveAdminOrigin(request.url, options);
  if (!allowedOrigin) {
    return { ok: false, error: 'ADMIN_ORIGIN_NOT_CONFIGURED', status: 503 };
  }

  const mediaType = request.headers.get('content-type')?.split(';', 1)[0].trim().toLowerCase();
  if (mediaType !== 'application/json') {
    return { ok: false, error: 'INVALID_CONTENT_TYPE', status: 415 };
  }

  const requestOrigin = request.headers.get('origin');
  if (requestOrigin !== allowedOrigin) {
    return { ok: false, error: 'INVALID_ORIGIN', status: 403 };
  }

  const fetchSite = request.headers.get('sec-fetch-site');
  if (fetchSite && fetchSite !== 'same-origin') {
    return { ok: false, error: 'CROSS_SITE_REQUEST', status: 403 };
  }

  return { ok: true, allowedOrigin };
}

export function createContentSecurityPolicy(
  nonce: string,
  supabaseUrl: string | undefined,
  isDevelopment: boolean
): string {
  let supabaseOrigin: string | null = null;
  try {
    supabaseOrigin = supabaseUrl ? new URL(supabaseUrl).origin : null;
  } catch {
    supabaseOrigin = null;
  }

  const connectSources = ["'self'", ...(supabaseOrigin ? [supabaseOrigin] : [])].join(' ');
  return [
    "default-src 'self'",
    `script-src 'self' 'nonce-${nonce}' 'strict-dynamic'${isDevelopment ? " 'unsafe-eval'" : ''}`,
    "style-src 'self' 'unsafe-inline'",
    "img-src 'self' blob: data:",
    "font-src 'self' data:",
    `connect-src ${connectSources}`,
    "object-src 'none'",
    "base-uri 'self'",
    "form-action 'self'",
    "frame-ancestors 'none'",
    "worker-src 'self' blob:",
    ...(isDevelopment ? [] : ['upgrade-insecure-requests']),
  ].join('; ');
}
