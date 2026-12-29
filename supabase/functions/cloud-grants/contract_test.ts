// SPDX-License-Identifier: MIT
import { assertEquals } from "@std/assert";
import { b64 } from "./handler.ts";
import { type BillingState, DAY, servicePolicy } from "./policy.ts";
import {
  type ServiceGrant,
  verifyServiceGrant,
} from "../../../relay/src/grants/service-grant.ts";

// Public deterministic test seed; generated only inside this test. Never used
// by runtime code. Both readers consume the resulting signed public fixtures.
export async function testSigningKey() {
  const der = new Uint8Array([
    48,
    46,
    2,
    1,
    0,
    48,
    5,
    6,
    3,
    43,
    101,
    112,
    4,
    34,
    4,
    32,
    ...Array.from({ length: 32 }, (_, i) => i),
  ]);
  const privateKey = await crypto.subtle.importKey(
    "pkcs8",
    der,
    "Ed25519",
    true,
    ["sign"],
  );
  const jwk = await crypto.subtle.exportKey("jwk", privateKey);
  return { privateKey, publicKey: jwk.x! };
}
const vectorPath = new URL(
  "../../../test/fixtures/cloud_grant_v1.json",
  import.meta.url,
);

Deno.test("shared grant vectors pin signer, relay reader and Dart reader", async () => {
  const { privateKey, publicKey } = await testSigningKey();
  const now = 1800000000;
  const vectors = [];
  for (const plan of ["free", "personal", "family", "legacy_pro"] as const) {
    for (
      const phase of plan === "free"
        ? ["free"]
        : ["active", "grace", "download", "free"]
    ) {
      const state: BillingState = {
        plan,
        revoked_at: 0,
        paid_until: plan === "free"
          ? 0
          : phase === "active"
          ? now + DAY
          : phase === "grace"
          ? now - 1
          : phase === "download"
          ? now - 8 * DAY
          : now - 38 * DAY,
      };
      const claims = {
        v: 1,
        iss: "unboundchat",
        aud: "unbound-cloud",
        family_id: "11111111-1111-4111-8111-111111111111",
        member_id: "22222222-2222-4222-8222-222222222222",
        device_key: publicKey,
        grant_version: 3,
        plan,
        iat: now,
        paid_until: state.paid_until,
        ...servicePolicy(state, now),
      } as ServiceGrant;
      const encode = (x: unknown) =>
        b64(new TextEncoder().encode(JSON.stringify(x)));
      const signingInput = `${
        encode({ alg: "EdDSA", typ: "UBC-GRANT", kid: "test-v1" })
      }.${encode(claims)}`;
      const sig = await crypto.subtle.sign(
        "Ed25519",
        privateKey,
        new TextEncoder().encode(signingInput),
      );
      const token = `${signingInput}.${b64(new Uint8Array(sig))}`;
      vectors.push({ token, claims });
      assertEquals(
        await verifyServiceGrant(token, {
          now,
          deviceKey: publicKey,
          keys: { "test-v1": publicKey },
          authority: () =>
            Promise.resolve({
              version: 3,
              memberActive: true,
              deviceActive: true,
            }),
        }),
        claims,
      );
    }
  }
  const fixture = { now, publicKey, vectors };
  if (Deno.env.get("CLOUD_WRITE_TEST_VECTORS") === "1") {
    await Deno.writeTextFile(
      vectorPath,
      JSON.stringify(fixture, null, 2) + "\n",
    );
  } else assertEquals(JSON.parse(await Deno.readTextFile(vectorPath)), fixture);
});
