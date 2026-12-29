// SPDX-License-Identifier: MIT
import { adminRpcResponse, intArgs } from '@/lib/api/admin-rpc';
import { readSupportReasons } from '@/lib/api/admin-data';
import { readTextFilter } from '@/lib/api/text-filter';
import { jsonError } from '@/lib/auth/admin-guard';

export const dynamic = 'force-dynamic';

// Reason counts across every support submission in the window, with the same
// exact-match platform/version filters as the list (the reason filter itself
// is ignored, so every reason stays visible as a choice).
export async function GET(request: Request) {
  return adminRpcResponse({
    route: 'supabase/support-reasons',
    fn: 'admin_get_support_reasons',
    request,
    args: (params) => {
      const platform = readTextFilter(params.get('platform'));
      if (!platform.ok) return { ok: false, response: jsonError('INVALID_PLATFORM', 400) };
      const version = readTextFilter(params.get('version'));
      if (!version.ok) return { ok: false, response: jsonError('INVALID_VERSION', 400) };
      const ints = intArgs(params, {
        p_days: { param: 'days', defaultValue: 7, min: 1, max: 365, error: 'INVALID_DAYS' },
      });
      if (!ints.ok) return ints;
      return {
        ok: true,
        value: {
          ...ints.value,
          p_platform: platform.value || null,
          p_version: version.value || null,
          p_now: new Date().toISOString(),
        },
      };
    },
    read: readSupportReasons,
  });
}
