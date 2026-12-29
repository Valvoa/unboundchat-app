// SPDX-License-Identifier: MIT
import { adminRpcResponse, intArgs } from '@/lib/api/admin-rpc';
import { readErrorAnalytics } from '@/lib/api/admin-data';

export const dynamic = 'force-dynamic';

export async function GET(request: Request) {
  return adminRpcResponse({
    route: 'supabase/errors',
    fn: 'admin_get_error_analytics',
    request,
    args: (params) => {
      const ints = intArgs(params, {
        p_days: { param: 'days', defaultValue: 30, min: 1, max: 90, error: 'INVALID_DAYS' },
      });
      return ints.ok
        ? { ok: true, value: { ...ints.value, p_now: new Date().toISOString() } }
        : ints;
    },
    read: readErrorAnalytics,
  });
}
