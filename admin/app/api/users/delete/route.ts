// SPDX-License-Identifier: MIT
import { FunctionsHttpError } from '@supabase/supabase-js';
import { NextResponse } from 'next/server';

import {
  jsonError,
  jsonOk,
  logAdminRouteError,
  NO_STORE_HEADERS,
  requireAdminMutation,
} from '@/lib/auth/admin-guard';
import {
  AdminOperationAction,
  runAdminAuditedOperation,
} from '@/lib/auth/admin-audit';
import { createAdminClient } from '@/lib/supabase/server';
import { readJsonObject } from '@/lib/api/validation';
import {
  createDeletionCapability,
  interpretDeletionSagaResponse,
  normalizeAdminDeletionRequest,
} from '@/lib/users/delete-user-saga';

export async function POST(request: Request) {
  const admin = await requireAdminMutation(request);
  if (!admin.ok) return admin.response;

  const body = await readJsonObject(request);
  if (!body.ok) return body.response;
  const normalized = normalizeAdminDeletionRequest(body.value);
  if (normalized === null) return jsonError('INVALID_BODY', 400);

  if (normalized.userId === admin.user.id) {
    return jsonError('CANNOT_DELETE_CURRENT_ADMIN', 400);
  }

  const supabase = createAdminClient();
  // Each POST is one operation, so polling intentionally writes multiple
  // attempted/succeeded pairs sharing the same target_user_id.
  const result = await runAdminAuditedOperation(supabase, {
    actorUserId: admin.user.id,
    action: AdminOperationAction.USER_DELETE,
    targetUserId: normalized.userId,
    effect: async () => {
      const { data: sessionData, error: sessionError } =
        await admin.supabase.auth.getSession();
      if (sessionError) {
        logAdminRouteError('users/delete', sessionError, {
          error: 'AUTH_STATUS_UNAVAILABLE',
        });
        return {
          ok: false as const,
          errorCode: 'AUTH_STATUS_UNAVAILABLE',
          status: 503,
        };
      }
      const accessToken = sessionData.session?.access_token;
      if (!accessToken) {
        return { ok: false as const, errorCode: 'UNAUTHORIZED', status: 401 };
      }

      const { data, error } = await admin.supabase.functions.invoke(
        'delete-user',
        {
          method: 'POST',
          headers: { Authorization: `Bearer ${accessToken}` },
          body: {
            user_id: normalized.userId,
            deletion_capability: createDeletionCapability(),
            ...(normalized.retryHermesCleanup
              ? { retry_hermes_cleanup: true }
              : {}),
          },
        }
      );

      let payload: unknown = data;
      let upstreamStatus = 200;
      if (error instanceof FunctionsHttpError) {
        upstreamStatus = error.context.status;
        try {
          payload = await error.context.json();
        } catch {
          payload = null;
        }
      } else if (error) {
        logAdminRouteError('users/delete', error, {
          error: 'DELETE_SAGA_UNAVAILABLE',
        });
        return {
          ok: false as const,
          errorCode: 'DELETE_SAGA_UNAVAILABLE',
          status: 503,
        };
      }

      const outcome = interpretDeletionSagaResponse(payload, upstreamStatus);
      if (outcome.kind === 'rejected') {
        if (outcome.status >= 500) {
          logAdminRouteError('users/delete', error, {
            error: outcome.errorCode,
            upstream_status: upstreamStatus,
          });
        }
        return {
          ok: false as const,
          errorCode: outcome.errorCode,
          status: outcome.status,
        };
      }
      return { ok: true as const, value: outcome };
    },
  });

  if (!result.ok) return jsonError(result.errorCode, result.status);
  const outcome = result.value;
  if (outcome.kind === 'completed') return jsonOk(outcome.body);
  return NextResponse.json(outcome.body, {
    status: 202,
    headers: {
      ...NO_STORE_HEADERS,
      'Retry-After': String(outcome.retryAfterSeconds),
    },
  });
}
