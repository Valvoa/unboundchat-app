// SPDX-License-Identifier: MIT
import {downgradeRetainedHistoryFixture} from "./retained-history-legacy-fixture";
import { env, evictDurableObject, runInDurableObject } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { connectHermes, enrollGateway, qualifyMediaGateway } from "./helpers";
import { fingerprintAtVersion } from "../src/crypto";
import {
  dropFingerprintFixtureTags,
  legacyFingerprint,
} from "./fingerprint-legacy-fixture";

const key1 = btoa(String.fromCharCode(...new Uint8Array(32).fill(4))).replace(
  /=+$/,
  "",
);
const key2 = btoa(String.fromCharCode(...new Uint8Array(32).fill(5))).replace(
  /=+$/,
  "",
);
const ring = JSON.stringify({ 1: key1, 2: key2 });
type Gateway = Awaited<ReturnType<typeof enrollGateway>>;
const identity = (g: Gateway) => ({ kind: "gateway" as const, ...g.access });
async function setup() {
  const gateway = await enrollGateway();
  const channel = await gateway.stub.createChannel({
    ...gateway.access,
    displayName: "Fingerprint synthetic",
  });
  // This new submission fixture has an explicit foreground actor; historical row mutations stay separate.
  const submittingDeviceId = crypto.randomUUID();
  await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });
  const input = {
    ...gateway.access,
    channelId: channel.channelId,
    clientMessageId: "synthetic-message",
    text: "Synthetic retained text",
  };
  return { gateway, input };
}
function binding(instance: unknown) {
  return Reflect.get(instance as object, "env") as Env;
}
function changedKeys(instance: unknown, active = "2", keys = ring) {
  const bindings = binding(instance);
  const prior = { ...bindings };
  bindings.RELAY_FINGERPRINT_KEYS = keys;
  bindings.RELAY_FINGERPRINT_KEY_VERSION = active;
  return () => {
    bindings.RELAY_FINGERPRINT_KEYS = prior.RELAY_FINGERPRINT_KEYS;
    bindings.RELAY_FINGERPRINT_KEY_VERSION =
      prior.RELAY_FINGERPRINT_KEY_VERSION;
  };
}
function stable(value: unknown): string {
  if (Array.isArray(value)) return `[${value.map(stable).join(",")}]`;
  if (value !== null && typeof value === "object") {
    return `{${
      Object.keys(value).sort().map((key) =>
        `${JSON.stringify(key)}:${stable(Reflect.get(value, key))}`
      ).join(",")
    }}`;
  }
  return JSON.stringify(value);
}

describe("gateway retained fingerprint versions", () => {
  it("writes active tags atomically while replay keeps the original digest and ciphertext", async () => {
    const { gateway: g, input } = await setup();
    const first = await g.stub.submitUserMessage(input);
    await runInDurableObject(g.stub, async (i, s) => {
      const before = s.storage.sql.exec("SELECT * FROM messages").toArray();
      const restore = changedKeys(i);
      try {
        expect(await i.submitUserMessage(input)).toEqual(first);
        expect(s.storage.sql.exec("SELECT * FROM messages").toArray()).toEqual(
          before,
        );
        await i.submitUserMessage({ ...input, clientMessageId: "new-version" });
        expect(
          s.storage.sql.exec(
            "SELECT fingerprint_key_version FROM messages WHERE message_id='new-version'",
          ).one().fingerprint_key_version,
        ).toBe(2);
        expect(
          s.storage.sql.exec(
            "SELECT fingerprint_key_version FROM user_submissions WHERE client_message_id='new-version'",
          ).one().fingerprint_key_version,
        ).toBe(2);
        expect(i.inspectFingerprintKeyUsage(identity(g))).toMatchObject({
          state: "KNOWN",
          fingerprintKeysKnown: true,
          requiresLegacyInternalKey: false,
          inventoryQualified: false,
        });
      } finally {
        restore();
      }
    });
  });
  it("reads stored version without an available active writer and fails a missing retained key without rewriting", async () => {
    const { gateway: g, input } = await setup();
    const first = await g.stub.submitUserMessage(input);
    await runInDurableObject(g.stub, async (i, s) => {
      const before = s.storage.sql.exec("SELECT * FROM user_submissions")
        .toArray();
      let restore = changedKeys(i, "2", JSON.stringify({ 1: key1 }));
      try {
        expect(await i.submitUserMessage(input)).toEqual(first);
      } finally {
        restore();
      }
      restore = changedKeys(i, "2", JSON.stringify({ 2: key2 }));
      try {
        await expect(i.submitUserMessage(input)).rejects.toThrow();
        expect(s.storage.sql.exec("SELECT * FROM user_submissions").toArray())
          .toEqual(before);
      } finally {
        restore();
      }
    });
  });
  it("migrates genuine legacy digests without rehashing and replays after eviction", async () => {
    const { gateway: g, input } = await setup();
    const first = await g.stub.submitUserMessage(input);
    const digest = await legacyFingerprint(
      g.access,
      "message_content",
      input.text,
    );
    const before = await runInDurableObject(g.stub, (_i, s) => {
      s.storage.sql.exec(
        "UPDATE messages SET content_hash=?,fingerprint_key_version=0",
        digest,
      );
      s.storage.sql.exec(
        "UPDATE user_submissions SET content_hash=?,fingerprint_key_version=0",
        digest,
      );
      dropFingerprintFixtureTags(s.storage.sql);
      return s.storage.sql.exec(
        "SELECT content_hash,nonce,ciphertext FROM messages",
      ).toArray();
    });
    await evictDurableObject(g.stub);
    await runInDurableObject(g.stub, async (i, s) => {
      expect(
        s.storage.sql.exec(
          "SELECT MAX(version) AS version FROM _sql_schema_migrations",
        ).one().version,
      ).toBe(19);
      expect(
        s.storage.sql.exec("SELECT content_hash,nonce,ciphertext FROM messages")
          .toArray(),
      ).toEqual(before);
      expect(await i.submitUserMessage(input)).toEqual(first);
      expect(i.inspectFingerprintKeyUsage(identity(g))).toMatchObject({
        requiresLegacyInternalKey: true,
      });
    });
  });
  it.each(["tag", "hash", "empty_tag", "partial"])(
    "reports %s metadata UNKNOWN without writes or alarm changes",
    async (mode) => {
      const { gateway: g, input } = await setup();
      await g.stub.submitUserMessage(input);
      await runInDurableObject(g.stub, async (i, s) => {
        if (mode === "tag") {
          s.storage.sql.exec("UPDATE messages SET fingerprint_key_version=-1");
        }
        if (mode === "hash") {
          s.storage.sql.exec("UPDATE messages SET content_hash='invalid'");
        }
        if (mode === "empty_tag") {
          s.storage.sql.exec(
            "UPDATE devices SET media_ack_fingerprint_key_version=-1",
          );
        }
        if (mode === "partial") {
          downgradeRetainedHistoryFixture(s.storage.sql);
          s.storage.sql.exec(
            "ALTER TABLE messages DROP COLUMN fingerprint_key_version",
          );
        }
        if (mode === "empty_tag") {
          const device = crypto.randomUUID();
          await i.registerDevice({ ...g.access, deviceId: device });
          s.storage.sql.exec(
            "UPDATE devices SET media_ack_fingerprint_key_version=-1",
          );
        }
        const before = s.storage.sql.exec("SELECT * FROM messages").toArray(),
          alarm = await s.storage.getAlarm();
        expect(i.inspectFingerprintKeyUsage(identity(g))).toMatchObject({
          state: "UNKNOWN",
          fingerprintKeysKnown: false,
          keyPurposes: null,
        });
        expect(s.storage.sql.exec("SELECT * FROM messages").toArray()).toEqual(
          before,
        );
        expect(await s.storage.getAlarm()).toBe(alarm);
      });
    },
  );
  it("restarts a raced submission under its saved version without a duplicate event", async () => {
    const { gateway: g, input } = await setup();
    await runInDurableObject(g.stub, async (i, s) => {
      const restore = changedKeys(i, "1");
      i.testArmCryptoBarrier("submit");
      const pending = i.submitUserMessage(input);
      void pending.catch(() => undefined);
      await i.testWaitForCryptoBarrier();
      try {
        binding(i).RELAY_FINGERPRINT_KEY_VERSION = "2";
        const held = Reflect.get(i, "cryptoBarrier");
        Reflect.set(i, "cryptoBarrier", null);
        const winner = await i.submitUserMessage(input);
        Reflect.set(i, "cryptoBarrier", held);
        i.testReleaseCryptoBarrier();
        expect(await pending).toEqual(winner);
        expect(
          s.storage.sql.exec("SELECT COUNT(*) AS count FROM messages").one()
            .count,
        ).toBe(1);
        expect(
          s.storage.sql.exec("SELECT COUNT(*) AS count FROM app_events").one()
            .count,
        ).toBe(1);
        expect(
          s.storage.sql.exec(
            "SELECT fingerprint_key_version FROM user_submissions",
          ).one().fingerprint_key_version,
        ).toBe(2);
      } finally {
        i.testReleaseCryptoBarrier();
        restore();
      }
    });
  });
  it("keeps a pause held across hashing from publishing a new tagged row", async () => {
    const { gateway: g, input } = await setup();
    await runInDurableObject(g.stub, async (i, s) => {
      i.testArmCryptoBarrier("submit");
      const pending = i.submitUserMessage(input);
      void pending.catch(() => undefined);
      await i.testWaitForCryptoBarrier();
      try {
        expect(
          i.changeOperation({
            identity: identity(g),
            operationId: crypto.randomUUID(),
            targetBindingHash: "a".repeat(64),
            planHash: "b".repeat(64),
            expectedRevision: 0,
            action: "pause",
          }),
        ).toMatchObject({ ok: true });
      } finally {
        i.testReleaseCryptoBarrier();
      }
      await expect(pending).rejects.toThrow("operation_paused");
      expect(
        s.storage.sql.exec("SELECT COUNT(*) AS count FROM messages").one()
          .count,
      ).toBe(0);
    });
  });
});

async function outbound(
  g: Gateway,
  requestId: string,
  action: unknown,
): Promise<unknown> {
  return runInDurableObject(
    g.stub,
    (i) =>
      Reflect.apply(Reflect.get(i, "withOperationServing"), i, [
        () =>
          Reflect.apply(Reflect.get(i, "handleOutbound"), i, [
            requestId,
            action,
          ]),
      ]),
  );
}
async function mediaSetup() {
  const { gateway: g, input } = await setup();
  await qualifyMediaGateway(g);
  const deviceId = crypto.randomUUID();
  const device = await g.stub.registerDevice({ ...g.access, deviceId });
  const profile = await g.stub.putCapabilityProfile({
    ...g.access,
    deviceId,
    deviceGeneration: device.deviceGeneration,
    expectedRevision: 0,
    capabilities: ["private_media"],
  });
  const admission = {
    ...g.access,
    deviceId,
    deviceGeneration: device.deviceGeneration,
    capabilityRevision: profile.capabilityRevision,
    acceptedCapabilities: [
      "typed_text_actions",
      "typed_text_events",
      "history_gaps",
      "private_media",
    ] as const,
  };
  const media = {
    mediaActionId: crypto.randomUUID(),
    clientMessageId: crypto.randomUUID(),
    channelId: input.channelId,
    mediaKind: "document" as const,
    mime: "application/octet-stream",
    filename: "synthetic.bin",
    size: 1,
    declaredSha256:
      "dbc1b4c900ffe48d575b5da5c638040125f65db0fe3e24494b76ea986457d986",
  };
  const body = () =>
    new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(Uint8Array.of(2));
        controller.close();
      },
    });
  return { g, admission, media, body };
}

describe("independently mixed retained families", () => {
  it("reconciles a legacy request placeholder with a differently tagged message and keeps both digests", async () => {
    const { gateway: g, input } = await setup();
    const requestId = "synthetic-outbound";
    const action = {
      op: "send",
      chat_id: input.channelId,
      message_id: "stock-message",
      content: "Synthetic stock text",
      metadata: {},
    };
    await runInDurableObject(g.stub, async (i) => {
      const restore = changedKeys(i, "1");
      try {
        expect(
          await Reflect.apply(Reflect.get(i, "withOperationServing"), i, [
            () =>
              Reflect.apply(Reflect.get(i, "handleOutbound"), i, [
                requestId,
                action,
              ]),
          ]),
        ).toMatchObject({ success: true });
      } finally {
        restore();
      }
    });
    const digest = await legacyFingerprint(
      g.access,
      "outbound_action",
      stable(action),
    );
    await runInDurableObject(
      g.stub,
      (_i, s) =>
        s.storage.sql.exec(
          "UPDATE outbound_requests SET channel_id=NULL,result_json=?,fingerprint_hash=?,fingerprint_key_version=0 WHERE request_id=?",
          JSON.stringify({
            success: false,
            error: { code: "invalid_action", message: "Action rejected" },
          }),
          digest,
          requestId,
        ),
    );
    const result = await outbound(g, requestId, action);
    expect(result).toMatchObject({
      success: true,
      message_id: "stock-message",
    });
    await runInDurableObject(g.stub, (_i, s) => {
      expect(
        s.storage.sql.exec(
          "SELECT fingerprint_hash,fingerprint_key_version FROM outbound_requests WHERE request_id=?",
          requestId,
        ).one(),
      ).toEqual({ fingerprint_hash: digest, fingerprint_key_version: 0 });
      expect(
        s.storage.sql.exec(
          "SELECT fingerprint_key_version FROM messages WHERE message_id='stock-message'",
        ).one().fingerprint_key_version,
      ).toBe(1);
    });
  });
  it("replays a prompt across independent request/prompt/message versions and writes new request at the active version", async () => {
    const { gateway: g, input } = await setup();
    await g.stub.testSetNewHermesConnectionDescriptorProfile("rich");
    const deviceId = crypto.randomUUID();
    const device = await g.stub.registerDevice({ ...g.access, deviceId });
    await g.stub.putCapabilityProfile({
      ...g.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      expectedRevision: 0,
      capabilities: ["interactive_prompts", "live_stop"],
    });
    const socket = await connectHermes(g.gatewayId, g.secret);
    socket.send({ type: "hello", platform: "relay", botId: "" });
    await socket.next();
    const action = {
      op: "prompt",
      chat_id: input.channelId,
      content: "Synthetic approval",
      prompt_kind: "approval",
      prompt_id: "a1b2c3.1234abcd",
      options: [{ id: "once", label: "Allow Once", style: "primary" }, {
        id: "deny",
        label: "Deny",
        style: "danger",
      }],
      reply_to: null,
      metadata: {},
    };
    socket.send({
      type: "outbound",
      requestId: "11111111111111111111111111111111",
      action,
    });
    const first = await socket.next() as {
      result: { success: boolean; message_id: string };
    };
    expect(first.result.success).toBe(true);
    const legacy = await legacyFingerprint(
      g.access,
      "prompt_action",
      stable(action),
    );
    const saved = await runInDurableObject(g.stub, async (i, s) => {
      const saved = {
        keys: binding(i).RELAY_FINGERPRINT_KEYS,
        active: binding(i).RELAY_FINGERPRINT_KEY_VERSION,
      };
      changedKeys(i);
      const tagged = await fingerprintAtVersion(
        g.access,
        "prompt_action",
        stable(action),
        2,
        binding(i),
      );
      s.storage.sql.exec(
        "UPDATE app_prompts SET action_fingerprint_hash=?,fingerprint_key_version=0",
        legacy,
      );
      s.storage.sql.exec(
        "UPDATE messages SET content_hash=?,fingerprint_key_version=2 WHERE message_id=?",
        tagged.digest,
        first.result.message_id,
      );
      return saved;
    });
    try {
      socket.send({
        type: "outbound",
        requestId: "11111111111111111111111111111111",
        action,
      });
      expect((await socket.next() as typeof first).result).toEqual(
        first.result,
      );
      socket.send({
        type: "outbound",
        requestId: "22222222222222222222222222222222",
        action,
      });
      expect((await socket.next() as typeof first).result).toEqual(
        first.result,
      );
      await runInDurableObject(g.stub, (_i, s) => {
        expect(
          s.storage.sql.exec(
            "SELECT fingerprint_key_version FROM outbound_requests WHERE request_id='22222222222222222222222222222222'",
          ).one().fingerprint_key_version,
        ).toBe(2);
        expect(
          s.storage.sql.exec("SELECT COUNT(*) AS count FROM messages").one()
            .count,
        ).toBe(1);
      });
    } finally {
      await runInDurableObject(g.stub, (i) => {
        binding(i).RELAY_FINGERPRINT_KEYS = saved.keys;
        binding(i).RELAY_FINGERPRINT_KEY_VERSION = saved.active;
      });
      socket.close();
    }
  });
  it("replays uploaded media and ACK receipts using retained versions after active-key rotation", async () => {
    const { g, admission, media, body } = await mediaSetup();
    const uploaded = await g.stub.uploadAppMedia({
      ...admission,
      media,
      body: body(),
    });
    expect(uploaded.status.state).toBe("ready");
    await runInDurableObject(g.stub, async (i, s) => {
      const restore = changedKeys(i);
      try {
        const before = s.storage.sql.exec(
          "SELECT intent_fingerprint,fingerprint_key_version FROM media_actions",
        ).toArray();
        expect(
          (await i.uploadAppMedia({ ...admission, media, body: body() })).first,
        ).toBe(false);
        expect(
          s.storage.sql.exec(
            "SELECT intent_fingerprint,fingerprint_key_version FROM media_actions",
          ).toArray(),
        ).toEqual(before);
        const accepted = await i.submitUserMedia({
          ...admission,
          action: {
            type: "send_media",
            channelId: media.channelId,
            clientMessageId: media.clientMessageId,
            mediaActionId: media.mediaActionId,
            mediaId: uploaded.status.mediaId!,
            mediaKind: "document",
            caption: "Synthetic media",
          },
        });
        const ack = {
          ...admission,
          throughCursor: accepted.sequence,
          mediaDispositions: [{
            eventId: accepted.eventId,
            mediaId: uploaded.status.mediaId!,
            disposition: "saved" as const,
            size: 1,
            sha256: media.declaredSha256,
          }],
        };
        const response = await i.acknowledge(ack);
        const receipt = s.storage.sql.exec(
          "SELECT media_ack_replay_json,media_ack_fingerprint_key_version FROM devices WHERE device_id=?",
          admission.deviceId,
        ).one();
        expect(receipt.media_ack_fingerprint_key_version).toBe(2);
        binding(i).RELAY_FINGERPRINT_KEY_VERSION = "1";
        expect(await i.acknowledge(ack)).toEqual(response);
        expect(
          s.storage.sql.exec(
            "SELECT media_ack_replay_json,media_ack_fingerprint_key_version FROM devices WHERE device_id=?",
            admission.deviceId,
          ).one(),
        ).toEqual(receipt);
        expect(i.inspectFingerprintKeyUsage(identity(g)).keyPurposes).toEqual(
          expect.arrayContaining([
            expect.objectContaining({
              purpose: "media_ack_intent",
              keyVersion: 2,
              recordCount: 1,
            }),
            expect.objectContaining({
              purpose: "media_ack_event_evidence",
              keyVersion: 2,
              recordCount: 1,
            }),
          ]),
        );
      } finally {
        restore();
      }
    });
  });
});

describe("retained control and media races", () => {
  it("uses legacy answer and stop digests without replaying their accepted side effects", async () => {
    const { gateway: g, input } = await setup();
    await g.stub.testSetNewHermesConnectionDescriptorProfile("rich");
    const deviceId = crypto.randomUUID();
    const device = await g.stub.registerDevice({ ...g.access, deviceId });
    const profile = await g.stub.putCapabilityProfile({
      ...g.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      expectedRevision: 0,
      capabilities: ["interactive_prompts", "live_stop"],
    });
    const admission = {
      ...g.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      capabilityRevision: profile.capabilityRevision,
      acceptedCapabilities: [
        "typed_text_actions",
        "typed_text_events",
        "history_gaps",
        "interactive_prompts",
        "live_stop",
      ] as const,
    };
    const socket = await connectHermes(g.gatewayId, g.secret);
    socket.send({ type: "hello", platform: "relay", botId: "" });
    await socket.next();
    const action = {
      op: "prompt",
      chat_id: input.channelId,
      content: "Synthetic control",
      prompt_kind: "approval",
      prompt_id: "b1b2c3.1234abcd",
      options: [{ id: "once", label: "Allow Once", style: "primary" }, {
        id: "deny",
        label: "Deny",
        style: "danger",
      }],
      reply_to: null,
      metadata: {},
    };
    socket.send({
      type: "outbound",
      requestId: "33333333333333333333333333333333",
      action,
    });
    const message = await socket.next() as {
      result: { success: boolean; message_id: string };
    };
    expect(message.result.success).toBe(true);
    const answer = {
      type: "answer_prompt" as const,
      channelId: input.channelId,
      answerId: crypto.randomUUID(),
      promptMessageId: message.result.message_id,
      promptId: action.prompt_id,
      optionId: "once",
    };
    const stop = {
      type: "stop_run" as const,
      channelId: input.channelId,
      clientActionId: crypto.randomUUID(),
    };
    const accepted = await g.stub.submitPromptAnswer({
      ...admission,
      ...answer,
    });
    const stopped = await g.stub.requestLiveStop({ ...admission, ...stop });
    const answerHash = await legacyFingerprint(
        g.access,
        "prompt_answer",
        stable(answer),
      ),
      stopHash = await legacyFingerprint(g.access, "stop_action", stable(stop));
    await runInDurableObject(g.stub, async (i, s) => {
      s.storage.sql.exec(
        "UPDATE app_prompt_answers SET fingerprint_hash=?,fingerprint_key_version=0",
        answerHash,
      );
      s.storage.sql.exec(
        "UPDATE app_control_actions SET fingerprint_hash=?,fingerprint_key_version=0",
        stopHash,
      );
      const before = s.storage.sql.exec("SELECT * FROM app_events").toArray();
      const restore = changedKeys(i, "2", JSON.stringify({ 2: key2 }));
      try {
        expect(await i.submitPromptAnswer({ ...admission, ...answer })).toEqual(
          accepted,
        );
        expect(await i.requestLiveStop({ ...admission, ...stop })).toEqual(
          stopped,
        );
        await expect(
          i.submitPromptAnswer({ ...admission, ...answer, optionId: "deny" }),
        ).rejects.toThrow("action_id_conflict");
        expect(s.storage.sql.exec("SELECT * FROM app_events").toArray())
          .toEqual(before);
      } finally {
        restore();
      }
    });
    socket.close();
  });
  it("restarts a held media ACK after another version commits, without a second disposition or cursor mutation", async () => {
    const { g, admission, media, body } = await mediaSetup();
    const uploaded = await g.stub.uploadAppMedia({
      ...admission,
      media,
      body: body(),
    });
    const accepted = await g.stub.submitUserMedia({
      ...admission,
      action: {
        type: "send_media",
        channelId: media.channelId,
        clientMessageId: media.clientMessageId,
        mediaActionId: media.mediaActionId,
        mediaId: uploaded.status.mediaId!,
        mediaKind: "document",
        caption: "Synthetic ACK race",
      },
    });
    const ack = {
      ...admission,
      throughCursor: accepted.sequence,
      mediaDispositions: [{
        eventId: accepted.eventId,
        mediaId: uploaded.status.mediaId!,
        disposition: "saved" as const,
        size: 1,
        sha256: media.declaredSha256,
      }],
    };
    await runInDurableObject(g.stub, async (i, s) => {
      const restore = changedKeys(i, "1");
      i.testArmCryptoBarrier("media_ack_intent");
      const pending = i.acknowledge(ack);
      void pending.catch(() => undefined);
      await i.testWaitForCryptoBarrier();
      try {
        binding(i).RELAY_FINGERPRINT_KEY_VERSION = "2";
        const winner = await i.acknowledge(ack);
        const before = s.storage.sql.exec("SELECT * FROM devices").toArray();
        i.testReleaseCryptoBarrier();
        expect(await pending).toEqual(winner);
        expect(s.storage.sql.exec("SELECT * FROM devices").toArray()).toEqual(
          before,
        );
        expect(
          s.storage.sql.exec(
            "SELECT media_ack_fingerprint_key_version FROM devices WHERE device_id=?",
            admission.deviceId,
          ).one().media_ack_fingerprint_key_version,
        ).toBe(2);
      } finally {
        i.testReleaseCryptoBarrier();
        restore();
      }
    });
  });
  it("restarts a held stock prompt across versions without repeating frame quota or prompt publication", async () => {
    const { gateway: g, input } = await setup();
    await g.stub.testSetNewHermesConnectionDescriptorProfile("rich");
    const deviceId = crypto.randomUUID();
    const device = await g.stub.registerDevice({ ...g.access, deviceId });
    await g.stub.putCapabilityProfile({
      ...g.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      expectedRevision: 0,
      capabilities: ["interactive_prompts"],
    });
    const socket = await connectHermes(g.gatewayId, g.secret);
    socket.send({ type: "hello", platform: "relay", botId: "" });
    await socket.next();
    const action = {
      op: "prompt",
      chat_id: input.channelId,
      content: "Synthetic prompt race",
      prompt_kind: "approval",
      prompt_id: "c1b2c3.1234abcd",
      options: [{ id: "once", label: "Allow Once", style: "primary" }, {
        id: "deny",
        label: "Deny",
        style: "danger",
      }],
      reply_to: null,
      metadata: {},
    };
    const saved = await runInDurableObject(g.stub, (i, s) => {
      const saved = {
        keys: binding(i).RELAY_FINGERPRINT_KEYS,
        active: binding(i).RELAY_FINGERPRINT_KEY_VERSION,
        before: s.storage.sql.exec<{ count: number }>(
          "SELECT COALESCE(SUM(request_count),0) AS count FROM rate_windows",
        ).one().count,
      };
      changedKeys(i, "1");
      i.testArmCryptoBarrier("prompt_fingerprint");
      return saved;
    });
    const frame = {
      type: "outbound",
      requestId: "44444444444444444444444444444444",
      action,
    };
    socket.send(frame);
    await g.stub.testWaitForCryptoBarrier();
    let held: unknown;
    await runInDurableObject(g.stub, (i) => {
      held = Reflect.get(i, "cryptoBarrier");
      Reflect.set(i, "cryptoBarrier", null);
      binding(i).RELAY_FINGERPRINT_KEY_VERSION = "2";
    });
    try {
      socket.send(frame);
      const winner = await socket.next() as { result: { success: boolean } };
      expect(winner.result.success).toBe(true);
      await runInDurableObject(g.stub, (i) => {
        Reflect.set(i, "cryptoBarrier", held);
        i.testReleaseCryptoBarrier();
      });
      expect(await socket.next()).toEqual(winner);
      await runInDurableObject(g.stub, (_i, s) => {
        expect(
          s.storage.sql.exec("SELECT COUNT(*) AS count FROM app_prompts").one()
            .count,
        ).toBe(1);
        expect(
          s.storage.sql.exec("SELECT COUNT(*) AS count FROM messages").one()
            .count,
        ).toBe(1);
        expect(
          s.storage.sql.exec<{ count: number }>(
            "SELECT COALESCE(SUM(request_count),0) AS count FROM rate_windows",
          ).one().count,
        ).toBe(saved.before + 2);
      });
    } finally {
      await runInDurableObject(g.stub, (i) => {
        Reflect.set(i, "cryptoBarrier", held);
        i.testReleaseCryptoBarrier();
        binding(i).RELAY_FINGERPRINT_KEYS = saved.keys;
        binding(i).RELAY_FINGERPRINT_KEY_VERSION = saved.active;
      });
      socket.close();
    }
  });
});

describe("bounded preparation and migration", () => {
  it("restarts a pure upload fingerprint race before stream consumption or provider admission", async () => {
    const { g, admission, media, body } = await mediaSetup();
    await runInDurableObject(g.stub, async (i, s) => {
      const restore = changedKeys(i, "1");
      let reads = 0;
      const heldBody = new ReadableStream<Uint8Array>({
        pull(controller) {
          reads++;
          controller.enqueue(Uint8Array.of(2));
          controller.close();
        },
      }, { highWaterMark: 0 });
      i.testArmCryptoBarrier("media_upload_fingerprint");
      const pending = i.uploadAppMedia({ ...admission, media, body: heldBody });
      void pending.catch(() => undefined);
      await i.testWaitForCryptoBarrier();
      try {
        expect(reads).toBe(0);
        binding(i).RELAY_FINGERPRINT_KEY_VERSION = "2";
        const winner = await i.uploadAppMedia({
          ...admission,
          media,
          body: body(),
        });
        expect(winner.first).toBe(true);
        const writes = s.storage.sql.exec("SELECT * FROM media_object_writes")
          .toArray();
        i.testReleaseCryptoBarrier();
        const replay = await pending;
        expect(replay.first).toBe(false);
        expect(replay.status.mediaId).toBe(winner.status.mediaId);
        expect(reads).toBe(1);
        expect(
          s.storage.sql.exec("SELECT * FROM media_object_writes").toArray(),
        ).toEqual(writes);
        expect(
          s.storage.sql.exec(
            "SELECT fingerprint_key_version FROM media_actions",
          ).one().fingerprint_key_version,
        ).toBe(2);
      } finally {
        i.testReleaseCryptoBarrier();
        restore();
      }
    });
  });
  it("bounds continuously replaced version comparisons to three restarts", async () => {
    const { gateway: g, input } = await setup();
    await g.stub.submitUserMessage(input);
    await runInDurableObject(g.stub, async (i, s) => {
      const keys = JSON.stringify(
        Object.fromEntries([1, 2, 3, 4, 5].map((v) => [v, key1])),
      );
      const restore = changedKeys(i, "1", keys);
      const original = Reflect.get(i, "fingerprint");
      let attempts = 0;
      Reflect.set(i, "fingerprint", async (...args: unknown[]) => {
        const result = await Reflect.apply(original, i, args);
        attempts++;
        const next = await fingerprintAtVersion(
          g.access,
          "message_content",
          input.text,
          attempts + 1,
          binding(i),
        );
        s.storage.sql.exec(
          "UPDATE user_submissions SET content_hash=?,fingerprint_key_version=?",
          next.digest,
          next.keyVersion,
        );
        return result;
      });
      const before = s.storage.sql.exec("SELECT * FROM app_events").toArray();
      try {
        await expect(i.submitUserMessage(input)).rejects.toThrow(
          "outbound_temporarily_unavailable",
        );
        expect(attempts).toBe(4);
        expect(s.storage.sql.exec("SELECT * FROM app_events").toArray())
          .toEqual(before);
      } finally {
        Reflect.set(i, "fingerprint", original);
        restore();
      }
    });
  });
  it("keeps one captured writer version while deployment selection changes during preparation", async () => {
    const { gateway: g, input } = await setup();
    await runInDurableObject(g.stub, async (i, s) => {
      const restore = changedKeys(i, "1");
      i.testArmCryptoBarrier("submit");
      const pending = i.submitUserMessage(input);
      void pending.catch(() => undefined);
      await i.testWaitForCryptoBarrier();
      try {
        binding(i).RELAY_FINGERPRINT_KEY_VERSION = "2";
        i.testReleaseCryptoBarrier();
        await pending;
        expect(
          s.storage.sql.exec("SELECT fingerprint_key_version FROM messages")
            .one().fingerprint_key_version,
        ).toBe(1);
      } finally {
        i.testReleaseCryptoBarrier();
        restore();
      }
    });
  });
  it("refuses future schema and leaves quarantined legacy inspection read-only", async () => {
    const { gateway: g } = await setup();
    await runInDurableObject(g.stub, async (i, s) => {
      s.storage.sql.exec(
        "INSERT INTO _sql_schema_migrations(version,applied_at) VALUES(20,?)",
        Date.now(),
      );
      const before = s.storage.sql.exec(
        "SELECT name,sql FROM sqlite_master ORDER BY name",
      ).toArray();
      expect(() => Reflect.apply(Reflect.get(i, "migrate"), i, [])).toThrow(
        "unsupported_gateway_schema",
      );
      expect(i.inspectFingerprintKeyUsage(identity(g))).toMatchObject({
        state: "UNKNOWN",
      });
      expect(
        s.storage.sql.exec("SELECT name,sql FROM sqlite_master ORDER BY name")
          .toArray(),
      ).toEqual(before);
      s.storage.sql.exec("DELETE FROM _sql_schema_migrations WHERE version=16");
      dropFingerprintFixtureTags(s.storage.sql);
    });
    const prior = env.RELAY_OPERATIONS_MODE;
    Reflect.set(env, "RELAY_OPERATIONS_MODE", "quarantine");
    try {
      await evictDurableObject(g.stub);
      await runInDurableObject(g.stub, async (i, s) => {
        const before = s.storage.sql.exec(
            "SELECT name,sql FROM sqlite_master ORDER BY name",
          ).toArray(),
          alarm = await s.storage.getAlarm();
        expect(i.inspectFingerprintKeyUsage(identity(g))).toMatchObject({
          state: "UNKNOWN",
          fingerprintKeysKnown: false,
        });
        expect(
          s.storage.sql.exec("SELECT name,sql FROM sqlite_master ORDER BY name")
            .toArray(),
        ).toEqual(before);
        expect(await s.storage.getAlarm()).toBe(alarm);
      });
    } finally {
      Reflect.set(env, "RELAY_OPERATIONS_MODE", prior);
    }
  });
});

describe("reply, edit and inventory boundaries", () => {
  it("replays a legacy reply submission independently of its newer message tag and unavailable writer", async () => {
    const { gateway: g, input } = await setup();
    await g.stub.submitUserMessage(input);
    const deviceId = crypto.randomUUID();
    const device = await g.stub.registerDevice({ ...g.access, deviceId });
    const profile = await g.stub.putCapabilityProfile({
      ...g.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      expectedRevision: 0,
      capabilities: ["reply_references"],
    });
    const reply = {
      ...input,
      clientMessageId: "synthetic-reply",
      text: "Synthetic reply",
      replyToMessageId: input.clientMessageId,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      capabilityRevision: profile.capabilityRevision,
      acceptedCapabilities: [
        "typed_text_actions",
        "typed_text_events",
        "history_gaps",
        "reply_references",
      ] as const,
    };
    await runInDurableObject(g.stub, async (i, s) => {
      const restore = changedKeys(i, "2");
      try {
        const accepted = await i.submitUserReply({
          ...reply,
          acceptedCapabilities: [...reply.acceptedCapabilities],
        });
        const digest = await legacyFingerprint(
          g.access,
          "reply_submission",
          stable({
            type: "send_reply",
            channelId: reply.channelId,
            clientMessageId: reply.clientMessageId,
            replyToMessageId: reply.replyToMessageId,
            text: reply.text,
          }),
        );
        s.storage.sql.exec(
          "UPDATE user_submissions SET content_hash=?,fingerprint_key_version=0 WHERE client_message_id=?",
          digest,
          reply.clientMessageId,
        );
        const before = s.storage.sql.exec("SELECT * FROM messages").toArray();
        binding(i).RELAY_FINGERPRINT_KEYS = JSON.stringify({ 1: key1 });
        binding(i).RELAY_FINGERPRINT_KEY_VERSION = "2";
        expect(
          await i.submitUserReply({
            ...reply,
            acceptedCapabilities: [...reply.acceptedCapabilities],
          }),
        ).toEqual(accepted);
        expect(s.storage.sql.exec("SELECT * FROM messages").toArray()).toEqual(
          before,
        );
        expect(
          s.storage.sql.exec(
            "SELECT fingerprint_key_version FROM messages WHERE message_id=?",
            reply.clientMessageId,
          ).one().fingerprint_key_version,
        ).toBe(2);
      } finally {
        restore();
      }
    });
  });
  it("atomically changes an edited message digest and tag while same-content replay creates no event", async () => {
    const { gateway: g, input } = await setup();
    const action = {
      op: "send",
      chat_id: input.channelId,
      message_id: "edited-message",
      content: "Synthetic before",
      metadata: {},
    };
    expect(await outbound(g, "edit-send", action)).toMatchObject({
      success: true,
    });
    await runInDurableObject(g.stub, async (i, s) => {
      const restore = changedKeys(i, "2");
      const invoke = (request: string, action: unknown) =>
        Reflect.apply(Reflect.get(i, "withOperationServing"), i, [
          () =>
            Reflect.apply(Reflect.get(i, "handleOutbound"), i, [
              request,
              action,
            ]),
        ]);
      try {
        const edit = {
          op: "edit",
          chat_id: input.channelId,
          message_id: "edited-message",
          content: "Synthetic after",
          metadata: {},
        };
        expect(await invoke("edit-change", edit)).toMatchObject({
          success: true,
        });
        const row = s.storage.sql.exec(
          "SELECT content_hash,fingerprint_key_version,revision FROM messages WHERE message_id='edited-message'",
        ).one();
        const tagged = await fingerprintAtVersion(
          g.access,
          "message_content",
          edit.content,
          2,
          binding(i),
        );
        expect(row).toEqual({
          content_hash: tagged.digest,
          fingerprint_key_version: 2,
          revision: 2,
        });
        const count =
          s.storage.sql.exec("SELECT COUNT(*) AS count FROM app_events").one()
            .count;
        expect(await invoke("edit-replay", edit)).toMatchObject({
          success: true,
        });
        expect(
          s.storage.sql.exec("SELECT COUNT(*) AS count FROM app_events").one()
            .count,
        ).toBe(count);
      } finally {
        restore();
      }
    });
  });
  it("reports more than 32 retained version groups UNKNOWN without truncation", async () => {
    const { gateway: g } = await setup();
    await runInDurableObject(g.stub, (i, s) => {
      for (let version = 1; version <= 33; version++) {
        s.storage.sql.exec(
          "INSERT INTO outbound_requests(request_id,channel_id,fingerprint_hash,fingerprint_key_version,result_json,expires_at) VALUES(?,'',?,?,?,?)",
          `group-${version}`,
          "a".repeat(64),
          version,
          JSON.stringify({ success: true }),
          Date.now() + 100000,
        );
      }
      expect(i.inspectFingerprintKeyUsage(identity(g))).toMatchObject({
        state: "UNKNOWN",
        keyPurposes: null,
      });
      s.storage.sql.exec(
        "DELETE FROM outbound_requests WHERE fingerprint_key_version=33",
      );
      expect(i.inspectFingerprintKeyUsage(identity(g))).toMatchObject({
        state: "KNOWN",
      });
    });
  });
});

describe("disappearing retained comparison rows", () => {
  it.each(["present", "missing"] as const)(
    "uses the captured active writer only when its key is %s after a legacy row disappears",
    async (availability) => {
      const { gateway: g, input } = await setup();
      await g.stub.submitUserMessage(input);
      const legacy = await legacyFingerprint(
        g.access,
        "message_content",
        input.text,
      );
      await runInDurableObject(g.stub, async (i, s) => {
        s.storage.sql.exec(
          "UPDATE messages SET content_hash=?,fingerprint_key_version=0",
          legacy,
        );
        s.storage.sql.exec(
          "UPDATE user_submissions SET content_hash=?,fingerprint_key_version=0",
          legacy,
        );
        const restore = changedKeys(
          i,
          "2",
          availability === "present" ? ring : JSON.stringify({ 1: key1 }),
        );
        const original = Reflect.get(i, "fingerprint");
        let enter!: () => void, release!: () => void;
        const entered = new Promise<void>((resolve) => {
          enter = resolve;
        });
        const held = new Promise<void>((resolve) => {
          release = resolve;
        });
        let first = true;
        Reflect.set(i, "fingerprint", async (...args: unknown[]) => {
          const tagged = await Reflect.apply(original, i, args);
          if (first) {
            first = false;
            enter();
            await held;
          }
          return tagged;
        });
        const pending = i.submitUserMessage(input);
        void pending.catch(() => undefined);
        await entered;
        s.storage.sql.exec("DELETE FROM user_submissions");
        s.storage.sql.exec("DELETE FROM messages");
        s.storage.sql.exec("DELETE FROM inbound_queue");
        s.storage.sql.exec("DELETE FROM app_events");
        release();
        try {
          if (availability === "present") {
            await pending;
            expect(
              s.storage.sql.exec("SELECT fingerprint_key_version FROM messages")
                .one().fingerprint_key_version,
            ).toBe(2);
            expect(
              s.storage.sql.exec(
                "SELECT fingerprint_key_version FROM user_submissions",
              ).one().fingerprint_key_version,
            ).toBe(2);
          } else {
            await expect(pending).rejects.toThrow();
            expect(
              s.storage.sql.exec("SELECT COUNT(*) AS count FROM messages").one()
                .count,
            ).toBe(0);
            expect(
              s.storage.sql.exec(
                "SELECT COUNT(*) AS count FROM user_submissions",
              ).one().count,
            ).toBe(0);
          }
        } finally {
          release();
          Reflect.set(i, "fingerprint", original);
          restore();
        }
      });
    },
  );
});

it("writes a fresh stock message with the active tag when its old comparison message disappears", async () => {
  const { gateway: g, input } = await setup();
  const action = {
    op: "send",
    chat_id: input.channelId,
    message_id: "recreated-stock",
    content: "Synthetic recreated stock",
    metadata: {},
  };
  expect(await outbound(g, "original-stock-request", action)).toMatchObject({
    success: true,
  });
  const legacy = await legacyFingerprint(
    g.access,
    "message_content",
    action.content,
  );
  await runInDurableObject(g.stub, async (i, s) => {
    s.storage.sql.exec(
      "UPDATE messages SET content_hash=?,fingerprint_key_version=0 WHERE message_id=?",
      legacy,
      action.message_id,
    );
    const restore = changedKeys(i, "2");
    const original = Reflect.get(i, "fingerprint");
    let enter!: () => void, release!: () => void;
    const entered = new Promise<void>((resolve) => {
      enter = resolve;
    });
    const held = new Promise<void>((resolve) => {
      release = resolve;
    });
    let first = true;
    Reflect.set(i, "fingerprint", async (...args: unknown[]) => {
      const result = await Reflect.apply(original, i, args);
      if (first && args[1] === "message_content") {
        first = false;
        enter();
        await held;
      }
      return result;
    });
    const pending = Reflect.apply(Reflect.get(i, "withOperationServing"), i, [
      () =>
        Reflect.apply(Reflect.get(i, "handleOutbound"), i, [
          "new-stock-request",
          action,
        ]),
    ]) as Promise<unknown>;
    void pending.catch(() => undefined);
    await entered;
    s.storage.sql.exec(
      "DELETE FROM messages WHERE message_id=?",
      action.message_id,
    );
    release();
    try {
      expect(await pending).toMatchObject({ success: true });
      expect(
        s.storage.sql.exec(
          "SELECT fingerprint_key_version FROM messages WHERE message_id=?",
          action.message_id,
        ).one().fingerprint_key_version,
      ).toBe(2);
      expect(
        s.storage.sql.exec(
          "SELECT fingerprint_key_version FROM outbound_requests WHERE request_id='new-stock-request'",
        ).one().fingerprint_key_version,
      ).toBe(2);
    } finally {
      release();
      Reflect.set(i, "fingerprint", original);
      restore();
    }
  });
});

it("prepares the separate reply submission writer before any fresh message business write", async () => {
  const { gateway: g, input } = await setup();
  await g.stub.submitUserMessage(input);
  const deviceId = crypto.randomUUID();
  const device = await g.stub.registerDevice({ ...g.access, deviceId });
  const profile = await g.stub.putCapabilityProfile({
    ...g.access,
    deviceId,
    deviceGeneration: device.deviceGeneration,
    expectedRevision: 0,
    capabilities: ["reply_references"],
  });
  const reply = {
    ...input,
    clientMessageId: "recreated-reply",
    text: "Synthetic recreated reply",
    replyToMessageId: input.clientMessageId,
    deviceId,
    deviceGeneration: device.deviceGeneration,
    capabilityRevision: profile.capabilityRevision,
    acceptedCapabilities: [
      "typed_text_actions",
      "typed_text_events",
      "history_gaps",
      "reply_references",
    ] as const,
  };
  await g.stub.submitUserReply({
    ...reply,
    acceptedCapabilities: [...reply.acceptedCapabilities],
  });
  const legacy = await legacyFingerprint(
    g.access,
    "reply_submission",
    stable({
      type: "send_reply",
      channelId: reply.channelId,
      clientMessageId: reply.clientMessageId,
      replyToMessageId: reply.replyToMessageId,
      text: reply.text,
    }),
  );
  await runInDurableObject(g.stub, async (i, s) => {
    s.storage.sql.exec(
      "UPDATE user_submissions SET content_hash=?,fingerprint_key_version=0 WHERE client_message_id=?",
      legacy,
      reply.clientMessageId,
    );
    const restore = changedKeys(i, "2"),
      original = Reflect.get(i, "fingerprint");
    let enter!: () => void, release!: () => void;
    const entered = new Promise<void>((resolve) => {
        enter = resolve;
      }),
      held = new Promise<void>((resolve) => {
        release = resolve;
      });
    let first = true;
    Reflect.set(i, "fingerprint", async (...args: unknown[]) => {
      const tagged = await Reflect.apply(original, i, args);
      if (first && args[1] === "reply_submission") {
        first = false;
        enter();
        await held;
      }
      return tagged;
    });
    const pending = i.submitUserReply({
      ...reply,
      acceptedCapabilities: [...reply.acceptedCapabilities],
    });
    void pending.catch(() => undefined);
    await entered;
    s.storage.sql.exec(
      "DELETE FROM user_submissions WHERE client_message_id=?",
      reply.clientMessageId,
    );
    s.storage.sql.exec(
      "DELETE FROM messages WHERE message_id=?",
      reply.clientMessageId,
    );
    s.storage.sql.exec(
      "DELETE FROM inbound_queue WHERE client_message_id=?",
      reply.clientMessageId,
    );
    release();
    try {
      await pending;
      expect(
        s.storage.sql.exec(
          "SELECT fingerprint_key_version FROM messages WHERE message_id=?",
          reply.clientMessageId,
        ).one().fingerprint_key_version,
      ).toBe(2);
      expect(
        s.storage.sql.exec(
          "SELECT fingerprint_key_version FROM user_submissions WHERE client_message_id=?",
          reply.clientMessageId,
        ).one().fingerprint_key_version,
      ).toBe(2);
      expect(
        s.storage.sql.exec("SELECT COUNT(*) AS count FROM messages").one()
          .count,
      ).toBe(2);
    } finally {
      release();
      Reflect.set(i, "fingerprint", original);
      restore();
    }
  });
});
