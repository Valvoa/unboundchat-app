// SPDX-License-Identifier: MIT
import { describe, expect, it } from "vitest";
import { createHmac } from "node:crypto";
import {
  type InternalProofKeyEnvironment,
  legacyInternalProofMessage,
  legacyRichInternalProofMessage,
  signInternalProof,
  signRichInternalProof,
  verifyInternalProof,
  verifyRichInternalProof,
} from "../src/crypto";
const key = (byte: number) => Buffer.alloc(32, byte).toString("base64url");
const env: InternalProofKeyEnvironment = {
  RELAY_INTERNAL_KEY: "synthetic-legacy-internal-key-over32bytes",
  RELAY_INTERNAL_PROOF_KEYS: JSON.stringify({
    1: key(1),
    2: key(2),
    3: key(3),
  }),
  RELAY_INTERNAL_PROOF_KEY_VERSION: "2",
};
const input = {
  accountId: "account",
  accountGeneration: "account-generation",
  gatewayId: "gateway",
  gatewayGeneration: "gateway-generation",
  deviceId: "device",
  method: "GET",
  path: "/v1/live",
  expiresAt: 1030,
};
const rich = {
  ...input,
  deviceGeneration: "device-generation",
  capabilityRevision: 3,
  acceptedCapabilities: ["rich_messages"],
};
const mac = (key: string | Buffer, message: string) =>
  createHmac("sha256", key).update(message).digest("hex");
const previous = {
  ...env,
  RELAY_INTERNAL_PROOF_PREVIOUS_FORMAT: "2",
  RELAY_INTERNAL_PROOF_PREVIOUS_KEY_VERSION: "1",
  RELAY_INTERNAL_PROOF_CUTOVER_AT: "1000",
};
describe("versioned internal proofs", () => {
  it("matches independent current raw-key base and rich vectors", async () => {
    const baseFields = [
      "unbound-relay-internal-request:v1",
      "account",
      "account-generation",
      "gateway",
      "gateway-generation",
      "device",
      "GET",
      "/v1/live",
      1030,
    ];
    const richFields = [
      "unbound-relay-internal-request:v2:rich",
      "account",
      "account-generation",
      "gateway",
      "gateway-generation",
      "device",
      "device-generation",
      3,
      ["rich_messages"],
      "GET",
      "/v1/live",
      1030,
    ];
    const base = await signInternalProof(input, env, 1000),
      full = await signRichInternalProof(rich, env, 1000);
    expect(base).toBe(
      `p2.2.${
        mac(
          Buffer.alloc(32, 2),
          JSON.stringify([
            "unbound-relay-internal-proof:v2",
            2,
            2,
            "base",
            baseFields,
          ]),
        )
      }`,
    );
    expect(full).toBe(
      `p2.2.${
        mac(
          Buffer.alloc(32, 2),
          JSON.stringify([
            "unbound-relay-internal-proof:v2",
            2,
            2,
            "rich",
            richFields,
          ]),
        )
      }`,
    );
    expect(await verifyInternalProof(input, base, env, 1000)).toBe(true);
    expect(await verifyRichInternalProof(rich, full, env, 1000)).toBe(true);
    expect(await verifyInternalProof(rich, full, env, 1000)).toBe(false);
    expect(await verifyRichInternalProof(rich, base, env, 1000)).toBe(false);
  });
  it("accepts previous only through the fixed deadline including reconstructed config", async () => {
    const proof = await signInternalProof(input, {
      ...env,
      RELAY_INTERNAL_PROOF_KEY_VERSION: "1",
    }, 1000);
    expect(await verifyInternalProof(input, proof, env, 1000)).toBe(false);
    expect(await verifyInternalProof(input, proof, previous, 1000)).toBe(true);
    expect(
      await verifyInternalProof(
        input,
        proof,
        JSON.parse(JSON.stringify(previous)),
        1030,
      ),
    ).toBe(true);
    expect(await verifyInternalProof(input, proof, previous, 1031)).toBe(false);
    const tooLate = { ...input, expiresAt: 1031 };
    const laterProof = await signInternalProof(tooLate, {
      ...env,
      RELAY_INTERNAL_PROOF_KEY_VERSION: "1",
    }, 1001);
    expect(await verifyInternalProof(tooLate, laterProof, previous, 1001)).toBe(
      false,
    );
  });
  it("requires explicit legacy 1/0 overlap for exact legacy base/rich vectors", async () => {
    const legacyEnv = {
      ...env,
      RELAY_INTERNAL_PROOF_PREVIOUS_FORMAT: "1",
      RELAY_INTERNAL_PROOF_PREVIOUS_KEY_VERSION: "0",
      RELAY_INTERNAL_PROOF_CUTOVER_AT: "1000",
    };
    const base = mac(env.RELAY_INTERNAL_KEY, legacyInternalProofMessage(input));
    const full = mac(
      env.RELAY_INTERNAL_KEY,
      legacyRichInternalProofMessage(rich),
    );
    expect(await verifyInternalProof(input, base, env, 1000)).toBe(false);
    expect(await verifyInternalProof(input, base, legacyEnv, 1030)).toBe(true);
    expect(await verifyRichInternalProof(rich, full, legacyEnv, 1030)).toBe(
      true,
    );
    expect(await verifyRichInternalProof(rich, full, legacyEnv, 1031)).toBe(
      false,
    );
    expect(await signInternalProof(input, legacyEnv, 1000)).toMatch(/^p2\.2\./);
  });
  it.each([
    { RELAY_INTERNAL_PROOF_PREVIOUS_FORMAT: "1" },
    {
      RELAY_INTERNAL_PROOF_PREVIOUS_FORMAT: "1",
      RELAY_INTERNAL_PROOF_PREVIOUS_KEY_VERSION: "1",
      RELAY_INTERNAL_PROOF_CUTOVER_AT: "1000",
    },
    {
      RELAY_INTERNAL_PROOF_PREVIOUS_FORMAT: "2",
      RELAY_INTERNAL_PROOF_PREVIOUS_KEY_VERSION: "0",
      RELAY_INTERNAL_PROOF_CUTOVER_AT: "1000",
    },
    {
      RELAY_INTERNAL_PROOF_PREVIOUS_FORMAT: "2",
      RELAY_INTERNAL_PROOF_PREVIOUS_KEY_VERSION: "2",
      RELAY_INTERNAL_PROOF_CUTOVER_AT: "1000",
    },
    {
      RELAY_INTERNAL_PROOF_PREVIOUS_FORMAT: "2",
      RELAY_INTERNAL_PROOF_PREVIOUS_KEY_VERSION: "1",
      RELAY_INTERNAL_PROOF_CUTOVER_AT: "01000",
    },
    {
      RELAY_INTERNAL_PROOF_PREVIOUS_FORMAT: "2",
      RELAY_INTERNAL_PROOF_PREVIOUS_KEY_VERSION: "1",
      RELAY_INTERNAL_PROOF_CUTOVER_AT: "9007199254740991",
    },
  ])("invalid overlap rejects even current proof %j", async (overlap) => {
    const proof = await signInternalProof(input, env, 1000);
    await expect(
      verifyInternalProof(input, proof, { ...env, ...overlap }, 1000),
    ).rejects.toThrow();
    await expect(signInternalProof(input, { ...env, ...overlap }, 1000)).rejects
      .toThrow();
  });
  it("empty overlap disables legacy; retained unselected versions never authenticate", async () => {
    const empty = {
      ...env,
      RELAY_INTERNAL_PROOF_PREVIOUS_FORMAT: "",
      RELAY_INTERNAL_PROOF_PREVIOUS_KEY_VERSION: "",
      RELAY_INTERNAL_PROOF_CUTOVER_AT: "",
    };
    const proof = await signInternalProof(input, {
      ...env,
      RELAY_INTERNAL_PROOF_KEY_VERSION: "3",
    }, 1000);
    expect(await verifyInternalProof(input, proof, empty, 1000)).toBe(false);
    expect(await verifyInternalProof(input, proof, previous, 1000)).toBe(false);
  });
  it("enforces thirty-second TTL and exact expiry boundary", async () => {
    const proof = await signInternalProof(input, env, 1000);
    expect(await verifyInternalProof(input, proof, env, 1030)).toBe(true);
    expect(await verifyInternalProof(input, proof, env, 999)).toBe(false);
    expect(await verifyInternalProof(input, proof, env, 1031)).toBe(false);
    await expect(signInternalProof({ ...input, expiresAt: 1031 }, env, 1000))
      .rejects.toThrow();
  });
  it("binds all coordinates and rich capability fields without version fallback", async () => {
    const proof = await signRichInternalProof(rich, env, 1000);
    for (
      const field of [
        "accountId",
        "accountGeneration",
        "gatewayId",
        "gatewayGeneration",
        "deviceId",
        "deviceGeneration",
        "method",
        "path",
      ] as const
    ) {
      expect(
        await verifyRichInternalProof(
          { ...rich, [field]: rich[field] + "changed" },
          proof,
          env,
          1000,
        ),
      ).toBe(false);
    }
    for (
      const change of [{ capabilityRevision: 4 }, {
        acceptedCapabilities: ["private_media"],
      }, { expiresAt: 1029 }]
    ) {
      expect(
        await verifyRichInternalProof({ ...rich, ...change }, proof, env, 1000),
      ).toBe(false);
    }
    expect(
      await verifyRichInternalProof(
        rich,
        proof.replace("p2.2.", "p2.1."),
        previous,
        1000,
      ),
    ).toBe(false);
    expect(
      await verifyRichInternalProof(
        rich,
        proof.replace("p2.2.", "p2.02."),
        env,
        1000,
      ),
    ).toBe(false);
    expect(
      await verifyRichInternalProof(rich, proof, {
        ...env,
        RELAY_INTERNAL_PROOF_KEYS: JSON.stringify({ 2: key(9) }),
      }, 1000),
    ).toBe(false);
    await expect(
      verifyRichInternalProof(rich, proof, {
        ...env,
        RELAY_INTERNAL_PROOF_KEYS: JSON.stringify({ 1: key(1) }),
      }, 1000),
    ).rejects.toThrow();
  });
});

describe("conversation proof domains", () => {
  it("keeps v2 bytes pinned and binds v3 addresses", async () => {
    const expected = `p2.2.${mac(Buffer.alloc(32,2),JSON.stringify([
      "unbound-relay-internal-proof:v2",2,2,"rich",[
        "unbound-relay-internal-request:v2:rich","account","account-generation","gateway","gateway-generation",
        "device","device-generation",3,["rich_messages"],"GET","/v1/live",1030,
      ],
    ]))}`;
    const old=await signRichInternalProof(rich,env,1000);
    expect(old).toBe(expected);
    const scoped={...rich,protocolVersion:3 as const,channelId:"11111111-1111-4111-8111-111111111111",conversationId:"22222222-2222-4222-8222-222222222222"};
    const proof=await signRichInternalProof(scoped,env,1000);
    expect(proof).not.toBe(old);
    expect(await verifyRichInternalProof(scoped,proof,env,1000)).toBe(true);
    expect(await verifyRichInternalProof({...scoped,conversationId:scoped.channelId},proof,env,1000)).toBe(false);
    expect(await verifyRichInternalProof(rich,proof,env,1000)).toBe(false);
    expect(await verifyRichInternalProof(scoped,old,env,1000)).toBe(false);
  });
});
