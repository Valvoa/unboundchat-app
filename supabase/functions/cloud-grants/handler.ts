// SPDX-License-Identifier: MIT
export function b64(bytes: Uint8Array): string {
  return btoa(String.fromCharCode(...bytes)).replaceAll("+", "-").replaceAll(
    "/",
    "_",
  ).replace(/=+$/, "");
}
export function bytes(value: string): Uint8Array<ArrayBuffer> {
  if (!/^[A-Za-z0-9_-]+$/.test(value)) throw new Error("cloud_encoding");
  const result = Uint8Array.from(
    atob(value.replaceAll("-", "+").replaceAll("_", "/")),
    (c) => c.charCodeAt(0),
  );
  if (b64(result) !== value) throw new Error("cloud_encoding");
  return result;
}
export async function hash(value: string): Promise<string> {
  const digest = new Uint8Array(
    await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value)),
  );
  return [...digest].map((x) => x.toString(16).padStart(2, "0")).join("");
}

export interface Challenge {
  challenge_id: string;
  message: string;
  device_key: string;
  action: string;
  data: Record<string, unknown>;
}
export interface GrantContext {
  family_id: string;
  member_id: string;
  device_key: string;
  grant_version: number;
  plan: "free" | "personal" | "family" | "legacy_pro";
  paid_until: number;
  revoked_at: number;
}
