// SPDX-License-Identifier: MIT
import { adminRpcResponse, intArgs } from '@/lib/api/admin-rpc';
import { readRevenueHealth } from '@/lib/api/admin-data';

export const dynamic = 'force-dynamic';

export async function GET(request: Request) {
  return adminRpcResponse({
    route: 'supabase/revenue-health',
    fn: 'admin_get_revenue_health',
    request,
    args: (params) => {
      const ints = intArgs(params, {
        p_days: { param: 'days', defaultValue: 30, min: 1, max: 365, error: 'INVALID_DAYS' },
        p_risk_days: { param: 'riskDays', defaultValue: 14, min: 1, max: 90, error: 'INVALID_RISK_DAYS' },
      });
      return ints.ok
        ? { ok: true, value: { ...ints.value, p_now: new Date().toISOString() } }
        : ints;
    },
    read: readRevenueHealth,
  });
}
