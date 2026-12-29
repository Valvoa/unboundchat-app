// SPDX-License-Identifier: MIT
import { createAdminClient } from '@/lib/supabase/server';
import {
  jsonError,
  jsonOk,
  logAdminRouteError,
  requireAdmin,
} from '@/lib/auth/admin-guard';
import { getIntParam } from '@/lib/api/validation';
import { utcTimestampWindow } from '@/lib/api/date-window';
import { readTextFilter } from '@/lib/api/text-filter';

export const dynamic = 'force-dynamic';

function isValidOptionalFilter(value: string | null): boolean {
  return readTextFilter(value).ok;
}

export async function GET(request: Request) {
  const admin = await requireAdmin();
  if (!admin.ok) return admin.response;

  const { searchParams } = new URL(request.url);
  const reason = searchParams.get('reason');
  const platform = searchParams.get('platform');
  const version = searchParams.get('version');
  const days = getIntParam(searchParams, 'days', {
    defaultValue: 7,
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

  if (!isValidOptionalFilter(reason)) {
    return jsonError('INVALID_REASON', 400);
  }
  if (!isValidOptionalFilter(platform)) {
    return jsonError('INVALID_PLATFORM', 400);
  }
  if (!isValidOptionalFilter(version)) {
    return jsonError('INVALID_VERSION', 400);
  }

  const supabase = createAdminClient();

  const { startIso, endIsoExclusive } = utcTimestampWindow(days.value);

  let query = supabase
    .from('developer_contacts')
    .select(
      'id, created_at, device_id, session_id, user_id, app_version, platform, os_version, locale, reason, user_note, provider, model_id, conversation_local_id, message_local_id, message_role, message_status, content_excerpt, image_url, logs, metadata',
      { count: 'exact' }
    )
    .gte('created_at', startIso)
    .lt('created_at', endIsoExclusive)
    .order('created_at', { ascending: false })
    .range(offset.value, offset.value + limit.value - 1);

  if (reason) {
    query = query.eq('reason', reason);
  }
  if (platform) {
    query = query.eq('platform', platform);
  }
  if (version) {
    query = query.eq('app_version', version);
  }

  const { data, error, count } = await query;

  if (error || typeof count !== 'number') {
    logAdminRouteError('supabase/developer-contacts', error, {
      error: 'SUPABASE_QUERY_FAILED',
    });
    return jsonError('SUPABASE_QUERY_FAILED', 500);
  }

  return jsonOk({ rows: data ?? [], total: count, limit: limit.value, offset: offset.value });
}
