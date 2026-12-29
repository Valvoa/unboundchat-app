// SPDX-License-Identifier: MIT
import { createServerSupabase } from '@/lib/supabase/server';
import { resolveAdminOrigin } from '@/lib/auth/request-security';
import { NextResponse } from 'next/server';

export async function GET(request: Request) {
  const { searchParams } = new URL(request.url);
  const adminOrigin = resolveAdminOrigin(request.url);
  if (!adminOrigin) {
    return new NextResponse('Admin dashboard is not configured', { status: 503 });
  }
  const loginUrl = new URL('/login', adminOrigin);
  const code = searchParams.get('code');
  if (!code) {
    loginUrl.searchParams.set('error', 'invalid_link');
    return NextResponse.redirect(loginUrl);
  }

  const supabase = await createServerSupabase();
  const { error } = await supabase.auth.exchangeCodeForSession(code);
  if (error) {
    loginUrl.searchParams.set('error', 'callback_failed');
    return NextResponse.redirect(loginUrl);
  }

  return NextResponse.redirect(new URL('/mfa', adminOrigin));
}
