// SPDX-License-Identifier: MIT
import { isUuid } from "./auth";
import type { GatewayAccess } from "./types";

export const PREVIEW_MAX_AGE_MS = 28 * 86_400_000;
// Shared with Android's allowlist; never include IDs or request data here.
const previewReasons = [
  "recipient_acked", "recipient_missing", "event_missing", "event_expired",
  "event_mismatch", "event_ineligible", "dispatch_missing", "dispatch_expired",
  "channel_missing", "content_silent", "credential_missing", "credential_invalid",
  "credential_expired", "signature_invalid", "keys_unavailable",
  "device_inactive", "generation_changed", "push_revision_changed",
  "account_inactive", "rate_limited", "invalid_request", "method_not_allowed",
  "operation_unavailable", "internal_error",
] as const;
export type PreviewReason = typeof previewReasons[number];
export interface PreviewIdentity extends GatewayAccess {
  deviceId: string;
  deviceGeneration: string;
  pushRevision: number;
}
interface PreviewKeys { active: string; keys: Record<string, string> }
interface PreviewEnvelope { version: 1; keyId: string; accountId: string; expiresAt: number; mac: Uint8Array; ingressMac: Uint8Array; signed: string }

export function previewKeys(raw: string | undefined): PreviewKeys | null {
  try {
    if (raw === undefined || raw.length > 8192) return null;
    const value = JSON.parse(raw) as PreviewKeys;
    if (value === null || typeof value !== "object" || Array.isArray(value) ||
        Object.keys(value).sort().join(",") !== "active,keys" ||
        typeof value.active !== "string" || value.keys === null ||
        typeof value.keys !== "object" || Array.isArray(value.keys)) return null;
    const entries = Object.entries(value.keys);
    if (entries.length < 1 || entries.length > 16 || !Object.hasOwn(value.keys, value.active)) return null;
    for (const [id, key] of entries) {
      if (!/^[a-zA-Z0-9_-]{1,32}$/.test(id) || typeof key !== "string" ||
          !/^[A-Za-z0-9+/]{43}=?$/.test(key) || atob(key).length !== 32) return null;
    }
    return value;
  } catch (error) {
    // Invalid configuration is surfaced as preview_unavailable at ingress.
    void error;
    return null;
  }
}

function encode(bytes: Uint8Array): string {
  return btoa(String.fromCharCode(...bytes)).replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, "");
}
function decode(value: string): Uint8Array {
  return Uint8Array.from(atob(value.replaceAll("-", "+").replaceAll("_", "/")), (c) => c.charCodeAt(0));
}

export function parsePreviewCredential(value: string): PreviewEnvelope | null {
  if (value.length > 512) return null;
  const parts = /^1\.([A-Za-z0-9_-]{1,32})\.([0-9a-f-]{36})\.([0-9]{1,16})\.([A-Za-z0-9_-]{43})\.([A-Za-z0-9_-]{43})$/i.exec(value);
  if (parts === null || !isUuid(parts[2])) return null;
  const expiresAt = Number(parts[3]);
  if (!Number.isSafeInteger(expiresAt) || expiresAt <= Date.now() || expiresAt > Date.now() + PREVIEW_MAX_AGE_MS) return null;
  return { version: 1, keyId: parts[1]!, accountId: parts[2]!, expiresAt, mac: decode(parts[4]!), ingressMac: decode(parts[5]!), signed: value.slice(0, -44) };
}

export function invalidPreviewCredentialReason(value: string): PreviewReason {
  if (value === "") return "credential_missing";
  const expiry = /^1\.[A-Za-z0-9_-]{1,32}\.[0-9a-f-]{36}\.([0-9]{1,16})\./i.exec(value);
  if (expiry !== null && Number(expiry[1]) <= Date.now()) return "credential_expired";
  return "credential_invalid";
}

// The bearer carries only routing and expiry. All other signed fields are read
// from live state, so a changed generation/revision invalidates old bearers.
function signingBytes(identity: PreviewIdentity, keyId: string, expiresAt: number): Uint8Array {
  return new TextEncoder().encode(JSON.stringify([
    "notification-preview", 1, keyId, identity.accountId, identity.accountGeneration,
    identity.gatewayId, identity.gatewayGeneration, identity.deviceId,
    identity.deviceGeneration, identity.pushRevision, expiresAt,
  ]));
}
async function importKey(value: string): Promise<CryptoKey> {
  return crypto.subtle.importKey("raw", Uint8Array.from(atob(value), (c) => c.charCodeAt(0)),
    { name: "HMAC", hash: "SHA-256" }, false, ["sign", "verify"]);
}
export async function mintPreviewCredential(identity: PreviewIdentity, expiresAt: number, keys: PreviewKeys): Promise<string> {
  const mac = await crypto.subtle.sign("HMAC", await importKey(keys.keys[keys.active]!), signingBytes(identity, keys.active, expiresAt));
  const signed = `1.${keys.active}.${identity.accountId}.${expiresAt}.${encode(new Uint8Array(mac))}`;
  const ingressMac = await crypto.subtle.sign("HMAC", await importKey(keys.keys[keys.active]!),
    ingressBytes(signed, identity.gatewayId, identity.deviceId));
  return `${signed}.${encode(new Uint8Array(ingressMac))}`;
}
export async function verifyPreviewCredential(identity: PreviewIdentity, envelope: PreviewEnvelope, keys: PreviewKeys): Promise<boolean> {
  const key = keys.keys[envelope.keyId];
  if (!Object.hasOwn(keys.keys, envelope.keyId) || key === undefined || envelope.accountId !== identity.accountId) return false;
  // Web Crypto performs the MAC comparison in constant time.
  return crypto.subtle.verify("HMAC", await importKey(key), envelope.mac,
    signingBytes(identity, envelope.keyId, envelope.expiresAt));
}

// Authenticate the routing envelope before looking up any account or device.
// A separate purpose keeps this MAC distinct from the live-binding MAC above.
function ingressBytes(signed: string, gatewayId: string, deviceId: string): Uint8Array {
  return new TextEncoder().encode(JSON.stringify(["notification-preview-ingress", signed, gatewayId, deviceId]));
}
export async function verifyPreviewIngress(envelope: PreviewEnvelope, gatewayId: string, deviceId: string, keys: PreviewKeys): Promise<boolean> {
  const known = Object.hasOwn(keys.keys, envelope.keyId);
  // Unknown key IDs still perform one real MAC check, without a default key.
  const key = keys.keys[known ? envelope.keyId : keys.active]!;
  const valid = await crypto.subtle.verify("HMAC", await importKey(key), envelope.ingressMac,
    ingressBytes(envelope.signed, gatewayId, deviceId));
  return known && valid;
}
