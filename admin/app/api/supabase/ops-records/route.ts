// SPDX-License-Identifier: MIT
import { adminRpcResponse, intArgs } from '@/lib/api/admin-rpc';
import { OPS_KINDS, readOpsRecords } from '@/lib/api/admin-data';
import { jsonError } from '@/lib/auth/admin-guard';

export const dynamic = 'force-dynamic';

export async function GET(request: Request) {
  return adminRpcResponse({
    route: 'supabase/ops-records',
    fn: 'admin_get_ops_records',
    request,
    args: (params) => {
      const kind = params.get('kind');
      if (!kind || !(OPS_KINDS as readonly string[]).includes(kind)) {
        return { ok: false, response: jsonError('INVALID_KIND', 400) };
      }
      const ints = intArgs(params, {
        p_limit: { param: 'limit', defaultValue: 50, min: 1, max: 200, error: 'INVALID_LIMIT' },
        p_offset: { param: 'offset', defaultValue: 0, min: 0, max: 100000, error: 'INVALID_OFFSET' },
      });
      return ints.ok ? { ok: true, value: { p_kind: kind, ...ints.value } } : ints;
    },
    shape: (data, args) => ({
      ...(data as object),
      kind: args.p_kind,
      limit: args.p_limit,
      offset: args.p_offset,
    }),
    read: readOpsRecords,
  });
}
