// SPDX-License-Identifier: MIT
import { getSentryIssues, SentryNotConfiguredError } from '@/lib/sentry/client';
import { jsonOk, jsonError, logAdminRouteError, requireAdmin } from '@/lib/auth/admin-guard';
import { getIntParam } from '@/lib/api/validation';
import { readSentryIssues } from '@/lib/api/admin-data';

export const dynamic = 'force-dynamic';

export async function GET(request: Request) {
  const admin = await requireAdmin();
  if (!admin.ok) return admin.response;

  const { searchParams } = new URL(request.url);
  const query = searchParams.get('query') ?? 'is:unresolved';
  const limit = getIntParam(searchParams, 'limit', {
    defaultValue: 25,
    min: 1,
    max: 100,
    error: 'INVALID_LIMIT',
  });
  if (!limit.ok) return limit.response;

  if (query.length > 200) {
    return jsonError('INVALID_QUERY', 400);
  }

  try {
    const { body, hits } = await getSentryIssues(query, limit.value);
    const rows = readSentryIssues(body);
    return jsonOk({ rows, total: hits, limit: limit.value });
  } catch (e: unknown) {
    if (e instanceof SentryNotConfiguredError) {
      return jsonError('SENTRY_NOT_CONFIGURED', 503);
    }
    logAdminRouteError('sentry/issues', e, { error: 'SENTRY_API_FAILED' });
    return jsonError('SENTRY_API_FAILED', 500);
  }
}
