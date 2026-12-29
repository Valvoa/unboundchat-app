// SPDX-License-Identifier: MIT
import { adminRpcResponse, intArgs } from '@/lib/api/admin-rpc';
import { isSubscriptionBucket, readSubscriptionSummary } from '@/lib/api/admin-data';
import { jsonError } from '@/lib/auth/admin-guard';

export const dynamic = 'force-dynamic';

export async function GET(request: Request) {
  return adminRpcResponse({
    route: 'supabase/subscriptions',
    fn: 'admin_get_subscription_summary',
    request,
    args: (params) => {
      const bucket = params.get('bucket');
      if (bucket && !isSubscriptionBucket(bucket)) {
        return { ok: false, response: jsonError('INVALID_BUCKET', 400) };
      }
      const ints = intArgs(params, {
        p_limit: { param: 'limit', defaultValue: 50, min: 1, max: 200, error: 'INVALID_LIMIT' },
        p_offset: { param: 'offset', defaultValue: 0, min: 0, max: 100000, error: 'INVALID_OFFSET' },
      });
      if (!ints.ok) return ints;
      return {
        ok: true,
        value: { p_now: new Date().toISOString(), p_bucket: bucket || null, ...ints.value },
      };
    },
    shape: (data, args) => ({ ...(data as object), limit: args.p_limit, offset: args.p_offset }),
    read: readSubscriptionSummary,
  });
}
