// SPDX-License-Identifier: MIT
import { createAdminClient } from '@/lib/supabase/server';
import { jsonOk, jsonError, logAdminRouteError, requireAdmin } from '@/lib/auth/admin-guard';
import { getIntParam } from '@/lib/api/validation';
import { readDevicePage } from '@/lib/api/admin-data';

export const dynamic = 'force-dynamic';

// One keyset page of device aggregates per request; the page asks for the
// next one with ?after=<next_after>.
export async function GET(request: Request) {
  const admin = await requireAdmin();
  if (!admin.ok) return admin.response;

  const { searchParams } = new URL(request.url);
  const after = searchParams.get('after');
  if (after !== null && (after.length < 1 || after.length > 128)) {
    return jsonError('INVALID_CURSOR', 400);
  }
  const limit = getIntParam(searchParams, 'limit', {
    defaultValue: 200,
    min: 1,
    max: 1000,
    error: 'INVALID_LIMIT',
  });
  if (!limit.ok) return limit.response;

  try {
    const supabase = createAdminClient();
    const { data, error } = await supabase.rpc('admin_get_device_users', {
      p_after_device_id: after,
      p_limit: limit.value,
    });
    if (error) throw error;
    if (!Array.isArray(data) || data.length > limit.value ||
        data.some((row) => !row || typeof row.device_id !== 'string' ||
          (after !== null && row.device_id === after))) {
      throw new Error('Invalid device aggregate page');
    }
    const nextAfter = data.length === limit.value
      ? (data[data.length - 1].device_id as string)
      : null;
    return jsonOk(readDevicePage({ rows: data, next_after: nextAfter }));
  } catch (error: unknown) {
    logAdminRouteError('supabase/device-users', error, { error: 'SUPABASE_QUERY_FAILED' });
    return jsonError('SUPABASE_QUERY_FAILED', 500);
  }
}
