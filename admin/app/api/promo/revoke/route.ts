// SPDX-License-Identifier: MIT
import {
  AdminOperationAction,
  hashAdminAuditEmail,
  runAdminAuditedOperation,
} from '@/lib/auth/admin-audit';
import { jsonError, jsonOk, requireAdminMutation } from '@/lib/auth/admin-guard';
import { createAdminClient } from '@/lib/supabase/server';
import { readJsonObject, validateEmail } from '@/lib/api/validation';

export async function POST(request: Request) {
  const admin = await requireAdminMutation(request);
  if (!admin.ok) return admin.response;

  const body = await readJsonObject(request);
  if (!body.ok) return body.response;

  const email = validateEmail(body.value.email);
  if (!email.ok) return email.response;

  const supabase = createAdminClient();
  const targetRef = await hashAdminAuditEmail(email.value);
  const result = await runAdminAuditedOperation(supabase, {
    actorUserId: admin.user.id,
    action: AdminOperationAction.PROMO_REVOKE,
    targetRef,
    effect: async () => {
      const { data, error } = await supabase.rpc('revoke_promo_access_by_email', {
        user_email: email.value,
      });

      return error
        ? { ok: false as const, errorCode: 'RPC_FAILED', status: 500 }
        : { ok: true as const, value: data };
    },
  });

  if (!result.ok) return jsonError(result.errorCode, result.status);
  return jsonOk({ success: result.value });
}
