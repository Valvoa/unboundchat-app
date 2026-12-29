// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import vectors from "../../test/fixtures/cloud_grant_v1.json";
import { CloudBindingPlan } from "../src/grants/cloud-plan";
import type { ServiceGrant } from "../src/grants/service-grant";
import type { GatewayRelay } from "../src/gateway-relay";
import { encode64 } from "../src/grants/service-grant";

export function paidCloudGrant(now = Math.floor(Date.now() / 1000)): ServiceGrant {
  const grant = structuredClone(vectors.vectors.find(v => v.claims.plan === "family" && v.claims.phase === "active")!.claims) as ServiceGrant;
  grant.iat = now; grant.exp = now + 900; grant.paid_until = now + 86400; grant.download_until = now + 38 * 86400;
  grant.family_id = crypto.randomUUID(); grant.member_id = crypto.randomUUID();
  return grant;
}
/** Fixtures begin after verified admission. Signature and proof tests exercise
 * that separate boundary using signed grants, never this stored-state helper.
 */
export async function setPaidCloudPlan(stub: DurableObjectStub<GatewayRelay>): Promise<ServiceGrant> {
  const grant = paidCloudGrant();
  await runInDurableObject(stub, (_instance, state) => new CloudBindingPlan(state.storage.kv).record(grant));
  return grant;
}
export async function cloudSigningKey(): Promise<CryptoKey> {
  return crypto.subtle.importKey("pkcs8", new Uint8Array([48,46,2,1,0,48,5,6,3,43,101,112,4,34,4,32,...Array.from({ length: 32 }, (_, i) => i)]), "Ed25519", false, ["sign"]);
}
export async function signCloudGrant(grant: ServiceGrant): Promise<string> {
  const encode = (value: unknown) => encode64(new TextEncoder().encode(JSON.stringify(value)));
  const input = `${encode({ alg: "EdDSA", typ: "UBC-GRANT", kid: "test-v1" })}.${encode(grant)}`;
  return `${input}.${encode64(new Uint8Array(await crypto.subtle.sign("Ed25519", await cloudSigningKey(), new TextEncoder().encode(input))))}`;
}
