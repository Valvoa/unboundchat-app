// SPDX-License-Identifier: MIT
import { createSupabaseSecretClient } from "../_shared/supabase_secret.ts";
import type { DispatchDatabase } from "./handler.ts";

export function createDispatchDatabase(
  url: string,
  secretKey: string,
  transport: typeof fetch = fetch,
): DispatchDatabase | null {
  if (
    !URL.canParse(url) ||
    !["http:", "https:"].includes(new URL(url).protocol) ||
    !/^sb_secret_.+$/.test(secretKey)
  ) return null;
  const client = createSupabaseSecretClient(
    url,
    secretKey,
    (input, init) =>
      transport(input, {
        ...init,
        redirect: "manual",
        signal: AbortSignal.timeout(10_000),
      }),
  );
  // Keep timeout identity for the handler's unknown-outcome diagnostic and
  // explicitly forbid transport retries of claim/finish mutations.
  return {
    rpc: (name, args) => client.rpc(name, args).retry(false).throwOnError(),
  };
}
