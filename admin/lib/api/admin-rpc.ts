// SPDX-License-Identifier: MIT
import type { NextResponse } from 'next/server';
import { jsonError, jsonOk, logAdminRouteError, requireAdmin } from '@/lib/auth/admin-guard';
import { createAdminClient } from '@/lib/supabase/server';
import { getIntParam } from '@/lib/api/validation';

export type ArgsResult =
  | { ok: true; value: Record<string, unknown> }
  | { ok: false; response: NextResponse };

// Shared body of the read-only aggregate routes: guard first, then parse the
// query, then one RPC, then validate the SQL payload with the same reader the
// page uses. A payload that fails the contract is a 500, never a partial page.
export async function adminRpcResponse<T>(options: {
  route: string;
  fn: string;
  request?: Request;
  args: (params: URLSearchParams) => ArgsResult;
  read: (value: unknown) => T;
  shape?: (value: unknown, args: Record<string, unknown>) => unknown;
  notFound?: string;
}): Promise<NextResponse> {
  const admin = await requireAdmin();
  if (!admin.ok) return admin.response;

  const params = options.request
    ? new URL(options.request.url).searchParams
    : new URLSearchParams();
  const args = options.args(params);
  if (!args.ok) return args.response;

  try {
    const supabase = createAdminClient();
    const { data, error } = await supabase.rpc(options.fn, args.value);
    if (error) throw error;
    if (data === null && options.notFound) {
      return jsonError(options.notFound, 404);
    }
    const shaped = options.shape ? options.shape(data, args.value) : data;
    return jsonOk(options.read(shaped));
  } catch (error: unknown) {
    logAdminRouteError(options.route, error, { error: 'SUPABASE_QUERY_FAILED' });
    return jsonError('SUPABASE_QUERY_FAILED', 500);
  }
}

// Parses several integer params; the first invalid one short-circuits.
export function intArgs(
  params: URLSearchParams,
  specs: Record<string, { param: string; defaultValue: number; min: number; max: number; error: string }>
): { ok: true; value: Record<string, number> } | { ok: false; response: NextResponse } {
  const value: Record<string, number> = {};
  for (const [name, spec] of Object.entries(specs)) {
    const result = getIntParam(params, spec.param, spec);
    if (!result.ok) return result;
    value[name] = result.value;
  }
  return { ok: true, value };
}
