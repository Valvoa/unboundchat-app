// SPDX-License-Identifier: MIT
import { describe, expect, it, vi } from "vitest";
import { createHmac } from "node:crypto";
import {
  deriveAssignedGatewayId,
  type EnrollmentKeyEnvironment,
  selectEnrollmentKeys,
  signEnrollmentToken,
  signSelectedEnrollmentToken,
  validEnrollmentKeySelection,
  verifySelectedEnrollmentTokenEnvelope,
} from "../src/crypto";
const id = "a".repeat(64),
  secret = "A".repeat(43),
  legacy = "synthetic-legacy-internal-key-over-32-bytes";
const key = (byte: number) => Buffer.alloc(32, byte).toString("base64url");
const env: EnrollmentKeyEnvironment = {
  RELAY_INTERNAL_KEY: legacy,
  RELAY_ENROLLMENT_SIGNING_KEYS: JSON.stringify({ 1: key(1), 2: key(2) }),
  RELAY_ENROLLMENT_SIGNING_KEY_VERSION: "1",
  RELAY_GATEWAY_ID_KEYS: JSON.stringify({ 1: key(3), 2: key(4) }),
  RELAY_GATEWAY_ID_KEY_VERSION: "1",
};
const mac = (key: string | Buffer, message: string) =>
  createHmac("sha256", key).update(message).digest("hex");
describe("selected enrollment signing and routing keys", () => {
  it("captures the selected tags before HMAC yields", async () => {
    const selected = selectEnrollmentKeys(env);
    const expected = await signSelectedEnrollmentToken(
      id,
      secret,
      selected,
      env,
    );
    const original = crypto.subtle.sign.bind(crypto.subtle);
    let entered!: () => void, release!: () => void;
    const barrier = new Promise<void>((resolve) => {
      entered = resolve;
    });
    const held = new Promise<void>((resolve) => {
      release = resolve;
    });
    const spy = vi.spyOn(crypto.subtle, "sign").mockImplementation(
      async (...args) => {
        const result = await original(...args);
        entered();
        await held;
        return result;
      },
    );
    try {
      const pending = signSelectedEnrollmentToken(id, secret, selected, env);
      await barrier;
      selected.signingKeyVersion = 2;
      selected.routingKeyVersion = 2;
      release();
      expect(await pending).toBe(expected);
    } finally {
      release();
      spy.mockRestore();
    }
  });

  it("matches independent byte-exact legacy token and route vectors", async () => {
    const selection = {
      formatVersion: 1 as const,
      signingKeyVersion: 0,
      routingKeyVersion: 0,
    };
    const expected = `${id}.${secret}.${
      mac(legacy, `unbound-relay-enrollment-token:v1\0${id}\0${secret}`)
    }`;
    expect(await signEnrollmentToken(id, secret, legacy)).toBe(expected);
    expect(await signSelectedEnrollmentToken(id, secret, selection, env)).toBe(
      expected,
    );
    expect(await verifySelectedEnrollmentTokenEnvelope(expected, env)).toEqual({
      tokenDoId: id,
      secret,
      ...selection,
    });
    expect(await deriveAssignedGatewayId(id, selection, env)).toBe(
      `gw-${mac(legacy, `unbound-relay-gateway-id:v1\0${id}`)}`,
    );
  });
  it("matches independent raw-key/domain vectors for six-part token and route", async () => {
    const selection = selectEnrollmentKeys(env);
    const expected = `${id}.${secret}.v2.1.1.${
      mac(
        Buffer.alloc(32, 1),
        JSON.stringify([
          "unbound-relay-enrollment-token:v2",
          2,
          1,
          1,
          id,
          secret,
        ]),
      )
    }`;
    expect(await signSelectedEnrollmentToken(id, secret, selection, env)).toBe(
      expected,
    );
    expect(await verifySelectedEnrollmentTokenEnvelope(expected, env)).toEqual({
      tokenDoId: id,
      secret,
      ...selection,
    });
    expect(await deriveAssignedGatewayId(id, selection, env)).toBe(
      `gw-${
        mac(
          Buffer.alloc(32, 3),
          JSON.stringify(["unbound-relay-gateway-id:v2", 2, 1, id]),
        )
      }`,
    );
  });
  it("retries stored selections byte-for-byte despite changed active keys and legacy key", async () => {
    const selected = selectEnrollmentKeys(env),
      token = await signSelectedEnrollmentToken(id, secret, selected, env),
      route = await deriveAssignedGatewayId(id, selected, env);
    const changed = {
      ...env,
      RELAY_ENROLLMENT_SIGNING_KEY_VERSION: "2",
      RELAY_GATEWAY_ID_KEY_VERSION: "2",
      RELAY_INTERNAL_KEY: `${env.RELAY_INTERNAL_KEY}-changed`,
    };
    expect(await signSelectedEnrollmentToken(id, secret, selected, changed))
      .toBe(token);
    expect(await deriveAssignedGatewayId(id, selected, changed)).toBe(route);
    expect(await verifySelectedEnrollmentTokenEnvelope(token, changed)).toEqual(
      { tokenDoId: id, secret, ...selected },
    );
    expect(
      await deriveAssignedGatewayId(id, selectEnrollmentKeys(changed), changed),
    ).not.toBe(route);
  });
  it("keeps signing and routing purposes independent", async () => {
    const selected = selectEnrollmentKeys(env),
      token = await signSelectedEnrollmentToken(id, secret, selected, env);
    const changed = {
      ...env,
      RELAY_GATEWAY_ID_KEYS: JSON.stringify({ 1: key(8) }),
    };
    expect(await signSelectedEnrollmentToken(id, secret, selected, changed))
      .toBe(token);
    expect(await deriveAssignedGatewayId(id, selected, changed)).not.toBe(
      await deriveAssignedGatewayId(id, selected, env),
    );
    expect(
      await verifySelectedEnrollmentTokenEnvelope(token, {
        ...env,
        RELAY_ENROLLMENT_SIGNING_KEYS: env.RELAY_GATEWAY_ID_KEYS,
      }),
    ).toBeNull();
  });
  it.each(["", "0", "01", "-1", "1e0", "1000000000"])(
    "rejects invalid active version %s",
    (version) => {
      expect(() =>
        selectEnrollmentKeys({
          ...env,
          RELAY_ENROLLMENT_SIGNING_KEY_VERSION: version,
        })
      ).toThrow();
      expect(() =>
        selectEnrollmentKeys({ ...env, RELAY_GATEWAY_ID_KEY_VERSION: version })
      ).toThrow();
    },
  );
  it.each([
    "",
    "{}",
    "[]",
    `{"1":"${key(1)}","1":"${key(2)}"}`,
    `{"\\u0031":"${key(1)}"}`,
    `{"01":"${key(1)}"}`,
    `{"1":"${key(1)}="}`,
    JSON.stringify({ 1: key(1).slice(0, -1) + "B" }),
    JSON.stringify(
      Object.fromEntries(Array.from({ length: 17 }, (_, i) => [i + 1, key(1)])),
    ),
  ])("rejects malformed or ambiguous rings %s", (ring) => {
    expect(() =>
      selectEnrollmentKeys({ ...env, RELAY_ENROLLMENT_SIGNING_KEYS: ring })
    ).toThrow();
    expect(() => selectEnrollmentKeys({ ...env, RELAY_GATEWAY_ID_KEYS: ring }))
      .toThrow();
  });
  it("never falls back for a missing retained signing or routing version", async () => {
    const selected = selectEnrollmentKeys(env),
      token = await signSelectedEnrollmentToken(id, secret, selected, env);
    const missing = {
      ...env,
      RELAY_ENROLLMENT_SIGNING_KEYS: JSON.stringify({ 2: key(2) }),
      RELAY_GATEWAY_ID_KEYS: JSON.stringify({ 2: key(4) }),
    };
    await expect(verifySelectedEnrollmentTokenEnvelope(token, missing)).rejects
      .toThrow();
    await expect(signSelectedEnrollmentToken(id, secret, selected, missing))
      .rejects.toThrow();
    await expect(deriveAssignedGatewayId(id, selected, missing)).rejects
      .toThrow();
  });
  it("authenticates every envelope part and rejects ambiguous formats", async () => {
    const token = await signSelectedEnrollmentToken(
      id,
      secret,
      selectEnrollmentKeys(env),
      env,
    );
    for (
      const candidate of [
        token.replace(id, "b".repeat(64)),
        token.replace(secret, "B".repeat(43)),
        token.replace(".v2.1.1.", ".v2.2.1."),
        token.replace(".v2.1.1.", ".v2.1.2."),
        token.replace(".v2.", ".v1."),
        token.replace(".v2.1.", ".v2.01."),
        token + ".extra",
        token.split(".").filter((_, i) => ![2, 3, 4].includes(i)).join("."),
      ]
    ) {
      expect(await verifySelectedEnrollmentTokenEnvelope(candidate, env))
        .toBeNull();
    }
  });
  it("accepts only exact legacy and modern selection pairs", () => {
    for (
      const value of [
        null,
        {},
        { formatVersion: 1, signingKeyVersion: 1, routingKeyVersion: 0 },
        { formatVersion: 2, signingKeyVersion: 0, routingKeyVersion: 1 },
        { formatVersion: 2, signingKeyVersion: 1, routingKeyVersion: 1.5 },
      ]
    ) expect(validEnrollmentKeySelection(value)).toBe(false);
  });
});
