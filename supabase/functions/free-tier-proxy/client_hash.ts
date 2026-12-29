// SPDX-License-Identifier: MIT
function firstForwardedIp(req: Request): string {
  const forwarded = req.headers.get("x-forwarded-for") ?? "";
  return forwarded.split(",")[0]?.trim() ?? "";
}

export class FreeTierConfigurationError extends Error {
  readonly code = "free_tier_client_hash_secret_missing";

  constructor() {
    super("free_tier_client_hash_secret_missing");
    this.name = "FreeTierConfigurationError";
  }
}

export function requireClientHashSecret(): string {
  const secret = Deno.env.get("FREE_TIER_CLIENT_HASH_SECRET");
  if (!secret?.trim()) {
    console.error(JSON.stringify({
      code: "free_tier.configuration.blocked",
      errorType: "FreeTierConfigurationError",
      errorCode: "free_tier_client_hash_secret_missing",
    }));
    throw new FreeTierConfigurationError();
  }
  return secret;
}

export async function getClientHash(
  req: Request,
  clientHashSecret: string,
): Promise<string> {
  const ip = req.headers.get("cf-connecting-ip") ||
    firstForwardedIp(req) ||
    req.headers.get("x-real-ip") ||
    "unknown";
  // Keep this salted digest byte-for-byte. Another calculation (HMAC included)
  // gives every IP another hash and so resets every IP's
  // accounting window.
  const input = `${clientHashSecret}:${ip}`;
  const bytes = new TextEncoder().encode(input);
  const digest = await crypto.subtle.digest("SHA-256", bytes);
  return Array.from(new Uint8Array(digest))
    .map((byte) => byte.toString(16).padStart(2, "0"))
    .join("");
}
