// SPDX-License-Identifier: MIT
import { env } from "cloudflare:test";
import { vi } from "vitest";
import { createRelayWorker } from "../src/index";
import { enrollGateway } from "./helpers";
import { cloudSigningKey, paidCloudGrant, signCloudGrant } from "./cloud-grant-fixture";
import { encode64, type ServiceGrant } from "../src/grants/service-grant";
import vector from "../../test/fixtures/cloud_grant_v1.json";
import { fixtureClientIp } from "./stock-fixture";

const identities = new Map<string, ServiceGrant>();
/** Existing multi-binding fixtures represent Paid accounts. Keep their real
 * signed service admission; the injected boundaries are account auth and the
 * external billing ledger, never the quota implementation.
 */
export function paidAccountGrant(accountId: string): ServiceGrant {
  const fresh = paidCloudGrant(), old = identities.get(accountId);
  const grant = old ? { ...fresh, family_id: old.family_id, member_id: old.member_id } : fresh;
  identities.set(accountId, grant); return grant;
}
export async function paidFixtureFetch(accountId: string, path: string, init: RequestInit = {}): Promise<Response> {
  const grant = paidAccountGrant(accountId), token = await signCloudGrant(grant);
  const url = `https://relay.test${path}`, method = init.method ?? "GET";
  const proof = { key: vector.publicKey, issued: Math.floor(Date.now() / 1000), nonce: crypto.randomUUID().replaceAll("-", "") + crypto.randomUUID().replaceAll("-", "") };
  const { relayGrantProofBytes } = await import("../src/grants/relay-grant");
  const signature = encode64(new Uint8Array(await crypto.subtle.sign("Ed25519", await cloudSigningKey(), relayGrantProofBytes(`${method} ${url}`, token, proof))));
  const headers = new Headers(init.headers);
  headers.set("x-unbound-service-grant", token); headers.set("x-unbound-service-proof", JSON.stringify({ ...proof, signature }));
  headers.set("cf-connecting-ip", fixtureClientIp(accountId));
  const fetcher = vi.spyOn(globalThis, "fetch").mockImplementation(async () => Response.json([{ revoked: false,
    cloud_members: { id: grant.member_id, family_id: grant.family_id, revoked: false, cloud_subscriptions: { id: grant.family_id,
      grant_version: grant.grant_version, plan: grant.plan, paid_until: grant.paid_until, revoked_at: 0 } } }]));
  try {
    return await createRelayWorker(async () => ({ ok: true, account: { accountId } })).fetch(new Request(url, { ...init, method, headers }),
      { ...env, CLOUD_GRANT_PUBLIC_KEYS: JSON.stringify({ "test-v1": vector.publicKey }), UNBOUND_SUPABASE_SECRET_KEY: "synthetic-authority" });
  } finally { fetcher.mockRestore(); }
}
export function enrollPaidGateway(accountId = crypto.randomUUID(), gatewayId = `gw-paid-${crypto.randomUUID()}`) {
  return enrollGateway(accountId, gatewayId, () => paidFixtureFetch(accountId, "/v1/relay/enrollment-tokens", { method: "POST", headers: { "content-type": "application/json" }, body: "{}" }));
}
