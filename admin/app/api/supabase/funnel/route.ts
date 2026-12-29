// SPDX-License-Identifier: MIT
import { adminRpcResponse, intArgs } from '@/lib/api/admin-rpc';
import { readActivationFunnel } from '@/lib/api/admin-data';

export const dynamic = 'force-dynamic';

export async function GET(request: Request) {
  return adminRpcResponse({
    route: 'supabase/funnel',
    fn: 'admin_get_activation_funnel',
    request,
    args: (params) => {
      const ints = intArgs(params, {
        p_days: { param: 'days', defaultValue: 30, min: 1, max: 365, error: 'INVALID_DAYS' },
      });
      return ints.ok
        ? { ok: true, value: { ...ints.value, p_now: new Date().toISOString() } }
        : ints;
    },
    read: readActivationFunnel,
  });
}
