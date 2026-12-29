// SPDX-License-Identifier: MIT
import { ConversationStore } from "../src/conversation-store";
import { connectStockFixtureHermes, fixtureClientIp } from "./stock-fixture";
import { downgradeOperationalFixture } from "./operational-legacy-fixture";
import {
  env,
  evictDurableObject,
  runInDurableObject,
  SELF,
} from "cloudflare:test";
import { describe, expect, it, vi } from "vitest";
import {
  fixedBaseV2Capabilities,
  protocolDescriptorForHermesProfile,
} from "../src/app-protocol";
import {
  createDescriptorFrame,
  selectedNewHermesConnectionDescriptorProfile,
} from "../src/protocol";
import type { ControlAdmission } from "../src/prompt-protocol";
import {
  connectHermes,
  enrollGateway,
  type EnrolledGateway,
  SocketDriver,
} from "./helpers";

const linkedCapabilities = [
  ...fixedBaseV2Capabilities,
  "interactive_prompts",
  "linked_threads",
  "live_stop",
] as const;

const legacyFixtureGateways = new WeakMap<SocketDriver,EnrolledGateway>();

const rejected = {
  success: false,
  error: "Action rejected",
};

describe("linked Hermes channels", () => {
  it("selects linked while preserving one explicit rich profile", async () => {
    expect(selectedNewHermesConnectionDescriptorProfile).toBe("linked");
    expect(createDescriptorFrame("linked").descriptor).toEqual({
      ...createDescriptorFrame("controls").descriptor,
      supports_threads: true,
      supported_ops: [
        ...createDescriptorFrame("controls").descriptor.supported_ops,
        "thread_create",
        "thread_rename",
      ],
    });
    expect(protocolDescriptorForHermesProfile(
      2,
      linkedCapabilities,
      "rich",
    ).capabilities).not.toContain("linked_threads");
    expect(protocolDescriptorForHermesProfile(
      2,
      linkedCapabilities,
      "linked",
    ).capabilities).toContain("linked_threads");

    const gateway = await enrollGateway();
    await gateway.stub.testSetNewHermesConnectionDescriptorProfile("rich");
    const legacy = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Existing private chat",
    });
    const hermes = await ready(gateway, "rich");
    expect((await outbound(hermes, "dormant-create", {
      op: "thread_create",
      chat_id: legacy.channelId,
      thread_name: "Must stay dormant",
      metadata: {},
    })).result).toEqual(rejected);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{
        root_routing_mode: string;
        parent_channel_id: string | null;
      }>(
        `SELECT root_routing_mode, parent_channel_id FROM channels
         WHERE channel_id = ?`,
        legacy.channelId,
      ).one()).toEqual({
        root_routing_mode: "dm",
        parent_channel_id: null,
      });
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
      capabilities: ["linked_threads"],
    });
    const dormantTopology = await appRequest(
      gateway,
      topologyPath(gateway, {
        deviceId,
        deviceGeneration: device.deviceGeneration,
        capabilityRevision: profile.capabilityRevision,
      }),
    );
    expect(dormantTopology.status).toBe(406);
    expect(await dormantTopology.json()).toEqual({
      error: "unsupported_capabilities",
    });
    hermes.close();
  });

  it("creates and routes exact group roots and thread children", async () => {
    const linked = await setupLinked("Routing root");
    const foregroundDeviceId = crypto.randomUUID();
    await linked.gateway.stub.registerDevice({ ...linked.gateway.access, deviceId: foregroundDeviceId });
    const created = await createLegacyThread(
      linked.hermes,
      linked.root.channelId,
      "create-routing-child",
      "Routing child",
    );
    const childId = created.thread_id;
    expect((await createLegacyThread(
      linked.hermes,
      linked.root.channelId,
      "create-routing-child",
      "Routing child",
    )).thread_id).toBe(childId);
    expect((await outbound(linked.hermes, "create-routing-child", {
      op: "thread_create",
      chat_id: linked.root.channelId,
      thread_name: "Conflicting body",
      metadata: {},
    })).result).toEqual(rejected);

    const rootInbound = await submitAndReceive(
      linked,
      linked.root.channelId,
      "root-user-message",
    );
    expect(rootInbound.event.source).toMatchObject({
      chat_id: linked.root.channelId,
      chat_type: "group",
      thread_id: null,
    });
    linked.hermes.send({ type: "inbound_ack", bufferId: rootInbound.bufferId });
    const ownerId = rootInbound.event.source.user_id;

    const childInbound = await submitAndReceive(
      linked,
      childId,
      "child-user-message",
    );
    expect(childInbound.event.source).toMatchObject({
      chat_id: linked.root.channelId,
      chat_type: "thread",
      thread_id: childId,
      user_id: ownerId,
    });
    linked.hermes.send({ type: "inbound_ack", bufferId: childInbound.bufferId });

    expect((await outbound(linked.hermes, "root-shared", {
      op: "send",
      chat_id: linked.root.channelId,
      content: "root copy",
      message_id: "same-family-id",
      metadata: { user_id: ownerId },
    })).result).toMatchObject({ success: true });
    expect((await outbound(linked.hermes, "child-shared", {
      op: "send",
      chat_id: linked.root.channelId,
      content: "child copy",
      message_id: "same-family-id",
      metadata: { user_id: ownerId, thread_id: childId },
    })).result).toMatchObject({ success: true });
    expect((await outbound(linked.hermes, "ambiguous-reaction", {
      op: "react",
      chat_id: linked.root.channelId,
      message_id: "same-family-id",
      emoji: "👍",
      remove: false,
      metadata: { user_id: ownerId },
    })).result).toEqual(rejected);

    expect((await outbound(linked.hermes, "child-unique", {
      op: "send",
      chat_id: linked.root.channelId,
      content: "unique child message",
      message_id: "unique-child-id",
      metadata: { thread_id: childId },
    })).result).toMatchObject({ success: true });
    expect((await outbound(linked.hermes, "warm-owner-reaction", {
      op: "react",
      chat_id: linked.root.channelId,
      message_id: "unique-child-id",
      emoji: "✅",
      remove: false,
      metadata: { user_id: ownerId },
    })).result).toEqual({ success: true });
    expect((await outbound(linked.hermes, "wrong-owner-reaction", {
      op: "react",
      chat_id: linked.root.channelId,
      message_id: "unique-child-id",
      emoji: "❌",
      remove: false,
      metadata: { user_id: "different-owner" },
    })).result).toEqual(rejected);

    const siblingFrame = await outbound(linked.hermes, "create-routing-sibling", {
      op: "thread_create",
      chat_id: linked.root.channelId,
      thread_name: "Routing sibling",
      metadata: { user_id: ownerId },
    });
    expect(siblingFrame.result).toMatchObject({ success: true });
    const sibling = siblingFrame.result as {
      success: true;
      thread_id: string;
    };
    await materializeLegacyFixture(linked.hermes,sibling.thread_id);
    expect((await outbound(linked.hermes, "sibling-shared", {
      op: "send",
      chat_id: linked.root.channelId,
      content: "sibling copy",
      message_id: "unique-child-id",
      metadata: { thread_id: sibling.thread_id },
    })).result).toMatchObject({ success: true });
    expect((await outbound(linked.hermes, "ambiguous-sibling-reaction", {
      op: "react",
      chat_id: linked.root.channelId,
      message_id: "unique-child-id",
      emoji: "⚠️",
      remove: false,
      metadata: {},
    })).result).toEqual(rejected);
    expect((await outbound(linked.hermes, "conflicting-child-scope", {
      op: "send",
      chat_id: sibling.thread_id,
      content: "must reject mismatched parent",
      metadata: { thread_id: childId },
    })).result).toEqual(rejected);

    await runInDurableObject(linked.gateway.stub, (_instance, state) => {
      const rows = state.storage.sql.exec<{
        channel_id: string;
        parent_channel_id: string | null;
        root_routing_mode: string;
      }>(
        `SELECT channel_id, parent_channel_id, root_routing_mode
         FROM channels ORDER BY ordinal`,
      ).toArray();
      expect(rows).toEqual([
        {
          channel_id: linked.root.channelId,
          parent_channel_id: null,
          root_routing_mode: "group",
        },
        {
          channel_id: childId,
          parent_channel_id: linked.root.channelId,
          root_routing_mode: "group",
        },
        {
          channel_id: sibling.thread_id,
          parent_channel_id: linked.root.channelId,
          root_routing_mode: "group",
        },
      ]);
    });
    linked.hermes.close();
  });

  it("admits notify only for owned text delivery across groups and children", async () => {
    const linked = await setupLinked("Stock final group");
    const foregroundDeviceId = crypto.randomUUID();
    await linked.gateway.stub.registerDevice({ ...linked.gateway.access, deviceId: foregroundDeviceId });
    const child = await createLegacyThread(
      linked.hermes,
      linked.root.channelId,
      "stock-final-child-create",
      "Stock final child",
    );
    const foreignRoot = await linked.gateway.stub.createChannel({
      ...linked.gateway.access,
      displayName: "Foreign group",
    });
    const foreignChild = await createLegacyThread(
      linked.hermes,
      foreignRoot.channelId,
      "stock-final-foreign-child-create",
      "Foreign child",
    );
    const warm = await submitAndReceive(
      linked,
      linked.root.channelId,
      "stock-final-owner-source",
    );
    linked.hermes.send({ type: "inbound_ack", bufferId: warm.bufferId });
    const ownerId = warm.event.source.user_id;

    const rootMetadata = { user_id: ownerId, notify: true };
    expect((await outbound(linked.hermes, "stock-final-group-send", {
      op: "send",
      chat_id: linked.root.channelId,
      message_id: "stock-final-group-message",
      content: "group final",
      metadata: rootMetadata,
    })).result).toEqual({
      success: true,
      message_id: "stock-final-group-message",
    });
    expect((await outbound(linked.hermes, "stock-final-group-edit", {
      op: "edit",
      chat_id: linked.root.channelId,
      message_id: "stock-final-group-message",
      content: "group final edited",
      metadata: rootMetadata,
    })).result).toEqual({
      success: true,
      message_id: "stock-final-group-message",
    });

    const childMetadata = {
      user_id: ownerId,
      thread_id: child.thread_id,
      notify: true,
    };
    expect((await outbound(linked.hermes, "stock-final-child-send", {
      op: "send",
      chat_id: linked.root.channelId,
      message_id: "stock-final-child-message",
      content: "child final",
      metadata: childMetadata,
    })).result).toEqual({
      success: true,
      message_id: "stock-final-child-message",
    });
    expect((await outbound(linked.hermes, "stock-final-child-edit", {
      op: "edit",
      chat_id: linked.root.channelId,
      message_id: "stock-final-child-message",
      content: "child final edited",
      metadata: childMetadata,
    })).result).toEqual({
      success: true,
      message_id: "stock-final-child-message",
    });

    const rejectedSends = [
      ["stock-final-wrong-owner", {
        user_id: "different-owner",
        notify: true,
      }],
      ["stock-final-mismatched-thread", {
        user_id: ownerId,
        thread_id: foreignChild.thread_id,
        notify: true,
      }],
      ["stock-final-unknown-metadata", {
        user_id: ownerId,
        notify: true,
        format_hints: {},
      }],
      ["stock-final-invalid-notify", {
        user_id: ownerId,
        notify: "true",
      }],
    ] as const;
    for (const [requestId, metadata] of rejectedSends) {
      expect((await outbound(linked.hermes, requestId, {
        op: "send",
        chat_id: linked.root.channelId,
        message_id: requestId,
        content: "must not be delivered",
        metadata,
      })).result).toEqual(rejected);
    }
    expect((await outbound(linked.hermes, "stock-final-wrong-owner", {
      op: "send",
      chat_id: linked.root.channelId,
      message_id: "stock-final-wrong-owner",
      content: "must not be delivered",
      metadata: { user_id: "different-owner", notify: true },
    })).result).toEqual(rejected);

    expect((await outbound(linked.hermes, "stock-final-reaction-notify", {
      op: "react",
      chat_id: linked.root.channelId,
      message_id: "stock-final-group-message",
      emoji: "✅",
      remove: false,
      metadata: { user_id: ownerId, notify: true },
    })).result).toEqual(rejected);
    expect((await outbound(linked.hermes, "stock-final-thread-create-notify", {
      op: "thread_create",
      chat_id: linked.root.channelId,
      thread_name: "Must not exist",
      metadata: { user_id: ownerId, notify: true },
    })).result).toEqual(rejected);
    expect((await outbound(linked.hermes, "stock-final-thread-rename-notify", {
      op: "thread_rename",
      chat_id: linked.root.channelId,
      message_id: child.thread_id,
      thread_name: "Must not rename",
      metadata: {
        user_id: ownerId,
        thread_id: child.thread_id,
        notify: true,
      },
    })).result).toEqual(rejected);
    expect((await outbound(
      linked.hermes,
      "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee",
      {
        op: "prompt",
        chat_id: linked.root.channelId,
        content: "Must not prompt",
        prompt_kind: "approval",
        prompt_id: "abcdef.12345678",
        options: [
          { id: "once", label: "Allow Once", style: "primary" },
          { id: "deny", label: "Deny", style: "danger" },
        ],
        reply_to: null,
        metadata: { user_id: ownerId, notify: true },
      },
    )).result).toEqual(rejected);

    await linked.gateway.stub.patchChannel({
      ...linked.gateway.access,
      channelId: linked.root.channelId,
      archived: true,
    });
    expect((await outbound(linked.hermes, "stock-final-archived-send", {
      op: "send",
      chat_id: linked.root.channelId,
      message_id: "stock-final-archived-send",
      content: "must not reach archived root",
      metadata: rootMetadata,
    })).result).toEqual(rejected);
    expect((await outbound(linked.hermes, "stock-final-archived-edit", {
      op: "edit",
      chat_id: linked.root.channelId,
      message_id: "stock-final-child-message",
      content: "must not edit archived child",
      metadata: childMetadata,
    })).result).toEqual(rejected);
    await linked.gateway.stub.patchChannel({
      ...linked.gateway.access,
      channelId: linked.root.channelId,
      archived: false,
    });

    expect(await linked.gateway.stub.deleteChannel({
      ...linked.gateway.access,
      channelId: foreignChild.thread_id,
    })).toBe(true);
    expect((await outbound(linked.hermes, "stock-final-deleted-send", {
      op: "send",
      chat_id: foreignRoot.channelId,
      message_id: "stock-final-deleted-send",
      content: "must not reach deleted child",
      metadata: {
        user_id: ownerId,
        thread_id: foreignChild.thread_id,
        notify: true,
      },
    })).result).toEqual(rejected);

    expect(await linked.gateway.stub.testReadMessageContent({
      access: linked.gateway.access,
      channelId: linked.root.channelId,
      messageId: "stock-final-group-message",
    })).toBe("group final edited");
    expect(await linked.gateway.stub.testReadMessageContent({
      access: linked.gateway.access,
      channelId: child.thread_id,
      messageId: "stock-final-child-message",
    })).toBe("child final edited");
    await runInDurableObject(linked.gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM messages WHERE message_id IN (
          'stock-final-wrong-owner',
          'stock-final-mismatched-thread',
          'stock-final-unknown-metadata',
          'stock-final-invalid-notify',
          'stock-final-archived-send',
          'stock-final-deleted-send'
        )`,
      ).one().count).toBe(0);
      expect(state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM app_prompts",
      ).one().count).toBe(0);
      expect(state.storage.sql.exec<{ display_name: string }>(
        "SELECT display_name FROM channels WHERE channel_id = ?",
        child.thread_id,
      ).one().display_name).toBe("Stock final child");
      expect(state.storage.sql.exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM app_events
         WHERE message_id = 'stock-final-group-message'
           AND event_type = 'message_edited'`,
      ).one().count).toBe(1);
    });
    linked.hermes.close();
  });

  it("keeps archived family history contiguous in v1 and v2 reads", async () => {
    const linked = await setupLinked("History root");
    const child = await createLegacyThread(linked.hermes, linked.root.channelId,
      "history-child-create", "History child");
    const activeRoot = await linked.gateway.stub.createChannel({
      ...linked.gateway.access, displayName: "History active root",
    });
    const firstDeviceId = crypto.randomUUID();
    const secondDeviceId = crypto.randomUUID();
    const firstDevice = await linked.gateway.stub.registerDevice({
      ...linked.gateway.access, deviceId: firstDeviceId,
    });
    await linked.gateway.stub.registerDevice({
      ...linked.gateway.access, deviceId: secondDeviceId,
    });
    const rootInbound = await submitAndReceive(linked, linked.root.channelId,
      "history-root-message");
    linked.hermes.send({ type: "inbound_ack", bufferId: rootInbound.bufferId });
    const childInbound = await submitAndReceive(linked, child.thread_id,
      "history-child-message");
    linked.hermes.send({ type: "inbound_ack", bufferId: childInbound.bufferId });

    await linked.gateway.stub.testArmCryptoBarrier("decrypt");
    const racingRead = linked.gateway.stub.readEventsV2({
      ...linked.gateway.access,
      deviceId: firstDeviceId,
      deviceGeneration: firstDevice.deviceGeneration,
      acceptedCapabilities: [...fixedBaseV2Capabilities],
      afterCursor: 0,
    });
    await linked.gateway.stub.testWaitForCryptoBarrier();
    await linked.gateway.stub.patchChannel({
      ...linked.gateway.access,
      channelId: linked.root.channelId,
      archived: true,
    });
    await linked.gateway.stub.testReleaseCryptoBarrier();
    await expect(racingRead).resolves.toMatchObject({
      kind: "events",
      events: [
        { sequence: 1, channelId: linked.root.channelId,
          content: "message history-root-message" },
        { sequence: 2, channelId: child.thread_id,
          content: "message history-child-message" },
      ],
      nextCursor: 2,
    });

    const activeInbound = await submitAndReceive(linked, activeRoot.channelId,
      "history-active-message");
    linked.hermes.send({ type: "inbound_ack", bufferId: activeInbound.bufferId });
    const legacy = await linked.gateway.stub.readEvents({
      ...linked.gateway.access, deviceId: secondDeviceId, afterCursor: 0,
    });
    expect(legacy.events.map((event) => ({
      sequence: event.sequence, channelId: event.channelId,
      content: event.content,
    }))).toEqual([
      { sequence: 1, channelId: linked.root.channelId,
        content: "message history-root-message" },
      { sequence: 2, channelId: child.thread_id,
        content: "message history-child-message" },
      { sequence: 3, channelId: activeRoot.channelId,
        content: "message history-active-message" },
    ]);
    await linked.gateway.stub.acknowledge({
      ...linked.gateway.access, deviceId: secondDeviceId, throughCursor: 3,
    });
    expect((await linked.gateway.stub.readEvents({
      ...linked.gateway.access, deviceId: secondDeviceId, afterCursor: 3,
    })).events).toEqual([]);
    await linked.gateway.stub.patchChannel({
      ...linked.gateway.access,
      channelId: linked.root.channelId,
      archived: false,
    });
    const restored = await linked.gateway.stub.readEventsV2({
      ...linked.gateway.access,
      deviceId: firstDeviceId,
      deviceGeneration: firstDevice.deviceGeneration,
      acceptedCapabilities: [...fixedBaseV2Capabilities],
      afterCursor: 0,
    });
    expect(restored.kind).toBe("events");
    if (restored.kind !== "events") throw new Error("missing_history_events");
    expect(restored.events.map((event) => event.sequence)).toEqual([1, 2, 3]);
    linked.hermes.close();
  });

  it("rejects reaction target collisions introduced during crypto", async () => {
    const linked = await setupLinked("Reaction race root");
    const foregroundDeviceId = crypto.randomUUID();
    await linked.gateway.stub.registerDevice({ ...linked.gateway.access, deviceId: foregroundDeviceId });
    const first = await createLegacyThread(linked.hermes, linked.root.channelId,
      "reaction-first-child", "Reaction first child");
    const second = await createLegacyThread(linked.hermes, linked.root.channelId,
      "reaction-second-child", "Reaction second child");
    const warm = await submitAndReceive(linked, first.thread_id,
      "reaction-owner-source");
    linked.hermes.send({ type: "inbound_ack", bufferId: warm.bufferId });
    const ownerId = warm.event.source.user_id;
    expect((await outbound(linked.hermes, "reaction-original", {
      op: "send", chat_id: linked.root.channelId,
      message_id: "reaction-race-target", content: "first target",
      metadata: { thread_id: first.thread_id },
    })).result).toMatchObject({ success: true });

    await linked.gateway.stub.testArmCryptoBarrier("reaction");
    linked.hermes.send({ type: "outbound", requestId: "reaction-race", action: {
      op: "react", chat_id: linked.root.channelId,
      message_id: "reaction-race-target", emoji: "👍", remove: false,
      metadata: { user_id: ownerId },
    } });
    await linked.gateway.stub.testWaitForCryptoBarrier();
    linked.hermes.send({ type: "outbound", requestId: "reaction-collision", action: {
      op: "send", chat_id: linked.root.channelId,
      message_id: "reaction-race-target", content: "second target",
      metadata: { thread_id: second.thread_id },
    } });
    expect(await linked.hermes.next()).toMatchObject({
      requestId: "reaction-collision", result: { success: true },
    });
    await linked.gateway.stub.testReleaseCryptoBarrier();
    expect(await linked.hermes.next()).toEqual({
      type: "outbound_result", requestId: "reaction-race", result: rejected,
    });
    expect((await outbound(linked.hermes, "reaction-race", {
      op: "react", chat_id: linked.root.channelId,
      message_id: "reaction-race-target", emoji: "👍", remove: false,
      metadata: { user_id: ownerId },
    })).result).toEqual(rejected);
    await runInDurableObject(linked.gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM app_events
         WHERE event_type = 'message_edited'
           AND message_id = 'reaction-race-target'`,
      ).one().count).toBe(0);
    });

    expect((await outbound(linked.hermes, "reaction-noop-original", {
      op: "send", chat_id: linked.root.channelId,
      message_id: "reaction-noop-target", content: "no-op target",
      metadata: { thread_id: first.thread_id },
    })).result).toMatchObject({ success: true });
    expect((await outbound(linked.hermes, "reaction-noop-prime", {
      op: "react", chat_id: linked.root.channelId,
      message_id: "reaction-noop-target", emoji: "✅", remove: false,
      metadata: { user_id: ownerId },
    })).result).toEqual({ success: true });
    await linked.gateway.stub.testArmCryptoBarrier("decrypt");
    linked.hermes.send({ type: "outbound", requestId: "reaction-noop-race",
      action: {
        op: "react", chat_id: linked.root.channelId,
        message_id: "reaction-noop-target", emoji: "✅", remove: false,
        metadata: { user_id: ownerId },
      } });
    await linked.gateway.stub.testWaitForCryptoBarrier();
    linked.hermes.send({ type: "outbound", requestId: "reaction-noop-collision",
      action: {
        op: "send", chat_id: linked.root.channelId,
        message_id: "reaction-noop-target", content: "no-op collision",
        metadata: { thread_id: second.thread_id },
      } });
    // `send` only queues the frame on the socket; the Durable Object handles
    // it on a later turn. Asserting straight away raced that turn and failed
    // in the gate under load, so wait (bounded) for the collision row.
    await vi.waitFor(() =>
      runInDurableObject(linked.gateway.stub, (_instance, state) => {
        expect(state.storage.sql.exec<{ count: number }>(
          `SELECT COUNT(*) AS count FROM messages
           WHERE channel_id = ? AND message_id = 'reaction-noop-target'`,
          second.thread_id,
        ).one().count).toBe(1);
      }), { timeout: 4_000, interval: 20 });
    await linked.gateway.stub.testReleaseCryptoBarrier();
    const completed = [await linked.hermes.next(), await linked.hermes.next()] as
      Array<{ requestId: string; result: unknown }>;
    expect(completed.find((frame) =>
      frame.requestId === "reaction-noop-collision")).toMatchObject({
        result: { success: true },
      });
    expect(completed.find((frame) =>
      frame.requestId === "reaction-noop-race")).toEqual({
      type: "outbound_result", requestId: "reaction-noop-race",
      result: rejected,
    });
    expect((await outbound(linked.hermes, "reaction-noop-race", {
      op: "react", chat_id: linked.root.channelId,
      message_id: "reaction-noop-target", emoji: "✅", remove: false,
      metadata: { user_id: ownerId },
    })).result).toEqual(rejected);
    await runInDurableObject(linked.gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM app_events
         WHERE event_type = 'message_edited'
           AND message_id = 'reaction-noop-target'`,
      ).one().count).toBe(1);
    });
    linked.hermes.close();
  });

  it("validates the complete stock follow-up session route", async () => {
    const linked = await setupLinked("Follow-up root");
    const foregroundDeviceId = crypto.randomUUID();
    await linked.gateway.stub.registerDevice({ ...linked.gateway.access, deviceId: foregroundDeviceId });
    const child = await createLegacyThread(linked.hermes, linked.root.channelId,
      "follow-up-child", "Follow-up child");
    const warm = await submitAndReceive(linked, child.thread_id,
      "follow-up-owner-source");
    linked.hermes.send({ type: "inbound_ack", bufferId: warm.bufferId });
    const ownerId = warm.event.source.user_id;
    const follow = async (requestId: string, sessionKey: string,
      metadata: Record<string, string> = {}, chatId?: string) =>
      (await outbound(linked.hermes, requestId, {
        op: "follow_up", session_key: sessionKey, kind: "relay.follow_up",
        content: requestId, metadata,
        ...(chatId === undefined ? {} : { chat_id: chatId }),
      })).result;
    expect(await follow("follow-group-owner",
      `agent:main:relay:group:${linked.root.channelId}:${ownerId}`))
      .toMatchObject({ success: true });
    expect(await follow("follow-group-shared",
      `agent:main:relay:group:${linked.root.channelId}`))
      .toMatchObject({ success: true });
    expect(await follow("follow-thread-shared",
      `agent:main:relay:thread:${linked.root.channelId}:${child.thread_id}`))
      .toMatchObject({ success: true });
    expect(await follow("follow-foreign-owner",
      `agent:main:relay:group:${linked.root.channelId}:foreign-owner`))
      .toEqual(rejected);
    expect(await follow("follow-wrong-kind",
      `agent:main:relay:dm:${linked.root.channelId}`)).toEqual(rejected);
    expect(await follow("follow-malformed-no-fallback", "malformed", {},
      linked.root.channelId)).toEqual(rejected);
    expect(await follow("follow-root-child-contradiction",
      `agent:main:relay:group:${linked.root.channelId}`,
      { thread_id: child.thread_id })).toEqual(rejected);
    expect(await follow("follow-thread-owner-unsupported",
      `agent:main:relay:thread:${linked.root.channelId}:${child.thread_id}:${ownerId}`))
      .toEqual(rejected);
    linked.hermes.close();

    const dmGateway = await enrollGateway();
    await dmGateway.stub.testSetNewHermesConnectionDescriptorProfile("rich");
    const dm = await dmGateway.stub.createChannel({
      ...dmGateway.access, displayName: "Follow-up DM",
    });
    const dmHermes = await ready(dmGateway, "rich");
    expect((await outbound(dmHermes, "follow-dm-default", {
      op: "follow_up", session_key: `agent:main:relay:dm:${dm.channelId}`,
      kind: "relay.follow_up", content: "DM continuation", metadata: {},
    })).result).toMatchObject({ success: true });
    dmHermes.close();
  });

  it("qualifies topology with stored recipient generation and emits a hint only", async () => {
    const linked = await setupLinked("Topology root");
    const deviceId = crypto.randomUUID();
    const registered = await linked.gateway.stub.registerDevice({
      ...linked.gateway.access,
      deviceId,
    });
    const profile = await linked.gateway.stub.putCapabilityProfile({
      ...linked.gateway.access,
      deviceId,
      deviceGeneration: registered.deviceGeneration,
      expectedRevision: 0,
      capabilities: ["linked_threads"],
    });
    const live = await openLinkedApp(linked.gateway, {
      deviceId,
      deviceGeneration: registered.deviceGeneration,
      capabilityRevision: profile.capabilityRevision,
    });
    expect(await live.next()).toEqual({
      type: "live",
      event: { version: 1, type: "transient_status_reset" },
    });

    const child = await createLegacyThread(
      linked.hermes,
      linked.root.channelId,
      "topology-create",
      "Topology child",
    );
    expect(await live.next()).toEqual({
      type: "live",
      event: { version: 1, type: "topology_changed" },
    });
    await runInDurableObject(linked.gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{ events: number; recipients: number }>(
        `SELECT
          (SELECT COUNT(*) FROM app_events) AS events,
          (SELECT COUNT(*) FROM event_recipients) AS recipients`,
      ).one()).toEqual({ events: 0, recipients: 0 });
    });
    const base = await appRequest(
      linked.gateway,
      `/v1/relay/gateways/${linked.gateway.gatewayId}/channels`,
    );
    expect(await base.json()).toEqual({
      channels: [
        linked.root,
        expect.objectContaining({
          gatewayId: linked.gateway.gatewayId,
          channelId: child.thread_id,
          displayName: "Topology child",
          archived: false,
          home: false,
        }),
      ],
    });
    const topology = await appRequest(
      linked.gateway,
      topologyPath(linked.gateway, {
        deviceId,
        deviceGeneration: registered.deviceGeneration,
        capabilityRevision: profile.capabilityRevision,
      }),
    );
    expect(topology.status).toBe(200);
    expect(await topology.json()).toEqual({
      protocolVersion: 2,
      deviceGeneration: registered.deviceGeneration,
      capabilityRevision: profile.capabilityRevision,
      channels: [
        { ...linked.root, parentChannelId: null },
        expect.objectContaining({
          gatewayId: linked.gateway.gatewayId,
          channelId: child.thread_id,
          displayName: "Topology child",
          archived: false,
          home: false,
          parentChannelId: linked.root.channelId,
        }),
      ],
    });

    const unprofiledId = crypto.randomUUID();
    const unprofiled = await linked.gateway.stub.registerDevice({
      ...linked.gateway.access,
      deviceId: unprofiledId,
    });
    const claimed = await appRequest(
      linked.gateway,
      topologyPath(linked.gateway, {
        deviceId: unprofiledId,
        deviceGeneration: unprofiled.deviceGeneration,
        capabilityRevision: 0,
      }),
    );
    expect(claimed.status).toBe(406);
    expect(await claimed.json()).toEqual({ error: "unsupported_capabilities" });
    live.close();
    linked.hermes.close();
  });

  it("keeps rename ownership, archive authority, and deletion replay durable", async () => {
    const linked = await setupLinked("Lifecycle root");
    const foregroundDeviceId = crypto.randomUUID();
    await linked.gateway.stub.registerDevice({ ...linked.gateway.access, deviceId: foregroundDeviceId });
    const requestId = "lifecycle-create";
    const created = await createLegacyThread(
      linked.hermes,
      linked.root.channelId,
      requestId,
      "Initial title",
    );
    const childId = created.thread_id;
    expect((await outbound(linked.hermes, "guarded-rename", {
      op: "thread_rename",
      chat_id: linked.root.channelId,
      message_id: childId,
      thread_name: "Connector title",
      metadata: {},
      only_if_connector_created: true,
    })).result).toEqual({ success: true });
    await runInDurableObject(linked.gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{
        connector_initial_name: string;
        connector_title_owned: number;
      }>(
        `SELECT connector_initial_name, connector_title_owned FROM channels
         WHERE channel_id = ?`,
        childId,
      ).one()).toEqual({
        connector_initial_name: "Initial title",
        connector_title_owned: 1,
      });
    });
    expect((await outbound(linked.hermes, "second-guarded-rename", {
      op: "thread_rename",
      chat_id: linked.root.channelId,
      message_id: childId,
      thread_name: "Must fail",
      metadata: {},
      only_if_connector_created: true,
    })).result).toEqual(rejected);
    await linked.gateway.stub.patchChannel({
      ...linked.gateway.access,
      channelId: childId,
      displayName: "Initial title",
    });
    await runInDurableObject(linked.gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{ connector_title_owned: number }>(
        "SELECT connector_title_owned FROM channels WHERE channel_id = ?",
        childId,
      ).one().connector_title_owned).toBe(0);
    });
    expect((await outbound(linked.hermes, "restored-title-guard", {
      op: "thread_rename",
      chat_id: childId,
      message_id: childId,
      thread_name: "Must still fail",
      metadata: { thread_id: childId },
      only_if_connector_created: true,
    })).result).toEqual(rejected);
    expect((await outbound(linked.hermes, "legacy-cas-rename", {
      op: "thread_rename",
      chat_id: childId,
      message_id: childId,
      thread_name: "CAS title",
      metadata: {},
      only_if_current_name: "Initial title",
    })).result).toEqual({ success: true });

    await linked.gateway.stub.testArmCryptoBarrier("thread_rename");
    linked.hermes.send({
      type: "outbound",
      requestId: "archive-racing-rename",
      action: {
        op: "thread_rename",
        chat_id: linked.root.channelId,
        message_id: childId,
        thread_name: "Must lose archive race",
        metadata: { thread_id: childId },
      },
    });
    await linked.gateway.stub.testWaitForCryptoBarrier();
    await linked.gateway.stub.patchChannel({
      ...linked.gateway.access,
      channelId: linked.root.channelId,
      archived: true,
    });
    await linked.gateway.stub.testReleaseCryptoBarrier();
    expect(await linked.hermes.next()).toMatchObject({ result: rejected });
    expect(await linked.gateway.stub.getChannel(
      linked.gateway.access,
      childId,
    )).toMatchObject({ archived: true, displayName: "CAS title" });
    const childUnarchive = await appRequest(
      linked.gateway,
      `/v1/relay/gateways/${linked.gateway.gatewayId}/channels/${childId}`,
      { method: "PATCH", body: JSON.stringify({ archived: false }) },
    );
    expect(childUnarchive.status).toBe(409);
    expect(await childUnarchive.json()).toEqual({ error: "parent_archived" });
    const childSubmit = await appRequest(
      linked.gateway,
      `/v1/relay/gateways/${linked.gateway.gatewayId}/messages`,
      {
        method: "POST",
        body: JSON.stringify({
          channelId: childId,
          clientMessageId: "blocked-child-message",
          text: "blocked",
        }),
      },
    );
    expect(childSubmit.status).toBe(409);
    expect(await childSubmit.json()).toEqual({ error: "channel_archived" });
    const parentDelete = await appRequest(
      linked.gateway,
      `/v1/relay/gateways/${linked.gateway.gatewayId}` +
        `/channels/${linked.root.channelId}`,
      { method: "DELETE" },
    );
    expect(parentDelete.status).toBe(409);
    expect(await parentDelete.json()).toEqual({ error: "channel_has_children" });
    await linked.gateway.stub.patchChannel({
      ...linked.gateway.access,
      channelId: linked.root.channelId,
      archived: false,
    });

    expect(await linked.gateway.stub.deleteChannel({
      ...linked.gateway.access,
      channelId: childId,
    })).toBe(true);
    expect((await outbound(linked.hermes, requestId, {
      op: "thread_create",
      chat_id: linked.root.channelId,
      thread_name: "Initial title",
      metadata: {},
    })).result).toEqual(rejected);
    expect(await linked.gateway.stub.listChannels(linked.gateway.access))
      .toHaveLength(1);

    linked.hermes.close();
    await evictDurableObject(linked.gateway.stub, { webSockets: "close" });
    const fresh = env.GATEWAY_RELAY.getByName(linked.gateway.gatewayId);
    await fresh.testSetNewHermesConnectionDescriptorProfile("linked");
    const restarted = await ready({ ...linked.gateway, stub: fresh }, "linked");
    expect((await outbound(restarted, requestId, {
      op: "thread_create",
      chat_id: linked.root.channelId,
      thread_name: "Initial title",
      metadata: {},
    })).result).toEqual(rejected);
    expect(await fresh.listChannels(linked.gateway.access)).toHaveLength(1);
    restarted.close();
  });

  it("routes child prompt answers and live Stop through the same stored source", async () => {
    const linked = await setupLinked("Control root");
    const child = await createLegacyThread(
      linked.hermes,
      linked.root.channelId,
      "control-child",
      "Control child",
    );
    const deviceId = crypto.randomUUID();
    const registered = await linked.gateway.stub.registerDevice({
      ...linked.gateway.access,
      deviceId,
    });
    const profile = await linked.gateway.stub.putCapabilityProfile({
      ...linked.gateway.access,
      deviceId,
      deviceGeneration: registered.deviceGeneration,
      expectedRevision: 0,
      capabilities: ["interactive_prompts", "linked_threads", "live_stop"],
    });
    const admission: ControlAdmission = {
      ...linked.gateway.access,
      deviceId,
      deviceGeneration: registered.deviceGeneration,
      capabilityRevision: profile.capabilityRevision,
      acceptedCapabilities: [...linkedCapabilities],
    };
    const warm = await submitAndReceive(
      linked,
      child.thread_id,
      "control-owner-source",
    );
    linked.hermes.send({ type: "inbound_ack", bufferId: warm.bufferId });

    const promptId = "a1b2c3.1234abcd";
    const prompt = await outbound(linked.hermes, "abcdef0123456789abcdef0123456789", {
      op: "prompt",
      chat_id: linked.root.channelId,
      content: "Approve the child operation?",
      prompt_kind: "approval",
      prompt_id: promptId,
      options: [
        { id: "once", label: "Allow Once", style: "primary" },
        { id: "deny", label: "Deny", style: "danger" },
      ],
      reply_to: null,
      metadata: {
        user_id: warm.event.source.user_id,
        thread_id: child.thread_id,
      },
    });
    expect(prompt.result).toMatchObject({ success: true });
    const promptMessageId = (prompt.result as { message_id: string }).message_id;
    const accepted = await linked.gateway.stub.submitPromptAnswer({
      ...admission,
      type: "answer_prompt",
      channelId: child.thread_id,
      answerId: crypto.randomUUID(),
      promptMessageId,
      promptId,
      optionId: "once",
    });
    const answer = await linked.hermes.next() as InboundFrame;
    expect(answer).toMatchObject({
      bufferId: accepted.bufferId,
      event: {
        message_type: "command",
        source: {
          chat_id: linked.root.channelId,
          chat_type: "thread",
          thread_id: child.thread_id,
        },
      },
    });
    linked.hermes.send({ type: "inbound_ack", bufferId: answer.bufferId });
    const stop = linked.gateway.stub.requestLiveStop({
      ...admission,
      type: "stop_run",
      channelId: child.thread_id,
      clientActionId: crypto.randomUUID(),
    });
    const stopFrame = await linked.hermes.next() as InboundFrame;
    expect(stopFrame).toMatchObject({
      event: {
        text: "/stop",
        message_type: "command",
        source: {
          chat_id: linked.root.channelId,
          chat_type: "thread",
          thread_id: child.thread_id,
        },
      },
    });
    await expect(stop).resolves.toMatchObject({ state: "requested" });
    linked.hermes.close();
  });

  it("archives every open child prompt atomically across restore and restart", async () => {
    const linked = await setupLinked("Atomic open root");
    const child = await createLegacyThread(linked.hermes, linked.root.channelId,
      "atomic-open-child", "Atomic open child");
    const { admission, ownerId } = await linkedControlAdmission(linked,
      child.thread_id, "atomic-open-owner");
    const firstPromptId = "a1b2c3.11111111";
    const firstMessageId = await createLinkedPrompt(linked, child.thread_id,
      ownerId, firstPromptId, "11111111111111111111111111111111");

    await linked.gateway.stub.testArmCryptoBarrier("prompt_edit");
    const archive = linked.gateway.stub.patchChannel({
      ...linked.gateway.access,
      channelId: linked.root.channelId,
      archived: true,
    });
    await linked.gateway.stub.testWaitForCryptoBarrier();
    await linked.gateway.stub.patchChannel({
      ...linked.gateway.access,
      channelId: linked.root.channelId,
      archived: false,
    });
    const secondPromptId = "a1b2c3.22222222";
    const secondMessageId = await createLinkedPrompt(linked, child.thread_id,
      ownerId, secondPromptId, "22222222222222222222222222222222");
    await linked.gateway.stub.testReleaseCryptoBarrier();
    await expect(archive).resolves.toMatchObject({ archived: true });
    expect(await linked.gateway.stub.getChannel(linked.gateway.access,
      linked.root.channelId)).toMatchObject({ archived: true });
    await expectPromptRows(linked.gateway, [
      { promptId: firstPromptId, state: "response_window_closed" },
      { promptId: secondPromptId, state: "response_window_closed" },
    ]);
    const archivedEvents = await linked.gateway.stub.readEventsV2({
      ...admission, acceptedCapabilities: [...admission.acceptedCapabilities],
      afterCursor: 0,
    });
    expect(archivedEvents.kind).toBe("events");
    if (archivedEvents.kind !== "events") {
      throw new Error("missing_archived_prompt_events");
    }
    expect(archivedEvents.events.filter((event) =>
      event.type === "message_edited" &&
      (event.messageId === firstMessageId || event.messageId === secondMessageId))
      .map((event) => event.metadata.contentKind === "prompt"
        ? event.metadata.prompt.state
        : null)).toEqual([
        "response_window_closed",
        "response_window_closed",
      ]);
    await linked.gateway.stub.acknowledge({
      ...linked.gateway.access, deviceId: admission.deviceId,
      throughCursor: archivedEvents.events.at(-1)!.sequence,
    });

    await linked.gateway.stub.patchChannel({
      ...linked.gateway.access,
      channelId: linked.root.channelId,
      archived: false,
    });
    const firstAnswer = await linkedActionRequest(linked.gateway, admission, {
      type: "answer_prompt", channelId: child.thread_id,
      answerId: crypto.randomUUID(), promptMessageId: firstMessageId,
      promptId: firstPromptId, optionId: "once",
    });
    expect(firstAnswer.status).toBe(409);
    expect(await firstAnswer.json()).toEqual({ error: "prompt_unavailable" });
    const secondAnswer = await linkedActionRequest(linked.gateway, admission, {
      type: "answer_prompt", channelId: child.thread_id,
      answerId: crypto.randomUUID(), promptMessageId: secondMessageId,
      promptId: secondPromptId, optionId: "once",
    });
    expect(secondAnswer.status).toBe(409);
    expect(await secondAnswer.json()).toEqual({ error: "prompt_unavailable" });
    linked.hermes.close();
    await evictDurableObject(linked.gateway.stub, { webSockets: "close" });
    const fresh = env.GATEWAY_RELAY.getByName(linked.gateway.gatewayId);
    await expectPromptRows({ ...linked.gateway, stub: fresh }, [
      { promptId: firstPromptId, state: "response_window_closed" },
      { promptId: secondPromptId, state: "response_window_closed" },
    ]);
  });

  it("atomically closes submitted child prompts and their queued answers", async () => {
    const linked = await setupLinked("Atomic submitted root");
    const child = await createLegacyThread(linked.hermes, linked.root.channelId,
      "atomic-submitted-child", "Atomic submitted child");
    const { admission, ownerId } = await linkedControlAdmission(linked,
      child.thread_id, "atomic-submitted-owner");
    const promptId = "a1b2c3.33333333";
    const promptMessageId = await createLinkedPrompt(linked, child.thread_id,
      ownerId, promptId, "33333333333333333333333333333333");
    const answerAction = {
      ...admission, type: "answer_prompt", channelId: child.thread_id,
      answerId: crypto.randomUUID(), promptMessageId, promptId,
      optionId: "once",
    } as const;
    const acceptedAnswer = await linked.gateway.stub.submitPromptAnswer(
      answerAction,
    );
    await linked.hermes.next();

    await linked.gateway.stub.testArmCryptoBarrier("prompt_edit");
    const archive = linked.gateway.stub.patchChannel({
      ...linked.gateway.access,
      channelId: linked.root.channelId,
      archived: true,
    });
    await linked.gateway.stub.testWaitForCryptoBarrier();
    await linked.gateway.stub.patchChannel({
      ...linked.gateway.access,
      channelId: linked.root.channelId,
      archived: false,
    });
    await linked.gateway.stub.testReleaseCryptoBarrier();
    await expect(archive).resolves.toMatchObject({ archived: true });
    await linked.gateway.stub.patchChannel({
      ...linked.gateway.access,
      channelId: linked.root.channelId,
      archived: false,
    });
    await expectPromptRows(linked.gateway, [
      { promptId, state: "outcome_unknown" },
    ]);
    await runInDurableObject(linked.gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM inbound_queue",
      ).one().count).toBe(0);
      expect(state.storage.sql.exec<{ state: string }>(
        "SELECT state FROM app_prompt_answers WHERE prompt_id = ?",
        promptId,
      ).one().state).toBe("outcome_unknown");
    });
    expect(await linked.gateway.stub.submitPromptAnswer(answerAction))
      .toEqual(acceptedAnswer);
    const rejectedAnswer = await linkedActionRequest(linked.gateway, admission, {
      type: "answer_prompt", channelId: child.thread_id,
      answerId: crypto.randomUUID(), promptMessageId, promptId,
      optionId: "once",
    });
    expect(rejectedAnswer.status).toBe(409);
    expect(await rejectedAnswer.json()).toEqual({
      error: "prompt_already_answered",
    });
    linked.hermes.close();
    await evictDurableObject(linked.gateway.stub, { webSockets: "close" });
    const fresh = env.GATEWAY_RELAY.getByName(linked.gateway.gatewayId);
    await expectPromptRows({ ...linked.gateway, stub: fresh }, [
      { promptId, state: "outcome_unknown" },
    ]);
  });

  it("lets child deletion win after create commits but before its result", async () => {
    const linked = await setupLinked("Create race root");
    const requestId = "create-result-delete-race";
    await linked.gateway.stub.testArmCryptoBarrier("thread_create_result");
    linked.hermes.send({
      type: "outbound",
      requestId,
      action: {
        op: "thread_create",
        chat_id: linked.root.channelId,
        thread_name: "Delete before result",
        metadata: {},
      },
    });
    await linked.gateway.stub.testWaitForCryptoBarrier();
    const childId = await runInDurableObject(
      linked.gateway.stub,
      (_instance, state) => state.storage.sql.exec<{ conversation_id: string }>(
        "SELECT conversation_id FROM relay_conversations WHERE legacy_channel_id IS NULL AND root_channel_id = ?",
        linked.root.channelId,
      ).one().conversation_id,
    );
    await runInDurableObject(linked.gateway.stub,(_instance,state) => state.storage.transactionSync(() => {
      new ConversationStore(state.storage.sql,state.storage.kv).tombstone(linked.root.channelId,childId,1,Date.now());
    }));
    await linked.gateway.stub.testReleaseCryptoBarrier();
    expect(await linked.hermes.next()).toMatchObject({ result: rejected });
    expect((await outbound(linked.hermes, requestId, {
      op: "thread_create",
      chat_id: linked.root.channelId,
      thread_name: "Delete before result",
      metadata: {},
    })).result).toEqual(rejected);
    expect(await linked.gateway.stub.listChannels(linked.gateway.access))
      .toEqual([linked.root]);
    linked.hermes.close();
  });

  it("scrubs only the deleted child's exact creation receipt", async () => {
    const linked = await setupLinked("Receipt root");
    const createRequestId = "receipt-child-create";
    const child = await createLegacyThread(linked.hermes, linked.root.channelId,
      createRequestId, "Receipt child");
    const parentSendRequestId = "receipt-parent-send";
    const parentSendAction = {
      op: "send", chat_id: linked.root.channelId,
      message_id: child.thread_id,
      content: "parent message with child-shaped identity", metadata: {},
    };
    const firstSend = await outbound(linked.hermes, parentSendRequestId,
      parentSendAction);
    expect(firstSend.result).toEqual({
      success: true, message_id: child.thread_id,
    });
    expect(await linked.gateway.stub.deleteChannel({
      ...linked.gateway.access, channelId: child.thread_id,
    })).toBe(true);
    expect((await outbound(linked.hermes, createRequestId, {
      op: "thread_create", chat_id: linked.root.channelId,
      thread_name: "Receipt child", metadata: {},
    })).result).toEqual(rejected);
    expect((await outbound(linked.hermes, parentSendRequestId,
      parentSendAction)).result).toEqual(firstSend.result);
    expect(await linked.gateway.stub.testReadMessageContent({
      access: linked.gateway.access, channelId: linked.root.channelId,
      messageId: child.thread_id,
    })).toBe("parent message with child-shaped identity");
    linked.hermes.close();
  });

  it("returns a committed child deletion when account purge races delivery", async () => {
    const linked = await setupLinked("Delete purge root");
    const child = await createLegacyThread(linked.hermes, linked.root.channelId,
      "delete-purge-child", "Delete purge child");
    const deviceId = crypto.randomUUID();
    const device = await linked.gateway.stub.registerDevice({
      ...linked.gateway.access, deviceId,
    });
    const profile = await linked.gateway.stub.putCapabilityProfile({
      ...linked.gateway.access, deviceId,
      deviceGeneration: device.deviceGeneration, expectedRevision: 0,
      capabilities: ["linked_threads"],
    });
    const live = await openLinkedApp(linked.gateway, {
      deviceId, deviceGeneration: device.deviceGeneration,
      capabilityRevision: profile.capabilityRevision,
    });
    await live.next();
    await linked.gateway.stub.testArmCryptoBarrier("channel_delete_result");
    const deletion = linked.gateway.stub.deleteChannel({
      ...linked.gateway.access, channelId: child.thread_id,
    });
    await linked.gateway.stub.testWaitForCryptoBarrier();
    const purge = linked.gateway.stub.purge(linked.gateway.access);
    await expect(purge).resolves.toBe(true);
    await linked.gateway.stub.testReleaseCryptoBarrier();
    await expect(deletion).resolves.toBe(true);
    await expect(live.closed()).resolves.toMatchObject({ code: 4401 });
    await expect(live.next(50)).rejects.toThrow("websocket_frame_timeout");
    linked.hermes.close();
  });

  it("rechecks a child submission after parent archive and drains another root", async () => {
    const linked = await setupLinked("Archived family root");
    const foregroundDeviceId = crypto.randomUUID();
    await linked.gateway.stub.registerDevice({ ...linked.gateway.access, deviceId: foregroundDeviceId });
    const child = await createLegacyThread(
      linked.hermes,
      linked.root.channelId,
      "archive-family-child",
      "Archived family child",
    );
    const activeRoot = await linked.gateway.stub.createChannel({
      ...linked.gateway.access,
      displayName: "Independent active root",
    });

    await linked.gateway.stub.testArmCryptoBarrier("submit");
    const racedSubmit = appRequest(
      linked.gateway,
      `/v1/relay/gateways/${linked.gateway.gatewayId}/messages`,
      {
        method: "POST",
        body: JSON.stringify({
          channelId: child.thread_id,
          clientMessageId: "archive-after-submit-await",
          text: "must not commit",
        }),
      },
    );
    await linked.gateway.stub.testWaitForCryptoBarrier();
    await linked.gateway.stub.patchChannel({
      ...linked.gateway.access,
      channelId: linked.root.channelId,
      archived: true,
    });
    await linked.gateway.stub.testReleaseCryptoBarrier();
    expect((await racedSubmit).status).toBe(404);
    await runInDurableObject(linked.gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{ total: number }>(
        `SELECT
          (SELECT COUNT(*) FROM messages WHERE message_id = ?) +
          (SELECT COUNT(*) FROM inbound_queue WHERE client_message_id = ?) +
          (SELECT COUNT(*) FROM user_submissions WHERE client_message_id = ?) +
          (SELECT COUNT(*) FROM app_events WHERE message_id = ?) AS total`,
        "archive-after-submit-await",
        "archive-after-submit-await",
        "archive-after-submit-await",
        "archive-after-submit-await",
      ).one().total).toBe(0);
    });

    await linked.gateway.stub.patchChannel({
      ...linked.gateway.access,
      channelId: linked.root.channelId,
      archived: false,
    });
    linked.hermes.send({ type: "going_idle" });
    expect(await linked.hermes.next()).toEqual({ type: "going_idle_ack" });
    await linked.gateway.stub.submitUserMessage({
      ...linked.gateway.access,
      channelId: child.thread_id,
      clientMessageId: "archived-family-queued-first",
      text: "must be skipped after archive",
    });
    await linked.gateway.stub.submitUserMessage({
      ...linked.gateway.access,
      channelId: activeRoot.channelId,
      clientMessageId: "active-root-queued-second",
      text: "must drain despite older archived family work",
    });
    await linked.gateway.stub.patchChannel({
      ...linked.gateway.access,
      channelId: linked.root.channelId,
      archived: true,
    });
    linked.hermes.close();
    const replacement = await ready(linked.gateway, "linked");
    const received = await replacement.next() as InboundFrame;
    expect(received.event.source).toMatchObject({
      chat_id: activeRoot.channelId,
      chat_type: "group",
      thread_id: null,
    });
    const queuedMessages = () => runInDurableObject(
      linked.gateway.stub,
      (_instance, state) => state.storage.sql.exec<{ client_message_id: string }>(
        "SELECT client_message_id FROM inbound_queue ORDER BY client_message_id",
      ).toArray(),
    );
    await linked.gateway.stub.testArmCryptoBarrier("inbound_ack");
    try {
      replacement.send({ type: "inbound_ack", bufferId: received.bufferId });
      await linked.gateway.stub.testWaitForCryptoBarrier();
      expect(await queuedMessages()).toEqual([
        { client_message_id: "active-root-queued-second" },
        { client_message_id: "archived-family-queued-first" },
      ]);
      await linked.gateway.stub.testReleaseCryptoBarrier();
      // Sending a frame does not await its asynchronous durable ACK processing.
      await expect.poll(queuedMessages).toEqual([
        { client_message_id: "archived-family-queued-first" },
      ]);
    } finally {
      await linked.gateway.stub.testReleaseCryptoBarrier();
      replacement.close();
    }
  });

  it("settles an archived in-flight child before draining another root", async () => {
    const linked = await setupLinked("Queue archive root");
    const foregroundDeviceId = crypto.randomUUID();
    await linked.gateway.stub.registerDevice({ ...linked.gateway.access, deviceId: foregroundDeviceId });
    const child = await createLegacyThread(linked.hermes, linked.root.channelId,
      "queue-archive-child", "Queue archive child");
    const activeRoot = await linked.gateway.stub.createChannel({
      ...linked.gateway.access, displayName: "Queue archive active root",
    });
    const blocked = await submitAndReceive(linked, child.thread_id,
      "queue-archive-blocked");
    await linked.gateway.stub.submitUserMessage({
      ...linked.gateway.access,
       channelId: activeRoot.channelId,
      clientMessageId: "queue-archive-next", text: "next active work",
    });
    await linked.gateway.stub.patchChannel({
      ...linked.gateway.access, channelId: linked.root.channelId,
      archived: true,
    });
    linked.hermes.send({ type: "inbound_ack", bufferId: blocked.bufferId });
    const next = await linked.hermes.next(200) as InboundFrame;
    expect(next.event.source).toMatchObject({
      chat_id: activeRoot.channelId, chat_type: "group", thread_id: null,
    });
    linked.hermes.send({ type: "inbound_ack", bufferId: next.bufferId });
    linked.hermes.send({ type: "hello", platform: "relay", botId: "" });
    expect(await linked.hermes.next()).toEqual(createDescriptorFrame("linked"));
    await runInDurableObject(linked.gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM inbound_queue",
      ).one().count).toBe(0);
      const attachment = state.getWebSockets("hermes")[0]!
        .deserializeAttachment() as { activeBufferId?: string };
      expect(attachment.activeBufferId).toBeUndefined();
    });
    await linked.gateway.stub.patchChannel({
      ...linked.gateway.access, channelId: linked.root.channelId,
      archived: false,
    });
    linked.hermes.send({ type: "hello", platform: "relay", botId: "" });
    expect(await linked.hermes.next()).toEqual(createDescriptorFrame("linked"));
    linked.hermes.close();
  });

  it("drains after archive removes an in-flight prompt answer", async () => {
    const linked = await setupLinked("Queue prompt root");
    const child = await createLegacyThread(linked.hermes, linked.root.channelId,
      "queue-prompt-child", "Queue prompt child");
    const activeRoot = await linked.gateway.stub.createChannel({
      ...linked.gateway.access, displayName: "Queue prompt active root",
    });
    const { admission, ownerId } = await linkedControlAdmission(linked,
      child.thread_id, "queue-prompt-owner");
    const promptId = "a1b2c3.44444444";
    const promptMessageId = await createLinkedPrompt(linked, child.thread_id,
      ownerId, promptId, "44444444444444444444444444444444");
    const answer = {
      ...admission, type: "answer_prompt", channelId: child.thread_id,
      answerId: crypto.randomUUID(), promptMessageId, promptId,
      optionId: "once",
    } as const;
    const accepted = await linked.gateway.stub.submitPromptAnswer(answer);
    const blocked = await linked.hermes.next() as InboundFrame;
    expect(blocked.bufferId).toBe(accepted.bufferId);
    await linked.gateway.stub.submitUserMessage({
      ...linked.gateway.access,
       channelId: activeRoot.channelId,
      clientMessageId: "queue-prompt-next", text: "next after prompt",
    });
    await linked.gateway.stub.testArmCryptoBarrier("inbound_ack");
    linked.hermes.send({ type: "inbound_ack", bufferId: blocked.bufferId });
    await linked.gateway.stub.testWaitForCryptoBarrier();
    const archive = linked.gateway.stub.patchChannel({
      ...linked.gateway.access, channelId: linked.root.channelId,
      archived: true,
    });
    await archive;
    await linked.gateway.stub.testReleaseCryptoBarrier();
    const next = await linked.hermes.next(200) as InboundFrame;
    expect(next.event.source).toMatchObject({
      chat_id: activeRoot.channelId, chat_type: "group", thread_id: null,
    });
    linked.hermes.send({ type: "inbound_ack", bufferId: blocked.bufferId });
    linked.hermes.send({ type: "inbound_ack", bufferId: next.bufferId });
    linked.hermes.send({ type: "hello", platform: "relay", botId: "" });
    expect(await linked.hermes.next()).toEqual(createDescriptorFrame("linked"));
    await linked.gateway.stub.patchChannel({
      ...linked.gateway.access, channelId: linked.root.channelId,
      archived: false,
    });
    expect(await linked.gateway.stub.submitPromptAnswer(answer)).toEqual(accepted);
    await runInDurableObject(linked.gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{ state: string }>(
        "SELECT state FROM app_prompts WHERE prompt_id = ?", promptId,
      ).one().state).toBe("outcome_unknown");
      expect(state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM inbound_queue",
      ).one().count).toBe(0);
    });
    linked.hermes.close();
  });

  it("drains after deleting an in-flight child without accepting its late ACK", async () => {
    const linked = await setupLinked("Queue delete root");
    const foregroundDeviceId = crypto.randomUUID();
    await linked.gateway.stub.registerDevice({ ...linked.gateway.access, deviceId: foregroundDeviceId });
    const child = await createLegacyThread(linked.hermes, linked.root.channelId,
      "queue-delete-child", "Queue delete child");
    const activeRoot = await linked.gateway.stub.createChannel({
      ...linked.gateway.access, displayName: "Queue delete active root",
    });
    const blocked = await submitAndReceive(linked, child.thread_id,
      "queue-delete-blocked");
    await linked.gateway.stub.submitUserMessage({
      ...linked.gateway.access,
       channelId: activeRoot.channelId,
      clientMessageId: "queue-delete-next", text: "next after deletion",
    });
    expect(await linked.gateway.stub.deleteChannel({
      ...linked.gateway.access, channelId: child.thread_id,
    })).toBe(true);
    linked.hermes.send({ type: "inbound_ack", bufferId: blocked.bufferId });
    const next = await linked.hermes.next(200) as InboundFrame;
    expect(next.event.source).toMatchObject({
      chat_id: activeRoot.channelId, chat_type: "group", thread_id: null,
    });
    linked.hermes.send({ type: "inbound_ack", bufferId: blocked.bufferId });
    linked.hermes.send({ type: "inbound_ack", bufferId: next.bufferId });
    linked.hermes.send({ type: "hello", platform: "relay", botId: "" });
    expect(await linked.hermes.next()).toEqual(createDescriptorFrame("linked"));
    await runInDurableObject(linked.gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM inbound_queue",
      ).one().count).toBe(0);
      expect(state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM messages WHERE channel_id = ?",
        child.thread_id,
      ).one().count).toBe(0);
    });
    linked.hermes.close();
  });

  it("restore alone wakes retained ordinary work on a ready idle socket", async () => {
    const linked = await setupLinked("Queue restore root");
    const foregroundDeviceId = crypto.randomUUID();
    await linked.gateway.stub.registerDevice({ ...linked.gateway.access, deviceId: foregroundDeviceId });
    const child = await createLegacyThread(linked.hermes, linked.root.channelId,
      "queue-restore-child", "Queue restore child");
    linked.hermes.send({ type: "going_idle" });
    expect(await linked.hermes.next()).toEqual({ type: "going_idle_ack" });
    await linked.gateway.stub.submitUserMessage({
      ...linked.gateway.access,
       channelId: child.thread_id,
      clientMessageId: "queue-restore-blocked", text: "restore this work",
    });
    await linked.gateway.stub.patchChannel({
      ...linked.gateway.access, channelId: linked.root.channelId,
      archived: true,
    });
    linked.hermes.close();
    const readyWhileArchived = await ready(linked.gateway, "linked");
    await linked.gateway.stub.patchChannel({
      ...linked.gateway.access, channelId: linked.root.channelId,
      archived: false,
    });
    const restored = await readyWhileArchived.next(200) as InboundFrame;
    expect(restored.event.source).toMatchObject({
      chat_id: linked.root.channelId, chat_type: "thread",
      thread_id: child.thread_id,
    });
    readyWhileArchived.send({
      type: "inbound_ack", bufferId: restored.bufferId,
    });
    readyWhileArchived.send({ type: "hello", platform: "relay", botId: "" });
    expect(await readyWhileArchived.next()).toEqual(
      createDescriptorFrame("linked"),
    );
    await runInDurableObject(linked.gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM inbound_queue",
      ).one().count).toBe(0);
    });
    readyWhileArchived.close();
  });

  it("preserves the active receipt across batched ACK and idle frames", async () => {
    const linked = await setupLinked("Queue frame root");
    const foregroundDeviceId = crypto.randomUUID();
    await linked.gateway.stub.registerDevice({ ...linked.gateway.access, deviceId: foregroundDeviceId });
    const blocked = await submitAndReceive(
      linked,
      linked.root.channelId,
      "queue-frame-blocked",
    );
    await linked.gateway.stub.submitUserMessage({
      ...linked.gateway.access,
      channelId: linked.root.channelId,
      clientMessageId: "queue-frame-next",
      text: "next after batched idle",
    });

    sendFrameBatch(linked.hermes, [
      { type: "inbound_ack", bufferId: blocked.bufferId },
      { type: "going_idle" },
    ]);
    const next = await linked.hermes.next() as InboundFrame;
    expect(next.bufferId).not.toBe(blocked.bufferId);
    expect(await linked.hermes.next()).toEqual({ type: "going_idle_ack" });

    sendFrameBatch(linked.hermes, [
      { type: "inbound_ack", bufferId: blocked.bufferId },
      { type: "hello", platform: "relay", botId: "" },
    ]);
    expect(await linked.hermes.next()).toEqual(createDescriptorFrame("linked"));
    await runInDurableObject(linked.gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{ buffer_id: string; client_message_id: string }>(
        "SELECT buffer_id, client_message_id FROM inbound_queue",
      ).toArray()).toEqual([{
        buffer_id: next.bufferId,
        client_message_id: "queue-frame-next",
      }]);
      const attachment = state.getWebSockets("hermes")[0]!
        .deserializeAttachment() as {
          activeBufferId?: string;
          bufferedOnly?: boolean;
        };
      expect(attachment).toMatchObject({
        activeBufferId: next.bufferId,
        bufferedOnly: true,
      });
    });

    sendFrameBatch(linked.hermes, [
      { type: "inbound_ack", bufferId: next.bufferId },
      { type: "hello", platform: "relay", botId: "" },
    ]);
    expect(await linked.hermes.next()).toEqual(createDescriptorFrame("linked"));
    await runInDurableObject(linked.gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM inbound_queue",
      ).one().count).toBe(0);
      const attachment = state.getWebSockets("hermes")[0]!
        .deserializeAttachment() as { activeBufferId?: string };
      expect(attachment.activeBufferId).toBeUndefined();
    });

    linked.hermes.close();
    const replacement = await ready(linked.gateway, "linked");
    await expect(replacement.next(50)).rejects.toThrow(
      "websocket_frame_timeout",
    );
    replacement.close();
  });

  it("dispatches once across two hello frames in one message", async () => {
    const gateway = await enrollGateway();
    await gateway.stub.testSetNewHermesConnectionDescriptorProfile("linked");
    const root = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Queue hello root",
    });
    const foregroundDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: foregroundDeviceId });

    // Public review has joined its temporary socket; this original measured socket has not sent HELLO.
    const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
    await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: root.channelId,
      clientMessageId: "queue-before-hello",
      text: "queued before handshake",
    });

    const hello = { type: "hello", platform: "relay", botId: "" };
    sendFrameBatch(hermes, [hello, hello]);
    expect(await hermes.next()).toEqual(createDescriptorFrame("linked"));
    const inbound = await hermes.next() as InboundFrame;
    expect(inbound.event.source).toMatchObject({
      chat_id: root.channelId,
      chat_type: "group",
      thread_id: null,
    });
    expect(await hermes.next()).toEqual(createDescriptorFrame("linked"));

    sendFrameBatch(hermes, [
      { type: "inbound_ack", bufferId: inbound.bufferId },
      hello,
    ]);
    expect(await hermes.next()).toEqual(createDescriptorFrame("linked"));
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM inbound_queue",
      ).one().count).toBe(0);
      const attachment = state.getWebSockets("hermes")[0]!
        .deserializeAttachment() as { activeBufferId?: string };
      expect(attachment.activeBufferId).toBeUndefined();
    });
    hermes.close();
  });

  it("keeps the physical 32-channel cap while stock adds a row-free thread", async () => {
    const linked = await setupLinked("Quota root");
    for (let index = 0; index < 31; index += 1) {
      await createLegacyThread(
        linked.hermes,
        linked.root.channelId,
        `quota-child-${index}`,
        `Quota child ${index}`,
      );
    }
    expect((await outbound(linked.hermes, "quota-overflow", {
      op: "thread_create",
      chat_id: linked.root.channelId,
      thread_name: "Quota overflow",
      metadata: {},
    })).result).toMatchObject({success:true});
    expect(await linked.gateway.stub.listChannels(linked.gateway.access))
      .toHaveLength(32);
    linked.hermes.close();
  }, 10_000);

  it("creates over 32 stock conversations with one physical channel",async () => {
    const linked=await setupLinked("Row-free stock root");
    const ids=new Set<string>();
    for(let n=0;n<40;n++) {
      const frame=await outbound(linked.hermes,`row-free-${n}`,{op:"thread_create",chat_id:linked.root.channelId,thread_name:`Thread ${n}`,metadata:{}});
      expect(frame.result).toMatchObject({success:true});
      ids.add((frame.result as {thread_id:string}).thread_id);
    }
    expect(ids.size).toBe(40);
    await runInDurableObject(linked.gateway.stub,(_instance,state) => {
      expect(state.storage.sql.exec<{n:number}>("SELECT COUNT(*) AS n FROM channels").one().n).toBe(1);
      expect(state.storage.sql.exec<{n:number}>("SELECT COUNT(*) AS n FROM relay_conversations WHERE legacy_channel_id IS NULL").one().n).toBe(40);
    });
    linked.hermes.close();
  },20_000);

  it("migrates schema 10 roots as immutable DM routing", async () => {
    const gateway = await enrollGateway();
    const root = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Legacy schema root",
    });
    await runInDurableObject(gateway.stub, async (_instance, state) => {
      await downgradeOperationalFixture(state);
      state.storage.sql.exec("DROP INDEX channel_parent");
      state.storage.sql.exec("ALTER TABLE channels DROP COLUMN parent_channel_id");
      state.storage.sql.exec("ALTER TABLE channels DROP COLUMN connector_initial_name");
      state.storage.sql.exec("ALTER TABLE channels DROP COLUMN connector_title_owned");
      state.storage.sql.exec("ALTER TABLE channels DROP COLUMN root_routing_mode");
      state.storage.sql.exec("DELETE FROM _sql_schema_migrations WHERE version >= 11");
    });
    await evictDurableObject(gateway.stub, { webSockets: "close" });
    const fresh = env.GATEWAY_RELAY.getByName(gateway.gatewayId);
    await runInDurableObject(fresh, (_instance, state) => {
      expect(state.storage.sql.exec<{ version: number }>(
        "SELECT MAX(version) AS version FROM _sql_schema_migrations",
      ).one().version).toBe(19);
      expect(state.storage.sql.exec<{
        channel_id: string;
        parent_channel_id: string | null;
        connector_initial_name: string | null;
        connector_title_owned: number;
        root_routing_mode: string;
      }>(
        `SELECT channel_id, parent_channel_id, connector_initial_name,
                connector_title_owned, root_routing_mode FROM channels`,
      ).one()).toEqual({
        channel_id: root.channelId,
        parent_channel_id: null,
        connector_initial_name: null,
        connector_title_owned: 0,
        root_routing_mode: "dm",
      });
    });
  });
});

interface LinkedSetup {
  gateway: EnrolledGateway;
  root: Awaited<ReturnType<EnrolledGateway["stub"]["createChannel"]>>;
  hermes: SocketDriver;
}

interface InboundFrame {
  bufferId: string;
  event: {
    message_type: string;
    source: {
      chat_id: string;
      chat_type: string;
      thread_id: string | null;
      user_id: string;
    };
  };
}

async function setupLinked(name: string): Promise<LinkedSetup> {
  const gateway = await enrollGateway();
  await gateway.stub.testSetNewHermesConnectionDescriptorProfile("linked");
  const root = await gateway.stub.createChannel({
    ...gateway.access,
    displayName: name,
  });
  const hermes = await ready(gateway, "linked");
  return { gateway, root, hermes };
}

async function ready(
  gateway: EnrolledGateway,
  profile: "rich" | "linked",
): Promise<SocketDriver> {
  const hermes = await connectStockFixtureHermes(gateway);
  hermes.send({ type: "hello", platform: "relay", botId: "",
     });
  expect(await hermes.next()).toEqual(createDescriptorFrame(profile));
  legacyFixtureGateways.set(hermes,gateway);
  return hermes;
}

function sendFrameBatch(hermes: SocketDriver, frames: unknown[]): void {
  hermes.socket.send(`${frames.map((frame) => JSON.stringify(frame)).join("\n")}\n`);
}

async function outbound(
  hermes: SocketDriver,
  requestId: string,
  action: Record<string, unknown>,
): Promise<{ result: unknown }> {
  hermes.send({ type: "outbound", requestId, action });
  return await hermes.next() as { result: unknown };
}

async function createLegacyThread(
  hermes: SocketDriver,
  parentId: string,
  requestId: string,
  name: string,
): Promise<{ success: true; thread_id: string }> {
  const frame = await outbound(hermes, requestId, {
    op: "thread_create",
    chat_id: parentId,
    thread_name: name,
    metadata: {},
  });
  expect(frame.result).toMatchObject({ success: true });
  const result = frame.result as {success:true;thread_id:string};
  await materializeLegacyFixture(hermes,result.thread_id);
  return result;
}

/** These regression cases keep testing pre-v19 physical children. New stock
 * row-free creation has its own cases below; production never materializes it. */
async function materializeLegacyFixture(hermes: SocketDriver,id:string):Promise<void> {
  const gateway=legacyFixtureGateways.get(hermes);
  if (gateway === undefined) throw new Error("legacy_fixture_gateway_missing");
  await runInDurableObject(gateway.stub,(_instance,state) => state.storage.transactionSync(() => {
    const sql=state.storage.sql;
    if (sql.exec("SELECT 1 FROM channels WHERE channel_id=?",id).toArray().length > 0) return;
    sql.exec(`INSERT INTO channels(channel_id,display_name,ordinal,archived,home,created_at,revision,parent_channel_id,connector_initial_name,connector_title_owned,root_routing_mode)
      SELECT conversation_id,COALESCE(title,''),(SELECT COALESCE(MAX(ordinal),0)+1 FROM channels),0,0,created_at,revision,root_channel_id,connector_initial_title,connector_title_owned,'group'
      FROM relay_conversations WHERE conversation_id=?`,id);
    sql.exec("UPDATE relay_conversations SET legacy_channel_id=conversation_id,parent_conversation_id=root_channel_id,origin='legacy' WHERE conversation_id=?",id);
  }));
}

async function submitAndReceive(
  linked: LinkedSetup,
  channelId: string,
  messageId: string,
): Promise<InboundFrame> {
  await linked.gateway.stub.submitUserMessage({
    ...linked.gateway.access,
    channelId,
    clientMessageId: messageId,
    text: `message ${messageId}`,
  });
  return await linked.hermes.next() as InboundFrame;
}

async function linkedControlAdmission(linked: LinkedSetup, channelId: string,
  messageId: string): Promise<{ admission: ControlAdmission; ownerId: string }> {
  const deviceId = crypto.randomUUID();
  const device = await linked.gateway.stub.registerDevice({
    ...linked.gateway.access, deviceId,
  });
  const profile = await linked.gateway.stub.putCapabilityProfile({
    ...linked.gateway.access, deviceId,
    deviceGeneration: device.deviceGeneration, expectedRevision: 0,
    capabilities: ["interactive_prompts", "linked_threads", "live_stop"],
  });
  const inbound = await submitAndReceive(linked, channelId, messageId);
  linked.hermes.send({ type: "inbound_ack", bufferId: inbound.bufferId });
  return {
    ownerId: inbound.event.source.user_id,
    admission: {
      ...linked.gateway.access, deviceId,
      deviceGeneration: device.deviceGeneration,
      capabilityRevision: profile.capabilityRevision,
      acceptedCapabilities: [...linkedCapabilities],
    },
  };
}

async function createLinkedPrompt(linked: LinkedSetup, childId: string,
  ownerId: string, promptId: string, requestId: string): Promise<string> {
  const frame = await outbound(linked.hermes, requestId, {
    op: "prompt", chat_id: linked.root.channelId,
    content: `Prompt ${promptId}`, prompt_kind: "approval", prompt_id: promptId,
    options: [
      { id: "once", label: "Allow Once", style: "primary" },
      { id: "deny", label: "Deny", style: "danger" },
    ],
    reply_to: null, metadata: { user_id: ownerId, thread_id: childId },
  });
  expect(frame.result).toMatchObject({ success: true });
  return (frame.result as { message_id: string }).message_id;
}

async function expectPromptRows(gateway: EnrolledGateway,
  expected: Array<{ promptId: string; state: string }>): Promise<void> {
  await runInDurableObject(gateway.stub, (_instance, state) => {
    expect(state.storage.sql.exec<{
      prompt_id: string; state: string; key_version: number | null;
    }>(
      `SELECT prompt_id, state, key_version FROM app_prompts
       ORDER BY prompt_id`,
    ).toArray()).toEqual(expected.map((row) => ({
      prompt_id: row.promptId, state: row.state, key_version: null,
    })));
  });
}

function linkedActionRequest(gateway: EnrolledGateway,
  admission: ControlAdmission, body: unknown): Promise<Response> {
  return appRequest(gateway,
    `/v1/relay/gateways/${gateway.gatewayId}/actions` +
      `?protocolVersion=2&accept=${admission.acceptedCapabilities.join(",")}` +
      `&deviceId=${admission.deviceId}` +
      `&deviceGeneration=${admission.deviceGeneration}` +
      `&capabilityRevision=${admission.capabilityRevision}`,
    { method: "POST", body: JSON.stringify(body) });
}

function appRequest(
  gateway: EnrolledGateway,
  path: string,
  init: RequestInit = {},
): Promise<Response> {
  const headers = new Headers(init.headers);
  headers.set("authorization", `Bearer test-account:${gateway.accountId}`);
  if (!headers.has("cf-connecting-ip")) headers.set("cf-connecting-ip", fixtureClientIp(gateway.accountId));
  if (init.body !== undefined) headers.set("content-type", "application/json");
  return SELF.fetch(`https://relay.test${path}`, { ...init, headers });
}

function topologyPath(
  gateway: EnrolledGateway,
  profile: {
    deviceId: string;
    deviceGeneration: string;
    capabilityRevision: number;
  },
): string {
  return `/v1/relay/gateways/${gateway.gatewayId}/channels` +
    `?protocolVersion=2&accept=${linkedCapabilities.join(",")}` +
    `&deviceId=${profile.deviceId}` +
    `&deviceGeneration=${profile.deviceGeneration}` +
    `&capabilityRevision=${profile.capabilityRevision}`;
}

async function openLinkedApp(
  gateway: EnrolledGateway,
  profile: {
    deviceId: string;
    deviceGeneration: string;
    capabilityRevision: number;
  },
): Promise<SocketDriver> {
  const response = await appRequest(
    gateway,
    `/v1/relay/gateways/${gateway.gatewayId}/live` +
      `?protocolVersion=2&accept=${linkedCapabilities.join(",")}` +
      `&deviceId=${profile.deviceId}` +
      `&deviceGeneration=${profile.deviceGeneration}` +
      `&capabilityRevision=${profile.capabilityRevision}`,
    { headers: { upgrade: "websocket" } },
  );
  if (response.status !== 101 || response.webSocket === null) {
    throw new Error(`linked_app_upgrade_failed_${response.status}`);
  }
  response.webSocket.accept();
  return new SocketDriver(response.webSocket);
}

import { conversationFixture,conversationQuery,conversationRequest,textAction } from "./conversation-fixture";
import { fixtureAppFetch } from "./stock-fixture";
it("isolates virtual text, replies, edits, reactions, typing and follow-up routes",async () => {
  const current=await conversationFixture();
  const a=textAction(current.root.channelId),b=textAction(current.root.channelId);
  for(const action of [a,b]) expect((await conversationRequest(current,"actions","POST",action)).status).toBe(201);
  const response=await fixtureAppFetch(current.gateway,`live?${conversationQuery(current.profile)}`,{headers:{upgrade:"websocket"}});
  expect(response.status).toBe(101);response.webSocket!.accept();
  const live=new SocketDriver(response.webSocket!);
  expect(await live.next()).toEqual({type:"live",event:{version:2,type:"transient_status_reset"}});
  const hermes=await ready(current.gateway,"linked");
  for(const action of [a,b]) {
    const frame=await hermes.next() as InboundFrame;
    expect(frame.event.source).toMatchObject({chat_id:current.root.channelId,chat_type:"thread",thread_id:action.conversationId});
    hermes.send({type:"inbound_ack",bufferId:frame.bufferId});
  }
  const reply={...textAction(current.root.channelId,a.conversationId),type:"send_reply",replyToMessageId:a.clientMessageId};
  expect((await conversationRequest(current,"actions","POST",{...reply,conversationId:b.conversationId})).status).toBe(409);
  expect((await conversationRequest(current,"actions","POST",reply)).status).toBe(201);
  const replyFrame=await hermes.next() as InboundFrame;
  expect(replyFrame.event.source.thread_id).toBe(a.conversationId);
  hermes.send({type:"inbound_ack",bufferId:replyFrame.bufferId});
  expect(await live.next()).toMatchObject({type:"event",event:{channelId:current.root.channelId,conversationId:a.conversationId}});
  const message=crypto.randomUUID();
  const emit=async (action:Record<string,unknown>) => (await outbound(hermes,crypto.randomUUID(),action)).result;
  expect(await emit({op:"send",chat_id:current.root.channelId,message_id:message,content:"first thread",metadata:{thread_id:a.conversationId}})).toMatchObject({success:true});
  expect(await live.next()).toMatchObject({type:"event",event:{conversationId:a.conversationId}});
  expect(await emit({op:"edit",chat_id:current.root.channelId,message_id:message,content:"wrong thread",metadata:{thread_id:b.conversationId}})).toEqual(rejected);
  expect(await emit({op:"edit",chat_id:current.root.channelId,message_id:message,content:"right thread",metadata:{thread_id:a.conversationId}})).toMatchObject({success:true});
  expect(await live.next()).toMatchObject({type:"event",event:{type:"message_edited",conversationId:a.conversationId}});
  expect(await emit({op:"react",chat_id:current.root.channelId,message_id:message,emoji:"👍",remove:false,metadata:{}})).toMatchObject({success:true});
  expect(await live.next()).toMatchObject({type:"event",event:{conversationId:a.conversationId}});
  expect(await emit({op:"typing",chat_id:current.root.channelId,metadata:{thread_id:b.conversationId}})).toMatchObject({success:true});
  expect(await live.next()).toMatchObject({type:"live",event:{version:2,type:"transient_status",channelId:current.root.channelId,conversationId:b.conversationId}});
  expect(await emit({op:"follow_up",session_key:`agent:main:relay:thread:${current.root.channelId}:${b.conversationId}`,kind:"relay.follow_up",content:"follow up",metadata:{}})).toMatchObject({success:true});
  expect(await live.next()).toMatchObject({type:"event",event:{conversationId:b.conversationId}});
  expect(await emit({op:"send",chat_id:current.root.channelId,content:"unknown thread",metadata:{thread_id:crypto.randomUUID()}})).toEqual(rejected);
  expect(await current.gateway.stub.listChannels(current.gateway.access)).toHaveLength(1);
  live.close();hermes.close();
});
