// SPDX-License-Identifier: MIT
import { createAdminClient } from '@/lib/supabase/server';
import { jsonOk, jsonError, logAdminRouteError, requireAdmin } from '@/lib/auth/admin-guard';

export const dynamic = 'force-dynamic';

export async function GET() {
  const admin = await requireAdmin();
  if (!admin.ok) return admin.response;

  const supabase = createAdminClient();

  const { data, error } = await supabase.rpc('admin_get_aggregate_stats');

  if (error) {
    logAdminRouteError('supabase/aggregate-stats', error, { error: 'RPC_FAILED' });
    return jsonError('RPC_FAILED', 500);
  }

  return jsonOk(data?.[0] ?? data);
}
