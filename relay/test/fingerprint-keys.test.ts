// SPDX-License-Identifier: MIT
import { createHmac } from "node:crypto";
import { describe, expect, it, vi } from "vitest";
import {
  fingerprintAtVersion,
  type FingerprintIdentity,
  selectFingerprintVersion,
  validFingerprintVersion,
} from "../src/crypto";
const identity: FingerprintIdentity = {
  accountId: "account",
  accountGeneration: "account-generation",
  gatewayId: "gw-synthetic",
  gatewayGeneration: "gateway-generation",
};
const legacy = "synthetic-legacy-fingerprint-key-32-bytes";
const key = (byte: number) => Buffer.alloc(32, byte).toString("base64url");
const config = {
  RELAY_INTERNAL_KEY: legacy,
  RELAY_FINGERPRINT_KEYS: JSON.stringify({ 1: key(4), 2: key(5) }),
  RELAY_FINGERPRINT_KEY_VERSION: "1",
};
const value = 'Synthetic Ω text\nwith a quote: "';
const mac = (key: string | Buffer, input: unknown[]) =>
  createHmac("sha256", key).update(JSON.stringify(input)).digest("hex");
describe("retained fingerprint keys", () => {
  it("matches exact independent legacy and new raw-key domains", async () => {
    expect(
      await fingerprintAtVersion(identity, "message_content", value, 0, {
        RELAY_INTERNAL_KEY: legacy,
      }),
    ).toEqual({
      keyVersion: 0,
      digest: mac(legacy, [
        "unbound-relay-fingerprint:v1",
        "message_content",
        ...Object.values(identity),
        value,
      ]),
    });
    expect(
      await fingerprintAtVersion(identity, "message_content", value, 1, config),
    ).toEqual({
      keyVersion: 1,
      digest: mac(Buffer.alloc(32, 4), [
        "unbound-relay-fingerprint:v2",
        2,
        1,
        "message_content",
        ...Object.values(identity),
        value,
      ]),
    });
  });
  it("reads the stored version independently of the active writer", async () => {
    const expected = await fingerprintAtVersion(
      identity,
      "media_upload",
      value,
      1,
      config,
    );
    expect(
      await fingerprintAtVersion(identity, "media_upload", value, 1, {
        ...config,
        RELAY_FINGERPRINT_KEY_VERSION: "2",
      }),
    ).toEqual(expected);
    expect(
      await fingerprintAtVersion(identity, "media_upload", value, 1, {
        RELAY_FINGERPRINT_KEYS: config.RELAY_FINGERPRINT_KEYS,
      }),
    ).toEqual(expected);
    expect(
      selectFingerprintVersion({
        ...config,
        RELAY_FINGERPRINT_KEY_VERSION: "2",
      }),
    ).toBe(2);
    expect(
      await fingerprintAtVersion(identity, "media_upload", value, 2, config),
    ).not.toEqual(expected);
  });
  it.each(
    [
      "accountId",
      "accountGeneration",
      "gatewayId",
      "gatewayGeneration",
    ] as const,
  )("binds %s", async (field) => {
    expect(
      await fingerprintAtVersion(
        { ...identity, [field]: "other" },
        "message_content",
        value,
        1,
        config,
      ),
    ).not.toEqual(
      await fingerprintAtVersion(identity, "message_content", value, 1, config),
    );
  });
  it("binds purpose, value and version even when ring bytes match", async () => {
    const expected = await fingerprintAtVersion(
      identity,
      "message_content",
      value,
      1,
      config,
    );
    expect(
      await fingerprintAtVersion(identity, "prompt_action", value, 1, config),
    ).not.toEqual(expected);
    expect(
      await fingerprintAtVersion(
        identity,
        "message_content",
        value + "changed",
        1,
        config,
      ),
    ).not.toEqual(expected);
    expect(
      await fingerprintAtVersion(identity, "message_content", value, 2, {
        ...config,
        RELAY_FINGERPRINT_KEYS: JSON.stringify({ 1: key(4), 2: key(4) }),
      }),
    ).not.toEqual(expected);
  });
  it.each([undefined, "", "0", "01", "1.0", "1000000000"])(
    "rejects invalid active version %s",
    (active) => {
      expect(() =>
        selectFingerprintVersion({
          ...config,
          RELAY_FINGERPRINT_KEY_VERSION: active,
        })
      ).toThrow();
    },
  );
  it.each([
    "{}",
    "[]",
    "null",
    '{"1":"bad"}',
    '{"01":"' + key(4) + '"}',
    '{"1":"' + key(4) + '","1":"' + key(5) + '"}',
    JSON.stringify(
      Object.fromEntries(Array.from({ length: 17 }, (_, i) => [i + 1, key(4)])),
    ),
  ])("rejects malformed ring %s", (ring) => {
    expect(() =>
      selectFingerprintVersion({ ...config, RELAY_FINGERPRINT_KEYS: ring })
    ).toThrow();
  });
  it("never falls back for missing version or missing legacy key", async () => {
    await expect(
      fingerprintAtVersion(identity, "message_content", value, 3, config),
    ).rejects.toThrow();
    await expect(
      fingerprintAtVersion(identity, "message_content", value, 0, {
        RELAY_FINGERPRINT_KEYS: config.RELAY_FINGERPRINT_KEYS,
      }),
    ).rejects.toThrow();
    expect(() => selectFingerprintVersion({ RELAY_INTERNAL_KEY: legacy }))
      .toThrow();
    for (
      const version of [
        -1,
        NaN,
        Infinity,
        1.5,
        "1",
        undefined,
        null,
        1000000000,
      ]
    ) expect(validFingerprintVersion(version)).toBe(false);
    for (const version of [0, 1, 999999999]) {
      expect(validFingerprintVersion(version)).toBe(true);
    }
  });
  it("captures selected bytes, version and identity before HMAC yields", async () => {
    const input = { ...identity };
    const bindings = { ...config };
    const expected = await fingerprintAtVersion(
      input,
      "message_content",
      value,
      1,
      bindings,
    );
    const original = crypto.subtle.sign.bind(crypto.subtle);
    let entered!: () => void, release!: () => void;
    const barrier = new Promise<void>((resolve) => entered = resolve),
      held = new Promise<void>((resolve) => release = resolve);
    const spy = vi.spyOn(crypto.subtle, "sign").mockImplementation(
      async (...args) => {
        const result = await original(...args);
        entered();
        await held;
        return result;
      },
    );
    try {
      const pending = fingerprintAtVersion(
        input,
        "message_content",
        value,
        selectFingerprintVersion(bindings),
        bindings,
      );
      await barrier;
      bindings.RELAY_FINGERPRINT_KEYS = JSON.stringify({ 1: key(9) });
      bindings.RELAY_FINGERPRINT_KEY_VERSION = "2";
      input.accountId = "changed";
      release();
      expect(await pending).toEqual(expected);
    } finally {
      release();
      spy.mockRestore();
    }
  });
});
