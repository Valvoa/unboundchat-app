// SPDX-License-Identifier: MIT
import { connectStockFixtureHermes } from "./stock-fixture";
import { runInDurableObject } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { decryptContent, encryptContent, type ContentIdentity } from "../src/crypto";
import { fixedBaseV2Capabilities } from "../src/app-protocol";
import { createDescriptorFrame } from "../src/protocol";
import { connectHermes, enrollGateway } from "./helpers";

const keyOne = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
const keyTwo = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB";

describe("data-key rotation", () => {
  it("reads prompt snapshots from the old key and writes accepted work with the new key", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Prompt rotation",
    });
    const deviceId = crypto.randomUUID();
    const device = await gateway.stub.registerDevice({
      ...gateway.access,
      deviceId,
    });
    const profile = await gateway.stub.putCapabilityProfile({
      ...gateway.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      expectedRevision: 0,
      capabilities: ["interactive_prompts"],
    });
    const hermes = await connectStockFixtureHermes(gateway);
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    expect(await hermes.next()).toEqual(createDescriptorFrame("linked"));
    const promptId = "a1b2c3.1234abcd";
    hermes.send({
      type: "outbound",
      requestId: "00000000000000000000000000000001",
      action: {
        op: "prompt",
        chat_id: channel.channelId,
        content: "ROTATING_PRIVATE_PROMPT",
        prompt_kind: "approval",
        prompt_id: promptId,
        options: [
          { id: "once", label: "Allow Once", style: "primary" },
          { id: "deny", label: "Deny", style: "danger" },
        ],
        reply_to: null,
        metadata: {},
      },
    });
    const emitted = await hermes.next() as {
      result: { success: boolean; message_id: string };
    };
    expect(emitted.result.success).toBe(true);
    await gateway.stub.testSetDataKeyConfig({
      RELAY_DATA_KEYS: JSON.stringify({ 1: keyOne, 2: keyTwo }),
      RELAY_DATA_KEY_VERSION: "2",
    });
    const accepted = await gateway.stub.submitPromptAnswer({
      ...gateway.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      capabilityRevision: profile.capabilityRevision,
      acceptedCapabilities: [
        ...fixedBaseV2Capabilities,
        "interactive_prompts",
      ],
      type: "answer_prompt",
      channelId: channel.channelId,
      answerId: crypto.randomUUID(),
      promptMessageId: emitted.result.message_id,
      promptId,
      optionId: "once",
    });
    expect(accepted.state).toBe("submitted");
    expect(await gateway.stub.listDataKeyVersions(gateway.access)).toEqual([
      { keyVersion: 1, rowCount: 2 },
      { keyVersion: 2, rowCount: 3 },
    ]);
    expect(await hermes.next()).toMatchObject({
      bufferId: accepted.bufferId,
      event: {
        prompt_response: {
          prompt_id: promptId,
          prompt_message_id: emitted.result.message_id,
          option_id: "once",
        },
      },
    });
    hermes.close();
  });

  it("reads old rows, writes the new version, and fails closed if an old key is removed", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Rotation",
    });
    // Explicit foreground actor for this new submission; no historical authority is adopted.
    const submittingDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });

    await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "key-one-row",
      text: "old key content",
    });
    const testGateway = gateway.stub as DurableObjectStub<
      import("../src").GatewayRelay
    > & {
      testSetDataKeyConfig(input: {
        RELAY_DATA_KEYS: string;
        RELAY_DATA_KEY_VERSION: string;
      }): Promise<void>;
    };
    await testGateway.testSetDataKeyConfig({
      RELAY_DATA_KEYS: JSON.stringify({ 1: keyOne, 2: keyTwo }),
      RELAY_DATA_KEY_VERSION: "2",
    });
    expect(
      (await gateway.stub.readEvents({ ...gateway.access, afterCursor: 0 }))
        .events.map((event) => event.content),
    ).toEqual(["old key content"]);
    await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "key-two-row",
      text: "new key content",
    });
    expect(await gateway.stub.listDataKeyVersions(gateway.access)).toEqual([
      { keyVersion: 1, rowCount: 3 },
      { keyVersion: 2, rowCount: 3 },
    ]);
    let oldCiphertext = "";
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ key_version: number }>(
            `SELECT key_version FROM app_events
             WHERE message_id = 'key-two-row'`,
          )
          .one().key_version,
      ).toBe(2);
      oldCiphertext = state.storage.sql
        .exec<{ value: string }>(
          `SELECT hex(nonce) || ':' || hex(ciphertext) AS value
           FROM app_events WHERE message_id = 'key-one-row'`,
        )
        .one().value;
    });
    await testGateway.testSetDataKeyConfig({
      RELAY_DATA_KEYS: JSON.stringify({ 2: keyTwo }),
      RELAY_DATA_KEY_VERSION: "2",
    });
    await expectRpcFailure(
      gateway.stub.readEvents({ ...gateway.access, afterCursor: 0 }),
      "missing_data_key_version",
    );
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            `SELECT COUNT(*) AS count FROM app_events
             WHERE message_id = 'key-one-row'`,
          )
          .one().count,
      ).toBe(1);
      expect(
        state.storage.sql
          .exec<{ value: string }>(
            `SELECT hex(nonce) || ':' || hex(ciphertext) AS value
             FROM app_events WHERE message_id = 'key-one-row'`,
          )
          .one().value,
      ).toBe(oldCiphertext);
    });
  });

  it("keeps bounded long text complete across key rotation", async () => {
    const gateway = await enrollGateway();
    await gateway.stub.testSetNewHermesConnectionDescriptorProfile("rich");
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Long text rotation",
    });
    const deviceId = crypto.randomUUID();
    const device = await gateway.stub.registerDevice({
      ...gateway.access,
      deviceId,
    });
    await gateway.stub.putCapabilityProfile({
      ...gateway.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      expectedRevision: 0,
      capabilities: ["long_text"],
    });
    const acceptedCapabilities = [
      ...fixedBaseV2Capabilities,
      "long_text",
    ] as const;
    const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    await hermes.next();

    const initial = "K".repeat(9_000);
    hermes.send({
      type: "outbound",
      requestId: "long-key-one",
      action: {
        op: "send",
        chat_id: channel.channelId,
        content: initial,
        metadata: {},
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });

    await gateway.stub.testSetDataKeyConfig({
      RELAY_DATA_KEYS: JSON.stringify({ 1: keyOne, 2: keyTwo }),
      RELAY_DATA_KEY_VERSION: "2",
    });
    const keyOnePage = await gateway.stub.readEventsV2({
      ...gateway.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      capabilityRevision: 1,
      acceptedCapabilities: [...acceptedCapabilities],
      afterCursor: 0,
    });
    expect(keyOnePage.kind).toBe("events");
    expect(keyOnePage.events.map((event) => event.content)).toEqual([initial]);

    const edited = "R".repeat(9_001);
    hermes.send({
      type: "outbound",
      requestId: "long-key-two",
      action: {
        op: "edit",
        chat_id: channel.channelId,
        message_id: "long-key-one",
        content: edited,
        metadata: {},
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    const bothKeysPage = await gateway.stub.readEventsV2({
      ...gateway.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      capabilityRevision: 1,
      acceptedCapabilities: [...acceptedCapabilities],
      afterCursor: 0,
    });
    expect(bothKeysPage.kind).toBe("events");
    expect(bothKeysPage.events.map((event) => event.content)).toEqual([
      initial,
      edited,
    ]);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ key_version: number }>(
            "SELECT key_version FROM app_events ORDER BY sequence",
          )
          .toArray()
          .map((row) => row.key_version),
      ).toEqual([1, 2]);
    });

    await gateway.stub.testSetDataKeyConfig({
      RELAY_DATA_KEYS: JSON.stringify({ 2: keyTwo }),
      RELAY_DATA_KEY_VERSION: "2",
    });
    await expectRpcFailure(
      gateway.stub.readEventsV2({
        ...gateway.access,
        deviceId,
        deviceGeneration: device.deviceGeneration,
        capabilityRevision: 1,
        acceptedCapabilities: [...acceptedCapabilities],
        afterCursor: 0,
      }),
      "missing_data_key_version",
    );
    const currentOnly = await gateway.stub.readEventsV2({
      ...gateway.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      capabilityRevision: 1,
      acceptedCapabilities: [...acceptedCapabilities],
      afterCursor: keyOnePage.events[0]?.sequence ?? 0,
    });
    expect(currentOnly.kind).toBe("events");
    expect(currentOnly.events.map((event) => event.content)).toEqual([edited]);
    expect(
      await gateway.stub.testReadMessageContent({
        access: gateway.access,
        channelId: channel.channelId,
        messageId: "long-key-one",
      }),
    ).toBe(edited);
    hermes.close();
  });

  it("keeps AAD-v1/v2 literal beside AAD-v3 across key rotation", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "AAD versions",
    });
    // Explicit foreground actor for this new submission; no historical authority is adopted.
    const submittingDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });
    const validLookingRichJson = JSON.stringify({
      storageVersion: 1,
      fallbackText: "FAKE",
      rich: {
        textFormat: "markdown",
        replyToMessageId: "fake",
        reactions: [{ actor: "hermes", emoji: "🔥" }],
      },
    });
    const legacy = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "aad-v1-row",
      text: validLookingRichJson,
    });
    let legacyIdentity:
      | Pick<ContentIdentity, "recordId" | "expiresAt">
      | undefined;
    await runInDurableObject(gateway.stub, (_instance, state) => {
      legacyIdentity = state.storage.sql
        .exec<{ recordId: string; expiresAt: number }>(
          `SELECT event_id AS recordId, expires_at AS expiresAt
           FROM app_events WHERE sequence = ?`,
          legacy.sequence,
        )
        .one();
    });
    if (legacyIdentity === undefined) throw new Error("legacy_identity_missing");
    const legacySealed = await encryptLegacyV1(
      validLookingRichJson,
      {
        accountId: gateway.accountId,
        gatewayId: gateway.gatewayId,
        kind: "event",
        recordId: legacyIdentity.recordId,
        expiresAt: legacyIdentity.expiresAt,
      },
      keyOne,
    );
    const legacyV2 = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "aad-v2-row",
      text: validLookingRichJson,
    });
    let legacyV2Identity: ContentIdentity | undefined;
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const row = state.storage.sql
        .exec<{
          recordId: string;
          direction: ContentIdentity["direction"];
          channelId: string;
          messageId: string;
          eventType: string;
          createdAt: number;
          expiresAt: number;
          revision: number;
        }>(
          `SELECT event_id AS recordId, direction, channel_id AS channelId,
                  message_id AS messageId, event_type AS eventType,
                  created_at AS createdAt, expires_at AS expiresAt, revision
           FROM app_events WHERE sequence = ?`,
          legacyV2.sequence,
        )
        .one();
      legacyV2Identity = {
        accountId: gateway.accountId,
        accountGeneration: gateway.access.accountGeneration,
        gatewayId: gateway.gatewayId,
        gatewayGeneration: gateway.access.gatewayGeneration,
        kind: "event",
        ...row,
      };
    });
    if (legacyV2Identity === undefined) {
      throw new Error("legacy_v2_identity_missing");
    }
    const legacyV2Sealed = await encryptLegacyV2(
      validLookingRichJson,
      legacyV2Identity,
      1,
      keyOne,
    );
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `UPDATE app_events SET aad_version = 1, key_version = 1,
             nonce = ?, ciphertext = ? WHERE sequence = ?`,
        legacySealed.nonce,
        legacySealed.ciphertext,
        legacy.sequence,
      );
      state.storage.sql.exec(
        `UPDATE app_events SET aad_version = 2, key_version = 1,
             nonce = ?, ciphertext = ? WHERE sequence = ?`,
        legacyV2Sealed.nonce,
        legacyV2Sealed.ciphertext,
        legacyV2.sequence,
      );
    });

    await gateway.stub.testSetDataKeyConfig({
      RELAY_DATA_KEYS: JSON.stringify({ 1: keyOne, 2: keyTwo }),
      RELAY_DATA_KEY_VERSION: "2",
    });
    const modern = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "aad-v3-row",
      text: validLookingRichJson,
    });
    expect(
      (await gateway.stub.readEvents({ ...gateway.access, afterCursor: 0 }))
        .events.map((event) => event.content),
    ).toEqual([
      validLookingRichJson,
      validLookingRichJson,
      validLookingRichJson,
    ]);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ aad_version: number }>(
            "SELECT aad_version FROM app_events ORDER BY sequence",
          )
          .toArray()
          .map((row) => row.aad_version),
      ).toEqual([1, 2, 3]);
    });

    await gateway.stub.testSetDataKeyConfig({
      RELAY_DATA_KEYS: JSON.stringify({ 2: keyTwo }),
      RELAY_DATA_KEY_VERSION: "2",
    });
    await expectRpcFailure(
      gateway.stub.readEvents({ ...gateway.access, afterCursor: 0 }),
      "missing_data_key_version",
    );
    expect(
      (await gateway.stub.readEvents({
        ...gateway.access,
        afterCursor: legacyV2.sequence,
      })).events.map((event) => [event.sequence, event.content]),
    ).toEqual([[modern.sequence, validLookingRichJson]]);
  });

  it("binds ciphertext to account and gateway identifiers", async () => {
    const identity: ContentIdentity = {
      accountId: crypto.randomUUID(),
      accountGeneration: crypto.randomUUID(),
      gatewayId: `gw-aad-${crypto.randomUUID()}`,
      gatewayGeneration: crypto.randomUUID(),
      kind: "event",
      recordId: crypto.randomUUID(),
      direction: "hermes_to_app",
      channelId: crypto.randomUUID(),
      messageId: "aad-transplant",
      eventType: "message_created",
      createdAt: 1_700_000_000_000,
      expiresAt: 1_700_000_100_000,
      revision: 1,
    };
    const keys = {
      RELAY_DATA_KEYS: JSON.stringify({ 1: keyOne }),
      RELAY_DATA_KEY_VERSION: "1",
    };
    const encrypted = await encryptContent(
      "bound to exact owner",
      identity,
      keys,
      "rich_payload_v1",
    );
    await expect(
      decryptContent(
        encrypted,
        { ...identity, accountId: crypto.randomUUID() },
        keys,
      ),
    ).rejects.toThrow("content_decryption_failed");
    await expect(
      decryptContent(
        encrypted,
        { ...identity, gatewayId: `gw-aad-${crypto.randomUUID()}` },
        keys,
      ),
    ).rejects.toThrow("content_decryption_failed");
  });
});

async function expectRpcFailure(
  promise: PromiseLike<unknown>,
  message: string,
): Promise<void> {
  let caught: unknown;
  try {
    await promise;
  } catch (error) {
    caught = error;
  }
  expect(caught).toMatchObject({ message });
}

async function encryptLegacyV1(
  plaintext: string,
  identity: Pick<
    ContentIdentity,
    "accountId" | "gatewayId" | "kind" | "recordId" | "expiresAt"
  >,
  encodedMasterKey: string,
): Promise<{ nonce: ArrayBuffer; ciphertext: ArrayBuffer }> {
  const encoder = new TextEncoder();
  const binary = atob(
    encodedMasterKey.replaceAll("-", "+").replaceAll("_", "/").padEnd(44, "="),
  );
  const masterKey = Uint8Array.from(binary, (character) =>
    character.charCodeAt(0)
  );
  const imported = await crypto.subtle.importKey(
    "raw",
    masterKey,
    "HKDF",
    false,
    ["deriveKey"],
  );
  const salt = await crypto.subtle.digest(
    "SHA-256",
    encoder.encode(
      `unbound-relay\0${identity.accountId}\0${identity.gatewayId}`,
    ),
  );
  const key = await crypto.subtle.deriveKey(
    {
      name: "HKDF",
      hash: "SHA-256",
      salt,
      info: encoder.encode("unbound-relay-content-v1"),
    },
    imported,
    { name: "AES-GCM", length: 256 },
    false,
    ["encrypt"],
  );
  const nonce = crypto.getRandomValues(new Uint8Array(12));
  const additionalData = encoder.encode(
    JSON.stringify([
      "unbound-relay-content-v1",
      identity.accountId,
      identity.gatewayId,
      identity.kind,
      identity.recordId,
      identity.expiresAt,
    ]),
  );
  return {
    nonce: nonce.buffer,
    ciphertext: await crypto.subtle.encrypt(
      {
        name: "AES-GCM",
        iv: nonce,
        additionalData,
        tagLength: 128,
      },
      key,
      encoder.encode(plaintext),
    ),
  };
}

async function encryptLegacyV2(
  plaintext: string,
  identity: ContentIdentity,
  keyVersion: number,
  encodedMasterKey: string,
): Promise<{ nonce: ArrayBuffer; ciphertext: ArrayBuffer }> {
  const encoder = new TextEncoder();
  const binary = atob(
    encodedMasterKey.replaceAll("-", "+").replaceAll("_", "/").padEnd(44, "="),
  );
  const imported = await crypto.subtle.importKey(
    "raw",
    Uint8Array.from(binary, (character) => character.charCodeAt(0)),
    "HKDF",
    false,
    ["deriveKey"],
  );
  const salt = await crypto.subtle.digest(
    "SHA-256",
    encoder.encode(JSON.stringify([
      "unbound-relay-content-key:v2",
      keyVersion,
      identity.accountId,
      identity.accountGeneration,
      identity.gatewayId,
      identity.gatewayGeneration,
    ])),
  );
  const key = await crypto.subtle.deriveKey(
    {
      name: "HKDF",
      hash: "SHA-256",
      salt,
      info: encoder.encode(`unbound-relay-content:v2:${identity.kind}`),
    },
    imported,
    { name: "AES-GCM", length: 256 },
    false,
    ["encrypt"],
  );
  const nonce = crypto.getRandomValues(new Uint8Array(12));
  const additionalData = encoder.encode(JSON.stringify([
    "unbound-relay-content-aad:v2",
    keyVersion,
    identity.accountId,
    identity.accountGeneration,
    identity.gatewayId,
    identity.gatewayGeneration,
    identity.kind,
    identity.recordId,
    identity.direction,
    identity.channelId,
    identity.messageId,
    identity.eventType,
    identity.createdAt,
    identity.expiresAt,
    identity.revision,
  ]));
  return {
    nonce: nonce.buffer,
    ciphertext: await crypto.subtle.encrypt(
      {
        name: "AES-GCM",
        iv: nonce,
        additionalData,
        tagLength: 128,
      },
      key,
      encoder.encode(plaintext),
    ),
  };
}
