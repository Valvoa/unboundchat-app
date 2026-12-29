// SPDX-License-Identifier: MIT
import { decode64, encode64, GrantError, verifyServiceGrant, type GrantAuthority, type ServiceGrant } from "./service-grant";
import { cloudLog } from "./cloud-plan";

declare global {
  interface Env { CLOUD_GRANT_PUBLIC_KEYS?: string }
}
/** Bound bytes as well as decoded characters before retaining authority JSON.
 * verifyServiceGrant owns rejection diagnostics when this lookup propagates.
 */
async function readAuthorityBody(response: Response): Promise<string> {
  const reader = response.body?.getReader();
  if (!reader) return "";
  const decoder = new TextDecoder();
  let bytes = 0;
  let body = "";
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      bytes += value.byteLength;
      if (bytes > 4096 * 4) throw new GrantError("grant_authority_unavailable");
      body += decoder.decode(value, { stream: true });
      if (body.length > 4096) throw new GrantError("grant_authority_unavailable");
    }
    body += decoder.decode();
    if (body.length > 4096) throw new GrantError("grant_authority_unavailable");
    return body;
  } finally {
    try { await reader.cancel(); }
    finally { reader.releaseLock(); }
  }
}

/** The ledger relationship is checked server-side; token claims alone never
 * establish membership. No billing or device identity is emitted in logs.
 */
export async function currentGrantAuthority(env: Env, grant: ServiceGrant): Promise<GrantAuthority> {
  const secretKey = env.UNBOUND_SUPABASE_SECRET_KEY?.trim();
  if (!secretKey) {
    cloudLog("configuration", "blocked", { errorType: "GrantError", errorCode: "supabase_secret_key_missing" });
    throw new GrantError("grant_authority_unavailable");
  }
  const url = new URL("/rest/v1/cloud_devices", env.SUPABASE_URL);
  url.searchParams.set("device_key", `eq.${grant.device_key}`);
  url.searchParams.set("member_id", `eq.${grant.member_id}`);
  url.searchParams.set("select", "revoked,cloud_members!inner(id,family_id,revoked,cloud_subscriptions!inner(id,grant_version,plan,paid_until,revoked_at))");
  url.searchParams.set("limit", "1");
  const response = await fetch(url, { headers: { apikey: secretKey }, signal: AbortSignal.timeout(2000) });
  if (!response.ok) { await response.body?.cancel(); throw new GrantError("grant_authority_unavailable"); }
  const body = await readAuthorityBody(response);
  const rows = JSON.parse(body) as { revoked: boolean; cloud_members: { id: string; family_id: string; revoked: boolean; cloud_subscriptions: { id: string; grant_version: number; plan: string; paid_until: number; revoked_at: number } } }[];
  const d = rows[0], m = d?.cloud_members, s = m?.cloud_subscriptions;
  return { version: s?.grant_version ?? 0, memberActive: m?.id === grant.member_id && m.family_id === grant.family_id && s?.id === grant.family_id && m.revoked === false, deviceActive: d?.revoked === false,
    paid: !!s && ["personal", "family", "legacy_pro"].includes(s.plan) && s.revoked_at === 0 && Number.isSafeInteger(s.paid_until) && s.paid_until + 7 * 86400 > Math.floor(Date.now() / 1000) };
}
export async function readRelayGrant(token: string | null | undefined, deviceKey: string, env: Env): Promise<ServiceGrant | null> {
  if (!token) return null;
  let keys: Record<string, string>;
  try {
    keys = JSON.parse(env.CLOUD_GRANT_PUBLIC_KEYS ?? "{}");
    if (!keys || Array.isArray(keys) || typeof keys !== "object") throw new GrantError("grant_configuration");
  } catch (error) {
    cloudLog("grant", "invalid", { errorType: "GrantError", errorCode: "grant_configuration" });
    return null;
  }
  try {
    return await verifyServiceGrant(token, { keys, deviceKey, now: Math.floor(Date.now() / 1000), authority: async g => {
      try { return await currentGrantAuthority(env, g); }
      catch (error) { throw new GrantError(error instanceof Error && ["TimeoutError", "AbortError"].includes(error.name) ? "grant_authority_timed_out" : "grant_authority_unavailable"); }
    } });
  } catch (error) {
    // verifyServiceGrant logs every rejection before this Free fallback.
    return null;
  }
}
export interface RelayGrantProof { key: string; issued: number; nonce: string; signature: string }
export function relayGrantProofBytes(context: string, token: string, proof: Omit<RelayGrantProof, "signature">): Uint8Array {
  return new TextEncoder().encode(JSON.stringify(["unbound-cloud-relay-v1", context, token, proof.key, proof.issued, proof.nonce]));
}
/** Account bearer auth is not proof of the Cloud device key. This extra proof
 * is bound to method/path, the grant and a single-use, short-lived nonce.
 */
export async function proveRelayGrant(context: string, token: string, proof: RelayGrantProof, env: Env): Promise<ServiceGrant | null> {
  try {
    const now = Math.floor(Date.now() / 1000);
    if (!proof || !Number.isSafeInteger(proof.issued) || proof.issued > now || proof.issued <= now - 60 || !/^[a-f0-9]{64}$/.test(proof.nonce) || decode64(proof.key).length !== 32) throw new GrantError("grant_proof");
    const key = await crypto.subtle.importKey("raw", decode64(proof.key), "Ed25519", false, ["verify"]);
    if (!await crypto.subtle.verify("Ed25519", key, decode64(proof.signature), relayGrantProofBytes(context, token, proof))) throw new GrantError("grant_proof");
    const digest = encode64(new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(`${proof.key}:${proof.nonce}`))));
    const nonce = await env.ABUSE_GUARD.getByName(`cloud-proof:${digest}`).cloudProof((proof.issued + 60) * 1000);
    if (!nonce) throw new GrantError("grant_proof_replay");
    return await readRelayGrant(token, proof.key, env);
  } catch (error) {
    cloudLog("grant", "invalid", { errorType: "GrantError", errorCode: error instanceof GrantError ? error.code : "grant_proof" });
    return null;
  }
}
export async function requestRelayGrant(request: Request, env: Env): Promise<ServiceGrant | null> {
  const token = request.headers.get("x-unbound-service-grant");
  if (!token) return null;
  try {
    const encoded = request.headers.get("x-unbound-service-proof") ?? "";
    if (encoded.length > 2048) throw new GrantError("grant_proof");
    const url = new URL(request.url);
    return await proveRelayGrant(`${request.method} ${url.origin}${url.pathname}${url.search}`, token, JSON.parse(encoded), env);
  } catch (error) {
    cloudLog("grant", "invalid", { errorType: "GrantError", errorCode: "grant_proof" }); return null;
  }
}
