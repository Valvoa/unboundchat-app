// SPDX-License-Identifier: MIT
import { adminRpcResponse, intArgs } from '@/lib/api/admin-rpc';
import { readFreeTierSummary } from '@/lib/api/admin-data';
import { freeTierCaps } from '@/lib/api/free-tier-caps';

export const dynamic = 'force-dynamic';

export async function GET(request: Request) {
  return adminRpcResponse({
    route: 'supabase/free-tier',
    fn: 'admin_get_free_tier_summary',
    request,
    args: (params) => {
      const ints = intArgs(params, {
        p_days: { param: 'days', defaultValue: 30, min: 1, max: 365, error: 'INVALID_DAYS' },
      });
      return ints.ok
        ? { ok: true, value: { ...ints.value, p_now: new Date().toISOString() } }
        : ints;
    },
    shape: (data) => ({ ...(data as object), caps: freeTierCaps() }),
    read: readFreeTierSummary,
  });
}
