// SPDX-License-Identifier: MIT
import { adminRpcResponse } from '@/lib/api/admin-rpc';
import { readFailures } from '@/lib/api/failures';

export const dynamic = 'force-dynamic';
export async function GET() {
  return adminRpcResponse({ route: 'supabase/failures', fn: 'admin_get_failures', args: () => ({ ok: true, value: {} }), read: readFailures });
}
