// SPDX-License-Identifier: MIT
import { adminRpcResponse } from '@/lib/api/admin-rpc';
import { readUserDetail } from '@/lib/api/admin-data';
import { validateUuid } from '@/lib/api/validation';

export const dynamic = 'force-dynamic';

export async function GET(request: Request) {
  return adminRpcResponse({
    route: 'supabase/user-detail',
    fn: 'admin_get_user_detail',
    request,
    args: (params) => {
      const userId = validateUuid(params.get('userId'));
      if (!userId.ok) return userId;
      return {
        ok: true,
        value: { p_user_id: userId.value, p_cost_days: 90, p_now: new Date().toISOString() },
      };
    },
    notFound: 'USER_NOT_FOUND',
    read: readUserDetail,
  });
}
