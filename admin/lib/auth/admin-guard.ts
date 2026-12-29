// SPDX-License-Identifier: MIT
import { cookies } from 'next/headers';
import { createServerSupabase } from '@/lib/supabase/server';
import { validateAdminMutationRequest } from '@/lib/auth/request-security';
import { isAuthApiError, isAuthSessionMissingError, type User } from '@supabase/supabase-js';
import { NextResponse } from 'next/server';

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

export const NO_STORE_HEADERS = { 'Cache-Control': 'no-store, max-age=0' };

type AdminGuardSuccess = {
  ok: true;
  user: User;
  adminEmail: string;
  supabase: Awaited<ReturnType<typeof createServerSupabase>>;
};

type AdminGuardResult =
  | AdminGuardSuccess
  | { ok: false; response: NextResponse };

export function jsonError(error: string, status: number): NextResponse {
  return NextResponse.json({ error }, { status, headers: NO_STORE_HEADERS });
}

export function jsonOk<T>(body: T): NextResponse {
  return NextResponse.json(body, { headers: NO_STORE_HEADERS });
}

export function logAdminRouteError(
  route: string,
  error: unknown,
  extra?: Record<string, string | number | boolean | null | undefined>
): void {
  const details =
    error && typeof error === 'object'
      ? {
          name: 'name' in error ? String(error.name) : undefined,
          code: 'code' in error ? String(error.code) : undefined,
          status: 'status' in error ? String(error.status) : undefined,
        }
      : {};

  console.error('[admin-api]', {
    route,
    ...extra,
    ...details,
  });
}

async function requireAdminIdentity(): Promise<AdminGuardResult> {
  const adminEmail = process.env.ADMIN_EMAIL?.trim().toLowerCase();

  if (!adminEmail) {
    return { ok: false, response: jsonError('ADMIN_NOT_CONFIGURED', 503) };
  }

  const supabase = await createServerSupabase();
  const {
    data: { user },
    error,
  } = await supabase.auth.getUser();

  if (isRejectedCredential(error)) {
    const cookieStore = await cookies();
    for (const { name } of cookieStore.getAll()) {
      if (isSessionCookie(name)) {
        cookieStore.set(name, '', { path: '/', maxAge: 0, sameSite: 'lax' });
      }
    }
    logAdminRouteError('admin-auth', null, { error: 'UNAUTHORIZED' });
    return { ok: false, response: jsonError('UNAUTHORIZED', 401) };
  }

  if (error && !isAuthSessionMissingError(error)) {
    logAdminRouteError('admin-auth', error, {
      error: 'AUTH_STATUS_UNAVAILABLE',
    });
    return {
      ok: false,
      response: jsonError('AUTH_STATUS_UNAVAILABLE', 503),
    };
  }

  if (error || !user?.email) {
    return { ok: false, response: jsonError('UNAUTHORIZED', 401) };
  }

  if (user.email.trim().toLowerCase() !== adminEmail) {
    return { ok: false, response: jsonError('FORBIDDEN', 403) };
  }

  return { ok: true, user, adminEmail, supabase };
}

async function requireSecondFactor(
  admin: AdminGuardSuccess,
  route: string
): Promise<AdminGuardResult> {
  const { data, error } =
    await admin.supabase.auth.mfa.getAuthenticatorAssuranceLevel();
  if (error) {
    logAdminRouteError(route, error, {
      error: 'MFA_STATUS_UNAVAILABLE',
    });
    return {
      ok: false,
      response: jsonError('MFA_STATUS_UNAVAILABLE', 503),
    };
  }

  if (data.currentLevel !== 'aal2') {
    return { ok: false, response: jsonError('MFA_REQUIRED', 403) };
  }

  return admin;
}

// Every admin read needs the admin identity AND a verified TOTP session, even
// if a request ever reaches a route without passing through proxy.ts.
export async function requireAdmin(): Promise<AdminGuardResult> {
  const admin = await requireAdminIdentity();
  if (!admin.ok) return admin;
  return requireSecondFactor(admin, 'admin-read');
}

export async function requireAdminMutation(request: Request): Promise<AdminGuardResult> {
  const admin = await requireAdminIdentity();
  if (!admin.ok) {
    return admin;
  }

  const requestSecurity = validateAdminMutationRequest(request);
  if (!requestSecurity.ok) {
    if (requestSecurity.error === 'ADMIN_ORIGIN_NOT_CONFIGURED') {
      logAdminRouteError('admin-mutation', null, { error: requestSecurity.error });
    }
    return {
      ok: false,
      response: jsonError(requestSecurity.error, requestSecurity.status),
    };
  }

  return requireSecondFactor(admin, 'admin-mutation');
}
