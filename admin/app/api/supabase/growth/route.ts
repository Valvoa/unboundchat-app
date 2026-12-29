// SPDX-License-Identifier: MIT
import { adminRpcResponse, intArgs } from '@/lib/api/admin-rpc';
import { readGrowth } from '@/lib/api/admin-data';

export const dynamic = 'force-dynamic';

export async function GET(request: Request) {
  return adminRpcResponse({
    route: 'supabase/growth',
    fn: 'admin_get_growth',
    request,
    args: (params) => {
      const ints = intArgs(params, {
        p_days: { param: 'days', defaultValue: 30, min: 1, max: 180, error: 'INVALID_DAYS' },
        p_cohort_weeks: { param: 'weeks', defaultValue: 8, min: 1, max: 26, error: 'INVALID_WEEKS' },
      });
      return ints.ok
        ? { ok: true, value: { ...ints.value, p_now: new Date().toISOString() } }
        : ints;
    },
    read: readGrowth,
  });
}
