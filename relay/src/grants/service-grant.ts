// SPDX-License-Identifier: MIT
export const SERVICE_PAID_STORAGE_BYTES = 50_000_000_000;

/** Unbound Cloud v1. A grant buys service, never access to content keys.
 * Callers supply fresh authority state and prove possession of device_key.
 */
export interface ServiceGrant {
  v: 1;
  iss: "unboundchat";
  aud: "unbound-cloud";
  family_id: string;
  member_id: string;
  device_key: string;
  grant_version: number;
  plan: "free" | "personal" | "family" | "legacy_pro";
  phase: "active" | "grace" | "download" | "free";
  iat: number;
  exp: number;
  paid_until: number;
  download_until: number;
  limits: {
    storage_bytes: number;
    history_days: number;
    devices: number;
    servers: number;
    members: number;
    full_history: boolean;
    offline_alerts: boolean;
    paid_writes: boolean;
  };
}

export class GrantError extends Error {
  constructor(readonly code: string) {
    super(code);
  }
}

export function encode64(bytes: Uint8Array): string {
  return btoa(String.fromCharCode(...bytes)).replaceAll("+", "-")
    .replaceAll("/", "_").replace(/=+$/, "");
}

export function decode64(value: string): Uint8Array<ArrayBuffer> {
  if (!/^[A-Za-z0-9_-]+$/.test(value) || value.length % 4 === 1) {
    throw new GrantError("grant_encoding");
  }
  const bytes = Uint8Array.from(
    atob(value.replaceAll("-", "+").replaceAll("_", "/")),
    (c) => c.charCodeAt(0),
  );
  if (encode64(bytes) !== value) throw new GrantError("grant_encoding");
  return bytes;
}

export interface GrantAuthority {
  version: number;
  memberActive: boolean;
  deviceActive: boolean;
  paid?: boolean;
}

export interface GrantVerification {
  /** Key-id => raw Ed25519 public key, base64url without padding. */
  keys: Readonly<Record<string, string>>;
  deviceKey: string;
  now: number;
  /** Must read current state; missing/unavailable state must fail closed. */
  authority: (grant: ServiceGrant) => Promise<GrantAuthority>;
}

function validateGrant(value: unknown, now: number): ServiceGrant {
  const g = value as ServiceGrant | null;
  if (g && typeof g === "object" && Number.isSafeInteger(g.exp) && g.exp <= now) throw new GrantError("grant_expired");
  if (
    !g || typeof g !== "object" || g.v !== 1 || g.iss !== "unboundchat" ||
    g.aud !== "unbound-cloud" ||
    !["free", "personal", "family", "legacy_pro"].includes(g.plan) ||
    !["active", "grace", "download", "free"].includes(g.phase) ||
    ![g.family_id, g.member_id].every((x) =>
      typeof x === "string" && /^[0-9a-f-]{36}$/.test(x)
    ) ||
    typeof g.device_key !== "string" || decode64(g.device_key).length !== 32 ||
    ![g.iat, g.exp, g.grant_version, g.paid_until, g.download_until].every(
      Number.isSafeInteger,
    ) ||
    g.grant_version < 1 || g.iat > now || g.exp <= now || g.exp <= g.iat ||
    g.exp - g.iat > 900 || g.paid_until < 0 || g.download_until < 0 || !g.limits
  ) {
    throw new GrantError("grant_claims");
  }
  const paid = g.phase === "active" || g.phase === "grace";
  const archived = paid || g.phase === "download";
  const expected = {
    storage_bytes: archived ? SERVICE_PAID_STORAGE_BYTES : 268_435_456,
    history_days: archived ? 365 : 7,
    devices: paid ? 10 : 2,
    servers: paid ? 5 : 1,
    members: g.plan === "family" || g.plan === "legacy_pro" ? 6 : 1,
    full_history: archived,
    offline_alerts: paid,
    paid_writes: paid,
  };
  if (
    (g.plan === "free" && g.phase !== "free") ||
    Object.entries(expected).some(([k, v]) =>
      g.limits[k as keyof typeof expected] !== v
    )
  ) {
    throw new GrantError("grant_limits");
  }
  return g;
}

/** Checks signature, scope, bounded lifetime and current revocation version. */
export async function verifyServiceGrant(
  token: string,
  options: GrantVerification,
): Promise<ServiceGrant> {
  try {
    const grant = await verifySignedGrant(token, options);
    console.log(JSON.stringify({ code: "cloud.grant.ok", paid: grant.limits.paid_writes }));
    return grant;
  } catch (error) {
    const code = error instanceof GrantError ? error.code : "grant_invalid";
    console.log(JSON.stringify({ code: code === "grant_expired" ? "cloud.grant.expired" : code === "grant_authority_timed_out" ? "cloud.grant.timedOut" : "cloud.grant.invalid", errorType: "GrantError", errorCode: code }));
    throw error;
  }
}

async function verifySignedGrant(token: string, options: GrantVerification): Promise<ServiceGrant> {
  if (token.length > 4096) throw new GrantError("grant_size");
  const parts = token.split(".");
  if (parts.length !== 3) throw new GrantError("grant_encoding");
  const [headerPart, payloadPart, signaturePart] = parts as [
    string,
    string,
    string,
  ];
  const header = JSON.parse(
    new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(
      decode64(headerPart),
    ),
  ) as Record<string, unknown>;
  if (
    !header || typeof header !== "object" || header.alg !== "EdDSA" || header.typ !== "UBC-GRANT" ||
    typeof header.kid !== "string" ||
    Object.keys(header).sort().join(",") !== "alg,kid,typ" ||
    !Object.hasOwn(options.keys, header.kid)
  ) {
    throw new GrantError("grant_key");
  }
  const publicKey = decode64(options.keys[header.kid]!);
  const signature = decode64(signaturePart);
  if (publicKey.length !== 32 || signature.length !== 64) {
    throw new GrantError("grant_key");
  }
  const key = await crypto.subtle.importKey(
    "raw",
    publicKey,
    "Ed25519",
    false,
    ["verify"],
  );
  if (
    !await crypto.subtle.verify(
      "Ed25519",
      key,
      signature,
      new TextEncoder().encode(`${headerPart}.${payloadPart}`),
    )
  ) {
    throw new GrantError("grant_signature");
  }
  const grant = validateGrant(
    JSON.parse(
      new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(
        decode64(payloadPart),
      ),
    ),
    options.now,
  );
  if (grant.device_key !== options.deviceKey) {
    throw new GrantError("grant_device");
  }
  const authority = await options.authority(grant);
  if (
    authority.version !== grant.grant_version || !authority.memberActive ||
    !authority.deviceActive
  ) {
    throw new GrantError("grant_revoked");
  }
  return grant;
}
