// SPDX-License-Identifier: MIT
import { createSupabaseSecretClient } from "./supabase_secret.ts";
import { authFailureTimedOut } from "./live_session.ts";

/** Supabase secret keys are API keys, never user JWTs or credential fallbacks. */
export function createOperatorClient(
  url: string,
  secret: string,
  onMissing: () => void,
  transport: typeof fetch = fetch,
) {
  if (
    !/^sb_secret_[A-Za-z0-9_-]+$/.test(secret) || !URL.canParse(url) ||
    !["https:", "http:"].includes(new URL(url).protocol)
  ) {
    onMissing();
    return null;
  }
  return createSupabaseSecretClient(
    url,
    secret,
    async (input, init) => {
      try {
        return await transport(input, {
          ...init,
          redirect: "manual",
          signal: AbortSignal.timeout(10000),
        });
      } catch (error) {
        // Auth logs raw thrown transport errors and then discards their type.
        // An internal HTTP result preserves timeout classification without
        // sending provider content to the SDK's console diagnostics. The
        // request handler owns the structured terminal event.
        const status = authFailureTimedOut(error) ? 504 : 503;
        return Response.json({ message: "upstream_unavailable" }, { status });
      }
    },
  );
}
