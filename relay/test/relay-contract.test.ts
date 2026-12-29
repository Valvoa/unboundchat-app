// SPDX-License-Identifier: MIT

import { connectStockFixtureHermes } from "./stock-fixture";
import { UNBOUNDCHAT_PLATFORM_HINT } from "../src/presentation-hint";
import { env, evictDurableObject, runInDurableObject } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { signInternalProof, signRichInternalProof } from "../src/crypto";
import { connectHermes, enrollGateway, SocketDriver } from "./helpers";

describe("stock Hermes relay contract", () => {
  it("handshakes, isolates three channels, and drains only after ordered acks", async () => {
    const gateway = await enrollGateway();
    await gateway.stub.testSetNewHermesConnectionDescriptorProfile("rich");
    const channels = await Promise.all(
      ["General", "Accountant", "News"].map((displayName) =>
        gateway.stub.createChannel({ ...gateway.access, displayName }),
      ),
    );
    for (const channel of channels) {
      expect(channel.channelId).toMatch(
        /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/,
      );
    }
    const fourth = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Fourth",
    });
    expect(fourth.channelId).not.toBe(channels[0]?.channelId);
    expect(await gateway.stub.listChannels(gateway.access)).toHaveLength(4);

    const submittingDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });
    const submissions = [];
    for (let index = 0; index < channels.length; index += 1) {
      const channel = channels[index];
      if (channel === undefined) throw new Error("missing_test_channel");
      submissions.push(
        await gateway.stub.submitUserMessage({
          ...gateway.access,
          channelId: channel.channelId,
          clientMessageId: `client-${index + 1}`,
          text: `private text ${index + 1}`,
        }),
      );
    }

    const firstSocket = await connectStockFixtureHermes(gateway);
    firstSocket.socket.send("{malformed}\n");
    firstSocket.send({ type: "hello", platform: "relay", botId: "" });
    expect(await firstSocket.next()).toEqual({
      type: "descriptor",
      descriptor: {
        contract_version: 1,
        platform: "relay",
        label: "UnboundChat",
        max_message_length: 4096,
        supports_draft_streaming: false,
        supports_edit: true,
        supports_threads: false,
        markdown_dialect: "markdown",
        platform_hint: UNBOUNDCHAT_PLATFORM_HINT,
        supports_block_formatting: true,
        len_unit: "chars",
        pii_safe: false,
        supported_ops: [
          "send",
          "edit",
          "typing",
          "react",
          "follow_up",
          "get_chat_info",
        ],
      },
    });
    const firstInbound = await firstSocket.next();
    if (firstInbound === null || typeof firstInbound !== "object") throw new Error("fixture_inbound_missing");
    expect(firstInbound).not.toHaveProperty("transferAuthority");
    expect(firstInbound).toMatchObject({
      type: "inbound",
      bufferId: submissions[0]?.bufferId,
      event: {
        text: "private text 1",
        message_id: "client-1",
        source: { chat_id: channels[0]?.channelId, chat_name: "General" },
      },
    });
    firstSocket.send({ type: "hello", platform: "relay", botId: "" });
    expect(await firstSocket.next()).toMatchObject({ type: "descriptor" });
    await expect(firstSocket.next(100)).rejects.toThrow("websocket_frame_timeout");
    firstSocket.send({ type: "inbound_ack", bufferId: "wrong-buffer" });
    firstSocket.close();

    const replaySocket = await connectStockFixtureHermes(gateway);
    replaySocket.send({ type: "hello", platform: "relay", botId: "" });
    await replaySocket.next();
    const replayInbound = await replaySocket.next();
    if (replayInbound === null || typeof replayInbound !== "object") throw new Error("fixture_inbound_missing");
    expect(replayInbound).toEqual(firstInbound);

    for (let index = 0; index < submissions.length; index += 1) {
      const submission = submissions[index];
      if (submission === undefined) throw new Error("missing_test_submission");
      replaySocket.send({ type: "inbound_ack", bufferId: submission.bufferId });
      if (index + 1 < submissions.length) {
        expect(await replaySocket.next()).toMatchObject({
          type: "inbound",
          bufferId: submissions[index + 1]?.bufferId,
          event: { source: { chat_id: channels[index + 1]?.channelId } },
        });
      }
    }

    const duplicate = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channels[0]?.channelId ?? "",
      clientMessageId: "client-1",
      text: "private text 1",
    });
    expect(duplicate).toEqual(submissions[0]);

    const fresh = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channels[0]?.channelId ?? "",
      clientMessageId: "client-4",
      text: "fresh after acks",
    });
    expect(await replaySocket.next()).toMatchObject({
      type: "inbound",
      bufferId: fresh.bufferId,
      event: { message_id: "client-4", source: { chat_id: channels[0]?.channelId } },
    });
    replaySocket.send({ type: "inbound_ack", bufferId: fresh.bufferId });
    const events = await gateway.stub.readEvents({
      ...gateway.access,
      afterCursor: 0,
    });
    expect(events.events.map((event) => event.messageId)).toEqual([
      "client-1",
      "client-2",
      "client-3",
      "client-4",
    ]);

    replaySocket.send({ type: "going_idle" });
    expect(await replaySocket.next()).toEqual({ type: "going_idle_ack" });
    replaySocket.close();
  });

  it("maps all stock outbound actions and returns ordered app events", async () => {
    const gateway = await enrollGateway();
    await gateway.stub.testSetNewHermesConnectionDescriptorProfile("rich");
    const first = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "General",
    });
    const second = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "News",
    });
    const appDeviceId = "44444444-4444-4444-8444-444444444444";
    await gateway.stub.registerDevice({
      ...gateway.access,
      deviceId: appDeviceId,
    });
    const expiresAt = Math.floor(Date.now() / 1_000) + 30;
    const internalProof = await signInternalProof({
      ...gateway.access,
      deviceId: appDeviceId,
      method: "GET",
      path: "/v1/live-internal",
      expiresAt,
    }, env);
    const appResponse = await gateway.stub.fetch(
      "https://gateway.test/v1/live-internal",
      {
      headers: {
        upgrade: "websocket",
        "x-unbound-account-id": gateway.accountId,
        "x-unbound-account-generation": gateway.access.accountGeneration,
        "x-unbound-gateway-id": gateway.gatewayId,
        "x-unbound-gateway-generation": gateway.access.gatewayGeneration,
        "x-unbound-device-id": appDeviceId,
        "x-unbound-relay-internal-expires": String(expiresAt),
        "x-unbound-relay-internal-proof": internalProof,
      },
      },
    );
    if (appResponse.webSocket === null) throw new Error("app_socket_missing");
    appResponse.webSocket.accept();
    const app = new SocketDriver(appResponse.webSocket);

    const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    await hermes.next();

    hermes.send({
      type: "outbound",
      requestId: "request-send",
      action: { op: "send", chat_id: first.channelId, content: "model answer" },
    });
    const sendResult = (await hermes.next()) as {
      type: string;
      requestId: string;
      result: { success: boolean; message_id: string };
    };
    expect(sendResult).toMatchObject({
      type: "outbound_result",
      requestId: "request-send",
      result: { success: true, message_id: "request-send" },
    });
    expect(await app.next()).toMatchObject({
      type: "event",
      event: { type: "message_created", channelId: first.channelId },
    });

    hermes.send({
      type: "outbound",
      requestId: "request-send",
      action: { op: "send", chat_id: first.channelId, content: "model answer" },
    });
    expect(await hermes.next()).toEqual(sendResult);

    hermes.send({
      type: "outbound",
      requestId: "request-edit",
      action: {
        op: "edit",
        chat_id: first.channelId,
        message_id: sendResult.result.message_id,
        content: "edited answer",
      },
    });
    expect(await hermes.next()).toMatchObject({
      requestId: "request-edit",
      result: { success: true, message_id: "request-send" },
    });
    await app.next();

    hermes.send({
      type: "outbound",
      requestId: "request-edit-retry",
      action: {
        op: "edit",
        chat_id: first.channelId,
        message_id: sendResult.result.message_id,
        content: "edited answer",
      },
    });
    expect(await hermes.next()).toMatchObject({
      requestId: "request-edit-retry",
      result: { success: true, message_id: "request-send" },
    });

    hermes.send({
      type: "outbound",
      requestId: "request-follow",
      action: {
        op: "follow_up",
        session_key: `agent:main:relay:dm:${second.channelId}`,
        kind: "relay.follow_up",
        content: "news update",
        metadata: {},
      },
    });
    expect(await hermes.next()).toMatchObject({
      requestId: "request-follow",
      result: { success: true, message_id: "request-follow" },
    });
    await app.next();

    hermes.send({
      type: "outbound",
      requestId: "request-info",
      action: { op: "get_chat_info", chat_id: second.channelId },
    });
    expect(await hermes.next()).toEqual({
      type: "outbound_result",
      requestId: "request-info",
      result: { success: true, chat_info: { name: "News", type: "dm" } },
    });

    hermes.send({
      type: "outbound",
      requestId: "request-typing",
      action: { op: "typing", chat_id: first.channelId },
    });
    expect(await hermes.next()).toMatchObject({
      requestId: "request-typing",
      result: { success: true },
    });
    expect(await app.next()).toEqual({
      type: "live",
      event: { type: "typing", channelId: first.channelId },
    });

    for (const [requestId, action] of [
      ["request-cross-edit", { op: "edit", chat_id: second.channelId, message_id: "request-send", content: "steal" }],
      ["request-unknown", { op: "delete", chat_id: first.channelId }],
      ["request-missing", { op: "send", chat_id: "unknown", content: "no" }],
    ] as const) {
      hermes.send({ type: "outbound", requestId, action });
      expect(await hermes.next()).toMatchObject({
        requestId,
        result: { success: false, error: "Action rejected" },
      });
    }

    hermes.send({
      type: "outbound",
      requestId: "request-send",
      action: { op: "send", chat_id: second.channelId, content: "conflict" },
    });
    expect(await hermes.next()).toMatchObject({
      requestId: "request-send",
      result: { success: false, error: "Action rejected" },
    });

    const page = await gateway.stub.readEvents({
      ...gateway.access,
      afterCursor: 0,
      limit: 10,
    });
    expect(page.events.map((event) => [event.type, event.channelId, event.content])).toEqual([
      ["message_created", first.channelId, "model answer"],
      ["message_edited", first.channelId, "edited answer"],
      ["message_created", second.channelId, "news update"],
    ]);
    expect(page.events.map((event) => event.sequence)).toEqual([1, 2, 3]);
    expect(page.events.every((event) => Number.isSafeInteger(event.createdAt))).toBe(
      true,
    );
    expect(
      await gateway.stub.readPushDispatches(gateway.access),
    ).toHaveLength(2); // Creation hints only; the edit is silent.
    app.close();
    hermes.close();
  });

  it("accepts only stock text-send preview hints and delivery metadata", async () => {
    const gateway = await enrollGateway();
    await gateway.stub.testSetNewHermesConnectionDescriptorProfile("rich");
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Stock final reply DM",
    });
    // Explicit foreground actor for this new submission; no historical authority is adopted.
    const submittingDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });
    const inbound = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "stock-final-dm-owner",
      text: "owner message",
    });
    const hermes = await connectStockFixtureHermes(gateway);
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    await hermes.next();
    const delivered = await hermes.next() as {
      bufferId: string;
      event: { source: { user_id: string } };
    };
    expect(delivered.bufferId).toBe(inbound.bufferId);
    hermes.send({ type: "inbound_ack", bufferId: inbound.bufferId });

    const ownerMetadata = {
      user_id: delivered.event.source.user_id,
    };
    hermes.send({
      type: "outbound",
      requestId: "stock-preview-dm-send",
      action: {
        op: "send",
        chat_id: channel.channelId,
        content: "stock preview answer",
        reply_to: "stock-final-dm-owner",
        metadata: {
          ...ownerMetadata,
          expect_edits: true,
          reply_to_message_id: "stock-final-dm-owner",
        },
      },
    });
    expect(await hermes.next()).toMatchObject({
      requestId: "stock-preview-dm-send",
      result: { success: true, message_id: "stock-preview-dm-send" },
    });

    const notifyMetadata = {
      user_id: delivered.event.source.user_id,
      notify: true,
    };
    hermes.send({
      type: "outbound",
      requestId: "stock-final-dm-send",
      action: {
        op: "send",
        chat_id: channel.channelId,
        content: "stock final answer",
        metadata: notifyMetadata,
      },
    });
    expect(await hermes.next()).toMatchObject({
      requestId: "stock-final-dm-send",
      result: { success: true, message_id: "stock-final-dm-send" },
    });

    hermes.send({
      type: "outbound",
      requestId: "stock-final-dm-edit",
      action: {
        op: "edit",
        chat_id: channel.channelId,
        message_id: "stock-final-dm-send",
        content: "stock final answer edited",
        metadata: notifyMetadata,
      },
    });
    expect(await hermes.next()).toMatchObject({
      requestId: "stock-final-dm-edit",
      result: { success: true, message_id: "stock-final-dm-send" },
    });
    expect(
      await gateway.stub.testReadMessageContent({
        access: gateway.access,
        channelId: channel.channelId,
        messageId: "stock-final-dm-send",
      }),
    ).toBe("stock final answer edited");

    for (const [requestId, action] of [
      [
        "stock-preview-string-hint",
        {
          op: "send",
          chat_id: channel.channelId,
          content: "string hints are not stock",
          metadata: { ...ownerMetadata, expect_edits: "true" },
        },
      ],
      [
        "stock-preview-edit-hint",
        {
          op: "edit",
          chat_id: channel.channelId,
          message_id: "stock-preview-dm-send",
          content: "edit cannot claim a preview hint",
          metadata: { ...ownerMetadata, expect_edits: true },
        },
      ],
      [
        "stock-preview-invalid-reply-hint",
        {
          op: "send",
          chat_id: channel.channelId,
          content: "invalid reply hint",
          metadata: {
            ...ownerMetadata,
            expect_edits: true,
            reply_to_message_id: 7,
          },
        },
      ],
      [
        "stock-preview-edit-reply-hint",
        {
          op: "edit",
          chat_id: channel.channelId,
          message_id: "stock-preview-dm-send",
          content: "edit cannot claim a reply hint",
          metadata: {
            ...ownerMetadata,
            reply_to_message_id: "stock-final-dm-owner",
          },
        },
      ],
      [
        "stock-preview-typing-hint",
        {
          op: "typing",
          chat_id: channel.channelId,
          metadata: { ...ownerMetadata, expect_edits: true },
        },
      ],
      [
        "stock-preview-wrong-owner",
        {
          op: "send",
          chat_id: channel.channelId,
          content: "wrong owner",
          metadata: { user_id: "wrong-owner", expect_edits: true },
        },
      ],
      [
        "stock-preview-wrong-thread",
        {
          op: "send",
          chat_id: channel.channelId,
          content: "wrong thread",
          metadata: {
            ...ownerMetadata,
            thread_id: crypto.randomUUID(),
            expect_edits: true,
          },
        },
      ],
      [
        "stock-preview-unknown-field",
        {
          op: "send",
          chat_id: channel.channelId,
          content: "unknown field",
          metadata: { ...ownerMetadata, expect_edits: true, style: "draft" },
        },
      ],
    ] as const) {
      hermes.send({ type: "outbound", requestId, action });
      expect(await hermes.next()).toEqual({
        type: "outbound_result",
        requestId,
        result: { success: false, error: "Action rejected" },
      });
    }
    hermes.close();
  });

  it("accepts bounded unsplit stock final sends and edits", async () => {
    const gateway = await enrollGateway();
    await gateway.stub.testSetNewHermesConnectionDescriptorProfile("rich");
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Long stock final reply",
    });
    const deviceId = crypto.randomUUID();
    const device = await gateway.stub.registerDevice({
      ...gateway.access,
      deviceId,
    });
    const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    await hermes.next();

    const initial = "😀".repeat(4_500);
    expect(initial.length).toBe(9_000);
    hermes.send({
      type: "outbound",
      requestId: "stock-long-final-send",
      action: {
        op: "send",
        chat_id: channel.channelId,
        content: initial,
        metadata: { notify: true, job_id: "stock-long-job" },
      },
    });
    expect(await hermes.next()).toEqual({
      type: "outbound_result",
      requestId: "stock-long-final-send",
      result: { success: true, message_id: "stock-long-final-send" },
    });

    const edited = "E".repeat(9_001);
    hermes.send({
      type: "outbound",
      requestId: "stock-long-final-edit",
      action: {
        op: "edit",
        chat_id: channel.channelId,
        message_id: "stock-long-final-send",
        content: edited,
        metadata: { notify: true },
      },
    });
    expect(await hermes.next()).toMatchObject({
      requestId: "stock-long-final-edit",
      result: { success: true, message_id: "stock-long-final-send" },
    });
    expect(
      await gateway.stub.testReadMessageContent({
        access: gateway.access,
        channelId: channel.channelId,
        messageId: "stock-long-final-send",
      }),
    ).toBe(edited);

    const limited = `[unbound:limited_copy]\n\n${edited.slice(0, 4_072)}`;
    const legacyPage = await gateway.stub.readEvents({
      ...gateway.access,
      deviceId,
      afterCursor: 0,
    });
    expect(legacyPage.events.map((event) => event.content)).toEqual([
      `[unbound:limited_copy]\n\n${Array.from(initial).slice(0, 4_072).join("")}`,
      limited,
    ]);
    const baseCapabilities = [
      "typed_text_actions",
      "typed_text_events",
      "history_gaps",
    ] as const;
    const basePage = await gateway.stub.readEventsV2({
      ...gateway.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      acceptedCapabilities: [...baseCapabilities],
      afterCursor: 0,
    });
    expect(basePage.kind).toBe("events");
    expect(basePage.events.map((event) => event.content)).toEqual(
      legacyPage.events.map((event) => event.content),
    );
    const profile = await gateway.stub.putCapabilityProfile({
      ...gateway.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      expectedRevision: 0,
      capabilities: ["long_text"],
    });
    expect(profile).toMatchObject({
      capabilityRevision: 1,
      capabilities: ["long_text"],
      changed: true,
    });
    const fullPage = await gateway.stub.readEventsV2({
      ...gateway.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      capabilityRevision: 1,
      acceptedCapabilities: [...baseCapabilities, "long_text"],
      afterCursor: 0,
    });
    expect(fullPage.kind).toBe("events");
    expect(fullPage.events.map((event) => event.content)).toEqual([
      initial,
      edited,
    ]);
    expect(fullPage.events.map((event) => [
      event.eventId,
      event.sequence,
      event.messageId,
    ])).toEqual(basePage.events.map((event) => [
      event.eventId,
      event.sequence,
      event.messageId,
    ]));

    const controlHeavy = "\u0000".repeat(10_000);
    hermes.send({
      type: "outbound",
      requestId: "stock-long-control-boundary",
      action: {
        op: "send",
        chat_id: channel.channelId,
        content: controlHeavy,
        metadata: {},
      },
    });
    expect(await hermes.next()).toMatchObject({
      requestId: "stock-long-control-boundary",
      result: { success: true },
    });
    expect(new TextEncoder().encode(controlHeavy)).toHaveLength(10_000);

    for (const [requestId, content] of [
      ["stock-long-code-unit-overflow", "x".repeat(10_001)],
      ["stock-long-astral-overflow", "😀".repeat(5_001)],
      ["stock-long-empty", ""],
    ] as const) {
      hermes.send({
        type: "outbound",
        requestId,
        action: {
          op: "send",
          chat_id: channel.channelId,
          content,
          metadata: {},
        },
      });
      expect(await hermes.next()).toEqual({
        type: "outbound_result",
        requestId,
        result: { success: false, error: "Action rejected" },
      });
    }
    for (const [requestId, action] of [
      [
        "stock-long-unknown-metadata",
        {
          op: "send",
          chat_id: channel.channelId,
          content: initial,
          metadata: { future_hint: true },
        },
      ],
      [
        "stock-long-foreign-thread",
        {
          op: "send",
          chat_id: channel.channelId,
          content: initial,
          metadata: { thread_id: crypto.randomUUID() },
        },
      ],
      [
        "stock-long-edit-job-id",
        {
          op: "edit",
          chat_id: channel.channelId,
          message_id: "stock-long-final-send",
          content: edited,
          metadata: { job_id: "send-only" },
        },
      ],
    ] as const) {
      hermes.send({ type: "outbound", requestId, action });
      expect(await hermes.next()).toEqual({
        type: "outbound_result",
        requestId,
        result: { success: false, error: "Action rejected" },
      });
    }
    const oversizedFrame = `${JSON.stringify({
      type: "outbound",
      requestId: "\u0000".repeat(1_000),
      action: {
        op: "send",
        chat_id: channel.channelId,
        content: controlHeavy,
        metadata: {},
      },
    })}\n`;
    expect(new TextEncoder().encode(oversizedFrame).byteLength)
      .toBeGreaterThan(65_536);
    hermes.socket.send(oversizedFrame);
    expect(await hermes.closed()).toEqual({
      code: 1009,
      reason: "frame_too_large",
    });
    await evictDurableObject(gateway.stub, { webSockets: "close" });
    const restarted = env.GATEWAY_RELAY.getByName(gateway.gatewayId);
    expect(
      await restarted.testReadMessageContent({
        access: gateway.access,
        channelId: channel.channelId,
        messageId: "stock-long-final-send",
      }),
    ).toBe(edited);
    const restartedPage = await restarted.readEventsV2({
      ...gateway.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      capabilityRevision: 1,
      acceptedCapabilities: [...baseCapabilities, "long_text"],
      afterCursor: 0,
    });
    expect(restartedPage.kind).toBe("events");
    expect(restartedPage.events.slice(0, 2).map((event) => event.content))
      .toEqual([initial, edited]);
  });

  it("bounds full long event pages without stranding a legal rich event", async () => {
    const gateway = await enrollGateway();
    await gateway.stub.testSetNewHermesConnectionDescriptorProfile("rich");
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Bounded long pages",
    });
    const deviceId = crypto.randomUUID();
    const device = await gateway.stub.registerDevice({
      ...gateway.access,
      deviceId,
    });
    const optional = [
      "long_text",
      "reaction_snapshots",
      "reply_references",
      "rich_text_events",
    ] as const;
    await gateway.stub.putCapabilityProfile({
      ...gateway.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      expectedRevision: 0,
      capabilities: [...optional],
    });
    const accepted = [
      "typed_text_actions",
      "typed_text_events",
      "history_gaps",
      ...optional,
    ] as const;
    const livePath = "/v1/live-internal";
    const liveExpiresAt = Math.floor(Date.now() / 1_000) + 30;
    const liveProof = await signRichInternalProof({
      ...gateway.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      capabilityRevision: 1,
      acceptedCapabilities: accepted,
      method: "GET",
      path: livePath,
      expiresAt: liveExpiresAt,
    }, env);
    const liveResponse = await gateway.stub.fetch(
      `https://gateway.test${livePath}`,
      {
        headers: {
          upgrade: "websocket",
          "x-unbound-account-id": gateway.accountId,
          "x-unbound-account-generation": gateway.access.accountGeneration,
          "x-unbound-gateway-id": gateway.gatewayId,
          "x-unbound-gateway-generation": gateway.access.gatewayGeneration,
          "x-unbound-device-id": deviceId,
          "x-unbound-device-generation": device.deviceGeneration,
          "x-unbound-capability-revision": "1",
          "x-unbound-accepted-capabilities": accepted.join(","),
          "x-unbound-app-protocol": "rich",
          "x-unbound-relay-internal-expires": String(liveExpiresAt),
          "x-unbound-relay-internal-proof": liveProof,
        },
      },
    );
    if (liveResponse.webSocket === null) throw new Error("app_socket_missing");
    liveResponse.webSocket.accept();
    const app = new SocketDriver(liveResponse.webSocket);
    expect(await app.next()).toEqual({
      type: "live",
      event: { version: 1, type: "transient_status_reset" },
    });
    const activeReader=crypto.randomUUID();
    await gateway.stub.registerDevice({...gateway.access,deviceId:activeReader});
    let activeCursor=0;
    const drainActiveReader=async()=>{
      const page=await gateway.stub.readEvents({...gateway.access,deviceId:activeReader,afterCursor:activeCursor,limit:100});
      if(page.events.length>0){activeCursor=page.nextCursor;await gateway.stub.acknowledge({...gateway.access,deviceId:activeReader,throughCursor:activeCursor});}
    };
    const hermes = await connectStockFixtureHermes(gateway);
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    await hermes.next();

    const messageId = "m".repeat(200);
    hermes.send({
      type: "outbound",
      requestId: "max-rich-text",
      action: {
        op: "send",
        chat_id: channel.channelId,
        message_id: messageId,
        content: "\u0000".repeat(10_000),
        metadata: {},
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    const createdLive = await app.next();
    expect(createdLive).toMatchObject({
      type: "event",
      event: { messageId, content: "\u0000".repeat(10_000) },
    });
    await drainActiveReader();
    const reply = await gateway.stub.submitUserReply({
      ...gateway.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      capabilityRevision: 1,
      acceptedCapabilities: [...accepted],
      channelId: channel.channelId,
      clientMessageId: "reply-to-max-rich",
      replyToMessageId: messageId,
      text: "short app reply",
    });
    await app.next();
    const replyInbound = await hermes.next() as {
      bufferId: string;
      event: {
        reply_to: { text: string; author: string; is_own: boolean };
      };
    };
    expect(replyInbound.event.reply_to).toEqual({
      text: `${"\u0000".repeat(4_095)}…`,
      author: "Hermes",
      is_own: true,
    });
    hermes.send({ type: "inbound_ack", bufferId: reply.bufferId });
    let maximalLive: unknown;
    for (let index = 1; index <= 32; index += 1) {
      hermes.send({
        type: "outbound",
        requestId: `max-rich-reaction-${index}`,
        action: {
          op: "react",
          chat_id: channel.channelId,
          message_id: messageId,
          emoji: String.fromCharCode(index).repeat(32),
          remove: false,
          metadata: {},
        },
      });
      expect(await hermes.next()).toMatchObject({ result: { success: true } });
      maximalLive = await app.next();
      await drainActiveReader();
    }
    const maximal = await gateway.stub.readEventsV2({
      ...gateway.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      capabilityRevision: 1,
      acceptedCapabilities: [...accepted],
      afterCursor: 33,
      limit: 1,
    });
    expect(maximal.kind).toBe("events");
    expect(maximal.events).toHaveLength(1);
    expect(maximal.events[0]).toMatchObject({
      sequence: 34,
      messageId,
      content: "\u0000".repeat(10_000),
      metadata: {
        reactions: expect.arrayContaining([
          { actor: "hermes", emoji: String.fromCharCode(32).repeat(32) },
        ]),
      },
    });
    const maximalMetadata = maximal.events[0]?.metadata;
    if (
      maximalMetadata?.version !== 2 || maximalMetadata.contentKind !== "text"
    ) {
      throw new Error("maximal_rich_metadata_missing");
    }
    expect(maximalMetadata.reactions).toHaveLength(32);
    const maximalBytes = new TextEncoder().encode(JSON.stringify(maximal))
      .byteLength;
    expect(maximalBytes).toBeGreaterThan(64 * 1_024);
    expect(maximalBytes).toBeLessThanOrEqual(128 * 1_024);
    expect(maximalLive).toMatchObject({
      type: "event",
      event: maximal.events[0],
    });
    const maximalLiveBytes = new TextEncoder().encode(
      `${JSON.stringify(maximalLive)}\n`,
    ).byteLength;
    expect(maximalLiveBytes).toBeGreaterThan(64 * 1_024);
    expect(maximalLiveBytes).toBeLessThanOrEqual(128 * 1_024);

    for (let index = 0; index < 20; index += 1) {
      hermes.send({
        type: "outbound",
        requestId: `page-long-${index}`,
        action: {
          op: "send",
          chat_id: channel.channelId,
          content: String(index).padStart(2, "0") + "x".repeat(9_998),
          metadata: {},
        },
      });
      expect(await hermes.next()).toMatchObject({ result: { success: true } });
    }
    const prefix = await gateway.stub.readEventsV2({
      ...gateway.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      capabilityRevision: 1,
      acceptedCapabilities: [...accepted],
      afterCursor: 34,
      limit: 100,
    });
    expect(prefix.kind).toBe("events");
    expect(prefix.events.length).toBeLessThan(20);
    expect(new TextEncoder().encode(JSON.stringify(prefix)).byteLength)
      .toBeLessThanOrEqual(128 * 1_024);
    const remainder = await gateway.stub.readEventsV2({
      ...gateway.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      capabilityRevision: 1,
      acceptedCapabilities: [...accepted],
      afterCursor: prefix.nextCursor,
      limit: 100,
    });
    expect(remainder.kind).toBe("events");
    expect(prefix.events.length + remainder.events.length).toBe(20);
    const tooLarge = {
      ...prefix,
      events: [...prefix.events, remainder.events[0]],
      nextCursor: remainder.events[0]?.sequence,
    };
    expect(new TextEncoder().encode(JSON.stringify(tooLarge)).byteLength)
      .toBeGreaterThan(128 * 1_024);
    const legacyPrefix = await gateway.stub.readEvents({
      ...gateway.access,
      deviceId,
      afterCursor: 0,
      limit: 100,
    });
    expect(legacyPrefix.events.length).toBeLessThan(54);
    expect(new TextEncoder().encode(JSON.stringify(legacyPrefix)).byteLength)
      .toBeLessThanOrEqual(128 * 1_024);
    const legacyRemainder = await gateway.stub.readEvents({
      ...gateway.access,
      deviceId,
      afterCursor: legacyPrefix.nextCursor,
      limit: 100,
    });
    const legacyTooLarge = {
      events: [...legacyPrefix.events, legacyRemainder.events[0]],
      nextCursor: legacyRemainder.events[0]?.sequence,
    };
    expect(new TextEncoder().encode(JSON.stringify(legacyTooLarge)).byteLength)
      .toBeGreaterThan(128 * 1_024);
    await gateway.stub.acknowledge({
      ...gateway.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      throughCursor: prefix.nextCursor,
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{ acknowledged: number }>(
        `SELECT acknowledged FROM event_recipients
         WHERE event_sequence = ? AND device_id = ?`,
        remainder.events[0]?.sequence,
        deviceId,
      ).one().acknowledged).toBe(0);
    });
    app.close();
    hermes.close();
  });

  it("accepts bounded cron job ids only on stock text sends", async () => {
    const gateway = await enrollGateway();
    await gateway.stub.testSetNewHermesConnectionDescriptorProfile("linked");
    const root = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Cron root",
    });
    const foreignRoot = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Foreign cron root",
    });
    const submittingDeviceId = crypto.randomUUID();
    const device=await gateway.stub.registerDevice({...gateway.access,deviceId:submittingDeviceId});
    const profile=await gateway.stub.putCapabilityProfile({...gateway.access,deviceId:submittingDeviceId,deviceGeneration:device.deviceGeneration,expectedRevision:0,capabilities:["conversation_threads"]});
    const admission={...gateway.access,deviceId:submittingDeviceId,deviceGeneration:device.deviceGeneration,capabilityRevision:profile.capabilityRevision,
      acceptedCapabilities:["typed_text_actions","typed_text_events","history_gaps","conversation_threads"] as const};
    const hermes = await connectStockFixtureHermes(gateway);
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    await hermes.next();

    const rootInbound = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: root.channelId,
      clientMessageId: "cron-owner-root",
      text: "root owner message",
    });
    const deliveredRoot = await hermes.next() as {
      bufferId: string;
      event: { source: { user_id: string } };
    };
    expect(deliveredRoot.bufferId).toBe(rootInbound.bufferId);
    hermes.send({ type: "inbound_ack", bufferId: rootInbound.bufferId });
    const ownerId = deliveredRoot.event.source.user_id;
    const rejected = {
      success: false,
      error: "Action rejected",
    };

    const createThread = async (
      requestId: string,
      parentId: string,
      name: string,
    ): Promise<string> => {
      hermes.send({
        type: "outbound",
        requestId,
        action: {
          op: "thread_create",
          chat_id: parentId,
          thread_name: name,
          metadata: { user_id: ownerId },
        },
      });
      const frame = await hermes.next() as {
        result: { success: boolean; thread_id: string };
      };
      expect(frame.result.success).toBe(true);
      return frame.result.thread_id;
    };
    const childId = await createThread(
      "cron-create-child",
      root.channelId,
      "Cron child",
    );
    const foreignChildId = await createThread(
      "cron-create-foreign-child",
      foreignRoot.channelId,
      "Foreign cron child",
    );

    const childInbound=await gateway.stub.submitConversationAction({...admission,action:{type:"send_text",channelId:root.channelId,conversationId:childId,
      clientMessageId:crypto.randomUUID(),text:"child owner message"}}) as {bufferId:string};
    const deliveredChild = await hermes.next() as { bufferId: string };
    expect(deliveredChild.bufferId).toBe(childInbound.bufferId);
    hermes.send({ type: "inbound_ack", bufferId: childInbound.bufferId });

    const ordinaryFrame = {
      type: "outbound",
      requestId: "cron-ordinary-send",
      action: {
        op: "send",
        chat_id: root.channelId,
        content: "ordinary send stays valid",
        metadata: { user_id: ownerId },
      },
    };
    hermes.send(ordinaryFrame);
    expect(await hermes.next()).toMatchObject({
      requestId: ordinaryFrame.requestId,
      result: { success: true, message_id: ordinaryFrame.requestId },
    });

    const rootCronFrame = {
      type: "outbound",
      requestId: "cron-root-send",
      action: {
        op: "send",
        chat_id: root.channelId,
        content: "root cron reply",
        metadata: {
          user_id: ownerId,
          job_id: "stock-cron-job-root",
        },
      },
    };
    hermes.send(rootCronFrame);
    const rootCronResult = await hermes.next();
    expect(rootCronResult).toMatchObject({
      requestId: rootCronFrame.requestId,
      result: { success: true, message_id: rootCronFrame.requestId },
    });
    hermes.send(rootCronFrame);
    expect(await hermes.next()).toEqual(rootCronResult);
    hermes.send({
      ...rootCronFrame,
      action: {
        ...rootCronFrame.action,
        metadata: {
          ...rootCronFrame.action.metadata,
          job_id: "stock-cron-job-conflict",
        },
      },
    });
    expect(await hermes.next()).toMatchObject({
      requestId: rootCronFrame.requestId,
      result: rejected,
    });

    hermes.send({
      type: "outbound",
      requestId: "cron-child-send",
      action: {
        op: "send",
        chat_id: root.channelId,
        content: "child cron reply",
        metadata: {
          user_id: ownerId,
          thread_id: childId,
          job_id: "stock-cron-job-child",
        },
      },
    });
    expect(await hermes.next()).toMatchObject({
      requestId: "cron-child-send",
      result: { success: true, message_id: "cron-child-send" },
    });
    const cronEvents = (await gateway.stub.readEventsV3({
      ...admission,
      afterCursor: 0,
    })).events.filter((event) =>
      [rootCronFrame.requestId, "cron-child-send"].includes(event.messageId)
    );
    expect(cronEvents.map((event) => [
      event.messageId,
      event.conversationId,
      event.content,
    ])).toEqual([
      [rootCronFrame.requestId, root.channelId, "root cron reply"],
      ["cron-child-send", childId, "child cron reply"],
    ]);
    expect(cronEvents.every((event) =>
      !Object.hasOwn(event, "job_id") && !Object.hasOwn(event, "jobId")
    )).toBe(true);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM messages WHERE message_id = ?",
        rootCronFrame.requestId,
      ).one().count).toBe(1);
      expect(state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM app_events WHERE message_id = ?",
        rootCronFrame.requestId,
      ).one().count).toBe(1);
    });

    const topologyBefore = await gateway.stub.listChannels(gateway.access);
    const rowCountsBefore = await runInDurableObject(
      gateway.stub,
      (_instance, state) => ({
        messages: state.storage.sql.exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM messages",
        ).one().count,
        events: state.storage.sql.exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM app_events",
        ).one().count,
        prompts: state.storage.sql.exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM app_prompts",
        ).one().count,
      }),
    );
    const invalidJobIds: Array<[string, unknown]> = [
      ["null", null],
      ["number", 7],
      ["bool", true],
      ["array", []],
      ["object", {}],
      ["empty", ""],
      ["overlength", "x".repeat(201)],
    ];
    for (const [name, jobId] of invalidJobIds) {
      const requestId = `cron-invalid-job-${name}`;
      hermes.send({
        type: "outbound",
        requestId,
        action: {
          op: "send",
          chat_id: root.channelId,
          content: "invalid cron metadata",
          metadata: { user_id: ownerId, job_id: jobId },
        },
      });
      expect(await hermes.next()).toMatchObject({ requestId, result: rejected });
    }

    const rejectedActions: Array<[string, Record<string, unknown>]> = [
      ["edit", {
        op: "edit",
        chat_id: root.channelId,
        message_id: rootCronFrame.requestId,
        content: "job id must not edit",
        metadata: { user_id: ownerId, job_id: "cron-edit" },
      }],
      ["prompt", {
        op: "prompt",
        chat_id: root.channelId,
        content: "job id must not prompt",
        prompt_kind: "approval",
        prompt_id: "abcdef.12345678",
        options: [
          { id: "once", label: "Allow Once", style: "primary" },
          { id: "deny", label: "Deny", style: "danger" },
        ],
        reply_to: null,
        metadata: { user_id: ownerId, job_id: "cron-prompt" },
      }],
      ["react", {
        op: "react",
        chat_id: root.channelId,
        message_id: rootCronFrame.requestId,
        emoji: "✅",
        remove: false,
        metadata: { user_id: ownerId, job_id: "cron-react" },
      }],
      ["thread-create", {
        op: "thread_create",
        chat_id: root.channelId,
        thread_name: "Must not exist",
        metadata: { user_id: ownerId, job_id: "cron-thread-create" },
      }],
      ["thread-rename", {
        op: "thread_rename",
        chat_id: root.channelId,
        message_id: childId,
        thread_name: "Must not rename",
        metadata: {
          user_id: ownerId,
          thread_id: childId,
          job_id: "cron-thread-rename",
        },
      }],
      ["typing", {
        op: "typing",
        chat_id: root.channelId,
        metadata: { user_id: ownerId, job_id: "cron-typing" },
      }],
      ["nontext-send", {
        op: "send",
        chat_id: root.channelId,
        content: { text: "not stock text" },
        metadata: { user_id: ownerId, job_id: "cron-nontext" },
      }],
      ["unsupported-send", {
        op: "send_media",
        chat_id: root.channelId,
        content: "unsupported send",
        metadata: { user_id: ownerId, job_id: "cron-unsupported" },
      }],
      ["unknown-sibling", {
        op: "send",
        chat_id: root.channelId,
        content: "unknown sibling",
        metadata: {
          user_id: ownerId,
          job_id: "cron-unknown-sibling",
          style: "draft",
        },
      }],
      ["wrong-owner", {
        op: "send",
        chat_id: root.channelId,
        content: "wrong owner",
        metadata: {
          user_id: "wrong-owner",
          job_id: "cron-wrong-owner",
        },
      }],
      ["foreign-thread", {
        op: "send",
        chat_id: root.channelId,
        content: "foreign thread",
        metadata: {
          user_id: ownerId,
          thread_id: foreignChildId,
          job_id: "cron-foreign-thread",
        },
      }],
      ["unknown-thread", {
        op: "send",
        chat_id: root.channelId,
        content: "unknown thread",
        metadata: {
          user_id: ownerId,
          thread_id: crypto.randomUUID(),
          job_id: "cron-unknown-thread",
        },
      }],
    ];
    for (const [name, action] of rejectedActions) {
      const requestId = name === "prompt"
        ? "11111111111111111111111111111111"
        : `cron-reject-${name}`;
      hermes.send({ type: "outbound", requestId, action });
      expect(await hermes.next()).toMatchObject({ requestId, result: rejected });
    }
    expect(await gateway.stub.listChannels(gateway.access)).toEqual(
      topologyBefore,
    );
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect({
        messages: state.storage.sql.exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM messages",
        ).one().count,
        events: state.storage.sql.exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM app_events",
        ).one().count,
        prompts: state.storage.sql.exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM app_prompts",
        ).one().count,
      }).toEqual(rowCountsBefore);
    });
    hermes.close();
  });

  it("returns a string error for a rejected action and its replay", async () => {
    const gateway = await enrollGateway();
    const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    await hermes.next();
    const frame = {
      type: "outbound",
      requestId: "stock-string-rejection",
      action: { op: "not-supported", metadata: {} },
    };

    hermes.send(frame);
    const first = await hermes.next();
    expect(first).toEqual({
      type: "outbound_result",
      requestId: "stock-string-rejection",
      result: { success: false, error: "Action rejected" },
    });
    hermes.send(frame);
    expect(await hermes.next()).toEqual(first);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM messages",
      ).one().count).toBe(0);
      expect(state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM app_events",
      ).one().count).toBe(0);
    });
    hermes.close();
  });

  it("keeps user messages separate from Hermes-authored messages", async () => {
    const gateway = await enrollGateway();
    await gateway.stub.testSetNewHermesConnectionDescriptorProfile("rich");
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "General",
    });
    // Explicit foreground actor for this new submission; no historical authority is adopted.
    const submittingDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });
    const submitted = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "user-owned-id",
      text: "human words",
    });
    const hermes = await connectStockFixtureHermes(gateway);
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    await hermes.next();
    await hermes.next();
    hermes.send({ type: "inbound_ack", bufferId: submitted.bufferId });

    hermes.send({
      type: "outbound",
      requestId: "edit-user-message",
      action: {
        op: "edit",
        chat_id: channel.channelId,
        message_id: "user-owned-id",
        content: "agent overwrite",
      },
    });
    expect(await hermes.next()).toMatchObject({
      requestId: "edit-user-message",
      result: { success: false },
    });

    hermes.send({
      type: "outbound",
      requestId: "claim-user-message",
      action: {
        op: "send",
        chat_id: channel.channelId,
        message_id: "user-owned-id",
        content: "human words",
      },
    });
    expect(await hermes.next()).toMatchObject({
      requestId: "claim-user-message",
      result: { success: false },
    });

    hermes.send({
      type: "outbound",
      requestId: "make-hermes-message",
      action: {
        op: "send",
        chat_id: channel.channelId,
        message_id: "hermes-owned-id",
        content: "agent words",
      },
    });
    expect(await hermes.next()).toMatchObject({
      requestId: "make-hermes-message",
      result: { success: true, message_id: "hermes-owned-id" },
    });
    await expectRpcError(
      gateway.stub.submitUserMessage({
        ...gateway.access,
        channelId: channel.channelId,
        clientMessageId: "hermes-owned-id",
        text: "colliding human words",
      }),
      "message_id_conflict",
    );

    const events = await gateway.stub.readEvents({
      ...gateway.access,
      afterCursor: 0,
    });
    expect(events.events.map((event) => [event.messageId, event.content])).toEqual([
      ["user-owned-id", "human words"],
      ["hermes-owned-id", "agent words"],
    ]);
    hermes.close();
  });

  it("exposes stored direction and time in catch-up and live events", async () => {
    const gateway = await enrollGateway();
    await gateway.stub.testSetNewHermesConnectionDescriptorProfile("rich");
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Direction contract",
    });
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const expiresAt = Math.floor(Date.now() / 1_000) + 30;
    const proof = await signInternalProof({
      ...gateway.access,
      deviceId: deviceId,
      method: "GET",
      path: "/v1/live-internal",
      expiresAt,
    }, env);
    const response = await gateway.stub.fetch(
      "https://gateway.test/v1/live-internal",
      {
        headers: {
          upgrade: "websocket",
          "x-unbound-account-id": gateway.accountId,
          "x-unbound-account-generation": gateway.access.accountGeneration,
          "x-unbound-gateway-id": gateway.gatewayId,
          "x-unbound-gateway-generation": gateway.access.gatewayGeneration,
          "x-unbound-device-id": deviceId,
          "x-unbound-relay-internal-expires": String(expiresAt),
          "x-unbound-relay-internal-proof": proof,
        },
      },
    );
    if (response.webSocket === null) throw new Error("app_socket_missing");
    response.webSocket.accept();
    const app = new SocketDriver(response.webSocket);


    await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "user-direction-id",
      text: "from another app",
    });
    const userLive = (await app.next()) as { event: Record<string, unknown> };

    const hermes = await connectStockFixtureHermes(gateway);
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    await hermes.next();
    await hermes.next();
    hermes.send({
      type: "outbound",
      requestId: "hermes-create-request",
      action: {
        op: "send",
        chat_id: channel.channelId,
        message_id: "hermes-direction-id",
        content: "from Hermes",
      },
    });
    await hermes.next();
    const hermesCreateLive = (await app.next()) as {
      event: Record<string, unknown>;
    };
    hermes.send({
      type: "outbound",
      requestId: "hermes-edit-request",
      action: {
        op: "edit",
        chat_id: channel.channelId,
        message_id: "hermes-direction-id",
        content: "edited by Hermes",
      },
    });
    await hermes.next();
    const hermesEditLive = (await app.next()) as {
      event: Record<string, unknown>;
    };

    const page = await gateway.stub.readEvents({
      ...gateway.access,
      deviceId,
      afterCursor: 0,
    });
    const stored = await runInDurableObject(
      gateway.stub,
      (_instance, state) =>
        state.storage.sql
          .exec<{ created_at: number; direction: string }>(
            "SELECT created_at, direction FROM app_events ORDER BY sequence",
          )
          .toArray(),
    );
    const expected = [
      ["app_to_hermes", stored[0]?.created_at],
      ["hermes_to_app", stored[1]?.created_at],
      ["hermes_to_app", stored[2]?.created_at],
    ];
    expect(
      [userLive, hermesCreateLive, hermesEditLive].map(({ event }) => [
        event.direction,
        event.createdAt,
      ]),
    ).toEqual(expected);
    expect(
      page.events.map((event) => [event.direction, event.createdAt]),
    ).toEqual(expected);
    expect(page.events.map((event) => event.createdAt)).toSatisfy(
      (values: number[]) => values.every(Number.isSafeInteger),
    );
    app.close();
    hermes.close();
  });
});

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
