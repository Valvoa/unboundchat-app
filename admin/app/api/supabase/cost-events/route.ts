// SPDX-License-Identifier: MIT
import { createAdminClient } from '@/lib/supabase/server';
import { jsonOk, jsonError, logAdminRouteError, requireAdmin } from '@/lib/auth/admin-guard';
import { getIntParam, validateOptionalUuidParam } from '@/lib/api/validation';
import { utcTimestampWindow } from '@/lib/api/date-window';

export const dynamic = 'force-dynamic';

export async function GET(request: Request) {
  const admin = await requireAdmin();
  if (!admin.ok) return admin.response;

  const { searchParams } = new URL(request.url);
  const userId = validateOptionalUuidParam(searchParams, 'userId');
  if (!userId.ok) return userId.response;
  const days = getIntParam(searchParams, 'days', {
    defaultValue: 30,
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

  const supabase = createAdminClient();
  const { startIso, endIsoExclusive } = utcTimestampWindow(days.value);

  let query = supabase
    .from('sync_cost_events')
    .select('model_id, cost, search_cost, prompt_tokens, completion_tokens, event_created_at', {
      count: 'exact',
    })
    .gte('event_created_at', startIso)
    .lt('event_created_at', endIsoExclusive)
    .order('event_created_at', { ascending: false })
    .range(offset.value, offset.value + limit.value - 1);

  if (userId.value) {
    query = query.eq('user_id', userId.value);
  }

  const { data, error, count } = await query;

  if (error || typeof count !== 'number') {
    logAdminRouteError('supabase/cost-events', error, { error: 'SUPABASE_QUERY_FAILED' });
    return jsonError('SUPABASE_QUERY_FAILED', 500);
  }

  return jsonOk({ rows: data ?? [], total: count, limit: limit.value, offset: offset.value });
}
