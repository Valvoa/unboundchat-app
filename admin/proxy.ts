// SPDX-License-Identifier: MIT
import { createServerClient } from '@supabase/ssr';
import { isAuthApiError, isAuthSessionMissingError } from '@supabase/supabase-js';
import { NextResponse, type NextRequest } from 'next/server';
import { createContentSecurityPolicy } from '@/lib/auth/request-security';

// Only definitive credential rejection permits discarding a session. Unknown
// codes, rate limits and upstream failures must remain recoverable outages.
function isRejectedCredential(error: unknown): boolean {
  return isAuthApiError(error) && [400, 401, 403, 404, 422].includes(error.status) && [
    'bad_jwt',
    'no_authorization',
    'unexpected_audience',
    'refresh_token_not_found',
    'refresh_token_already_used',
    'session_not_found',
    'session_expired',
    'user_not_found',
    'user_banned',
    'invalid_credentials',
  ].includes(error.code ?? '');
}

// Match Supabase's default storage key and its numeric cookie chunks, without
// clearing other projects or an in-progress PKCE sign-in.
function isSessionCookie(name: string): boolean {
  const key = `sb-${new URL(process.env.NEXT_PUBLIC_SUPABASE_URL!).hostname.split('.')[0]}-auth-token`;
  return [key, `${key}-user`].some(base =>
    name === base || (name.startsWith(`${base}.`) && /^\d+$/.test(name.slice(base.length + 1)))
  );
}

const NO_STORE_HEADERS = { 'Cache-Control': 'no-store, max-age=0' };

function createRequestResponse(
  request: NextRequest,
  csp: string,
  nonce: string
): NextResponse {
  const requestHeaders = new Headers(request.headers);
  requestHeaders.set('x-nonce', nonce);
  requestHeaders.set('Content-Security-Policy', csp);

  return NextResponse.next({
    request: { headers: requestHeaders },
  });
}

function applySecurityHeaders(response: NextResponse, csp: string): NextResponse {
  response.headers.set('Content-Security-Policy', csp);
  response.headers.set('Cache-Control', NO_STORE_HEADERS['Cache-Control']);
  response.headers.set('Referrer-Policy', 'no-referrer');
  response.headers.set('X-Content-Type-Options', 'nosniff');
  response.headers.set('X-Frame-Options', 'DENY');
  response.headers.set('Cross-Origin-Opener-Policy', 'same-origin');
  response.headers.set('Cross-Origin-Resource-Policy', 'same-origin');
  response.headers.set(
    'Permissions-Policy',
    'camera=(), microphone=(), geolocation=(), payment=(), usb=()'
  );
  if (process.env.NODE_ENV === 'production') {
    response.headers.set(
      'Strict-Transport-Security',
      'max-age=63072000; includeSubDomains'
    );
  }
  return response;
}

function copyCookies(source: NextResponse, destination: NextResponse): void {
  for (const cookie of source.cookies.getAll()) {
    destination.cookies.set(cookie);
  }
}

function secureRedirect(
  request: NextRequest,
  responseWithSessionCookies: NextResponse,
  pathname: string,
  csp: string,
  error?: string
): NextResponse {
  const url = new URL(pathname, request.url);
  if (error) {
    url.searchParams.set('error', error);
  }
  const redirect = NextResponse.redirect(url);
  copyCookies(responseWithSessionCookies, redirect);
  return applySecurityHeaders(redirect, csp);
}

function secureApiError(
  responseWithSessionCookies: NextResponse,
  error: string,
  status: number,
  csp: string
): NextResponse {
  const response = NextResponse.json(
    { error },
    { status, headers: NO_STORE_HEADERS }
  );
  copyCookies(responseWithSessionCookies, response);
  return applySecurityHeaders(response, csp);
}

function securePageError(
  responseWithSessionCookies: NextResponse,
  message: string,
  status: number,
  csp: string
): NextResponse {
  const response = new NextResponse(message, {
    status,
    headers: NO_STORE_HEADERS,
  });
  copyCookies(responseWithSessionCookies, response);
  return applySecurityHeaders(response, csp);
}

export async function proxy(request: NextRequest) {
  const { pathname } = request.nextUrl;
  const isApi = pathname.startsWith('/api/');
  const nonce = Buffer.from(crypto.randomUUID()).toString('base64');
  const csp = createContentSecurityPolicy(
    nonce,
    process.env.NEXT_PUBLIC_SUPABASE_URL,
    process.env.NODE_ENV === 'development'
  );

  if (pathname === '/login' || pathname === '/api/auth/callback') {
    return applySecurityHeaders(
      createRequestResponse(request, csp, nonce),
      csp
    );
  }

  const adminEmail = process.env.ADMIN_EMAIL?.trim().toLowerCase();
  if (!adminEmail) {
    return applySecurityHeaders(
      isApi
        ? NextResponse.json(
            { error: 'ADMIN_NOT_CONFIGURED' },
            { status: 503, headers: NO_STORE_HEADERS }
          )
        : new NextResponse('Admin dashboard is not configured', {
            status: 503,
            headers: NO_STORE_HEADERS,
          }),
      csp
    );
  }

  let response = createRequestResponse(request, csp, nonce);
  const supabase = createServerClient(
    process.env.NEXT_PUBLIC_SUPABASE_URL!,
    process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY!,
    {
      cookies: {
        getAll() {
          return request.cookies.getAll();
        },
        setAll(
          cookiesToSet: {
            name: string;
            value: string;
            options?: Record<string, unknown>;
          }[]
        ) {
          cookiesToSet.forEach(({ name, value }) =>
            request.cookies.set(name, value)
          );
          response = createRequestResponse(request, csp, nonce);
          cookiesToSet.forEach(({ name, value, options }) =>
            response.cookies.set(name, value, options as never)
          );
        },
      },
    }
  );

  const {
    data: { user },
    error: userError,
  } = await supabase.auth.getUser();

  if (isRejectedCredential(userError)) {
    // Clear cookies directly: signOut can fail while loading/refreshing the
    // rejected session and must not prevent local sign-in recovery.
    for (const { name } of request.cookies.getAll()) {
      if (isSessionCookie(name)) {
        request.cookies.delete(name);
        response.cookies.set(name, '', { path: '/', maxAge: 0, sameSite: 'lax' });
      }
    }
    console.error('[admin-auth]', { error: 'UNAUTHORIZED' });
    return isApi
      ? secureApiError(response, 'UNAUTHORIZED', 401, csp)
      : secureRedirect(request, response, '/login', csp);
  }

  if (userError && !isAuthSessionMissingError(userError)) {
    return isApi
      ? secureApiError(response, 'AUTH_STATUS_UNAVAILABLE', 503, csp)
      : securePageError(
          response,
          'Authentication status is temporarily unavailable',
          503,
          csp
        );
  }

  if (userError || !user) {
    return isApi
      ? secureApiError(response, 'UNAUTHORIZED', 401, csp)
      : secureRedirect(request, response, '/login', csp);
  }

  if (user.email?.trim().toLowerCase() !== adminEmail) {
    await supabase.auth.signOut({ scope: 'local' });
    return isApi
      ? secureApiError(response, 'FORBIDDEN', 403, csp)
      : secureRedirect(request, response, '/login', csp, 'unauthorized');
  }

  const { data: aal, error: aalError } =
    await supabase.auth.mfa.getAuthenticatorAssuranceLevel();
  if (aalError) {
    return isApi
      ? secureApiError(response, 'MFA_STATUS_UNAVAILABLE', 503, csp)
      : securePageError(
          response,
          'Authentication status is temporarily unavailable',
          503,
          csp
        );
  }

  if (aal.currentLevel !== 'aal2') {
    return isApi
      ? secureApiError(response, 'MFA_REQUIRED', 403, csp)
      : pathname === '/mfa'
        ? applySecurityHeaders(response, csp)
        : secureRedirect(request, response, '/mfa', csp);
  }

  if (pathname === '/mfa') {
    return secureRedirect(request, response, '/dashboard', csp);
  }

  return applySecurityHeaders(response, csp);
}

export const config = {
  matcher: [
    '/((?!_next/static|_next/image|favicon.ico|.*\\.(?:svg|png|jpg|jpeg|gif|webp)$).*)',
  ],
};
