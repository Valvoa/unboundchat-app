// SPDX-License-Identifier: MIT
import { setPaidCloudPlan } from "./cloud-grant-fixture";
import { connectStockFixtureHermes, fixtureClientIp } from "./stock-fixture";
import { env, listDurableObjectIds, runInDurableObject, SELF } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { fixedBaseV2Capabilities } from "../src/app-protocol";
import { createDescriptorFrame } from "../src/protocol";
import { enrollOnGateway as enrollGateway } from "./cloud-mode-fixture";
import { conversationCapabilities } from "./conversation-fixture";
import {
  connectHermes,
  enrollGateway as enrollOffGateway,
  type EnrolledGateway,
  qualifyMediaGateway,
} from "./helpers";
import {
  MAX_CHANNELS_PER_GATEWAY,
  MAX_DEVICE_RECORDS_PER_GATEWAY,
  MAX_DEVICES_PER_GATEWAY,
  MAX_USER_SUBMISSIONS,
} from "../src/limits";

async function reserve(accountId: string) {
  const account = env.RELAY_ACCOUNT.getByName(accountId);
  const tokenDoId = env.ENROLLMENT_TOKEN.newUniqueId().toString();
  const tokenGeneration = crypto.randomUUID();
  for (let attempt = 0; attempt < 3; attempt += 1) {
    const result = await account.reserveEnrollment({
      accountId,
      tokenDoId,
      tokenGeneration,
      expiresInSeconds: 300,
      observedLifecycle: await account.getIssuanceLifecycle(accountId),
    });
    if (!result.ok && result.code === "account_lifecycle_changed") continue;
    return result;
  }
  throw new Error("test_account_lifecycle_did_not_settle");
}

describe("exact quotas and rate windows", () => {
  it("atomically caps pending enrollment slots at three", async () => {
    const accountId = crypto.randomUUID();
    const account = env.RELAY_ACCOUNT.getByName(accountId);
    const attempts = await Promise.all(
      Array.from({ length: 12 }, () =>
        reserve(accountId),
      ),
    );
    expect(attempts.filter((result) => result.ok)).toHaveLength(3);
    expect(
      attempts.filter(
        (result) => !result.ok && result.code === "pending_enrollment_quota_exceeded",
      ),
    ).toHaveLength(9);
    expect(await account.inspect(accountId)).toMatchObject({ pending: 3 });
  });

  it("allows one Free gateway and rejects the second without allocating a token", async () => {
    const accountId = crypto.randomUUID();
    for (let index = 0; index < 1; index += 1) {
      await enrollGateway(accountId, `gw-account-limit-${index}-${crypto.randomUUID()}`);
    }
    const before = await env.RELAY_ACCOUNT.getByName(accountId).inspect(accountId);
    const beforeTokenIds = (await listDurableObjectIds(env.ENROLLMENT_TOKEN))
      .map(String)
      .sort();
    expect(before).toMatchObject({ gateways: 1, pending: 0 });
    const response = await SELF.fetch(
      "https://relay.test/v1/relay/enrollment-tokens",
      {
        method: "POST",
        headers: {
          authorization: `Bearer test-account:${accountId}`,
          "content-type": "application/json",
        },
        body: "{}",
      },
    );
    expect(response.status).toBe(429);
    await expect(response.json()).resolves.toEqual({ error: "cloud_binding_quota_exceeded" });
    expect(await env.RELAY_ACCOUNT.getByName(accountId).inspect(accountId)).toEqual(
      before,
    );
    expect(
      (await listDurableObjectIds(env.ENROLLMENT_TOKEN)).map(String).sort(),
    ).toEqual(beforeTokenIds);
  });

  it("allows five enrollment issues per hour and isolates accounts", async () => {
    const accountId = crypto.randomUUID();
    const account = env.RELAY_ACCOUNT.getByName(accountId);
    for (let index = 0; index < 5; index += 1) {
      const result = await reserve(accountId);
      expect(result.ok).toBe(true);
      if (!result.ok) throw new Error("unexpected_rate_rejection");
      await account.cancelReservation(result);
    }
    const limited = await reserve(accountId);
    expect(limited).toMatchObject({ ok: false, code: "rate_limited" });

    const independentId = crypto.randomUUID();
    await expect(
      reserve(independentId),
    ).resolves.toMatchObject({ ok: true });
  });

  it("caps concurrent channels at 32 and hard deletion frees one slot", async () => {
    const gateway = await enrollGateway();
    const attempts = await Promise.allSettled(
      Array.from({ length: 40 }, (_, index) =>
        gateway.stub.createChannel({
          ...gateway.access,
          displayName: `Channel ${index}`,
        }),
      ),
    );
    expect(attempts.filter((result) => result.status === "fulfilled")).toHaveLength(32);
    const channels = await gateway.stub.listChannels(gateway.access);
    expect(channels).toHaveLength(32);
    expect(
      await gateway.stub.deleteChannel({
        ...gateway.access,
        channelId: channels[0]?.channelId ?? "",
      }),
    ).toBe(true);
    await expect(
      gateway.stub.createChannel({
        ...gateway.access,
        displayName: "Freed slot",
      }),
    ).resolves.toMatchObject({ displayName: "Freed slot" });
  });

  it("caps devices at ten under concurrency", async () => {
    const gateway = await enrollGateway();
    await setPaidCloudPlan(gateway.stub);
    const attempts = await Promise.allSettled(
      Array.from({ length: 15 }, () =>
        gateway.stub.registerDevice({
          ...gateway.access,
          deviceId: crypto.randomUUID(),
        }),
      ),
    );
    expect(attempts.filter((result) => result.status === "fulfilled")).toHaveLength(10);
    expect((await gateway.stub.getStatus(gateway.access)).deviceCount).toBe(10);
  });

  it("bounds retained device IDs while allowing an existing ID to reactivate", async () => {
    const gateway = await enrollGateway();
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `WITH RECURSIVE numbers(value) AS (
           SELECT 1 UNION ALL SELECT value + 1 FROM numbers WHERE value < ?
         ) INSERT INTO devices
           (device_id, created_at, expires_at, revoked_at, last_ack_cursor, revision)
         SELECT '00000000-0000-4000-8000-' || printf('%012d', value),
                ?, ?, ?, 0, 1 FROM numbers`,
        MAX_DEVICE_RECORDS_PER_GATEWAY,
        Date.now(),
        Date.now() + 60_000,
        Date.now(),
      );
    });
    await expectRpcError(
      gateway.stub.registerDevice({
        ...gateway.access,
        deviceId: crypto.randomUUID(),
      }),
      "device_record_quota_exceeded",
    );
    await expect(
      gateway.stub.registerDevice({
        ...gateway.access,
        deviceId: "00000000-0000-4000-8000-000000000001",
      }),
    ).resolves.toMatchObject({
      deviceId: "00000000-0000-4000-8000-000000000001",
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>("SELECT COUNT(*) AS count FROM devices")
          .one().count,
      ).toBe(MAX_DEVICE_RECORDS_PER_GATEWAY);
    });
  });

  it(
    "caps a channel user-to-Hermes queue at64 under a boundary race",
    async () => {
      const gateway = await enrollGateway();
      const channel = await gateway.stub.createChannel({
        ...gateway.access,
        displayName: "Queue",
      });
      // Explicit foreground actor for this new submission; no historical authority is adopted.
      const submittingDeviceId = crypto.randomUUID();
      await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });

      for (let index = 0; index < 63; index += 1) {
        await gateway.stub.submitUserMessage({
          ...gateway.access,
          channelId: channel.channelId,
          clientMessageId: `queued-${index}`,
          text: "x",
        });
      }
      const boundary = await Promise.allSettled([
        gateway.stub.submitUserMessage({
          ...gateway.access,
          channelId: channel.channelId,
          clientMessageId: "boundary-a",
          text: "x",
        }),
        gateway.stub.submitUserMessage({
          ...gateway.access,
          channelId: channel.channelId,
          clientMessageId: "boundary-b",
          text: "x",
        }),
      ]);
      expect(boundary.filter((result) => result.status === "fulfilled")).toHaveLength(1);
      expect((await gateway.stub.getStatus(gateway.access)).queuedMessageCount).toBe(
        64,
      );
    },
    30_000,
  );

  it("caps durable app idempotency rows before creating content", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Idempotency",
    });
    // Explicit foreground actor for this new submission; no historical authority is adopted.
    const submittingDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });

    await gateway.stub.testSetRetainedReceiptLimit(MAX_USER_SUBMISSIONS);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `WITH RECURSIVE numbers(value) AS (
           SELECT 1 UNION ALL SELECT value + 1 FROM numbers WHERE value < ?
         ) INSERT INTO user_submissions
           (channel_id, client_message_id, content_hash, buffer_id, event_id,
            event_sequence, expires_at)
         SELECT ?, 'seed-' || value, 'hash', 'buffer-' || value,
                'event-' || value, -value, ? FROM numbers`,
        MAX_USER_SUBMISSIONS - 1,
        channel.channelId,
        Date.now() + 60_000,
      );
    });
    await expect(gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "idempotency-boundary",
      text: "accepted",
    })).resolves.toMatchObject({ messageId: "idempotency-boundary" });
    await expectRpcError(
      gateway.stub.submitUserMessage({
        ...gateway.access,
        channelId: channel.channelId,
        clientMessageId: "idempotency-over",
        text: "rejected",
      }),
      "idempotency_quota_exceeded",
    );
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM user_submissions",
          )
          .one().count,
      ).toBe(MAX_USER_SUBMISSIONS);
      expect(
        state.storage.sql
          .exec<{ count: number }>("SELECT COUNT(*) AS count FROM app_events")
          .one().count,
      ).toBe(1);
    });
  });

  it("shares the logical allowance with media cancellation tombstones", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Combined quota",
    });
    await gateway.stub.testSetRetainedReceiptLimit(MAX_USER_SUBMISSIONS);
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
      capabilities: ["private_media"],
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `WITH RECURSIVE numbers(value) AS (
           SELECT 1 UNION ALL SELECT value + 1 FROM numbers WHERE value < ?
         ) INSERT INTO user_submissions
           (channel_id, client_message_id, content_hash, buffer_id, event_id,
            event_sequence, expires_at)
         SELECT ?, 'combined-seed-' || value, 'hash', 'buffer-' || value,
                'event-' || value, -value, ? FROM numbers`,
        MAX_USER_SUBMISSIONS,
        channel.channelId,
        Date.now() + 60_000,
      );
    });

    await expectRpcError(
      gateway.stub.cancelMediaAction({
        ...gateway.access,
        deviceId,
        deviceGeneration: device.deviceGeneration,
        capabilityRevision: profile.capabilityRevision,
        acceptedCapabilities: [
          "typed_text_actions",
          "typed_text_events",
          "history_gaps",
          "private_media",
        ],
        mediaActionId: crypto.randomUUID(),
      }),
      "idempotency_quota_exceeded",
    );
  });

  it("applies one mixed allowance to every fresh app action", async () => {
    const gateway = await enrollGateway();
    await qualifyMediaGateway(gateway);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Mixed logical actions",
    });
    await gateway.stub.testSetRetainedReceiptLimit(MAX_USER_SUBMISSIONS+1);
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
      capabilities: [
        "interactive_prompts",
        "live_stop",
        "private_media",
        "reply_references",
      ],
    });
    const admission = {
      deviceId,
      deviceGeneration: device.deviceGeneration,
      capabilityRevision: profile.capabilityRevision,
      acceptedCapabilities: [
        ...fixedBaseV2Capabilities,
        "interactive_prompts" as const,
        "live_stop" as const,
        "private_media" as const,
        "reply_references" as const,
      ],
    };
    const hermes = await connectStockFixtureHermes(gateway);
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    expect(await hermes.next()).toEqual(createDescriptorFrame("linked", true));

    const warmId = crypto.randomUUID();
    const warm = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: warmId,
      text: "logical receipt",
    });
    const warmFrame = await hermes.next() as {
      bufferId: string;
      event: { source: { user_id: string } };
    };
    hermes.send({ type: "inbound_ack", bufferId: warmFrame.bufferId });

    const promptId = "a1b2c3.23300001";
    hermes.send({
      type: "outbound",
      requestId: "23323323323323323323323323323323",
      action: {
        op: "prompt",
        chat_id: channel.channelId,
        content: "Quota prompt",
        prompt_kind: "approval",
        prompt_id: promptId,
        options: [
          { id: "once", label: "Allow Once", style: "primary" },
          { id: "deny", label: "Deny", style: "danger" },
        ],
        reply_to: null,
        metadata: { user_id: warmFrame.event.source.user_id },
      },
    });
    const prompt = await hermes.next() as {
      result: { success: boolean; message_id: string };
    };
    expect(prompt.result.success).toBe(true);

    const tombstoneId = crypto.randomUUID();
    await expect(gateway.stub.cancelMediaAction({
      ...gateway.access,
      ...admission,
      mediaActionId: tombstoneId,
    })).resolves.toBe("cancelled");
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `WITH RECURSIVE numbers(value) AS (
           SELECT 1 UNION ALL SELECT value + 1 FROM numbers WHERE value < ?
         ) INSERT INTO user_submissions
           (channel_id,client_message_id,content_hash,buffer_id,event_id,
            event_sequence,expires_at)
         SELECT ?,'mixed-seed-' || value,'hash','buffer-' || value,
                'event-' || value,-value,? FROM numbers`,
        MAX_USER_SUBMISSIONS - 2,
        channel.channelId,
        Date.now() + 60_000,
      );
    });

    await expect(gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: warmId,
      text: "logical receipt",
    })).resolves.toEqual(warm);
    await expect(gateway.stub.cancelMediaAction({
      ...gateway.access,
      ...admission,
      mediaActionId: tombstoneId,
    })).resolves.toBe("cancelled");
    await expectRpcError(gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: warmId,
      text: "conflicting replay",
    }), "idempotency_conflict");
    await expectRpcError(gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: crypto.randomUUID(),
      text: "fresh text",
    }), "idempotency_quota_exceeded");
    await expectRpcError(gateway.stub.submitUserReply({
      ...gateway.access,
      ...admission,
      channelId: channel.channelId,
      clientMessageId: crypto.randomUUID(),
      replyToMessageId: warmId,
      text: "fresh reply",
    }), "idempotency_quota_exceeded");
    await expectRpcError(gateway.stub.submitPromptAnswer({
      ...gateway.access,
      ...admission,
      type: "answer_prompt",
      channelId: channel.channelId,
      answerId: crypto.randomUUID(),
      promptMessageId: prompt.result.message_id,
      promptId,
      optionId: "once",
    }), "idempotency_quota_exceeded");
    await expectRpcError(gateway.stub.requestLiveStop({
      ...gateway.access,
      ...admission,
      type: "stop_run",
      channelId: channel.channelId,
      clientActionId: crypto.randomUUID(),
    }), "idempotency_quota_exceeded");

    const body = new TextEncoder().encode("body must stay untouched");
    const digest = Array.from(
      new Uint8Array(await crypto.subtle.digest("SHA-256", body)),
      (byte) => byte.toString(16).padStart(2, "0"),
    ).join("");
    await expectRpcError(gateway.stub.uploadAppMedia({
      ...gateway.access,
      ...admission,
      media: {
        mediaActionId: crypto.randomUUID(),
        clientMessageId: crypto.randomUUID(),
        channelId: channel.channelId,
        mediaKind: "document",
        mime: "application/octet-stream",
        filename: "fresh.bin",
        size: body.byteLength,
        declaredSha256: digest,
      },
      body: untouchedBody(body, () => undefined),
    }), "idempotency_quota_exceeded");

    await expectRpcError(gateway.stub.uploadStockMedia({
      ...gateway.access,
      media: {
        mime: "application/octet-stream",
        filename: "stock.bin",
        size: body.byteLength,
      },
      body: untouchedBody(body, () => undefined),
    }), "media_quota_exceeded");

    await runInDurableObject(gateway.stub, async (instance) => {
      let appPulls = 0;
      await expectRpcError(instance.uploadAppMedia({
        ...gateway.access,
        ...admission,
        media: {
          mediaActionId: crypto.randomUUID(),
          clientMessageId: crypto.randomUUID(),
          channelId: channel.channelId,
          mediaKind: "document",
          mime: "application/octet-stream",
          filename: "local-fresh.bin",
          size: body.byteLength,
          declaredSha256: digest,
        },
        body: untouchedBody(body, () => appPulls += 1),
      }), "idempotency_quota_exceeded");
      expect(appPulls).toBe(0);

      let stockPulls = 0;
      await expectRpcError(instance.uploadStockMedia({
        ...gateway.access,
        media: {
          mime: "application/octet-stream",
          filename: "local-stock.bin",
          size: body.byteLength,
        },
        body: untouchedBody(body, () => stockPulls += 1),
      }), "media_quota_exceeded");
      expect(stockPulls).toBe(0);
    });

    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM app_prompt_answers",
      ).one().count).toBe(0);
      expect(state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM app_control_actions",
      ).one().count).toBe(0);
      expect(state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM media_actions",
      ).one().count).toBe(1);
    });
    hermes.close();
  }, 15_000);
});

describe("v3 quota refusals", () => {
  function appPost(
    gateway: EnrolledGateway,
    path: string,
    query: string,
    body: Record<string, unknown>,
  ): Promise<Response> {
    return SELF.fetch(
      `https://relay.test/v1/relay/gateways/${gateway.gatewayId}/${path}${query}`,
      {
        method: "POST",
        headers: {
          authorization: `Bearer test-account:${gateway.accountId}`,
          "cf-connecting-ip": fixtureClientIp(gateway.accountId),
          "content-type": "application/json",
        },
        body: JSON.stringify(body),
      },
    );
  }
  const v3 = `?protocolVersion=3&accept=${conversationCapabilities.join(",")}`;
  const registerV3 = (gateway: EnrolledGateway) =>
    appPost(gateway, "devices", v3, { deviceId: crypto.randomUUID() });

  it("asks a v3 app to wait five minutes on every device-count quota", async () => {
    const simple = await enrollOffGateway();
    for (let index = 0; index < MAX_DEVICES_PER_GATEWAY; index += 1) {
      await simple.stub.registerDevice({
        ...simple.access,
        deviceId: crypto.randomUUID(),
      });
    }
    const overActive = await registerV3(simple);
    expect(overActive.status).toBe(429);
    expect(overActive.headers.get("retry-after")).toBe("300");
    await expect(overActive.json()).resolves.toEqual({
      error: "device_quota_exceeded",
    });
    // The installed v1 contract stays a header-less 409.
    const legacy = await appPost(simple, "devices", "", {
      deviceId: crypto.randomUUID(),
    });
    expect(legacy.status).toBe(409);
    expect(legacy.headers.get("retry-after")).toBeNull();
    await expect(legacy.json()).resolves.toEqual({
      error: "device_quota_exceeded",
    });

    const records = await enrollOffGateway();
    await runInDurableObject(records.stub, (_instance, state) => {
      state.storage.sql.exec(
        `WITH RECURSIVE numbers(value) AS (
           SELECT 1 UNION ALL SELECT value + 1 FROM numbers WHERE value < ?
         ) INSERT INTO devices
           (device_id, created_at, expires_at, revoked_at, last_ack_cursor, revision)
         SELECT '00000000-0000-4000-8000-' || printf('%012d', value),
                ?, ?, ?, 0, 1 FROM numbers`,
        MAX_DEVICE_RECORDS_PER_GATEWAY,
        Date.now(),
        Date.now() + 60_000,
        Date.now(),
      );
    });
    const overRecords = await registerV3(records);
    expect(overRecords.status).toBe(429);
    expect(overRecords.headers.get("retry-after")).toBe("300");
    await expect(overRecords.json()).resolves.toEqual({
      error: "device_record_quota_exceeded",
    });

    const free = await enrollGateway();
    for (let index = 0; index < 2; index += 1) {
      expect((await registerV3(free)).status).toBe(201);
    }
    const overPlan = await registerV3(free);
    expect(overPlan.status).toBe(429);
    expect(overPlan.headers.get("retry-after")).toBe("300");
    await expect(overPlan.json()).resolves.toEqual({
      error: "cloud_device_quota_exceeded",
    });
  });

  it("keeps other v3 quotas a header-less 429 so a user's own action is never held", async () => {
    const gateway = await enrollOffGateway();
    for (let index = 0; index < MAX_CHANNELS_PER_GATEWAY; index += 1) {
      await gateway.stub.createChannel({
        ...gateway.access,
        displayName: `Channel ${index}`,
      });
    }
    const response = await appPost(gateway, "channels", v3, {
      displayName: "One too many",
    });
    expect(response.status).toBe(429);
    expect(response.headers.get("retry-after")).toBeNull();
    await expect(response.json()).resolves.toEqual({
      error: "channel_quota_exceeded",
    });
  });
});

function untouchedBody(
  value: Uint8Array,
  pulled: () => void,
): ReadableStream<Uint8Array> {
  return new ReadableStream({
    pull(controller) {
      pulled();
      controller.enqueue(value);
      controller.close();
    },
  }, { highWaterMark: 0 });
}

async function expectRpcError(
  promise: PromiseLike<unknown>,
  expectedMessage: string,
): Promise<void> {
  let caught: unknown;
  try {
    await promise;
  } catch (error) {
    caught = error;
  }
  expect(caught).toMatchObject({ message: expectedMessage });
}
