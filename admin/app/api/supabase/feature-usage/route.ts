// SPDX-License-Identifier: MIT
import { readFeatureAnalytics } from '@/lib/api/analytics';
import { createAdminClient } from '@/lib/supabase/server';
import { jsonOk, jsonError, logAdminRouteError, requireAdmin } from '@/lib/auth/admin-guard';
import { getIntParam } from '@/lib/api/validation';

export const dynamic = 'force-dynamic';

export async function GET(request: Request) {
  const admin = await requireAdmin();
  if (!admin.ok) return admin.response;

  const { searchParams } = new URL(request.url);
  const days = getIntParam(searchParams, 'days', {
    defaultValue: 30,
    min: 1,
    max: 365,
    error: 'INVALID_DAYS',
  });
  if (!days.ok) return days.response;

  const now = new Date();

  try {
    const supabase = createAdminClient();
    const { data, error } = await supabase.rpc('admin_get_analytics', {
      p_kind: 'feature_usage',
      p_days: days.value,
      p_now: now.toISOString(),
    });
    if (error) throw error;
    return jsonOk(readFeatureAnalytics(data));
  } catch (error: unknown) {
    logAdminRouteError('supabase/feature-usage', error, { error: 'SUPABASE_QUERY_FAILED' });
    return jsonError('SUPABASE_QUERY_FAILED', 500);
  }
}
