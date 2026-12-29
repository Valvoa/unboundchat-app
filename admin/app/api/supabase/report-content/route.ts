// SPDX-License-Identifier: MIT
import { createAdminClient } from '@/lib/supabase/server';
import { jsonError, jsonOk, logAdminRouteError, requireAdminMutation } from '@/lib/auth/admin-guard';
import { readJsonObject, validateUuid } from '@/lib/api/validation';

export const dynamic = 'force-dynamic';

export async function POST(request: Request) {
  const admin = await requireAdminMutation(request);
  if (!admin.ok) return admin.response;

  const body = await readJsonObject(request);
  if (!body.ok) return body.response;
  if (Object.keys(body.value).length !== 1) return jsonError('INVALID_BODY', 400);
  const reportId = validateUuid(body.value.reportId, 'INVALID_REPORT_ID');
  if (!reportId.ok) return reportId.response;

  try {
    const { data, error } = await createAdminClient().rpc('admin_reveal_report_content', {
      p_report_id: reportId.value,
      p_actor: admin.user.email,
    });
    if (error) {
      logAdminRouteError('supabase/report-content', error, { error: 'RPC_FAILED' });
      return jsonError(error.code === 'P0002' ? 'REPORT_NOT_FOUND' : 'RPC_FAILED',
        error.code === 'P0002' ? 404 : 503);
    }
    if (!data || typeof data !== 'object' || Array.isArray(data)
      || typeof data.content_removed !== 'boolean'
      || !['content_excerpt', 'user_note', 'image_url'].every(
        (key) => data[key] === null || typeof data[key] === 'string'
      )) return jsonError('INVALID_RESPONSE', 502);
    return jsonOk({
      content_excerpt: data.content_excerpt,
      user_note: data.user_note,
      image_url: data.image_url,
      content_removed: data.content_removed,
    });
  } catch (error) {
    logAdminRouteError('supabase/report-content', error, { error: 'RPC_FAILED' });
    return jsonError('RPC_FAILED', 503);
  }
}
