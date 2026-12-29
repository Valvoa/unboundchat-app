// SPDX-License-Identifier: MIT
import { adminRpcResponse, intArgs } from '@/lib/api/admin-rpc';
import { RECENCY_FILTERS, SUBSCRIPTION_BUCKETS, readUserPage } from '@/lib/api/admin-data';
import { jsonError } from '@/lib/auth/admin-guard';

export const dynamic = 'force-dynamic';

const SORTS = ['last_used', 'last_sync', 'created', 'last_sign_in', 'email'];

export async function GET(request: Request) {
  return adminRpcResponse({
    route: 'supabase/users',
    fn: 'admin_list_users',
    request,
    args: (params) => {
      const search = params.get('search')?.trim() ?? '';
      if (search.length > 254 || /[\u0000-\u001f\u007f]/.test(search)) {
        return { ok: false, response: jsonError('INVALID_SEARCH', 400) };
      }
      const sort = params.get('sort') || 'last_sync';
      if (!SORTS.includes(sort)) {
        return { ok: false, response: jsonError('INVALID_SORT', 400) };
      }
      const bucket = params.get('bucket') || null;
      if (bucket !== null && !(SUBSCRIPTION_BUCKETS as readonly string[]).includes(bucket)) {
        return { ok: false, response: jsonError('INVALID_BUCKET', 400) };
      }
      const recency = params.get('recency') || null;
      if (recency !== null && !(RECENCY_FILTERS as readonly string[]).includes(recency)) {
        return { ok: false, response: jsonError('INVALID_RECENCY', 400) };
      }
      const ints = intArgs(params, {
        p_limit: { param: 'limit', defaultValue: 50, min: 1, max: 200, error: 'INVALID_LIMIT' },
        p_offset: { param: 'offset', defaultValue: 0, min: 0, max: 100000, error: 'INVALID_OFFSET' },
      });
      if (!ints.ok) return ints;
      return {
        ok: true,
        value: {
          p_search: search || null,
          p_sort: sort,
          ...ints.value,
          p_now: new Date().toISOString(),
          p_bucket: bucket,
          p_recency: recency,
        },
      };
    },
    shape: (data, args) => ({ ...(data as object), limit: args.p_limit, offset: args.p_offset }),
    read: readUserPage,
  });
}
