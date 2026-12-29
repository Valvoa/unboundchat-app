// SPDX-License-Identifier: MIT
import { readDeviceAnalytics } from '@/lib/api/analytics';
import { createAdminClient } from '@/lib/supabase/server';
import { jsonOk, jsonError, logAdminRouteError, requireAdmin } from '@/lib/auth/admin-guard';

export const dynamic = 'force-dynamic';

export async function GET() {
  const admin = await requireAdmin();
  if (!admin.ok) return admin.response;

  const now = new Date();

  try {
    const supabase = createAdminClient();
    const { data, error } = await supabase.rpc('admin_get_analytics', {
      p_kind: 'device_stats',
      p_days: 30,
      p_now: now.toISOString(),
    });
    if (error) throw error;
    return jsonOk(readDeviceAnalytics(data));
  } catch (error: unknown) {
    logAdminRouteError('supabase/device-stats', error, { error: 'SUPABASE_QUERY_FAILED' });
    return jsonError('SUPABASE_QUERY_FAILED', 500);
  }
}
