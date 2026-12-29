// SPDX-License-Identifier: MIT
import { describe, expect, it } from "vitest";
import {
  openOperationalJson,
  type OperationalIdentity,
  type OperationalKeyEnvironment,
  type SealedOperationalValue,
  sealOperationalJson,
  validOperationalKeyTag,
} from "../src/crypto";

const keyOne = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
const keyTwo = "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE";
const internalKey = "fake-test-internal-key-that-is-at-least-32-bytes";
const identity: OperationalIdentity = {
  purpose: "active_gateway",
  accountId: "00000000-0000-4000-8000-000000000001",
  accountGeneration: "00000000-0000-4000-8000-000000000002",
  objectId: "gw-legacy-fixture",
  generation: "00000000-0000-4000-8000-000000000003",
  revision: 7,
};
const bothKeys: OperationalKeyEnvironment = {
  RELAY_INTERNAL_KEY: internalKey,
  RELAY_OPERATIONAL_KEYS: JSON.stringify({ 1: keyOne, 2: keyTwo }),
  RELAY_OPERATIONAL_KEY_VERSION: "2",
};
const fromHex = (hex: string): ArrayBuffer =>
  Uint8Array.from(hex.match(/../g)!, (value) => Number.parseInt(value, 16))
    .buffer;
// Independent Node crypto HKDF/AES-GCM vectors, not produced by the reader/writer
// under test. Keys, nonce and payload are deliberately synthetic public fixtures.
const legacy: SealedOperationalValue = {
  formatVersion: 1,
  keyVersion: 0,
  nonce: fromHex("000102030405060708090a0b"),
  ciphertext: fromHex(
    "bb3d94c2225b126ee16f6c2cb4f7931ec16d557e59143c0ceb3030c745454205c3f30b327368814e8ec4c9f0c14d1a7d4fed599690dd0cd9977d3b94e694d6",
  ),
};
const versioned: SealedOperationalValue = {
  formatVersion: 2,
  keyVersion: 2,
  nonce: fromHex("000102030405060708090a0b"),
  ciphertext: fromHex(
    "96dc140354575517d2e304173cee259965291a4054e50f291490ac132ed1087c4e73c66457cc75e48b5613e544688e3d00e480f9dffedb8659b3327cc75a9c40c19b",
  ),
};

describe("versioned operational encryption", () => {
  it("reads the unchanged legacy vector only with an explicit legacy tag", async () => {
    expect(
      await openOperationalJson(legacy, identity, {
        RELAY_INTERNAL_KEY: internalKey,
        RELAY_OPERATIONAL_KEYS: "deliberately-invalid-unused-ring",
        RELAY_OPERATIONAL_KEY_VERSION: "invalid",
      }),
    ).toEqual({ token: "synthetic-legacy-value", revision: 7 });
    await expect(openOperationalJson(legacy, identity, {
      RELAY_OPERATIONAL_KEYS: bothKeys.RELAY_OPERATIONAL_KEYS,
    })).rejects.toThrow("invalid_relay_internal_key");
    await expect(
      openOperationalJson(
        { ...legacy, formatVersion: 2, keyVersion: 1 },
        identity,
        bothKeys,
      ),
    )
      .rejects.toThrow("operational_decryption_failed");
  });

  it("reads an independent v2 vector using its stored version without a legacy or active key", async () => {
    expect(
      await openOperationalJson(versioned, identity, {
        RELAY_OPERATIONAL_KEYS: bothKeys.RELAY_OPERATIONAL_KEYS,
      }),
    ).toEqual({ token: "synthetic-versioned-value", revision: 7 });
    expect(
      await openOperationalJson(versioned, identity, {
        ...bothKeys,
        RELAY_OPERATIONAL_KEY_VERSION: "1",
        RELAY_INTERNAL_KEY: "invalid-unused-legacy",
      }),
    ).toEqual({ token: "synthetic-versioned-value", revision: 7 });
  });

  it.each<OperationalIdentity["purpose"]>([
    "enrollment_token",
    "prepared_gateway",
    "active_gateway",
    "device_push",
  ])("writes and reads %s across a new-write key cutover", async (purpose) => {
    const bound = { ...identity, purpose };
    const old = await sealOperationalJson({ value: "synthetic" }, bound, {
      ...bothKeys,
      RELAY_OPERATIONAL_KEY_VERSION: "1",
    });
    const fresh = await sealOperationalJson(
      { value: "synthetic" },
      bound,
      bothKeys,
    );
    expect([
      old.formatVersion,
      old.keyVersion,
      fresh.formatVersion,
      fresh.keyVersion,
    ]).toEqual([2, 1, 2, 2]);
    expect(await openOperationalJson(old, bound, bothKeys)).toEqual({
      value: "synthetic",
    });
    expect(await openOperationalJson(fresh, bound, bothKeys)).toEqual({
      value: "synthetic",
    });
    expect(new Uint8Array(old.nonce)).not.toEqual(new Uint8Array(fresh.nonce));
    await expect(
      openOperationalJson(
        old,
        { ...bound, revision: bound.revision + 1 },
        bothKeys,
      ),
    )
      .rejects.toThrow("operational_decryption_failed");
  });

  it("fails closed when a retained key is removed without modifying the envelope", async () => {
    const before = structuredClone(versioned);
    await expect(openOperationalJson(versioned, identity, {
      ...bothKeys,
      RELAY_OPERATIONAL_KEYS: JSON.stringify({ 1: keyOne }),
    })).rejects.toThrow("missing_operational_key_version");
    expect(versioned).toEqual(before);
  });

  it("binds every identity field, purpose, format and version", async () => {
    for (
      const change of [
        { purpose: "device_push" as const },
        { accountId: "different" },
        { accountGeneration: "different" },
        { objectId: "different" },
        { generation: "different" },
        { revision: 8 },
      ]
    ) {
      await expect(
        openOperationalJson(versioned, { ...identity, ...change }, bothKeys),
      )
        .rejects.toThrow("operational_decryption_failed");
    }
    await expect(
      openOperationalJson(
        { ...versioned, formatVersion: 1, keyVersion: 0 },
        identity,
        bothKeys,
      ),
    )
      .rejects.toThrow("operational_decryption_failed");
    // Equal key bytes at another version still cannot authenticate another tag.
    await expect(
      openOperationalJson({ ...versioned, keyVersion: 1 }, identity, {
        ...bothKeys,
        RELAY_OPERATIONAL_KEYS: JSON.stringify({ 1: keyTwo, 2: keyTwo }),
      }),
    ).rejects.toThrow("operational_decryption_failed");
    const damaged = structuredClone(versioned);
    new Uint8Array(damaged.ciphertext)[0]! ^= 1;
    await expect(openOperationalJson(damaged, identity, bothKeys)).rejects
      .toThrow("operational_decryption_failed");
  });

  it.each([undefined, "", "0", "01", "-1", "1.0", "1e0", "1000000000", " 1"])(
    "rejects noncanonical or absent active version %s",
    async (active) => {
      await expect(
        sealOperationalJson({}, identity, {
          ...bothKeys,
          RELAY_OPERATIONAL_KEY_VERSION: active,
        }),
      )
        .rejects.toThrow("invalid_operational_key_version");
    },
  );

  it("never derives a writer key from the legacy key or silently selects another version", async () => {
    await expect(
      sealOperationalJson({}, identity, { RELAY_INTERNAL_KEY: internalKey }),
    )
      .rejects.toThrow("invalid_operational_key_version");
    await expect(sealOperationalJson({}, identity, {
      RELAY_INTERNAL_KEY: internalKey,
      RELAY_OPERATIONAL_KEY_VERSION: "1",
    })).rejects.toThrow("invalid_operational_keys");
    await expect(sealOperationalJson({}, identity, {
      ...bothKeys,
      RELAY_OPERATIONAL_KEY_VERSION: "3",
    })).rejects.toThrow("missing_operational_key_version");
  });

  it.each([
    "",
    "null",
    "[]",
    "{}",
    "{",
    '{"1":123}',
    JSON.stringify({ "01": keyOne }),
    JSON.stringify({ "0": keyOne }),
    JSON.stringify({ "1000000000": keyOne }),
    JSON.stringify({ "1": `${keyOne}=` }),
    JSON.stringify({ "1": "A".repeat(42) }),
    JSON.stringify({ "1": "B".repeat(43) }),
    `{"1":"${keyOne}","1":"${keyTwo}"}`,
    `{"\\u0031":"${keyOne}"}`,
    JSON.stringify(
      Object.fromEntries(
        Array.from({ length: 17 }, (_, index) => [index + 1, keyOne]),
      ),
    ),
    JSON.stringify({ "1": keyOne, "2": "invalid-unused-key" }),
  ])(
    "rejects malformed rings without legacy fallback (%#)",
    async (serialized) => {
      await expect(sealOperationalJson({}, identity, {
        ...bothKeys,
        RELAY_OPERATIONAL_KEYS: serialized,
        RELAY_OPERATIONAL_KEY_VERSION: "1",
      })).rejects.toThrow("invalid_operational_keys");
    },
  );

  it("accepts reordered canonical rings and the maximum supported positive version", async () => {
    const env = {
      RELAY_OPERATIONAL_KEYS:
        ` { "999999999" : "${keyTwo}", "1":"${keyOne}" } `,
      RELAY_OPERATIONAL_KEY_VERSION: "999999999",
    };
    const sealed = await sealOperationalJson({}, identity, env);
    expect(sealed.keyVersion).toBe(999_999_999);
    expect(await openOperationalJson(sealed, identity, env)).toEqual({});
  });

  it("rejects missing, unknown and mismatched stored tags before decrypting", async () => {
    for (
      const [format, version] of [
        [undefined, undefined],
        [1, 1],
        [2, 0],
        [3, 1],
        [2, -1],
        [2, 1.5],
        [2, 1_000_000_000],
      ]
    ) {
      expect(validOperationalKeyTag(format, version)).toBe(false);
      await expect(
        openOperationalJson(
          {
            ...versioned,
            formatVersion: format,
            keyVersion: version,
          } as SealedOperationalValue,
          identity,
          bothKeys,
        ),
      )
        .rejects.toThrow("operational_decryption_failed");
    }
    expect(validOperationalKeyTag(1, 0)).toBe(true);
    expect(validOperationalKeyTag(2, 1)).toBe(true);
  });
});
