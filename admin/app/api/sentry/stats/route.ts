// SPDX-License-Identifier: MIT
import { getSentryStats, SentryNotConfiguredError } from '@/lib/sentry/client';
import { jsonOk, jsonError, logAdminRouteError, requireAdmin } from '@/lib/auth/admin-guard';
import { getIntParam } from '@/lib/api/validation';
import { utcTimestampWindow } from '@/lib/api/date-window';
import { readSentryStats } from '@/lib/api/admin-data';

export const dynamic = 'force-dynamic';

const STATS = ['received', 'rejected', 'blacklisted'] as const;

// Daily Sentry event counts over N whole UTC days (default 30), requested
// with an explicit `since` so the label and the query cover the same window.
export async function GET(request: Request) {
  const admin = await requireAdmin();
  if (!admin.ok) return admin.response;

  const { searchParams } = new URL(request.url);
  const stat = searchParams.get('stat') ?? 'received';
  if (!STATS.includes(stat as (typeof STATS)[number])) {
    return jsonError('INVALID_STAT', 400);
  }
  const days = getIntParam(searchParams, 'days', {
    defaultValue: 30,
    min: 1,
    max: 90,
    error: 'INVALID_DAYS',
  });
  if (!days.ok) return days.response;

  const { startIso } = utcTimestampWindow(days.value);
  const since = Math.floor(Date.parse(startIso) / 1000);

  try {
    const { body } = await getSentryStats(stat as (typeof STATS)[number], '1d', since);
    const points = readSentryStats(body).filter(([timestamp]) => timestamp >= since);
    return jsonOk({ days: days.value, since: startIso, points });
  } catch (e: unknown) {
    if (e instanceof SentryNotConfiguredError) {
      return jsonError('SENTRY_NOT_CONFIGURED', 503);
    }
    logAdminRouteError('sentry/stats', e, { error: 'SENTRY_API_FAILED' });
    return jsonError('SENTRY_API_FAILED', 500);
  }
}
