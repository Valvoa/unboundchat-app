// SPDX-License-Identifier: MIT
import type { SupabaseClient } from "@supabase/supabase-js";
import { liveSessionUser } from "../_shared/live_session.ts";

/** Remote verification binds the request to a live Supabase account. */
export async function authenticateAccount(
  db: SupabaseClient,
  req: Request,
): Promise<string | null> {
  const header = req.headers.get("authorization");
  if (!header?.startsWith("Bearer ")) return null;
  return await liveSessionUser({
    auth: { getUser: () => db.auth.getUser(header.slice(7)) },
    // Scope only this probe to the caller. Never mutate the operator client's
    // shared headers or let the secret API key stand in for a session JWT.
    rpc: (name) => db.rpc(name).setHeader("Authorization", header).retry(false),
  });
}
