// SPDX-License-Identifier: MIT
import { createClient } from "@supabase/supabase-js";

export type SupabaseConfigurationCode =
  | "supabase_secret_key_missing"
  | "supabase_secret_keys_invalid"
  | "supabase_publishable_key_missing"
  | "supabase_publishable_keys_invalid";

export class SupabaseConfigurationError extends Error {
  constructor(readonly code: SupabaseConfigurationCode) {
    super(code);
    this.name = "SupabaseConfigurationError";
  }
}

export function configurationBlocked(code: SupabaseConfigurationCode): never {
  console.error(JSON.stringify({
    code: "supabase.configuration.blocked",
    errorType: "SupabaseConfigurationError",
    errorCode: code,
  }));
  throw new SupabaseConfigurationError(code);
}

// An explicitly configured empty map/string is invalid, never a legacy opt-out.
export function configuredKeyMap(
  name: string,
  prefix: string,
  code: SupabaseConfigurationCode,
): Record<string, string> | undefined {
  const raw = Deno.env.get(name);
  if (raw === undefined) return undefined;
  let keys: unknown;
  try {
    keys = JSON.parse(raw);
  } catch {
    return configurationBlocked(code);
  }
  if (!keys || typeof keys !== "object" || Array.isArray(keys)) {
    return configurationBlocked(code);
  }
  const entries = Object.entries(keys);
  if (
    entries.length === 0 ||
    (!Object.hasOwn(keys, "default") && entries.length !== 1) ||
    entries.some(([, key]) =>
      typeof key !== "string" || !key.startsWith(prefix) ||
      key.length === prefix.length || /\s/.test(key)
    )
  ) return configurationBlocked(code);
  return keys as Record<string, string>;
}

export function configuredSupabaseSecretKeys(): string[] | undefined {
  const keys = configuredKeyMap(
    "SUPABASE_SECRET_KEYS",
    "sb_secret_",
    "supabase_secret_keys_invalid",
  );
  return keys === undefined ? undefined : Object.values(keys);
}

// Legacy coexistence is a per-function decision; other consumers stay new-only.
export function requireSupabaseSecretKey(
  options: { allowLegacy?: boolean } = {},
): string {
  if (!options.allowLegacy && !Deno.env.get("SUPABASE_SECRET_KEYS")?.trim()) {
    return configurationBlocked("supabase_secret_key_missing");
  }
  const keys = configuredKeyMap(
    "SUPABASE_SECRET_KEYS",
    "sb_secret_",
    "supabase_secret_keys_invalid",
  );
  if (keys !== undefined) return keys.default ?? Object.values(keys)[0];
  if (!options.allowLegacy) {
    return configurationBlocked("supabase_secret_key_missing");
  }
  const legacy = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")?.trim();
  if (!legacy || /\s/.test(legacy) || legacy.startsWith("sb_publishable_")) {
    return configurationBlocked("supabase_secret_key_missing");
  }
  return legacy;
}

// Secret API keys are not JWTs. The gateway authenticates this header.
export function supabaseSecretHeaders(
  secretKey: string,
): Record<string, string> {
  return secretKey.startsWith("sb_secret_")
    ? { apikey: secretKey }
    : { apikey: secretKey, Authorization: `Bearer ${secretKey}` };
}

export function createSupabaseSecretClient(
  url: string,
  secretKey: string,
  fetcher: typeof fetch = (...args) => fetch(...args),
) {
  return createClient(url, secretKey, {
    auth: { persistSession: false, autoRefreshToken: false },
    global: {
      fetch: (input, init) => {
        const headers = new Headers(
          init?.headers ??
            (input instanceof Request ? input.headers : undefined),
        );
        // The pinned SDK still adds the API key as a bearer for PostgREST/Auth.
        // Remove only that fallback; a caller's JWT must keep its authority.
        if (
          secretKey.startsWith("sb_secret_") &&
          headers.get("Authorization") === `Bearer ${secretKey}`
        ) {
          headers.delete("Authorization");
        }
        return fetcher(input, { ...init, headers });
      },
    },
  });
}
