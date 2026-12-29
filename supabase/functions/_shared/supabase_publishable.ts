// SPDX-License-Identifier: MIT
import { createClient } from "@supabase/supabase-js";
import { configurationBlocked, configuredKeyMap } from "./supabase_secret.ts";

export function configuredSupabasePublishableKeys(): string[] | undefined {
  const keys = configuredKeyMap(
    "SUPABASE_PUBLISHABLE_KEYS",
    "sb_publishable_",
    "supabase_publishable_keys_invalid",
  );
  return keys === undefined ? undefined : Object.values(keys);
}

// Legacy coexistence is a per-function decision; other consumers stay new-only.
export function requireSupabasePublishableKey(
  options: { allowLegacy?: boolean } = {},
): string {
  if (
    !options.allowLegacy && !Deno.env.get("SUPABASE_PUBLISHABLE_KEYS")?.trim()
  ) {
    return configurationBlocked("supabase_publishable_key_missing");
  }
  const keys = configuredKeyMap(
    "SUPABASE_PUBLISHABLE_KEYS",
    "sb_publishable_",
    "supabase_publishable_keys_invalid",
  );
  if (keys !== undefined) return keys.default ?? Object.values(keys)[0];
  if (!options.allowLegacy) {
    return configurationBlocked("supabase_publishable_key_missing");
  }
  const legacy = Deno.env.get("SUPABASE_ANON_KEY")?.trim();
  if (!legacy || /\s/.test(legacy) || legacy.startsWith("sb_secret_")) {
    return configurationBlocked("supabase_publishable_key_missing");
  }
  return legacy;
}

// Preserve caller authority and validated request context, never SDK session state.
export function createSupabaseUserClient(
  url: string,
  publicKey: string,
  authorization: string,
  headers: Record<string, string> = {},
  fetcher: typeof fetch = (...args) => fetch(...args),
) {
  return createClient(url, publicKey, {
    auth: { persistSession: false, autoRefreshToken: false },
    global: {
      headers: { ...headers, apikey: publicKey, Authorization: authorization },
      fetch: fetcher,
    },
  });
}
