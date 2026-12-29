// SPDX-License-Identifier: MIT
import { setPaidCloudPlan } from "./cloud-grant-fixture";
import { fixtureClientIp } from "./stock-fixture";

import {
  env,
  evictDurableObject,
  runInDurableObject,
  SELF,
} from "cloudflare:test";
import { describe, expect, it } from "vitest";
import type { AppProtocolCapability } from "../src/app-protocol";
import { encryptContent, signRichInternalProof, type ContentIdentity } from "../src/crypto";
import {
  createDescriptorFrame,
  selectedNewHermesConnectionDescriptorProfile,
  stableJson,
} from "../src/protocol";
import {
  connectHermes,
  enrollGateway,
  type EnrolledGateway,
  SocketDriver,
} from "./helpers";

const baseCapabilities = [
  "typed_text_actions",
  "typed_text_events",
  "history_gaps",
] as const;
const allCapabilities = [
  ...baseCapabilities,
  "interactive_prompts",
  "live_stop",
  "reaction_snapshots",
  "reply_references",
  "rich_text_events",
  "transient_status",
] as const;
const selectedHermesTextFormat = createDescriptorFrame(
  selectedNewHermesConnectionDescriptorProfile,
).descriptor.markdown_dialect;

describe("rich Hermes messaging", () => {
  it("pins the selected descriptor on new Hermes sockets and legacy attachments", async () => {
    expect(createDescriptorFrame("base").descriptor).toMatchObject({
      markdown_dialect: "plain",
      supported_ops: ["send", "edit", "typing", "follow_up", "get_chat_info"],
    });
    expect(createDescriptorFrame("rich").descriptor).toMatchObject({
      markdown_dialect: "markdown",
      supports_block_formatting: true,
      supported_ops: [
        "send",
        "edit",
        "typing",
        "react",
        "follow_up",
        "get_chat_info",
      ],
    });

    const gateway = await enrollGateway();
    const profile = await enableRich(gateway, ["rich_text_events"]);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Descriptor pinning",
    });
    const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
    expect(await repeatHermesHello(hermes)).toEqual(
      createDescriptorFrame(selectedNewHermesConnectionDescriptorProfile),
    );
    expect(await repeatHermesHello(hermes)).toEqual(
      createDescriptorFrame(selectedNewHermesConnectionDescriptorProfile),
    );
    await evictDurableObject(gateway.stub, { webSockets: "hibernate" });
    expect(await repeatHermesHello(hermes)).toEqual(
      createDescriptorFrame(selectedNewHermesConnectionDescriptorProfile),
    );

    await setHermesAttachmentDescriptor(gateway, "rich");
    expect(await repeatHermesHello(hermes)).toEqual(createDescriptorFrame("rich"));
    hermes.send({
      type: "outbound",
      requestId: "rich-attachment-source",
      action: {
        op: "send",
        chat_id: channel.channelId,
        message_id: "rich-attachment-source",
        content: "rich source",
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });

    await setHermesAttachmentDescriptor(gateway, "base");
    expect(await repeatHermesHello(hermes)).toEqual(createDescriptorFrame("base"));
    hermes.send({
      type: "outbound",
      requestId: "base-attachment-source",
      action: {
        op: "send",
        chat_id: channel.channelId,
        message_id: "base-attachment-source",
        content: "base source",
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });

    await setHermesAttachmentDescriptor(gateway, undefined);
    await evictDurableObject(gateway.stub, { webSockets: "hibernate" });
    expect(await repeatHermesHello(hermes)).toEqual(createDescriptorFrame("base"));
    hermes.send({
      type: "outbound",
      requestId: "legacy-attachment-source",
      action: {
        op: "send",
        chat_id: channel.channelId,
        message_id: "legacy-attachment-source",
        content: "legacy source",
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });

    const page = await gateway.stub.readEventsV2({
      ...gateway.access,
      ...profile,
      acceptedCapabilities: [...allCapabilities],
      afterCursor: 0,
    });
    if (page.kind !== "events") throw new Error("test_descriptor_events_missing");
    expect(page.events.map((event) => event.metadata.textFormat)).toEqual([
      "markdown",
      "plain",
      "plain",
    ]);
    hermes.close();
  });

  it("invalidates the original proof after each rich tuple field changes", async () => {
    const gateway = await enrollGateway();
    const profile = await enableRich(gateway, ["transient_status"]);
    const expiresAt = Math.floor(Date.now() / 1_000) + 20;
    const proofInput = {
      accountId: gateway.accountId,
      accountGeneration: gateway.access.accountGeneration,
      gatewayId: gateway.gatewayId,
      gatewayGeneration: gateway.access.gatewayGeneration,
      deviceId: profile.deviceId,
      deviceGeneration: profile.deviceGeneration,
      capabilityRevision: profile.capabilityRevision,
      acceptedCapabilities: [...allCapabilities],
      method: "GET",
      path: "/v1/live-internal",
      expiresAt,
    };
    const proof = await signRichInternalProof(proofInput, env);
    const valid = await directRichLive(gateway, proofInput, proof);
    expect(valid.status).toBe(101);
    if (valid.webSocket === null) throw new Error("test_rich_socket_missing");
    valid.webSocket.accept();
    const socket = new SocketDriver(valid.webSocket);
    expect(await socket.next()).toEqual({
      type: "live",
      event: { version: 1, type: "transient_status_reset" },
    });

    expect(await gateway.stub.testRichInternalProofValid({
      ...proofInput,
      proof,
    })).toBe(true);
    const changes: Array<Partial<RichProofInput>> = [
      { acceptedCapabilities: [...baseCapabilities, "transient_status"] },
      { accountId: crypto.randomUUID() },
      { accountGeneration: crypto.randomUUID() },
      { gatewayId: `gw-${crypto.randomUUID()}` },
      { deviceGeneration: crypto.randomUUID() },
      { capabilityRevision: profile.capabilityRevision + 1 },
      { deviceId: crypto.randomUUID() },
      { gatewayGeneration: crypto.randomUUID() },
      { method: "POST" },
      { path: "/v1/changed-live-internal" },
      { expiresAt: expiresAt + 1 },
    ];
    for (const changed of changes) {
      const changedInput = { ...proofInput, ...changed };
      expect(
        await gateway.stub.testRichInternalProofValid({
          ...changedInput,
          proof,
        }),
        JSON.stringify(changed),
      ).toBe(false);
      const changedProof = await signRichInternalProof(changedInput, env);
      expect(
        await gateway.stub.testRichInternalProofValid({
          ...changedInput,
          proof: changedProof,
        }),
        `resigned ${JSON.stringify(changed)}`,
      ).toBe(true);
    }
    socket.close();
  });

  it("authenticates the AAD-v3 format bit and fails closed on a validly encrypted bad envelope", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "AAD v3",
    });
    const foregroundDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: foregroundDeviceId });
    const submitted = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "aad-v3-message",
      text: "authenticated envelope",
    });
    let eventIdentity: ContentIdentity | undefined;
    let originalCiphertext: ArrayBuffer | undefined;
    let originalNonce: ArrayBuffer | undefined;
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const versions = state.storage.sql
        .exec<{ aad_version: number }>(
          `SELECT aad_version FROM messages WHERE message_id = ?
           UNION ALL SELECT aad_version FROM inbound_queue
             WHERE client_message_id = ?
           UNION ALL SELECT aad_version FROM app_events WHERE message_id = ?`,
          submitted.messageId,
          submitted.messageId,
          submitted.messageId,
        )
        .toArray();
      expect(versions.map((row) => row.aad_version)).toEqual([3, 3, 3]);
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
          nonce: ArrayBuffer;
          ciphertext: ArrayBuffer;
        }>(
          `SELECT event_id AS recordId, direction, channel_id AS channelId,
                  message_id AS messageId, event_type AS eventType,
                  created_at AS createdAt, expires_at AS expiresAt, revision,
                  nonce, ciphertext
           FROM app_events WHERE sequence = ?`,
          submitted.sequence,
        )
        .one();
      eventIdentity = {
        accountId: gateway.accountId,
        accountGeneration: gateway.access.accountGeneration,
        gatewayId: gateway.gatewayId,
        gatewayGeneration: gateway.access.gatewayGeneration,
        kind: "event",
        recordId: row.recordId,
        direction: row.direction,
        channelId: row.channelId,
        messageId: row.messageId,
        eventType: row.eventType,
        createdAt: row.createdAt,
        expiresAt: row.expiresAt,
        revision: row.revision,
      };
      originalNonce = row.nonce;
      originalCiphertext = row.ciphertext;
      state.storage.sql.exec(
        "UPDATE app_events SET aad_version = 2 WHERE sequence = ?",
        submitted.sequence,
      );
    });
    await expectRpcFailure(
      gateway.stub.readEvents({ ...gateway.access, afterCursor: 0 }),
      "content_decryption_failed",
    );
    if (
      eventIdentity === undefined ||
      originalNonce === undefined ||
      originalCiphertext === undefined
    ) {
      throw new Error("test_aad_v3_identity_missing");
    }
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `UPDATE app_events SET aad_version = 3, nonce = ?, ciphertext = ?
         WHERE sequence = ?`,
        originalNonce!,
        originalCiphertext!,
        submitted.sequence,
      );
    });
    const invalidEnvelope = await encryptContent(
      "{}",
      eventIdentity,
      env,
      "rich_payload_v1",
    );
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `UPDATE app_events SET aad_version = ?, key_version = ?, nonce = ?,
             ciphertext = ? WHERE sequence = ?`,
        invalidEnvelope.aadVersion,
        invalidEnvelope.keyVersion,
        invalidEnvelope.nonce,
        invalidEnvelope.ciphertext,
        submitted.sequence,
      );
    });
    await expectRpcFailure(
      gateway.stub.readEvents({ ...gateway.access, afterCursor: 0 }),
      "retained_content_unavailable",
    );
  });

  it("builds both server-owned reply directions, survives restart, and replays after target scrub", async () => {
    const gateway = await enrollGateway();
    const profile = await enableRich(gateway, [
      "reaction_snapshots",
      "reply_references",
      "rich_text_events",
    ]);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Replies",
    });
    let hermes = await readyHermes(gateway);
    hermes.send({
      type: "outbound",
      requestId: "hermes-target-request",
      action: {
        op: "send",
        chat_id: channel.channelId,
        message_id: "hermes-target",
        content: "Hermes-owned quote",
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    hermes.close();

    const beforeReplyBytes = (await gateway.stub.getStatus(gateway.access))
      .undeliveredBytes;
    const firstReply = await sendReply(gateway, profile, {
      channelId: channel.channelId,
      clientMessageId: "reply-to-hermes",
      replyToMessageId: "hermes-target",
      text: "reply body one",
    });
    expect(firstReply.status).toBe(201);
    const firstAcceptance = await firstReply.json<Record<string, unknown>>();
    const afterReplyBytes = (await gateway.stub.getStatus(gateway.access))
      .undeliveredBytes;
    expect(afterReplyBytes - beforeReplyBytes).toBe(replyStoredBytes(
      "reply body one",
      "hermes-target",
      "Hermes-owned quote",
      "Hermes",
      true,
    ));

    await evictDurableObject(gateway.stub, { webSockets: "close" });
    gateway.stub = env.GATEWAY_RELAY.getByName(gateway.gatewayId);
    hermes = await readyHermes(gateway);
    const restartedInbound = await hermes.next();
    expect(restartedInbound).toMatchObject({
      type: "inbound",
      event: {
        text: "reply body one",
        message_id: "reply-to-hermes",
        reply_to_message_id: "hermes-target",
        reply_to: {
          text: "Hermes-owned quote",
          author: "Hermes",
          is_own: true,
        },
      },
    });
    hermes.send({
      type: "inbound_ack",
      bufferId: (restartedInbound as { bufferId: string }).bufferId,
    });

    const ownerTarget = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "owner-target",
      text: "Owner-owned quote",
    });
    const ownerInbound = await hermes.next();
    hermes.send({
      type: "inbound_ack",
      bufferId: (ownerInbound as { bufferId: string }).bufferId,
    });
    const ownerReply = await sendReply(gateway, profile, {
      channelId: channel.channelId,
      clientMessageId: "reply-to-owner",
      replyToMessageId: "owner-target",
      text: "reply body two",
    });
    expect(ownerReply.status).toBe(201);
    const ownerReplyInbound = await hermes.next();
    expect(ownerReplyInbound).toMatchObject({
      event: {
        reply_to_message_id: "owner-target",
        reply_to: {
          text: "Owner-owned quote",
          author: "Owner",
          is_own: false,
        },
      },
    });
    hermes.send({
      type: "inbound_ack",
      bufferId: (ownerReplyInbound as { bufferId: string }).bufferId,
    });
    hermes.send({
      type: "outbound",
      requestId: "react-to-owner-reply",
      action: reactionAction(
        channel.channelId,
        "reply-to-owner",
        "✅",
        false,
      ),
    });
    expect(await hermes.next()).toEqual({
      type: "outbound_result",
      requestId: "react-to-owner-reply",
      result: { success: true },
    });

    const richPage = await gateway.stub.readEventsV2({
      ...gateway.access,
      deviceId: profile.deviceId,
      deviceGeneration: profile.deviceGeneration,
      capabilityRevision: profile.capabilityRevision,
      acceptedCapabilities: [...allCapabilities],
      afterCursor: 0,
    });
    expect(richPage.kind).toBe("events");
    if (richPage.kind !== "events") throw new Error("test_rich_page_missing");
    const projectedReply = richPage.events.find(
      (event) => event.messageId === "reply-to-hermes",
    );
    expect(projectedReply).toMatchObject({
      eventId: firstAcceptance.eventId,
      sequence: firstAcceptance.sequence,
      direction: "app_to_hermes",
      content: "reply body one",
      metadata: {
        version: 2,
        textFormat: "plain",
        replyToMessageId: "hermes-target",
        reactions: [],
      },
    });
    expect(richPage.events.at(-1)).toMatchObject({
      type: "message_edited",
      direction: "app_to_hermes",
      messageId: "reply-to-owner",
      content: "reply body two",
      metadata: {
        replyToMessageId: "owner-target",
        reactions: [{ actor: "hermes", emoji: "✅" }],
      },
    });

    await gateway.stub.acknowledge({
      ...gateway.access,
      deviceId: profile.deviceId,
      deviceGeneration: profile.deviceGeneration,
      throughCursor: 1,
    });
    const replay = await sendReply(gateway, profile, {
      channelId: channel.channelId,
      clientMessageId: "reply-to-hermes",
      replyToMessageId: "hermes-target",
      text: "reply body one",
    });
    expect(replay.status).toBe(201);
    expect(await replay.json()).toEqual(firstAcceptance);

    const targetConflict = await sendReply(gateway, profile, {
      channelId: channel.channelId,
      clientMessageId: "reply-to-hermes",
      replyToMessageId: "owner-target",
      text: "reply body one",
    });
    expect(targetConflict.status).toBe(409);
    expect(await targetConflict.json()).toEqual({ error: "idempotency_conflict" });

    await gateway.stub.acknowledge({
      ...gateway.access,
      deviceId: profile.deviceId,
      deviceGeneration: profile.deviceGeneration,
      throughCursor: ownerTarget.sequence,
    });
    const unavailable = await sendReply(gateway, profile, {
      channelId: channel.channelId,
      clientMessageId: "new-reply-after-ack",
      replyToMessageId: "owner-target",
      text: "must fail",
    });
    expect(unavailable.status).toBe(409);
    expect(await unavailable.json()).toEqual({ error: "reply_target_unavailable" });
    hermes.close();
  });

  it("keeps plain sends and replies in separate idempotency domains", async () => {
    const gateway = await enrollGateway();
    const profile = await enableRich(gateway, ["reply_references"]);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Reply idempotency domains",
    });
    const hermes = await readyHermes(gateway);
    hermes.send({
      type: "outbound",
      requestId: "reply-domain-target-create",
      action: {
        op: "send",
        chat_id: channel.channelId,
        message_id: "reply-domain-target",
        content: "server-owned target",
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });

    const plainFirstReply = {
      channelId: channel.channelId,
      clientMessageId: "plain-first-collision",
      replyToMessageId: "reply-domain-target",
      text: "reply after plain",
    };
    const plainFirstText = stableJson({
      type: "send_reply",
      ...plainFirstReply,
    });
    const plainFirst = await sendTextAction(gateway, {
      channelId: channel.channelId,
      clientMessageId: plainFirstReply.clientMessageId,
      text: plainFirstText,
    });
    expect(plainFirst.status).toBe(201);
    const afterPlainFirst = await durablePayloadCounts(gateway);
    const replyAfterPlain = await sendReply(gateway, profile, plainFirstReply);
    const replyAfterPlainBody = await replyAfterPlain.json();
    expect(await durablePayloadCounts(gateway)).toEqual(afterPlainFirst);

    const replyFirstBody = {
      channelId: channel.channelId,
      clientMessageId: "reply-first-collision",
      replyToMessageId: "reply-domain-target",
      text: "reply before plain",
    };
    const replyFirst = await sendReply(gateway, profile, replyFirstBody);
    expect(replyFirst.status).toBe(201);
    const afterReplyFirst = await durablePayloadCounts(gateway);
    const plainAfterReply = await sendTextAction(gateway, {
      channelId: channel.channelId,
      clientMessageId: replyFirstBody.clientMessageId,
      text: stableJson({ type: "send_reply", ...replyFirstBody }),
    });
    const plainAfterReplyBody = await plainAfterReply.json();
    expect(await durablePayloadCounts(gateway)).toEqual(afterReplyFirst);
    expect([replyAfterPlain.status, plainAfterReply.status]).toEqual([409, 409]);
    expect([replyAfterPlainBody, plainAfterReplyBody]).toEqual([
      { error: "idempotency_conflict" },
      { error: "idempotency_conflict" },
    ]);

    const plainInbound = await hermes.next() as {
      bufferId: string;
      event: Record<string, unknown>;
    };
    expect(plainInbound.event).not.toHaveProperty("reply_to_message_id");
    expect(plainInbound.event).not.toHaveProperty("reply_to");
    hermes.send({ type: "inbound_ack", bufferId: plainInbound.bufferId });
    const replyInbound = await hermes.next() as {
      bufferId: string;
      event: Record<string, unknown>;
    };
    expect(replyInbound.event).toMatchObject({
      message_id: replyFirstBody.clientMessageId,
      reply_to_message_id: "reply-domain-target",
      reply_to: {
        text: "server-owned target",
        author: "Hermes",
        is_own: true,
      },
    });
    hermes.send({ type: "inbound_ack", bufferId: replyInbound.bufferId });
    hermes.close();
  });

  it("rejects new replies when target content disappears during preparation", async () => {
    const gateway = await enrollGateway();
    const profile = await enableRich(gateway, ["reply_references"]);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Reply target fences",
    });
    const foreignChannel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Foreign reply target",
    });
    const hermes = await readyHermes(gateway);
    hermes.send({
      type: "outbound",
      requestId: "reply-race-create",
      action: {
        op: "send",
        chat_id: channel.channelId,
        message_id: "reply-race-target",
        content: "target that will be scrubbed",
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });

    const foreign = await sendReply(gateway, profile, {
      channelId: foreignChannel.channelId,
      clientMessageId: "foreign-reply",
      replyToMessageId: "reply-race-target",
      text: "must not cross channels",
    });
    expect(foreign.status).toBe(409);
    expect(await foreign.json()).toEqual({ error: "reply_target_unavailable" });

    await gateway.stub.testArmCryptoBarrier("decrypt");
    const pending = sendReply(gateway, profile, {
      channelId: channel.channelId,
      clientMessageId: "reply-race-new",
      replyToMessageId: "reply-race-target",
      text: "must not use stale plaintext",
    });
    await gateway.stub.testWaitForCryptoBarrier();
    await gateway.stub.acknowledge({
      ...gateway.access,
      deviceId: profile.deviceId,
      deviceGeneration: profile.deviceGeneration,
      throughCursor: 1,
    });
    await gateway.stub.testReleaseCryptoBarrier();
    const rejected = await pending;
    expect(rejected.status).toBe(409);
    expect(await rejected.json()).toEqual({ error: "reply_target_unavailable" });

    hermes.send({
      type: "outbound",
      requestId: "expired-reply-create",
      action: {
        op: "send",
        chat_id: channel.channelId,
        message_id: "expired-reply-target",
        content: "target that expires",
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    await runInDurableObject(gateway.stub, async (instance, state) => {
      const past = Date.now() - 1;
      state.storage.sql.exec(
        "UPDATE messages SET expires_at = ? WHERE message_id = ?",
        past,
        "expired-reply-target",
      );
      state.storage.sql.exec(
        "UPDATE app_events SET expires_at = ? WHERE message_id = ?",
        past,
        "expired-reply-target",
      );
      await instance.getStatus(gateway.access);
    });
    const expired = await sendReply(gateway, profile, {
      channelId: channel.channelId,
      clientMessageId: "expired-reply",
      replyToMessageId: "expired-reply-target",
      text: "must reject expiry",
    });
    expect(expired.status).toBe(409);
    expect(await expired.json()).toEqual({ error: "reply_target_unavailable" });
    hermes.close();
  });

  it("stores atomic reaction snapshots, exact no-ops, and crash-safe results", async () => {
    const gateway = await enrollGateway();
    const profile = await enableRich(gateway, ["reaction_snapshots"]);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Reactions",
    });
    let hermes = await readyHermes(gateway);
    hermes.send({
      type: "outbound",
      requestId: "reaction-target-create",
      action: {
        op: "send",
        chat_id: channel.channelId,
        message_id: "reaction-target",
        content: "reaction text stays fixed",
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    const add = reactionAction(channel.channelId, "reaction-target", "✅", false);
    hermes.send({ type: "outbound", requestId: "reaction-add", action: add });
    expect(await hermes.next()).toEqual({
      type: "outbound_result",
      requestId: "reaction-add",
      result: { success: true },
    });
    expect(await eventCount(gateway, "reaction-target")).toBe(2);

    hermes.send({
      type: "outbound",
      requestId: "reaction-add-noop",
      action: add,
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    hermes.send({
      type: "outbound",
      requestId: "reaction-remove-noop",
      action: reactionAction(channel.channelId, "reaction-target", "❌", true),
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    expect(await eventCount(gateway, "reaction-target")).toBe(2);

    const crashAction = reactionAction(
      channel.channelId,
      "reaction-target",
      "🔥",
      false,
    );
    await gateway.stub.testArmOutboundFault("after_business_commit");
    hermes.send({
      type: "outbound",
      requestId: "reaction-crash",
      action: crashAction,
    });
    expect(await hermes.closed()).toMatchObject({ code: 1011 });
    expect(await eventCount(gateway, "reaction-target")).toBe(3);
    await evictDurableObject(gateway.stub, { webSockets: "close" });
    gateway.stub = env.GATEWAY_RELAY.getByName(gateway.gatewayId);
    hermes = await readyHermes(gateway);
    hermes.send({
      type: "outbound",
      requestId: "reaction-crash",
      action: crashAction,
    });
    expect(await hermes.next()).toEqual({
      type: "outbound_result",
      requestId: "reaction-crash",
      result: { success: true },
    });
    expect(await eventCount(gateway, "reaction-target")).toBe(3);

    const page = await gateway.stub.readEventsV2({
      ...gateway.access,
      ...profile,
      acceptedCapabilities: [...allCapabilities],
      afterCursor: 0,
    });
    if (page.kind !== "events") throw new Error("test_reaction_page_missing");
    expect(page.events.at(-1)).toMatchObject({
      type: "message_edited",
      direction: "hermes_to_app",
      messageId: "reaction-target",
      content: "reaction text stays fixed",
      metadata: {
        reactions: [
          { actor: "hermes", emoji: "✅" },
          { actor: "hermes", emoji: "🔥" },
        ],
      },
    });
    hermes.send({
      type: "outbound",
      requestId: "edit-preserves-reactions",
      action: {
        op: "edit",
        chat_id: channel.channelId,
        message_id: "reaction-target",
        content: "edited while keeping reactions",
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    const editedPage = await gateway.stub.readEventsV2({
      ...gateway.access,
      ...profile,
      acceptedCapabilities: [...allCapabilities],
      afterCursor: page.nextCursor,
    });
    if (editedPage.kind !== "events") throw new Error("test_edit_page_missing");
    expect(editedPage.events).toEqual([
      expect.objectContaining({
        type: "message_edited",
        direction: "hermes_to_app",
        content: "edited while keeping reactions",
        metadata: expect.objectContaining({
          reactions: [
            { actor: "hermes", emoji: "✅" },
            { actor: "hermes", emoji: "🔥" },
          ],
        }),
      }),
    ]);
    hermes.close();
  });

  it("rejects reaction preparation that loses encrypted target content at final ACK", async () => {
    const gateway = await enrollGateway();
    const profile = await enableRich(gateway, ["reaction_snapshots"]);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Reaction ACK race",
    });
    const hermes = await readyHermes(gateway);
    hermes.send({
      type: "outbound",
      requestId: "reaction-race-create",
      action: {
        op: "send",
        chat_id: channel.channelId,
        message_id: "reaction-race-target",
        content: "scrub during reaction",
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    await gateway.stub.testArmCryptoBarrier("reaction");
    hermes.send({
      type: "outbound",
      requestId: "reaction-race",
      action: reactionAction(
        channel.channelId,
        "reaction-race-target",
        "✅",
        false,
      ),
    });
    await gateway.stub.testWaitForCryptoBarrier();
    await gateway.stub.acknowledge({
      ...gateway.access,
      deviceId: profile.deviceId,
      deviceGeneration: profile.deviceGeneration,
      throughCursor: 1,
    });
    await gateway.stub.testReleaseCryptoBarrier();
    expect(await hermes.next()).toMatchObject({ result: { success: false } });
    expect(await eventCount(gateway, "reaction-race-target")).toBe(0);
    hermes.close();
  });

  it("enforces the 32-reaction cap while accepting an exact no-op at the cap", async () => {
    const gateway = await enrollGateway();
    await enableRich(gateway, ["reaction_snapshots"]);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Reaction cap",
    });
    const hermes = await readyHermes(gateway);
    hermes.send({
      type: "outbound",
      requestId: "reaction-cap-create",
      action: {
        op: "send",
        chat_id: channel.channelId,
        message_id: "reaction-cap-target",
        content: "bounded reactions",
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    const emojis = Array.from(
      { length: 32 },
      (_, index) => `r${String(index).padStart(2, "0")}`,
    );
    for (const [index, emoji] of emojis.entries()) {
      hermes.send({
        type: "outbound",
        requestId: `reaction-cap-${index}`,
        action: reactionAction(
          channel.channelId,
          "reaction-cap-target",
          emoji,
          false,
        ),
      });
      expect(await hermes.next()).toMatchObject({ result: { success: true } });
    }
    expect(await eventCount(gateway, "reaction-cap-target")).toBe(33);
    hermes.send({
      type: "outbound",
      requestId: "reaction-cap-noop",
      action: reactionAction(
        channel.channelId,
        "reaction-cap-target",
        emojis[0]!,
        false,
      ),
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    hermes.send({
      type: "outbound",
      requestId: "reaction-cap-overflow",
      action: reactionAction(
        channel.channelId,
        "reaction-cap-target",
        "overflow",
        false,
      ),
    });
    expect(await hermes.next()).toMatchObject({ result: { success: false } });
    expect(await eventCount(gateway, "reaction-cap-target")).toBe(33);
    hermes.close();
  });

  it("emits private live-only typing states and invalidates only the rich socket", async () => {
    const gateway = await enrollGateway();
    const profile = await enableRich(gateway, ["transient_status"]);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Typing",
    });
    const base = await openBase(gateway, profile.deviceId);
    const rich = await openRich(gateway, profile);
    expect(await rich.next()).toEqual({
      type: "live",
      event: { version: 1, type: "transient_status_reset" },
    });
    const otherProfile = await enableRich(gateway, ["transient_status"]);
    const otherRich = await openRich(gateway, otherProfile);
    await otherRich.next();
    const before = await durablePayloadCounts(gateway);
    const hermes = await readyHermes(gateway);

    const beforeTyping = Date.now();
    hermes.send({
      type: "outbound",
      requestId: "typing-heartbeat",
      action: { op: "typing", chat_id: channel.channelId },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    expect(await base.next()).toEqual({
      type: "live",
      event: { type: "typing", channelId: channel.channelId },
    });
    const heartbeat = await rich.next() as {
      type: string;
      event: { status: string; expiresAt: number };
    };
    expect(heartbeat).toMatchObject({
      type: "live",
      event: {
        version: 1,
        type: "transient_status",
        channelId: channel.channelId,
        status: "typing",
      },
    });
    expect(heartbeat.event.expiresAt).toBeGreaterThanOrEqual(beforeTyping + 6_000);
    expect(heartbeat.event.expiresAt).toBeLessThanOrEqual(Date.now() + 6_000);
    await otherRich.next();

    const privatePhrase = "PRIVATE WORKING PHRASE MUST NOT ESCAPE";
    hermes.send({
      type: "outbound",
      requestId: "typing-working",
      action: { op: "typing", chat_id: channel.channelId, content: privatePhrase },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    await base.next();
    const working = await rich.next();
    expect(working).toMatchObject({
      event: { type: "transient_status", status: "working" },
    });
    expect(JSON.stringify(working)).not.toContain(privatePhrase);
    await otherRich.next();

    hermes.send({
      type: "outbound",
      requestId: "typing-clear",
      action: { op: "typing", chat_id: channel.channelId, content: "" },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    await base.next();
    expect(await rich.next()).toEqual({
      type: "live",
      event: {
        version: 1,
        type: "transient_status_clear",
        channelId: channel.channelId,
      },
    });
    await otherRich.next();
    expect(await durablePayloadCounts(gateway)).toEqual(before);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      for (const table of [
        "messages",
        "inbound_queue",
        "app_events",
        "outbound_requests",
      ]) {
        expect(JSON.stringify(
          state.storage.sql
            .exec<Record<string, SqlStorageValue>>(`SELECT * FROM ${table}`)
            .toArray(),
        )).not.toContain(privatePhrase);
      }
    });

    const noOp = await gateway.stub.putCapabilityProfile({
      ...gateway.access,
      deviceId: profile.deviceId,
      deviceGeneration: profile.deviceGeneration,
      expectedRevision: profile.capabilityRevision,
      capabilities: ["transient_status"],
    });
    expect(noOp.changed).toBe(false);
    hermes.send({
      type: "outbound",
      requestId: "typing-after-noop",
      action: { op: "typing", chat_id: channel.channelId },
    });
    await hermes.next();
    await base.next();
    expect(await rich.next()).toMatchObject({
      event: { type: "transient_status", status: "typing" },
    });
    await otherRich.next();

    const richClosed = rich.closed();
    const changed = await gateway.stub.putCapabilityProfile({
      ...gateway.access,
      deviceId: profile.deviceId,
      deviceGeneration: profile.deviceGeneration,
      expectedRevision: profile.capabilityRevision,
      capabilities: [],
    });
    expect(changed.changed).toBe(true);
    expect(await richClosed).toEqual({
      code: 4409,
      reason: "stale_capability_profile",
    });
    hermes.send({
      type: "outbound",
      requestId: "typing-base-survives",
      action: { op: "typing", chat_id: channel.channelId },
    });
    await hermes.next();
    expect(await base.next()).toEqual({
      type: "live",
      event: { type: "typing", channelId: channel.channelId },
    });
    expect(await otherRich.next()).toMatchObject({
      event: { type: "transient_status", status: "typing" },
    });
    base.close();
    otherRich.close();
    hermes.close();
  });

  it("keeps post-ACK edits partial and rejects unknown reaction state", async () => {
    const gateway = await enrollGateway();
    const profile = await enableRich(gateway, [
      "reaction_snapshots",
      "reply_references",
      "rich_text_events",
    ]);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Post ACK edit",
    });
    let hermes = await readyHermes(gateway);
    hermes.send({
      type: "outbound",
      requestId: "post-ack-create",
      action: {
        op: "send",
        chat_id: channel.channelId,
        message_id: "post-ack-target",
        content: "before ACK",
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });

    const baseFirst = await gateway.stub.readEventsV2({
      ...gateway.access,
      deviceId: profile.deviceId,
      deviceGeneration: profile.deviceGeneration,
      acceptedCapabilities: [...baseCapabilities],
      afterCursor: 0,
    });
    const richSecond = await gateway.stub.readEventsV2({
      ...gateway.access,
      ...profile,
      acceptedCapabilities: [...allCapabilities],
      afterCursor: 0,
    });
    if (baseFirst.kind !== "events" || richSecond.kind !== "events") {
      throw new Error("test_projection_pair_missing");
    }
    const baseEvent = baseFirst.events[0]!;
    const richEvent = richSecond.events[0]!;
    expect(baseEvent).toMatchObject({
      eventId: richEvent.eventId,
      sequence: richEvent.sequence,
      metadata: { version: 1 },
    });
    expect(richEvent).toMatchObject({
      metadata: { version: 2, replyToMessageId: null, reactions: [] },
    });

    await gateway.stub.acknowledge({
      ...gateway.access,
      deviceId: profile.deviceId,
      deviceGeneration: profile.deviceGeneration,
      throughCursor: 1,
    });
    hermes.send({
      type: "outbound",
      requestId: "post-ack-edit",
      action: {
        op: "edit",
        chat_id: channel.channelId,
        message_id: "post-ack-target",
        content: "after ACK",
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    hermes.close();
    await evictDurableObject(gateway.stub, { webSockets: "close" });
    gateway.stub = env.GATEWAY_RELAY.getByName(gateway.gatewayId);
    const partial = await gateway.stub.readEventsV2({
      ...gateway.access,
      ...profile,
      acceptedCapabilities: [...allCapabilities],
      afterCursor: 1,
    });
    if (partial.kind !== "events") throw new Error("test_partial_event_missing");
    expect(partial.events).toHaveLength(1);
    const partialEvent = partial.events[0]!;
    expect(partialEvent).toMatchObject({
      type: "message_edited",
      content: "after ACK",
      metadata: { version: 2, textFormat: selectedHermesTextFormat },
    });
    expect(partialEvent.metadata).not.toHaveProperty("replyToMessageId");
    expect(partialEvent.metadata).not.toHaveProperty("reactions");

    await gateway.stub.acknowledge({
      ...gateway.access,
      deviceId: profile.deviceId,
      deviceGeneration: profile.deviceGeneration,
      throughCursor: 2,
    });
    hermes = await readyHermes(gateway);
    hermes.send({
      type: "outbound",
      requestId: "unknown-reaction-after-ack",
      action: reactionAction(
        channel.channelId,
        "post-ack-target",
        "✅",
        false,
      ),
    });
    expect(await hermes.next()).toMatchObject({ result: { success: false } });
    expect(await eventCount(gateway, "post-ack-target")).toBe(0);
    hermes.close();
  });

  it("rejects partial rich live tuples without replacing valid sockets", async () => {
    const gateway = await enrollGateway();
    const profile = await enableRich(gateway, ["transient_status"]);
    const otherDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: otherDeviceId });
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Strict live tuple",
    });
    const hermes = await readyHermes(gateway);
    hermes.send({
      type: "outbound",
      requestId: "strict-live-receipt",
      action: {
        op: "send",
        chat_id: channel.channelId,
        message_id: "strict-live-receipt",
        content: "retained receipt state",
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });

    const legacyBase = await openBase(gateway, otherDeviceId);
    const base = await openBaseV2(gateway, profile.deviceId);
    const rich = await openRich(gateway, profile);
    expect(await rich.next()).toEqual({
      type: "live",
      event: { version: 1, type: "transient_status_reset" },
    });
    const before = await liveProfileState(gateway, profile.deviceId);
    const baseAccept = baseCapabilities.join(",");
    const richAccept = allCapabilities.join(",");
    const root = `/v1/relay/gateways/${gateway.gatewayId}/live`;
    const invalidQueries = [
      `protocolVersion=2&accept=${richAccept}&deviceId=${profile.deviceId}`,
      `protocolVersion=2&accept=${richAccept}&deviceId=${profile.deviceId}` +
        `&deviceGeneration=${profile.deviceGeneration}`,
      `protocolVersion=2&accept=${richAccept}&deviceId=${profile.deviceId}` +
        `&capabilityRevision=${profile.capabilityRevision}`,
      `protocolVersion=2&accept=${richAccept}&deviceId=${profile.deviceId}` +
        `&deviceGeneration=${profile.deviceGeneration}` +
        `&deviceGeneration=${profile.deviceGeneration}` +
        `&capabilityRevision=${profile.capabilityRevision}`,
      `protocolVersion=2&accept=${richAccept}&deviceId=${profile.deviceId}` +
        `&deviceGeneration=${profile.deviceGeneration}` +
        `&capabilityRevision=${profile.capabilityRevision}` +
        `&capabilityRevision=${profile.capabilityRevision}`,
      `protocolVersion=2&accept=${richAccept}&deviceId=${profile.deviceId}` +
        `&deviceGeneration=bad&capabilityRevision=${profile.capabilityRevision}`,
      `protocolVersion=2&accept=${richAccept}&deviceId=${profile.deviceId}` +
        `&deviceGeneration=${profile.deviceGeneration}&capabilityRevision=bad`,
      `protocolVersion=2&accept=${baseAccept}&deviceId=${profile.deviceId}` +
        `&deviceGeneration=${profile.deviceGeneration}` +
        `&capabilityRevision=${profile.capabilityRevision}`,
      `deviceId=${profile.deviceId}` +
        `&deviceGeneration=${profile.deviceGeneration}` +
        `&capabilityRevision=${profile.capabilityRevision}`,
    ];
    for (const query of invalidQueries) {
      const response = await appRequest(gateway, `${root}?${query}`, {
        headers: { upgrade: "websocket" },
      });
      expect(response.status, query).toBe(422);
      expect(response.webSocket, query).toBeNull();
      expect(await response.json(), query).toEqual({ error: "invalid_request" });
    }
    expect(await liveProfileState(gateway, profile.deviceId)).toEqual(before);

    hermes.send({
      type: "outbound",
      requestId: "strict-live-still-active",
      action: { op: "typing", chat_id: channel.channelId },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    for (const socket of [legacyBase, base]) {
      expect(await socket.next()).toEqual({
        type: "live",
        event: { type: "typing", channelId: channel.channelId },
      });
    }
    expect(await rich.next()).toMatchObject({
      type: "live",
      event: {
        version: 1,
        type: "transient_status",
        channelId: channel.channelId,
        status: "typing",
      },
    });
    legacyBase.close();
    base.close();
    rich.close();
    hermes.close();
  });

  it("fences rich pages, delivery, and socket replacement across profile changes", async () => {
    const gateway = await enrollGateway();
    await setPaidCloudPlan(gateway.stub);
    const pageProfile = await enableRich(gateway, ["rich_text_events"]);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Profile race fences",
    });
    const hermes = await readyHermes(gateway);
    hermes.send({
      type: "outbound",
      requestId: "profile-page-race",
      action: {
        op: "send",
        chat_id: channel.channelId,
        message_id: "profile-page-race",
        content: "held page",
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    await gateway.stub.testArmCryptoBarrier("decrypt");
    const pendingPage = expectRpcFailure(
      gateway.stub.readEventsV2({
        ...gateway.access,
        ...pageProfile,
        acceptedCapabilities: [...allCapabilities],
        afterCursor: 0,
      }),
      "stale_capability_profile",
    );
    await gateway.stub.testWaitForCryptoBarrier();
    await gateway.stub.putCapabilityProfile({
      ...gateway.access,
      deviceId: pageProfile.deviceId,
      deviceGeneration: pageProfile.deviceGeneration,
      expectedRevision: pageProfile.capabilityRevision,
      capabilities: [],
    });
    await gateway.stub.testReleaseCryptoBarrier();
    await pendingPage;

    const deliveryProfile = await enableRich(gateway, ["rich_text_events"]);
    const base = await openBaseV2(gateway, deliveryProfile.deviceId);
    const rich = await openRich(gateway, deliveryProfile);
    expect(await rich.next()).toMatchObject({
      event: { type: "transient_status_reset" },
    });
    const richClosed = rich.closed();
    await gateway.stub.testArmCryptoBarrier("decrypt");
    hermes.send({
      type: "outbound",
      requestId: "profile-delivery-race",
      action: {
        op: "send",
        chat_id: channel.channelId,
        message_id: "profile-delivery-race",
        content: "base only after profile change",
      },
    });
    await gateway.stub.testWaitForCryptoBarrier();
    await gateway.stub.putCapabilityProfile({
      ...gateway.access,
      deviceId: deliveryProfile.deviceId,
      deviceGeneration: deliveryProfile.deviceGeneration,
      expectedRevision: deliveryProfile.capabilityRevision,
      capabilities: [],
    });
    await gateway.stub.testReleaseCryptoBarrier();
    expect(await richClosed).toEqual({
      code: 4409,
      reason: "stale_capability_profile",
    });
    expect(await base.next()).toMatchObject({
      type: "event",
      event: {
        messageId: "profile-delivery-race",
        content: "base only after profile change",
      },
    });
    await expect(rich.next(50)).rejects.toThrow("websocket_frame_timeout");
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    base.close();
    hermes.close();

    const socketProfile = await enableRich(gateway, ["transient_status"]);
    const existing = await openRich(gateway, socketProfile);
    await existing.next();
    const existingClosed = existing.closed();
    await gateway.stub.testArmCryptoBarrier("socket_replace");
    const pendingUpgrade = appRequest(
      gateway,
      richLivePath(gateway, socketProfile),
      { headers: { upgrade: "websocket" } },
    );
    await gateway.stub.testWaitForCryptoBarrier();
    await gateway.stub.putCapabilityProfile({
      ...gateway.access,
      deviceId: socketProfile.deviceId,
      deviceGeneration: socketProfile.deviceGeneration,
      expectedRevision: socketProfile.capabilityRevision,
      capabilities: [],
    });
    await gateway.stub.testReleaseCryptoBarrier();
    const rejectedUpgrade = await pendingUpgrade;
    expect(rejectedUpgrade.status).toBe(404);
    expect(rejectedUpgrade.webSocket).toBeNull();
    expect(await existingClosed).toEqual({
      code: 4409,
      reason: "stale_capability_profile",
    });
  });

  it("records a rich format change for same-text legacy edits", async () => {
    const gateway = await enrollGateway();
    const profile = await enableRich(gateway, ["rich_text_events"]);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Legacy format edits",
    });
    const hermes = await readyHermes(gateway);
    for (const messageId of ["legacy-v1-rich", "legacy-v2-rich", "legacy-v2-plain"]) {
      hermes.send({
        type: "outbound",
        requestId: `create-${messageId}`,
        action: {
          op: "send",
          chat_id: channel.channelId,
          message_id: messageId,
          content: `same text ${messageId}`,
        },
      });
      expect(await hermes.next()).toMatchObject({ result: { success: true } });
    }
    await replaceMessageWithLegacyText(
      gateway,
      channel.channelId,
      "legacy-v1-rich",
      1,
    );
    await replaceMessageWithLegacyText(
      gateway,
      channel.channelId,
      "legacy-v2-rich",
      2,
    );
    await replaceMessageWithLegacyText(
      gateway,
      channel.channelId,
      "legacy-v2-plain",
      2,
    );

    await setHermesAttachmentDescriptor(gateway, "rich");
    expect(await repeatHermesHello(hermes)).toEqual(createDescriptorFrame("rich"));
    for (const messageId of ["legacy-v1-rich", "legacy-v2-rich"]) {
      hermes.send({
        type: "outbound",
        requestId: `edit-${messageId}`,
        action: {
          op: "edit",
          chat_id: channel.channelId,
          message_id: messageId,
          content: `same text ${messageId}`,
        },
      });
      expect(await hermes.next()).toMatchObject({ result: { success: true } });
      expect(await eventCount(gateway, messageId)).toBe(2);
    }

    const richEdits = await gateway.stub.readEventsV2({
      ...gateway.access,
      ...profile,
      acceptedCapabilities: [...allCapabilities],
      afterCursor: 3,
    });
    if (richEdits.kind !== "events") throw new Error("test_rich_edits_missing");
    expect(richEdits.events.map((event) => event.metadata)).toEqual([
      expect.objectContaining({ version: 2, textFormat: "markdown" }),
      expect.objectContaining({ version: 2, textFormat: "markdown" }),
    ]);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ message_id: string; aad_version: number; revision: number }>(
            `SELECT message_id, aad_version, revision FROM messages
             WHERE message_id IN ('legacy-v1-rich', 'legacy-v2-rich')
             ORDER BY message_id`,
          )
          .toArray(),
      ).toEqual([
        { message_id: "legacy-v1-rich", aad_version: 3, revision: 2 },
        { message_id: "legacy-v2-rich", aad_version: 3, revision: 2 },
      ]);
    });

    await setHermesAttachmentDescriptor(gateway, "base");
    expect(await repeatHermesHello(hermes)).toEqual(createDescriptorFrame("base"));
    hermes.send({
      type: "outbound",
      requestId: "edit-legacy-v2-plain",
      action: {
        op: "edit",
        chat_id: channel.channelId,
        message_id: "legacy-v2-plain",
        content: "same text legacy-v2-plain",
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    expect(await eventCount(gateway, "legacy-v2-plain")).toBe(1);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ aad_version: number; revision: number }>(
            `SELECT aad_version, revision FROM messages
             WHERE message_id = 'legacy-v2-plain'`,
          )
          .one(),
      ).toEqual({ aad_version: 2, revision: 1 });
    });
    hermes.close();
  });

  it("replays the same authoritative clear event across base and rich profiles", async () => {
    const gateway = await enrollGateway();
    const profile = await enableRich(gateway, [
      "reaction_snapshots",
      "reply_references",
      "rich_text_events",
    ]);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Authoritative reaction clear",
    });
    const hermes = await readyHermes(gateway);
    hermes.send({
      type: "outbound",
      requestId: "clear-create",
      action: {
        op: "send",
        chat_id: channel.channelId,
        message_id: "clear-target",
        content: "unchanged clear text",
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    hermes.send({
      type: "outbound",
      requestId: "clear-add",
      action: reactionAction(channel.channelId, "clear-target", "✅", false),
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    hermes.send({
      type: "outbound",
      requestId: "clear-remove",
      action: reactionAction(channel.channelId, "clear-target", "✅", true),
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    const [created, reacted, cleared] = await messageEventIdentities(
      gateway,
      "clear-target",
    );
    expect([created?.sequence, reacted?.sequence, cleared?.sequence]).toEqual([
      1,
      2,
      3,
    ]);
    if (reacted === undefined || cleared === undefined) {
      throw new Error("test_clear_identity_missing");
    }

    const downgraded = await gateway.stub.putCapabilityProfile({
      ...gateway.access,
      deviceId: profile.deviceId,
      deviceGeneration: profile.deviceGeneration,
      expectedRevision: profile.capabilityRevision,
      capabilities: [],
    });
    const basePage = await gateway.stub.readEventsV2({
      ...gateway.access,
      deviceId: profile.deviceId,
      deviceGeneration: profile.deviceGeneration,
      acceptedCapabilities: [...baseCapabilities],
      afterCursor: reacted.sequence,
      limit: 1,
    });
    if (basePage.kind !== "events") throw new Error("test_base_clear_missing");
    const baseClear = basePage.events[0]!;
    expect(baseClear).toEqual({
      eventId: cleared.eventId,
      sequence: cleared.sequence,
      createdAt: cleared.createdAt,
      type: "message_edited",
      direction: "hermes_to_app",
      gatewayId: gateway.gatewayId,
      channelId: channel.channelId,
      messageId: "clear-target",
      content: "unchanged clear text",
      metadata: { version: 1, contentKind: "text", textFormat: "plain" },
    });

    const upgraded = await gateway.stub.putCapabilityProfile({
      ...gateway.access,
      deviceId: profile.deviceId,
      deviceGeneration: profile.deviceGeneration,
      expectedRevision: downgraded.capabilityRevision,
      capabilities: [
        "reaction_snapshots",
        "reply_references",
        "rich_text_events",
      ],
    });
    const readRichClear = () => gateway.stub.readEventsV2({
      ...gateway.access,
      deviceId: profile.deviceId,
      deviceGeneration: profile.deviceGeneration,
      capabilityRevision: upgraded.capabilityRevision,
      acceptedCapabilities: [...allCapabilities],
      afterCursor: reacted.sequence,
      limit: 1,
    });
    const richPage = await readRichClear();
    if (richPage.kind !== "events") throw new Error("test_rich_clear_missing");
    const richClear = richPage.events[0]!;
    expect(richClear).toEqual({
      ...baseClear,
      metadata: {
        version: 2,
        contentKind: "text",
        textFormat: selectedHermesTextFormat,
        replyToMessageId: null,
        reactions: [],
      },
    });

    hermes.send({
      type: "outbound",
      requestId: "clear-later-edit",
      action: {
        op: "edit",
        chat_id: channel.channelId,
        message_id: "clear-target",
        content: "later text",
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    const replayAfterEdit = await readRichClear();
    if (replayAfterEdit.kind !== "events") {
      throw new Error("test_replayed_clear_missing");
    }
    expect(replayAfterEdit.events[0]).toEqual(richClear);
    hermes.close();
  });
});

interface RichProfile {
  deviceId: string;
  deviceGeneration: string;
  capabilityRevision: number;
}

interface RichProofInput {
  accountId: string;
  accountGeneration: string;
  gatewayId: string;
  gatewayGeneration: string;
  deviceId: string;
  deviceGeneration: string;
  capabilityRevision: number;
  acceptedCapabilities: readonly AppProtocolCapability[];
  method: string;
  path: string;
  expiresAt: number;
}

function directRichLive(
  gateway: EnrolledGateway,
  input: RichProofInput,
  proof: string,
): Promise<Response> {
  return gateway.stub.fetch(new Request(`https://gateway.test${input.path}`, {
    method: input.method,
    headers: {
      upgrade: "websocket",
      "x-unbound-account-id": input.accountId,
      "x-unbound-account-generation": input.accountGeneration,
      "x-unbound-gateway-id": input.gatewayId,
      "x-unbound-gateway-generation": input.gatewayGeneration,
      "x-unbound-device-id": input.deviceId,
      "x-unbound-device-generation": input.deviceGeneration,
      "x-unbound-capability-revision": String(input.capabilityRevision),
      "x-unbound-accepted-capabilities":
        input.acceptedCapabilities.join(","),
      "x-unbound-app-protocol": "rich",
      "x-unbound-relay-internal-expires": String(input.expiresAt),
      "x-unbound-relay-internal-proof": proof,
    },
  }));
}

async function enableRich(
  gateway: EnrolledGateway,
  capabilities: Array<
    "reaction_snapshots" |
    "reply_references" |
    "rich_text_events" |
    "transient_status"
  >,
): Promise<RichProfile> {
  const deviceId = crypto.randomUUID();
  const registered = await gateway.stub.registerDevice({
    ...gateway.access,
    deviceId,
  });
  const profile = await gateway.stub.putCapabilityProfile({
    ...gateway.access,
    deviceId,
    deviceGeneration: registered.deviceGeneration,
    expectedRevision: 0,
    capabilities: [...capabilities].sort(),
  });
  return {
    deviceId,
    deviceGeneration: registered.deviceGeneration,
    capabilityRevision: profile.capabilityRevision,
  };
}

async function readyHermes(gateway: EnrolledGateway): Promise<SocketDriver> {
  const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
  hermes.send({ type: "hello", platform: "relay", botId: "",
     });
  expect(await hermes.next()).toEqual(
    createDescriptorFrame(selectedNewHermesConnectionDescriptorProfile),
  );
  return hermes;
}

function sendReply(
  gateway: EnrolledGateway,
  profile: RichProfile,
  body: {
    channelId: string;
    clientMessageId: string;
    replyToMessageId: string;
    text: string;
  },
): Promise<Response> {
  const query = `protocolVersion=2&accept=${allCapabilities.join(",")}` +
    `&deviceId=${profile.deviceId}` +
    `&deviceGeneration=${profile.deviceGeneration}` +
    `&capabilityRevision=${profile.capabilityRevision}`;
  return appRequest(
    gateway,
    `/v1/relay/gateways/${gateway.gatewayId}/actions?${query}`,
    { method: "POST", body: JSON.stringify({ type: "send_reply", ...body }) },
  );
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

function openBase(
  gateway: EnrolledGateway,
  deviceId: string,
): Promise<SocketDriver> {
  return openAppSocket(
    gateway,
    `/v1/relay/gateways/${gateway.gatewayId}/live?deviceId=${deviceId}`,
  );
}

function openBaseV2(
  gateway: EnrolledGateway,
  deviceId: string,
): Promise<SocketDriver> {
  return openAppSocket(
    gateway,
    `/v1/relay/gateways/${gateway.gatewayId}/live` +
      `?protocolVersion=2&accept=${baseCapabilities.join(",")}` +
      `&deviceId=${deviceId}`,
  );
}

function openRich(
  gateway: EnrolledGateway,
  profile: RichProfile,
): Promise<SocketDriver> {
  return openAppSocket(gateway, richLivePath(gateway, profile));
}

function richLivePath(
  gateway: EnrolledGateway,
  profile: RichProfile,
): string {
  return `/v1/relay/gateways/${gateway.gatewayId}/live` +
    `?protocolVersion=2&accept=${allCapabilities.join(",")}` +
    `&deviceId=${profile.deviceId}` +
    `&deviceGeneration=${profile.deviceGeneration}` +
    `&capabilityRevision=${profile.capabilityRevision}`;
}

async function openAppSocket(
  gateway: EnrolledGateway,
  path: string,
): Promise<SocketDriver> {
  const response = await appRequest(gateway, path, {
    headers: { upgrade: "websocket" },
  });
  if (response.status !== 101 || response.webSocket === null) {
    throw new Error(`test_live_upgrade_failed_${response.status}`);
  }
  response.webSocket.accept();
  return new SocketDriver(response.webSocket);
}

function reactionAction(
  channelId: string,
  messageId: string,
  emoji: string,
  remove: boolean,
): Record<string, unknown> {
  return {
    op: "react",
    chat_id: channelId,
    message_id: messageId,
    emoji,
    remove,
    metadata: {},
  };
}

function sendTextAction(
  gateway: EnrolledGateway,
  body: { channelId: string; clientMessageId: string; text: string },
): Promise<Response> {
  return appRequest(
    gateway,
    `/v1/relay/gateways/${gateway.gatewayId}/actions?protocolVersion=2`,
    { method: "POST", body: JSON.stringify({ type: "send_text", ...body }) },
  );
}

function liveProfileState(
  gateway: EnrolledGateway,
  deviceId: string,
): Promise<Record<string, unknown>> {
  return runInDurableObject(gateway.stub, (_instance, state) => {
    const device = state.storage.sql
      .exec<Record<string, SqlStorageValue>>(
        `SELECT app_socket_nonce, rich_app_socket_nonce, capability_revision,
                capability_names FROM devices WHERE device_id = ?`,
        deviceId,
      )
      .one();
    const receipts = state.storage.sql
      .exec<Record<string, SqlStorageValue>>(
        `SELECT event_sequence, acknowledged FROM event_recipients
         WHERE device_id = ? ORDER BY event_sequence`,
        deviceId,
      )
      .toArray();
    return { device, receipts };
  });
}

async function setHermesAttachmentDescriptor(
  gateway: EnrolledGateway,
  descriptorProfile: "base" | "rich" | undefined,
): Promise<void> {
  await runInDurableObject(gateway.stub, (_instance, state) => {
    const socket = state.getWebSockets("hermes")[0];
    if (socket === undefined) throw new Error("test_hermes_socket_missing");
    const attachment = socket.deserializeAttachment() as Record<string, unknown>;
    if (descriptorProfile === undefined) delete attachment.descriptorProfile;
    else attachment.descriptorProfile = descriptorProfile;
    socket.serializeAttachment(attachment);
  });
}

async function repeatHermesHello(hermes: SocketDriver): Promise<unknown> {
  hermes.send({ type: "hello", platform: "relay", botId: "" });
  return hermes.next();
}

interface MessageEventIdentity {
  sequence: number;
  eventId: string;
  createdAt: number;
}

function messageEventIdentities(
  gateway: EnrolledGateway,
  messageId: string,
): Promise<MessageEventIdentity[]> {
  return runInDurableObject(gateway.stub, (_instance, state) =>
    state.storage.sql
      .exec<{
        sequence: number;
        eventId: string;
        createdAt: number;
      }>(
        `SELECT sequence, event_id AS eventId, created_at AS createdAt
         FROM app_events WHERE message_id = ? ORDER BY sequence`,
        messageId,
      )
      .toArray()
  );
}

function replyStoredBytes(
  text: string,
  replyToMessageId: string,
  quoteText: string,
  author: "Owner" | "Hermes",
  isOwn: boolean,
): number {
  const messagePayload = JSON.stringify({
    storageVersion: 1,
    fallbackText: text,
    rich: { textFormat: "plain", replyToMessageId, reactions: [] },
  });
  const inboundPayload = JSON.stringify({
    storageVersion: 1,
    fallbackText: text,
    rich: {
      replyToMessageId,
      replyTo: { text: quoteText, author, isOwn },
    },
  });
  const encoder = new TextEncoder();
  return 2 * (encoder.encode(messagePayload).byteLength + 28) +
    encoder.encode(inboundPayload).byteLength + 28;
}

function eventCount(
  gateway: EnrolledGateway,
  messageId: string,
): Promise<number> {
  return runInDurableObject(gateway.stub, (_instance, state) =>
    state.storage.sql
      .exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM app_events WHERE message_id = ?",
        messageId,
      )
      .one().count
  );
}

function durablePayloadCounts(
  gateway: EnrolledGateway,
): Promise<Record<string, number>> {
  return runInDurableObject(gateway.stub, (_instance, state) =>
    Object.fromEntries([
      "messages",
      "inbound_queue",
      "app_events",
      "event_recipients",
      "push_dispatches",
      "push_deliveries",
      "outbound_requests",
    ].map((table) => [
      table,
      state.storage.sql
        .exec<{ count: number }>(`SELECT COUNT(*) AS count FROM ${table}`)
        .one().count,
    ]))
  );
}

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

interface LegacyMessageRow extends Record<string, SqlStorageValue> {
  channelId: string;
  messageId: string;
  direction: "user" | "hermes";
  createdAt: number;
  expiresAt: number;
  revision: number;
}

async function replaceMessageWithLegacyText(
  gateway: EnrolledGateway,
  channelId: string,
  messageId: string,
  aadVersion: 1 | 2,
): Promise<void> {
  const row = await runInDurableObject(gateway.stub, (_instance, state) =>
    state.storage.sql
      .exec<LegacyMessageRow>(
        `SELECT channel_id AS channelId, message_id AS messageId, direction,
                created_at AS createdAt, expires_at AS expiresAt, revision
         FROM messages WHERE channel_id = ? AND message_id = ?`,
        channelId,
        messageId,
      )
      .one()
  );
  const plaintext = `same text ${messageId}`;
  const identity: ContentIdentity = {
    accountId: gateway.accountId,
    accountGeneration: gateway.access.accountGeneration,
    gatewayId: gateway.gatewayId,
    gatewayGeneration: gateway.access.gatewayGeneration,
    kind: "message",
    recordId: `${channelId}:${messageId}`,
    direction: row.direction === "hermes" ? "hermes_to_app" : "app_to_hermes",
    channelId,
    messageId,
    eventType: "message_content",
    createdAt: row.createdAt,
    expiresAt: row.expiresAt,
    revision: row.revision,
  };
  const masterKeys = JSON.parse(env.RELAY_DATA_KEYS) as Record<string, unknown>;
  const encodedMasterKey = masterKeys["1"];
  if (typeof encodedMasterKey !== "string") {
    throw new Error("test_master_key_missing");
  }
  const encrypted = aadVersion === 1
    ? await encryptLegacyV1(plaintext, identity, encodedMasterKey)
    : await encryptLegacyV2(plaintext, identity, 1, encodedMasterKey);
  await runInDurableObject(gateway.stub, (_instance, state) => {
    state.storage.sql.exec(
      `UPDATE messages SET aad_version = ?, key_version = 1, nonce = ?,
           ciphertext = ? WHERE channel_id = ? AND message_id = ?`,
      aadVersion,
      encrypted.nonce,
      encrypted.ciphertext,
      channelId,
      messageId,
    );
  });
}

async function encryptLegacyV1(
  plaintext: string,
  identity: ContentIdentity,
  encodedMasterKey: string,
): Promise<{ nonce: ArrayBuffer; ciphertext: ArrayBuffer }> {
  const encoder = new TextEncoder();
  const imported = await crypto.subtle.importKey(
    "raw",
    decodeMasterKey(encodedMasterKey),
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
  return {
    nonce: nonce.buffer,
    ciphertext: await crypto.subtle.encrypt(
      {
        name: "AES-GCM",
        iv: nonce,
        additionalData: encoder.encode(JSON.stringify([
          "unbound-relay-content-v1",
          identity.accountId,
          identity.gatewayId,
          identity.kind,
          identity.recordId,
          identity.expiresAt,
        ])),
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
  const imported = await crypto.subtle.importKey(
    "raw",
    decodeMasterKey(encodedMasterKey),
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
  return {
    nonce: nonce.buffer,
    ciphertext: await crypto.subtle.encrypt(
      {
        name: "AES-GCM",
        iv: nonce,
        additionalData: encoder.encode(JSON.stringify([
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
        ])),
        tagLength: 128,
      },
      key,
      encoder.encode(plaintext),
    ),
  };
}

function decodeMasterKey(value: string): Uint8Array {
  const binary = atob(
    value.replaceAll("-", "+").replaceAll("_", "/").padEnd(44, "="),
  );
  return Uint8Array.from(binary, (character) => character.charCodeAt(0));
}
