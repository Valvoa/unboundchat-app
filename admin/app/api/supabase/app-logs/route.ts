// SPDX-License-Identifier: MIT
import { createAdminClient } from '@/lib/supabase/server';
import { jsonOk, jsonError, logAdminRouteError, requireAdmin } from '@/lib/auth/admin-guard';
import { getIntParam } from '@/lib/api/validation';
import { utcTimestampWindow } from '@/lib/api/date-window';
import { readTextFilter } from '@/lib/api/text-filter';
import { APP_LOG_LEVELS, ERROR_LOG_LEVEL, readErrorGroupFilter, readGroupWindow } from '@/lib/api/log-filters';

export const dynamic = 'force-dynamic';

export async function GET(request: Request) {
  const admin = await requireAdmin();
  if (!admin.ok) return admin.response;

  const { searchParams } = new URL(request.url);
  const level = searchParams.get('level');
  const days = getIntParam(searchParams, 'days', {
    defaultValue: 7,
    min: 1,
    max: 365,
    error: 'INVALID_DAYS',
  });
  if (!days.ok) return days.response;
  const limit = getIntParam(searchParams, 'limit', {
    defaultValue: 100,
    min: 1,
    max: 500,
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

  if (level && !APP_LOG_LEVELS.some(value => value === level)) {
    return jsonError('INVALID_LEVEL', 400);
  }
  const group = readErrorGroupFilter(searchParams.get('group'));
  if (!group.ok || group.value !== null && (level !== ERROR_LOG_LEVEL || ['event', 'errorCode', 'stackDigest'].some(key => searchParams.has(key)))) {
    return jsonError('INVALID_ERROR_GROUP', 400);
  }
  const pinnedWindow = readGroupWindow(searchParams, days.value);
  if (!pinnedWindow.ok || pinnedWindow.value !== null && group.value === null) return jsonError('INVALID_GROUP_WINDOW', 400);
  const filters: Array<[string, string, string]> = [
    ['version', 'app_version', 'INVALID_VERSION'],
    ['event', 'event', 'INVALID_EVENT'],
    ['errorCode', 'error_code', 'INVALID_ERROR_CODE'],
    ['stackDigest', 'stack_digest', 'INVALID_STACK_DIGEST'],
  ];
  const equals: Array<[string, string]> = [];
  for (const [param, column, error] of filters) {
    const filter = readTextFilter(searchParams.get(param), 128);
    if (!filter.ok) return jsonError(error, 400);
    if (filter.value) equals.push([column, filter.value]);
  }

  const supabase = createAdminClient();
  const { startIso, endIsoExclusive } = pinnedWindow.value ?? utcTimestampWindow(days.value);

  let query = supabase
    .from('app_logs')
    .select(
      'id, level, message, event, error_code, error, stack_trace, stack_digest, device_id, device_model, os_version, app_version, fields, extra_data, created_at',
      { count: 'exact' }
    )
    .gte('created_at', startIso)
    .lt('created_at', endIsoExclusive)
    .order('created_at', { ascending: false })
    .range(offset.value, offset.value + limit.value - 1);

  if (level === ERROR_LOG_LEVEL) {
    query = query.in('level', ['error', 'fatal']);
  } else if (level) {
    query = query.eq('level', level);
  }
  for (const [column, value] of equals) {
    query = query.eq(column, value);
  }
  if (group.value !== null) {
    for (const [column, value] of Object.entries(group.value)) {
      query = value === null ? query.is(column, null) : query.eq(column, value);
    }
  }

  const { data, error, count } = await query;

  if (error || typeof count !== 'number') {
    logAdminRouteError('supabase/app-logs', error, { error: 'SUPABASE_QUERY_FAILED' });
    return jsonError('SUPABASE_QUERY_FAILED', 500);
  }

  return jsonOk({ rows: data ?? [], total: count, limit: limit.value, offset: offset.value });
}
