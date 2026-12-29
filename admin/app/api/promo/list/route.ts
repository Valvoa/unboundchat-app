// SPDX-License-Identifier: MIT
import { createAdminClient } from '@/lib/supabase/server';
import { jsonOk, jsonError, logAdminRouteError, requireAdmin } from '@/lib/auth/admin-guard';

export const dynamic = 'force-dynamic';

export async function GET() {
  const admin = await requireAdmin();
  if (!admin.ok) return admin.response;

  const supabase = createAdminClient();

  const { data, error } = await supabase.rpc('list_promo_users');

  if (error) {
    logAdminRouteError('promo/list', error, { error: 'RPC_FAILED' });
    return jsonError('RPC_FAILED', 500);
  }

  return jsonOk(data);
}
