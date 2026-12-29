// SPDX-License-Identifier: MIT
import { createBrowserClient } from '@supabase/ssr';

/**
 * Browser-side Supabase client (anon key).
 * Used for auth only — never for admin data queries.
 */
export function createBrowserSupabase() {
  return createBrowserClient(
    process.env.NEXT_PUBLIC_SUPABASE_URL!,
    process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY!
  );
}
