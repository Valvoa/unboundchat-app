// SPDX-License-Identifier: MIT
import { createAdminClient } from '@/lib/supabase/server';
import { jsonOk, jsonError, logAdminRouteError, requireAdmin } from '@/lib/auth/admin-guard';
import { getIntParam } from '@/lib/api/validation';
import { readInactiveUsers } from '@/lib/api/admin-data';

export const dynamic = 'force-dynamic';

export async function GET(request: Request) {
  const admin = await requireAdmin();
  if (!admin.ok) return admin.response;

  const { searchParams } = new URL(request.url);
  const days = getIntParam(searchParams, 'days', {
    defaultValue: 90,
    min: 1,
    max: 365,
    error: 'INVALID_DAYS',
  });
  if (!days.ok) return days.response;
  const limit = getIntParam(searchParams, 'limit', {
    defaultValue: 50,
    min: 1,
    max: 200,
    error: 'INVALID_LIMIT',
  });
  if (!limit.ok) return limit.response;
  const offset = getIntParam(searchParams, 'offset', {
    defaultValue: 0,
    min: 0,
    max: 100000,
    error: 'INVALID_OFFSET',
  });
  if (!offset.ok) return offset.response;

  try {
    const supabase = createAdminClient();
    const { data, error, count } = await supabase
      .rpc('admin_get_inactive_users', { inactive_days: days.value }, { count: 'exact' })
      .range(offset.value, offset.value + limit.value - 1);
    if (error || typeof count !== 'number') throw error ?? new Error('missing count');
    return jsonOk(readInactiveUsers({
      rows: data ?? [],
      total: count,
      limit: limit.value,
      offset: offset.value,
    }));
  } catch (error: unknown) {
    logAdminRouteError('supabase/inactive-users', error, { error: 'RPC_FAILED' });
    return jsonError('RPC_FAILED', 500);
  }
}
