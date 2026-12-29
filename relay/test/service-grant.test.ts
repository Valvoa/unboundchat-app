// SPDX-License-Identifier: MIT
import { describe, expect, it } from "vitest";
import fixture from "../../test/fixtures/cloud_grant_v1.json";
import {
  decode64,
  encode64,
  type GrantVerification,
  type ServiceGrant,
  verifyServiceGrant,
} from "../src/grants/service-grant";

const authority = async () => ({
  version: 3,
  memberActive: true,
  deviceActive: true,
});
const options = (): GrantVerification => ({
  keys: { "test-v1": fixture.publicKey },
  deviceKey: fixture.publicKey,
  now: fixture.now,
  authority,
});
const vector = () => fixture.vectors[0]!;

// This seed is public test material, matching the Deno contract generator.
async function resign(
  change: (g: ServiceGrant) => void,
  header = { alg: "EdDSA", typ: "UBC-GRANT", kid: "test-v1" },
) {
  const claims = structuredClone(vector().claims) as ServiceGrant;
  change(claims);
  const key = await crypto.subtle.importKey(
    "pkcs8",
    new Uint8Array([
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
    ]),
    "Ed25519",
    false,
    ["sign"],
  );
  const encode = (v: unknown) =>
    encode64(new TextEncoder().encode(JSON.stringify(v)));
  const input = `${encode(header)}.${encode(claims)}`;
  return `${input}.${
    encode64(
      new Uint8Array(
        await crypto.subtle.sign(
          "Ed25519",
          key,
          new TextEncoder().encode(input),
        ),
      ),
    )
  }`;
}

describe("Cloud v1 verifier contract (enforcement is a later lane)", () => {
  for (const v of fixture.vectors) {
    it(`reads the server-signed ${v.claims.plan}/${v.claims.phase} vector`, async () => {
      expect(await verifyServiceGrant(v.token, options())).toEqual(v.claims);
    });
  }

  it("rejects another device, version, revoked member/device and unavailable authority", async () => {
    await expect(
      verifyServiceGrant(vector().token, {
        ...options(),
        deviceKey: "different-device",
      }),
    ).rejects.toThrow("grant_device");
    for (
      const state of [
        { version: 4, memberActive: true, deviceActive: true },
        { version: 3, memberActive: false, deviceActive: true },
        { version: 3, memberActive: true, deviceActive: false },
      ]
    ) {
      await expect(
        verifyServiceGrant(vector().token, {
          ...options(),
          authority: async () => state,
        }),
      ).rejects.toThrow("grant_revoked");
    }
    await expect(
      verifyServiceGrant(vector().token, {
        ...options(),
        authority: async () => {
          throw new Error("authority_unavailable");
        },
      }),
    ).rejects.toThrow("authority_unavailable");
  });

  it("rejects tampering, untrusted keys, wrong algorithm and header extensions", async () => {
    const parts = vector().token.split(".");
    const signature = decode64(parts[2]!);
    signature[0] = signature[0]! ^ 1;
    await expect(
      verifyServiceGrant(
        `${parts[0]}.${parts[1]}.${encode64(signature)}`,
        options(),
      ),
    ).rejects.toThrow("grant_signature");
    await expect(verifyServiceGrant(vector().token, { ...options(), keys: {} }))
      .rejects.toThrow("grant_key");
    await expect(
      verifyServiceGrant(
        await resign(() => {}, {
          alg: "HS256",
          typ: "UBC-GRANT",
          kid: "test-v1",
        }),
        options(),
      ),
    ).rejects.toThrow("grant_key");
    await expect(
      verifyServiceGrant(
        await resign(() => {}, { alg: "EdDSA", typ: "other", kid: "test-v1" }),
        options(),
      ),
    ).rejects.toThrow("grant_key");
  });

  it("rejects expired, future, overly long, malformed, wrong-audience and altered-limit grants", async () => {
    for (
      const change of [
        (g: ServiceGrant) => {
          g.exp = fixture.now;
        },
        (g: ServiceGrant) => {
          g.iat = fixture.now + 1;
        },
        (g: ServiceGrant) => {
          g.exp = fixture.now + 901;
        },
        (g: ServiceGrant) => {
          (g as unknown as Record<string, unknown>).aud = "content-keys";
        },
        (g: ServiceGrant) => {
          g.v = 2 as 1;
        },
        (g: ServiceGrant) => {
          g.limits.devices = 100;
        },
        (g: ServiceGrant) => {
          g.grant_version = 0;
        },
        (g: ServiceGrant) => {
          g.exp = 1.5;
        },
      ]
    ) {
      await expect(verifyServiceGrant(await resign(change), options())).rejects
        .toThrow();
    }
    for (const token of ["", "x.y", "x.y.z", "A".repeat(4097)]) {
      await expect(verifyServiceGrant(token, options())).rejects.toThrow();
    }
    expect(() => decode64("AA==")).toThrow();
    expect(() => decode64("AB")).toThrow();
  });
});
