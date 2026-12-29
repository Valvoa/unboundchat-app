// SPDX-License-Identifier: MIT
import { setPaidCloudPlan } from "./cloud-grant-fixture";

import { connectStockFixtureHermes, fixtureClientIp } from "./stock-fixture";
import { qualifyMediaGateway } from "./helpers";
import { runInDurableObject, SELF } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import {
  fixedBaseV2Capabilities,
  type AppProtocolCapability,
  type SendMediaAction,
} from "../src/app-protocol";
import type { StoredMediaKind } from "../src/app-event-projector";
import { createDescriptorFrame } from "../src/protocol";
import type { AppEventV2 } from "../src/types";
import {
  decodeCanonicalMediaFilename,
  hashExactMediaBody,
  parseMediaLength,
  validateMediaMime,
} from "../src/private-media";
import {
  MAX_MEDIA_PLAINTEXT_BYTES,
  MAX_MEDIA_UNKNOWN_WRITERS_PER_GATEWAY,
  MAX_REFERENCED_MEDIA_BYTES,
  MAX_REFERENCED_MEDIA_OBJECTS,
  MAX_USER_SUBMISSIONS,
} from "../src/limits";
import {
  enrollGateway,
  hermesAuthToken,
  type SocketDriver,
} from "./helpers";

const mediaReplyCapabilities = [
  ...fixedBaseV2Capabilities,
  "private_media",
  "reply_references",
  "interactive_prompts",
] satisfies AppProtocolCapability[];

describe("private media storage", () => {
  it.each([
    ["report.txt", "text/plain", "txt"],
    ["test-čšćžđ-claude.txt", "text/plain", "txt"],
    ["report.pdf", "application/pdf", "pdf"],
    ["report.docx", "application/octet-stream", "docx"],
    ["report.docx", "application/vnd.openxmlformats-officedocument.wordprocessingml.document", "docx"],
  ])("serves app-uploaded %s with the stock tool suffix and exact bytes", async (filename, mime, extension) => {
    const gateway = await enrollGateway();
    await qualifyMediaGateway(gateway);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Document suffixes",
    });
    const admission = await enableMediaReplies(gateway);
    const body = new TextEncoder().encode("Exact document bytes: čšćžđ\n");
    const prepared = await prepareAppMedia(gateway, admission, channel.channelId, {
      kind: "document", mime, filename, caption: "", body, hermesKind: "document",
    });
    await gateway.stub.submitUserMedia({
      ...gateway.access,
      ...admission,
      action: prepared.action,
    });
    const token = await hermesAuthToken(gateway.gatewayId, gateway.secret);
    const downloaded = await SELF.fetch(
      `https://relay.test/relay/media/${prepared.action.mediaId}`,
      { headers: {
        authorization: `Bearer ${token}`,
        "cf-connecting-ip": fixtureClientIp(gateway.accountId),
      } },
    );
    expect(downloaded.status).toBe(200);
    expect(downloaded.headers.get("content-type")).toBe(mime);
    expect(downloaded.headers.get("content-disposition"))
      .toBe(`attachment; filename="attachment.${extension}"`);
    expect(new Uint8Array(await downloaded.arrayBuffer())).toEqual(body);
  });

  it("serves only authenticated full stock downloads", async () => {
    const gateway = await enrollGateway();
  await qualifyMediaGateway(gateway);
    const token = await hermesAuthToken(gateway.gatewayId, gateway.secret);
    const body = new TextEncoder().encode("stock bytes");
    const uploaded = await SELF.fetch("https://relay.test/relay/media", {
      method: "POST",
      headers: {
        authorization: `Bearer ${token}`,
        "cf-connecting-ip": fixtureClientIp(gateway.accountId),
        "content-type": "application/pdf",
        "content-length": String(body.byteLength),
        "x-media-filename": "report.pdf",
      },
      body,
    });
    expect(uploaded.status).toBe(201);
    const result = await uploaded.json() as { id: string; size: number };
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM devices",
      ).one().count).toBe(0);
    });
    expect(result.size).toBe(body.byteLength);
    expect(Object.keys(result).sort()).toEqual(["id", "size"]);
    const path = `https://relay.test/relay/media/${result.id}`;
    expect((await SELF.fetch(path)).status).toBe(401);
    const ranged = await SELF.fetch(path, {
      headers: { authorization: `Bearer ${token}`,
        "cf-connecting-ip": fixtureClientIp(gateway.accountId), range: "bytes=0-1" },
    });
    expect(ranged.status).toBe(416);
    expect(await ranged.json()).toEqual({ error: "range_not_supported" });
    const downloaded = await SELF.fetch(path, {
      headers: { authorization: `Bearer ${token}`,
        "cf-connecting-ip": fixtureClientIp(gateway.accountId) },
    });
    expect(downloaded.status).toBe(200);
    expect(downloaded.headers.get("cache-control")).toBe("no-store, no-transform");
    expect(downloaded.headers.get("content-length")).toBe(
      String(body.byteLength),
    );
    expect(downloaded.headers.get("content-disposition"))
      .toBe('attachment; filename="attachment.pdf"');
    expect(new Uint8Array(await downloaded.arrayBuffer())).toEqual(body);
  });

  it("rejects noncanonical filenames and invalid sizes, keeps the bare MIME", () => {
    expect(() => decodeCanonicalMediaFilename("Zh"))
      .toThrowError("invalid_media_filename");
    expect(() => decodeCanonicalMediaFilename("cGhvdG8ucG5n="))
      .toThrowError("invalid_media_filename");
    // Parameters are stripped, not refused; see media-filename-encoding.test.ts.
    expect(validateMediaMime("image/png; charset=utf-8")).toBe("image/png");
    expect(() => parseMediaLength(String(25 * 1024 * 1024 + 1)))
      .toThrowError("media_too_large");
  });

  it("cancels an oversized hash source before releasing its caller", async () => {
    let markCancelRequested: () => void = () => undefined;
    let finishCancel: () => void = () => undefined;
    let cancelCount = 0;
    const cancelRequested = new Promise<void>((resolve) => {
      markCancelRequested = resolve;
    });
    const cancelFinished = new Promise<void>((resolve) => {
      finishCancel = resolve;
    });
    const source = new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(Uint8Array.of(1, 2));
      },
      async cancel() {
        cancelCount += 1;
        markCancelRequested();
        await cancelFinished;
      },
    });

    const result = hashExactMediaBody(source, 1);
    void result.catch(() => undefined);
    try {
      await cancelRequested;
      expect(cancelCount).toBe(1);
      expect(await isSettled(result)).toBe(false);

      finishCancel();
      await expect(result).rejects.toThrow("media_body_length_mismatch");
      expect(cancelCount).toBe(1);
    } finally {
      finishCancel();
    }
  });

  it.each([undefined, null])("accepts a stock source with absent reply %s and freezes media debt", async (replyTo) => {
    const gateway = await enrollGateway();
  await qualifyMediaGateway(gateway);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Stock output",
    });
    const deviceId = crypto.randomUUID();
    const device = await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const profile = await gateway.stub.putCapabilityProfile({
      ...gateway.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      expectedRevision: 0,
      capabilities: ["private_media"],
    });
    const hermes = await connectStockFixtureHermes(gateway);
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    expect(await hermes.next()).toEqual(createDescriptorFrame("linked", true));
    const warm = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: crypto.randomUUID(),
      text: "owner probe",
    });
    const inbound = await hermes.next() as {
      event: { source: { user_id: string } };
      bufferId: string;
    };
    hermes.send({ type: "inbound_ack", bufferId: inbound.bufferId });
    const token = await hermesAuthToken(gateway.gatewayId, gateway.secret);
    const bytes = new TextEncoder().encode("stock image");
    const upload = await SELF.fetch("https://relay.test/relay/media", {
      method: "POST",
      headers: {
        authorization: `Bearer ${token}`,
        "cf-connecting-ip": fixtureClientIp(gateway.accountId),
        "content-type": "image/png",
        "content-length": String(bytes.byteLength),
        "x-media-filename": "stock.png",
      },
      body: bytes,
    });
    const stored = await upload.json() as { id: string };
    // Stock emits null for no reply; other supplied values remain strict.
    for (const invalidReply of ["", 1, {}, "x".repeat(201)]) {
      hermes.send({
        type: "outbound",
        requestId: crypto.randomUUID().replaceAll("-", ""),
        action: {
          op: "send_media",
          chat_id: channel.channelId,
          content: "invalid reply must not consume the source",
          media_kind: "image",
          source_url: `https://relay.test/relay/media/${stored.id}`,
          filename: "stock.png",
          reply_to: invalidReply,
          metadata: { user_id: inbound.event.source.user_id },
        },
      });
      expect(await hermes.next()).toMatchObject({ result: { success: false } });
    }
    hermes.send({
      type: "outbound",
      requestId: crypto.randomUUID().replaceAll("-", ""),
      action: {
        op: "send_media",
        chat_id: channel.channelId,
        content: "stock caption",
        media_kind: "image",
        source_url: `https://relay.test/relay/media/${stored.id}`,
        filename: "stock.png",
        reply_to: replyTo,
        metadata: { user_id: inbound.event.source.user_id },
      },
    });
    expect(await hermes.next()).toMatchObject({
      result: { success: true },
    });
    const page = await gateway.stub.readEventsV2({
      ...gateway.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      capabilityRevision: profile.capabilityRevision,
      acceptedCapabilities: [...fixedBaseV2Capabilities, "private_media"],
      afterCursor: warm.sequence,
      limit: 10,
    });
    expect(page.kind).toBe("events");
    expect(page.events[0]).toMatchObject({
      content: "stock caption",
      metadata: {
        version: 3,
        contentKind: "media",
        media: { mediaId: stored.id },
        recipient: { responsibility: "media_required" },
      },
    });
    const eventId = page.events[0]?.eventId;
    if (typeof eventId !== "string") throw new Error("media_event_missing");
    const downloadQuery = new URLSearchParams({
      protocolVersion: "2",
      accept: [...fixedBaseV2Capabilities, "private_media"].join(","),
      deviceId,
      deviceGeneration: device.deviceGeneration,
      capabilityRevision: String(profile.capabilityRevision),
      eventId,
    });
    const downloaded = await SELF.fetch(
      `https://relay.test/v1/relay/gateways/${gateway.gatewayId}/media/${stored.id}?${downloadQuery}`,
      { headers: {
        authorization: `Bearer test-account:${gateway.accountId}`,
        "cf-connecting-ip": fixtureClientIp(gateway.accountId),
      } },
    );
    expect(downloaded.status).toBe(200);
    expect(downloaded.headers.get("cache-control")).toBe("no-store, no-transform");
    expect(downloaded.headers.get("content-length")).toBe(
      String(bytes.byteLength),
    );
    expect(new Uint8Array(await downloaded.arrayBuffer())).toEqual(bytes);
    hermes.send({
      type: "outbound",
      requestId: crypto.randomUUID().replaceAll("-", ""),
      action: {
        op: "send_media",
        chat_id: channel.channelId,
        content: "must fail",
        media_kind: "image",
        source_url: `https://attacker.invalid/relay/media/${stored.id}`,
        filename: "stock.png",
        metadata: { user_id: inbound.event.source.user_id },
      },
    });
    expect(await hermes.next()).toMatchObject({
      result: { success: false, error: "unsupported_media_source" },
    });
    hermes.close();
  });

  it("carries exact reply context and media identity through real Hermes frames", async () => {
    const gateway = await enrollGateway();
  await qualifyMediaGateway(gateway);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Media replies",
    });
    const admission = await enableMediaReplies(gateway);
    const hermes = await connectStockFixtureHermes(gateway);
    let unackedBufferId: string | null = null;
    let primaryFailure: unknown;
    try {
      hermes.send({ type: "hello", platform: "relay", botId: "" });
      expect(await hermes.next()).toEqual(createDescriptorFrame("linked", true));

      const ownerTargetId = crypto.randomUUID();
      const ownerTarget = await gateway.stub.submitUserMessage({
        ...gateway.access,
        channelId: channel.channelId,
        clientMessageId: ownerTargetId,
        text: "Owner target text",
      });
      const ownerFrame = await hermes.next() as InboundFrame;
      unackedBufferId = ownerFrame.bufferId;
      const ownerId = ownerFrame.event.source.user_id;
      expect(ownerFrame).toMatchObject({
        type: "inbound",
        bufferId: ownerTarget.bufferId,
        event: {
          text: "Owner target text",
          message_type: "text",
          message_id: ownerTargetId,
          source: {
            platform: "relay",
            chat_id: channel.channelId,
            chat_type: "group",
            chat_name: "Media replies",
            user_id: ownerId,
            user_name: "Owner",
            message_id: ownerTargetId,
            thread_id: null,
            chat_topic: null,
          },
        },
      });
      hermes.send({ type: "inbound_ack", bufferId: ownerTarget.bufferId });
      unackedBufferId = null;

      const fixtures: MediaFixture[] = [
        {
          kind: "image",
          mime: "image/png",
          filename: "reply.png",
          caption: "Image reply caption",
          body: new TextEncoder().encode("image reply bytes"),
          hermesKind: "photo",
        },
        {
          kind: "audio",
          mime: "audio/mpeg",
          filename: "reply.mp3",
          caption: "",
          body: new TextEncoder().encode("audio reply bytes"),
          hermesKind: "audio",
        },
        {
          kind: "voice",
          mime: "audio/ogg",
          filename: "reply.ogg",
          caption: "Voice reply caption",
          body: new TextEncoder().encode("voice reply bytes"),
          hermesKind: "voice",
        },
        {
          kind: "document",
          mime: "application/pdf",
          filename: "reply.pdf",
          caption: "Document reply caption",
          body: new TextEncoder().encode("document reply bytes"),
          hermesKind: "document",
        },
      ];
      const acceptedMedia: AcceptedPreparedMedia[] = [];
      for (const fixture of fixtures) {
        const prepared = await prepareAppMedia(
          gateway,
          admission,
          channel.channelId,
          fixture,
        );
        const accepted = await gateway.stub.submitUserMedia({
          ...gateway.access,
          ...admission,
          action: {
            ...prepared.action,
            replyToMessageId: ownerTargetId,
          },
        });
        acceptedMedia.push({
          ...prepared,
          acceptedEventId: accepted.eventId,
          acceptedSequence: accepted.sequence,
        });
        const frame = await hermes.next() as InboundFrame;
        unackedBufferId = frame.bufferId;
        const fallbackText = fixture.caption.length === 0
          ? "[Audio file]"
          : fixture.caption;
        const mediaUrl =
          `https://relay.test/relay/media/${prepared.action.mediaId}`;
        expect(frame).toEqual({
          type: "inbound",
          bufferId: accepted.bufferId,
          event: {
            text: fallbackText,
            message_type: fixture.hermesKind,
            message_id: prepared.action.clientMessageId,
            source: {
              platform: "relay",
              chat_id: channel.channelId,
              chat_type: "group",
              chat_name: "Media replies",
              user_id: ownerId,
              user_name: "Owner",
              message_id: prepared.action.clientMessageId,
              thread_id: null,
              chat_topic: null,
            },
            media_urls: [mediaUrl],
            media: [{
              url: mediaUrl,
              mime: fixture.mime,
              filename: fixture.filename,
              size: fixture.body.byteLength,
            }],
            reply_to_message_id: ownerTargetId,
            reply_to: {
              text: "Owner target text",
              author: "Owner",
              is_own: false,
            },
          },
        });
        expect(accepted).toMatchObject({
          messageId: prepared.action.clientMessageId,
          bufferId: frame.bufferId,
        });
        hermes.send({ type: "inbound_ack", bufferId: frame.bufferId });
        unackedBufferId = null;
      }

      const token = await hermesAuthToken(gateway.gatewayId, gateway.secret);
      const stockBody = new TextEncoder().encode("stock voice target bytes");
      const stockUpload = await SELF.fetch("https://relay.test/relay/media", {
        method: "POST",
        headers: {
          authorization: `Bearer ${token}`,
        "cf-connecting-ip": fixtureClientIp(gateway.accountId),
          "content-type": "audio/ogg",
          "content-length": String(stockBody.byteLength),
          "x-media-filename": "target.ogg",
        },
        body: stockBody,
      });
      expect(stockUpload.status).toBe(201);
      const stockStored = await stockUpload.json() as { id: string };
      const stockTargetId = crypto.randomUUID();
      hermes.send({
        type: "outbound",
        requestId: crypto.randomUUID().replaceAll("-", ""),
        action: {
          op: "send_media",
          chat_id: channel.channelId,
          message_id: stockTargetId,
          content: "",
          media_kind: "voice",
          source_url: `https://relay.test/relay/media/${stockStored.id}`,
          filename: "target.ogg",
          metadata: { user_id: ownerId },
        },
      });
      expect(await hermes.next()).toMatchObject({
        result: { success: true, message_id: stockTargetId },
      });

      // Stock Hermes labels a non-voice audio attachment (an mp3, a TTS file)
      // `audio`; the relay stores and projects that kind everywhere else, so
      // the outbound op must accept it too instead of forcing a text fallback.
      const audioBody = new TextEncoder().encode("stock audio file bytes");
      const audioUpload = await SELF.fetch("https://relay.test/relay/media", {
        method: "POST",
        headers: {
          authorization: `Bearer ${token}`,
        "cf-connecting-ip": fixtureClientIp(gateway.accountId),
          "content-type": "audio/mpeg",
          "content-length": String(audioBody.byteLength),
          "x-media-filename": "song.mp3",
        },
        body: audioBody,
      });
      expect(audioUpload.status).toBe(201);
      const audioStored = await audioUpload.json() as { id: string };
      const audioMessageId = crypto.randomUUID();
      hermes.send({
        type: "outbound",
        requestId: crypto.randomUUID().replaceAll("-", ""),
        action: {
          op: "send_media",
          chat_id: channel.channelId,
          message_id: audioMessageId,
          content: "",
          media_kind: "audio",
          source_url: `https://relay.test/relay/media/${audioStored.id}`,
          filename: "song.mp3",
          metadata: { user_id: ownerId },
        },
      });
      expect(await hermes.next()).toMatchObject({
        result: { success: true, message_id: audioMessageId },
      });

      const textReplyId = crypto.randomUUID();
      const textReply = await gateway.stub.submitUserReply({
        ...gateway.access,
        ...admission,
        channelId: channel.channelId,
        clientMessageId: textReplyId,
        replyToMessageId: stockTargetId,
        text: "Text reply to media",
      });
      const textFrame = await hermes.next() as InboundFrame;
      unackedBufferId = textFrame.bufferId;
      await expectCommittedReplyIdentity(
        gateway,
        textReply,
      );
      expect(textFrame).toEqual({
        type: "inbound",
        bufferId: textReply.bufferId,
        event: {
          text: "Text reply to media",
          message_type: "text",
          message_id: textReplyId,
          source: {
            platform: "relay",
            chat_id: channel.channelId,
            chat_type: "group",
            chat_name: "Media replies",
            user_id: ownerId,
            user_name: "Owner",
            message_id: textReplyId,
            thread_id: null,
            chat_topic: null,
          },
          reply_to_message_id: stockTargetId,
          reply_to: {
            text: "[Voice message]",
            author: "Hermes",
            is_own: true,
          },
        },
      });
      hermes.send({ type: "inbound_ack", bufferId: textFrame.bufferId });
      unackedBufferId = null;

      const mediaReply = await prepareAppMedia(
        gateway,
        admission,
        channel.channelId,
        {
          kind: "image",
          mime: "image/png",
          filename: "media-to-media.png",
          caption: "Media reply to media",
          body: new TextEncoder().encode("media to media bytes"),
          hermesKind: "photo",
        },
      );
      const mediaReplyAccepted = await gateway.stub.submitUserMedia({
        ...gateway.access,
        ...admission,
        action: {
          ...mediaReply.action,
          replyToMessageId: stockTargetId,
        },
      });
      const mediaReplyFrame = await hermes.next() as InboundFrame;
      unackedBufferId = mediaReplyFrame.bufferId;
      await expectCommittedReplyIdentity(
        gateway,
        mediaReplyAccepted,
      );
      const mediaReplyUrl =
        `https://relay.test/relay/media/${mediaReply.action.mediaId}`;
      expect(mediaReplyFrame).toEqual({
        type: "inbound",
        bufferId: mediaReplyAccepted.bufferId,
        event: {
          text: mediaReply.fixture.caption,
          message_type: mediaReply.fixture.hermesKind,
          message_id: mediaReply.action.clientMessageId,
          source: {
            platform: "relay",
            chat_id: channel.channelId,
            chat_type: "group",
            chat_name: "Media replies",
            user_id: ownerId,
            user_name: "Owner",
            message_id: mediaReply.action.clientMessageId,
            thread_id: null,
            chat_topic: null,
          },
          media_urls: [mediaReplyUrl],
          media: [{
            url: mediaReplyUrl,
            mime: mediaReply.fixture.mime,
            filename: mediaReply.fixture.filename,
            size: mediaReply.fixture.body.byteLength,
          }],
          reply_to_message_id: stockTargetId,
          reply_to: {
            text: "[Voice message]",
            author: "Hermes",
            is_own: true,
          },
        },
      });
      hermes.send({
        type: "inbound_ack",
        bufferId: mediaReplyFrame.bufferId,
      });
      unackedBufferId = null;

      const page = await gateway.stub.readEventsV2({
        ...gateway.access,
        ...admission,
        afterCursor: ownerTarget.sequence,
        limit: 20,
      });
      expect(page.kind).toBe("events");
      if (page.kind !== "events") throw new Error("media_events_missing");
      const projectedMedia = [
        ...acceptedMedia,
        {
          ...mediaReply,
          acceptedEventId: mediaReplyAccepted.eventId,
          acceptedSequence: mediaReplyAccepted.sequence,
        },
      ];
      for (const prepared of projectedMedia) {
        expect(page.events).toContainEqual(expect.objectContaining({
          eventId: expect.any(String),
          sequence: prepared.acceptedSequence,
          messageId: prepared.action.clientMessageId,
          content: prepared.fixture.caption,
          metadata: expect.objectContaining({
            version: 3,
            contentKind: "media",
            replyToMessageId: prepared.action.clientMessageId ===
                mediaReply.action.clientMessageId
              ? stockTargetId
              : ownerTargetId,
            media: {
              mediaId: prepared.action.mediaId,
              kind: prepared.fixture.kind,
              mime: prepared.fixture.mime,
              filename: prepared.fixture.filename,
              size: prepared.fixture.body.byteLength,
              sha256: prepared.sha256,
            },
          }),
        }));
        expect(page.events.find((event) =>
          event.messageId === prepared.action.clientMessageId
        )?.eventId).toBe(prepared.acceptedEventId);
      }
      expect(new TextEncoder().encode(JSON.stringify(page)).byteLength)
        .toBeLessThanOrEqual(128 * 1024);

      const largeMedia: AcceptedPreparedMedia[] = [];
      // A second real app consumes dispatch while the rich app still owes every
      // retained media page. Hermes queue ACK alone is not app delivery evidence.
      const streamingDeviceId = crypto.randomUUID();
      await gateway.stub.registerDevice({ ...gateway.access, deviceId: streamingDeviceId });
      let streamingCursor = mediaReplyAccepted.sequence;
      for (let index = 0; index < 30; index += 1) {
        const prefix = `large-${String(index).padStart(2, "0")}:`;
        const caption = prefix + "x".repeat(4096 - prefix.length);
        const prepared = await prepareAppMedia(
          gateway,
          admission,
          channel.channelId,
          {
            kind: "document",
            mime: "application/pdf",
            filename: `large-${String(index).padStart(2, "0")}.pdf`,
            caption,
            body: new TextEncoder().encode(`large media ${index}`),
            hermesKind: "document",
          },
        );
        const accepted = await gateway.stub.submitUserMedia({
          ...gateway.access,
          ...admission,
          action: {
            ...prepared.action,
            replyToMessageId: stockTargetId,
          },
        });
        const frame = await hermes.next() as InboundFrame;
        unackedBufferId = frame.bufferId;
        expect(frame).toMatchObject({
          bufferId: accepted.bufferId,
          event: {
            text: caption,
            message_type: "document",
            message_id: prepared.action.clientMessageId,
            source: { message_id: prepared.action.clientMessageId },
            media: [{
              mime: prepared.fixture.mime,
              filename: prepared.fixture.filename,
              size: prepared.fixture.body.byteLength,
            }],
            reply_to_message_id: stockTargetId,
            reply_to: {
              text: "[Voice message]",
              author: "Hermes",
              is_own: true,
            },
          },
        });
        largeMedia.push({
          ...prepared,
          acceptedEventId: accepted.eventId,
          acceptedSequence: accepted.sequence,
        });
        hermes.send({ type: "inbound_ack", bufferId: frame.bufferId });
        unackedBufferId = null;
        const consumed = await gateway.stub.readEvents({ ...gateway.access, deviceId: streamingDeviceId, afterCursor: streamingCursor, limit: 1 });
        expect(consumed.events).toHaveLength(1);
        expect(consumed.events[0]).toMatchObject({ sequence: accepted.sequence });
        await gateway.stub.acknowledge({ ...gateway.access, deviceId: streamingDeviceId, throughCursor: consumed.nextCursor });
        streamingCursor = consumed.nextCursor;
      }

      const fullPages = await readMediaPages(
        gateway,
        admission,
        mediaReplyAccepted.sequence,
        largeMedia.length,
        mediaReplyCapabilities,
      );
      const fallbackPages = await readMediaPages(
        gateway,
        admission,
        mediaReplyAccepted.sequence,
        largeMedia.length,
        [...fixedBaseV2Capabilities, "reply_references"],
      );
      expect(fullPages.pageSizes.length).toBeGreaterThan(1);
      expect(fallbackPages.pageSizes.length).toBeGreaterThan(1);
      expect(fullPages.events.map((event) => event.messageId)).toEqual(
        largeMedia.map((prepared) => prepared.action.clientMessageId),
      );
      expect(fallbackPages.events.map((event) => event.messageId)).toEqual(
        largeMedia.map((prepared) => prepared.action.clientMessageId),
      );
      expect(new Set(fullPages.events.map((event) => event.eventId)).size)
        .toBe(largeMedia.length);
      expect(new Set(fallbackPages.events.map((event) => event.eventId)).size)
        .toBe(largeMedia.length);
      for (const prepared of largeMedia) {
        const full = fullPages.events.find((event) =>
          event.messageId === prepared.action.clientMessageId
        );
        const fallback = fallbackPages.events.find((event) =>
          event.messageId === prepared.action.clientMessageId
        );
        expect(full).toMatchObject({
          eventId: prepared.acceptedEventId,
          sequence: prepared.acceptedSequence,
          messageId: prepared.action.clientMessageId,
          content: prepared.fixture.caption,
          metadata: {
            version: 3,
            contentKind: "media",
            textFormat: "plain",
            media: {
              mediaId: prepared.action.mediaId,
              kind: prepared.fixture.kind,
              mime: prepared.fixture.mime,
              filename: prepared.fixture.filename,
              size: prepared.fixture.body.byteLength,
              sha256: prepared.sha256,
            },
            recipient: {
              deviceId: admission.deviceId,
              deviceGeneration: admission.deviceGeneration,
              capabilityRevisionAtEvent: admission.capabilityRevision,
              responsibility: "media_required",
            },
            replyToMessageId: stockTargetId,
          },
        });
        expect(fallback).toMatchObject({
          eventId: prepared.acceptedEventId,
          sequence: prepared.acceptedSequence,
          messageId: prepared.action.clientMessageId,
          content: prepared.fixture.caption,
          metadata: {
            version: 2,
            contentKind: "text",
            textFormat: "plain",
            replyToMessageId: stockTargetId,
          },
        });
        if (full === undefined || fallback === undefined) {
          throw new Error("qualified_media_event_missing");
        }
        expect(eventIdentity(full)).toEqual(eventIdentity(fallback));
      }
      for (const projection of [fullPages, fallbackPages]) {
        const unbounded = {
          protocolVersion: 2,
          deviceGeneration: admission.deviceGeneration,
          kind: "events",
          events: projection.events,
          nextCursor: projection.events.at(-1)?.sequence,
        };
        expect(new TextEncoder().encode(JSON.stringify(unbounded)).byteLength)
          .toBeGreaterThan(128 * 1024);
      }
    } catch (error) {
      primaryFailure = error;
      throw error;
    } finally {
      if (unackedBufferId !== null) {
        hermes.send({ type: "inbound_ack", bufferId: unackedBufferId });
      }
      await settleHermes(gateway, hermes, primaryFailure);
    }
  }, 30_000);

  it("rejects unavailable and prompt reply targets without committing work", async () => {
    const gateway = await enrollGateway();
  await qualifyMediaGateway(gateway);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Media reply target fences",
    });
    const admission = await enableMediaReplies(gateway);
    const hermes = await connectStockFixtureHermes(gateway);
    let unackedBufferId: string | null = null;
    let primaryFailure: unknown;
    try {
      hermes.send({ type: "hello", platform: "relay", botId: "" });
      expect(await hermes.next()).toEqual(createDescriptorFrame("linked", true));

      const missingMedia = await prepareAppMedia(
        gateway,
        admission,
        channel.channelId,
        negativeFixture("missing"),
      );
      await expectNoCommittedReply(
        gateway,
        channel.channelId,
        missingMedia.action.clientMessageId,
        gateway.stub.submitUserMedia({
          ...gateway.access,
          ...admission,
          action: {
            ...missingMedia.action,
            replyToMessageId: crypto.randomUUID(),
          },
        }),
      );

      for (const state of ["deleted", "expired", "unavailable"] as const) {
        const targetId = crypto.randomUUID();
        const target = await gateway.stub.submitUserMessage({
          ...gateway.access,
          channelId: channel.channelId,
          clientMessageId: targetId,
          text: `${state} target`,
        });
        const targetFrame = await hermes.next() as InboundFrame;
        unackedBufferId = targetFrame.bufferId;
        hermes.send({ type: "inbound_ack", bufferId: target.bufferId });
        unackedBufferId = null;
        await makeReplyTargetUnavailable(gateway, targetId, state);
        const clientMessageId = crypto.randomUUID();
        await expectNoCommittedReply(
          gateway,
          channel.channelId,
          clientMessageId,
          gateway.stub.submitUserReply({
            ...gateway.access,
            ...admission,
            channelId: channel.channelId,
            clientMessageId,
            replyToMessageId: targetId,
            text: `reply to ${state}`,
          }),
        );
      }

      const warm = await gateway.stub.submitUserMessage({
        ...gateway.access,
        channelId: channel.channelId,
        clientMessageId: crypto.randomUUID(),
        text: "prompt owner source",
      });
      const warmFrame = await hermes.next() as InboundFrame;
      unackedBufferId = warmFrame.bufferId;
      const ownerId = warmFrame.event.source.user_id;
      hermes.send({ type: "inbound_ack", bufferId: warm.bufferId });
      unackedBufferId = null;

      const promptId = "a1b2c3.23600001";
      hermes.send({
        type: "outbound",
        requestId: "23623623623623623623623623623623",
        action: {
          op: "prompt",
          chat_id: channel.channelId,
          content: "Approve media reply qualification?",
          prompt_kind: "approval",
          prompt_id: promptId,
          options: [
            { id: "once", label: "Allow Once", style: "primary" },
            { id: "deny", label: "Deny", style: "danger" },
          ],
          reply_to: null,
          metadata: { user_id: ownerId },
        },
      });
      const promptResult = await hermes.next() as {
        result: { success: boolean; message_id: string };
      };
      expect(promptResult.result.success).toBe(true);
      const promptMessageId = promptResult.result.message_id;
      const promptTextReplyId = crypto.randomUUID();
      await expectNoCommittedReply(
        gateway,
        channel.channelId,
        promptTextReplyId,
        gateway.stub.submitUserReply({
          ...gateway.access,
          ...admission,
          channelId: channel.channelId,
          clientMessageId: promptTextReplyId,
          replyToMessageId: promptMessageId,
          text: "must not reply to prompt",
        }),
      );
      const promptMediaReply = await prepareAppMedia(
        gateway,
        admission,
        channel.channelId,
        negativeFixture("prompt"),
      );
      await expectNoCommittedReply(
        gateway,
        channel.channelId,
        promptMediaReply.action.clientMessageId,
        gateway.stub.submitUserMedia({
          ...gateway.access,
          ...admission,
          action: {
            ...promptMediaReply.action,
            replyToMessageId: promptMessageId,
          },
        }),
      );

      const acceptedAnswer = await gateway.stub.submitPromptAnswer({
        ...gateway.access,
        ...admission,
        type: "answer_prompt",
        channelId: channel.channelId,
        answerId: crypto.randomUUID(),
        promptMessageId,
        promptId,
        optionId: "once",
      });
      const answerFrame = await hermes.next() as InboundFrame;
      unackedBufferId = answerFrame.bufferId;
      expect(answerFrame.bufferId).toBe(acceptedAnswer.bufferId);
      const promptResponseId = answerFrame.event.message_id;
      const responseTextReplyId = crypto.randomUUID();
      await expectNoCommittedReply(
        gateway,
        channel.channelId,
        responseTextReplyId,
        gateway.stub.submitUserReply({
          ...gateway.access,
          ...admission,
          channelId: channel.channelId,
          clientMessageId: responseTextReplyId,
          replyToMessageId: promptResponseId,
          text: "must not reply to prompt response",
        }),
      );
      const responseMediaReply = await prepareAppMedia(
        gateway,
        admission,
        channel.channelId,
        negativeFixture("prompt-response"),
      );
      await expectNoCommittedReply(
        gateway,
        channel.channelId,
        responseMediaReply.action.clientMessageId,
        gateway.stub.submitUserMedia({
          ...gateway.access,
          ...admission,
          action: {
            ...responseMediaReply.action,
            replyToMessageId: promptResponseId,
          },
        }),
      );
      hermes.send({ type: "inbound_ack", bufferId: answerFrame.bufferId });
      unackedBufferId = null;
    } catch (error) {
      primaryFailure = error;
      throw error;
    } finally {
      if (unackedBufferId !== null) {
        hermes.send({ type: "inbound_ack", bufferId: unackedBufferId });
      }
      await settleHermes(gateway, hermes, primaryFailure);
    }
  }, 15_000);

  it("converts one ready reservation and keeps its durable quota binding", async () => {
    const gateway = await enrollGateway();
  await qualifyMediaGateway(gateway);
    const mediaChannel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Bound media",
    });
    const quotaChannel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Quota receipts",
    });
    const admission = await enableMediaReplies(gateway);
    const prepared = await prepareAppMedia(
      gateway,
      admission,
      mediaChannel.channelId,
      negativeFixture("bound"),
    );
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `WITH RECURSIVE numbers(value) AS (
           SELECT 1 UNION ALL SELECT value + 1 FROM numbers WHERE value < ?
         ) INSERT INTO user_submissions
           (channel_id,client_message_id,content_hash,buffer_id,event_id,
            event_sequence,expires_at)
         SELECT ?,'bound-seed-' || value,'hash','buffer-' || value,
                'event-' || value,-value,? FROM numbers`,
        MAX_USER_SUBMISSIONS - 1,
        quotaChannel.channelId,
        Date.now() + 60_000,
      );
    });

    const accepted = await gateway.stub.submitUserMedia({
      ...gateway.access,
      ...admission,
      action: prepared.action,
    });
    expect(await gateway.stub.submitUserMedia({
      ...gateway.access,
      ...admission,
      action: prepared.action,
    })).toEqual(accepted);
    await expectRpcError(gateway.stub.submitUserMedia({
      ...gateway.access,
      ...admission,
      action: { ...prepared.action, caption: "conflicting replay" },
    }), "media_action_conflict");
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{
        submission_event_sequence: number | null;
      }>(
        `SELECT submission_event_sequence FROM media_actions
         WHERE media_action_id=?`,
        prepared.action.mediaActionId,
      ).one().submission_event_sequence).toBe(accepted.sequence);
      state.storage.sql.exec(
        "UPDATE media_actions SET state='cancelled' WHERE media_action_id=?",
        prepared.action.mediaActionId,
      );
      state.storage.sql.exec(
        "UPDATE media_objects SET state='FENCED' WHERE media_id=?",
        prepared.action.mediaId,
      );
      state.storage.sql.exec(
        "DELETE FROM user_submissions WHERE client_message_id='bound-seed-1'",
      );
    });
    await gateway.stub.testSetRetainedReceiptLimit(MAX_USER_SUBMISSIONS + 1);
    const survivingBound = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: quotaChannel.channelId,
      clientMessageId: "surviving-bound-counts-once",
      text: "one freed slot",
    });
    expect(survivingBound.sequence).not.toBe(accepted.sequence);
    await expectRpcError(gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: quotaChannel.channelId,
      clientMessageId: "surviving-submission-capacity",
      text: "still full",
    }), "idempotency_quota_exceeded");

    expect(await gateway.stub.deleteChannel({
      ...gateway.access,
      channelId: mediaChannel.channelId,
    })).toBe(true);
    // Deleting the channel releases its submission receipt; the protected media
    // action remains independently charged, so only that one slot is reusable.
    await expect(gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: quotaChannel.channelId,
      clientMessageId: "released-submission-receipt",
      text: "one receipt freed by channel deletion",
    })).resolves.toMatchObject({ channelId: quotaChannel.channelId });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const action = state.storage.sql.exec<{
        state: string;
        submission_event_sequence: number | null;
      }>(
        `SELECT state,submission_event_sequence FROM media_actions
         WHERE media_action_id=?`,
        prepared.action.mediaActionId,
      ).one();
      expect(action).toEqual({
        state: "cancelled",
        submission_event_sequence: accepted.sequence,
      });
      expect(state.storage.sql.exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM user_submissions
         WHERE event_sequence=?`,
        accepted.sequence,
      ).one().count).toBe(0);
    });
    await expectRpcError(gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: quotaChannel.channelId,
      clientMessageId: "unrelated-cannot-bind",
      text: "full again",
    }), "idempotency_quota_exceeded");
  }, 15_000);

  it("admits the last referenced object and rejects the next app conversion atomically", async () => {
    const gateway = await enrollGateway();
  await qualifyMediaGateway(gateway);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Referenced object boundary",
    });
    const admission = await enableMediaReplies(gateway);
    const lastSlot = await prepareAppMedia(
      gateway,
      admission,
      channel.channelId,
      negativeFixture("last-reference-slot"),
    );
    await seedReferencedMediaInventory(
      gateway,
      admission,
      Array.from({ length: MAX_REFERENCED_MEDIA_OBJECTS - 1 }, () => 1),
      "count-boundary",
    );

    expect((await gateway.stub.submitUserMedia({
      ...gateway.access,
      ...admission,
      action: lastSlot.action,
    })).sequence).toBeGreaterThan(0);
    await expectReferencedInventory(gateway, {
      count: MAX_REFERENCED_MEDIA_OBJECTS,
      bytes: MAX_REFERENCED_MEDIA_OBJECTS - 1 +
        lastSlot.fixture.body.byteLength,
    });

    const blocked = await prepareAppMedia(
      gateway,
      admission,
      channel.channelId,
      negativeFixture("over-reference-count"),
    );
    const before = await readSendMutationState(gateway, blocked.action);
    await expectRpcError(gateway.stub.submitUserMedia({
      ...gateway.access,
      ...admission,
      action: blocked.action,
    }), "media_quota_exceeded");
    expect(await readSendMutationState(gateway, blocked.action)).toEqual(before);
    await expectReferencedInventory(gateway, {
      count: MAX_REFERENCED_MEDIA_OBJECTS,
      bytes: MAX_REFERENCED_MEDIA_OBJECTS - 1 +
        lastSlot.fixture.body.byteLength,
    });
  }, 15_000);

  it("admits the last referenced byte and rejects the next stock conversion atomically", async () => {
    const gateway = await enrollGateway();
    await setPaidCloudPlan(gateway.stub);
  await qualifyMediaGateway(gateway);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Referenced byte boundary",
    });
    const admission = await enableMediaReplies(gateway);
    const hermes = await connectStockFixtureHermes(gateway);
    try {
      hermes.send({ type: "hello", platform: "relay", botId: "" });
      expect(await hermes.next()).toEqual(createDescriptorFrame("linked", true));
      await gateway.stub.submitUserMessage({
        ...gateway.access,
        channelId: channel.channelId,
        clientMessageId: crypto.randomUUID(),
        text: "reference owner probe",
      });
      const inbound = await hermes.next() as {
        event: { source: { user_id: string } };
        bufferId: string;
      };
      hermes.send({ type: "inbound_ack", bufferId: inbound.bufferId });
      const token = await hermesAuthToken(gateway.gatewayId, gateway.secret);
      const lastByte = await uploadStockMedia(
        gateway,
        token,
        new TextEncoder().encode("last referenced byte candidate"),
        "last-byte.pdf",
      );
      await seedReferencedMediaInventory(
        gateway,
        admission,
        boundedMediaSizes(MAX_REFERENCED_MEDIA_BYTES - lastByte.size),
        "byte-boundary",
      );

      hermes.send(stockMediaOutbound(
        channel.channelId,
        inbound.event.source.user_id,
        lastByte.id,
        "last-byte.pdf",
      ));
      expect(await hermes.next()).toMatchObject({ result: { success: true } });
      await expectReferencedInventory(gateway, {
        count: boundedMediaSizes(
          MAX_REFERENCED_MEDIA_BYTES - lastByte.size,
        ).length + 1,
        bytes: MAX_REFERENCED_MEDIA_BYTES,
      });

      const blocked = await uploadStockMedia(
        gateway,
        token,
        new TextEncoder().encode("over referenced byte candidate"),
        "over-byte.pdf",
      );
      const before = await readStockConversionState(gateway, blocked.id);
      hermes.send(stockMediaOutbound(
        channel.channelId,
        inbound.event.source.user_id,
        blocked.id,
        "over-byte.pdf",
      ));
      expect(await hermes.next()).toMatchObject({ result: { success: false } });
      expect(await readStockConversionState(gateway, blocked.id)).toEqual(before);
      await expectReferencedInventory(gateway, {
        count: boundedMediaSizes(
          MAX_REFERENCED_MEDIA_BYTES - lastByte.size,
        ).length + 1,
        bytes: MAX_REFERENCED_MEDIA_BYTES,
      });
    } finally {
      hermes.close();
    }
  }, 15_000);

  it("rechecks ready and committed media expiry after asynchronous work", async () => {
    const gateway = await enrollGateway();
  await qualifyMediaGateway(gateway);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Media expiry fences",
    });
    const admission = await enableMediaReplies(gateway);
    const expiredObject = await prepareAppMedia(
      gateway,
      admission,
      channel.channelId,
      negativeFixture("expired-object"),
    );
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE media_objects SET expires_at=? WHERE media_id=?",
        Date.now() - 1,
        expiredObject.action.mediaId,
      );
      expect(state.storage.sql.exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM media_actions
         WHERE media_action_id=? AND expires_at>?`,
        expiredObject.action.mediaActionId,
        Date.now(),
      ).one().count).toBe(1);
    });
    const beforeExpiredObject = await readSendMutationState(
      gateway,
      expiredObject.action,
    );
    await expectRpcError(gateway.stub.submitUserMedia({
      ...gateway.access,
      ...admission,
      action: expiredObject.action,
    }), "media_not_ready");
    expect(await readSendMutationState(gateway, expiredObject.action))
      .toEqual(beforeExpiredObject);

    const crossing = await prepareAppMedia(
      gateway,
      admission,
      channel.channelId,
      negativeFixture("crossing"),
    );
    const beforeReady = await readSendMutationState(gateway, crossing.action);
    await gateway.stub.testArmCryptoBarrier("submit");
    const newSend = gateway.stub.submitUserMedia({
      ...gateway.access,
      ...admission,
      action: crossing.action,
    });
    void newSend.catch(() => undefined);
    try {
      await gateway.stub.testWaitForCryptoBarrier();
      await runInDurableObject(gateway.stub, (_instance, state) => {
        const past = Date.now() - 1;
        state.storage.sql.exec(
          "UPDATE media_actions SET expires_at=? WHERE media_action_id=?",
          past,
          crossing.action.mediaActionId,
        );
        state.storage.sql.exec(
          "UPDATE media_objects SET expires_at=? WHERE media_id=?",
          past,
          crossing.action.mediaId,
        );
      });
      await gateway.stub.testReleaseCryptoBarrier();
      await expectRpcError(newSend, "media_action_expired");
    } finally {
      await gateway.stub.testReleaseCryptoBarrier();
    }
    expect(await readSendMutationState(gateway, crossing.action))
      .toEqual(beforeReady);

    const replay = await prepareAppMedia(
      gateway,
      admission,
      channel.channelId,
      negativeFixture("committed-replay"),
    );
    await gateway.stub.submitUserMedia({
      ...gateway.access,
      ...admission,
      action: replay.action,
    });
    const beforeReplay = await readSendMutationState(gateway, replay.action);
    await gateway.stub.testArmCryptoBarrier("media_send_replay");
    const committedReplay = gateway.stub.submitUserMedia({
      ...gateway.access,
      ...admission,
      action: replay.action,
    });
    void committedReplay.catch(() => undefined);
    try {
      await gateway.stub.testWaitForCryptoBarrier();
      await runInDurableObject(gateway.stub, (_instance, state) => {
        state.storage.sql.exec(
          "UPDATE media_actions SET expires_at=? WHERE media_action_id=?",
          Date.now() - 1,
          replay.action.mediaActionId,
        );
      });
      await gateway.stub.testReleaseCryptoBarrier();
      await expectRpcError(committedReplay, "media_action_expired");
    } finally {
      await gateway.stub.testReleaseCryptoBarrier();
    }
    expect(await readSendMutationState(gateway, replay.action))
      .toEqual(beforeReplay);
  }, 15_000);

  it("releases expired logical quota without dropping unknown writer debt", async () => {
    const gateway = await enrollGateway();
  await qualifyMediaGateway(gateway);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Independent media debt",
    });
    const admission = await enableMediaReplies(gateway);
    const expiredActionIds: string[] = [];
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const now = Date.now();
      state.storage.sql.exec(
        `WITH RECURSIVE numbers(value) AS (
           SELECT 1 UNION ALL SELECT value + 1 FROM numbers WHERE value < ?
         ) INSERT INTO user_submissions
           (channel_id,client_message_id,content_hash,buffer_id,event_id,
            event_sequence,expires_at)
         SELECT ?,'writer-seed-' || value,'hash','buffer-' || value,
                'event-' || value,-value,? FROM numbers`,
        MAX_USER_SUBMISSIONS - 1,
        channel.channelId,
        now + 60_000,
      );
      for (let index = 0;
        index < MAX_MEDIA_UNKNOWN_WRITERS_PER_GATEWAY;
        index += 1) {
        const actionId = crypto.randomUUID();
        const mediaId = crypto.randomUUID();
        const writeId = crypto.randomUUID();
        const r2Key = `unknown-writer-${index}`;
        expiredActionIds.push(actionId);
        state.storage.sql.exec(
          `INSERT INTO media_actions
           (media_action_id,media_id,intent_fingerprint,state,aad_version,
            key_version,nonce,ciphertext,device_id,device_generation,
            created_at,expires_at,revision)
           VALUES (?,?,'expired-debt','outcome_unknown',NULL,NULL,NULL,NULL,
                   ?,?,?,?,1)`,
          actionId,
          mediaId,
          admission.deviceId,
          admission.deviceGeneration,
          now - 2,
          now - 1,
        );
        state.storage.sql.exec(
          `INSERT INTO media_objects
           (media_id,media_action_id,r2_key,state,direction,plaintext_size,
            encoded_size,physical_attempt_id,envelope_key_version,r2_etag,
            created_at,expires_at,revision)
           VALUES (?,?,?,'PREPARING','app_to_hermes',1,81,?,1,NULL,?,?,1)`,
          mediaId,
          actionId,
          r2Key,
          writeId,
          now - 2,
          now - 1,
        );
        state.storage.sql.exec(
          `INSERT INTO media_object_writes
           (write_id,media_id,r2_key,write_kind,state,condition_etag,
            result_etag,result_size,writer_may_exist,qualification_id,
            lifecycle_revision,object_revision,created_at,settled_at)
           VALUES (?,?,?,'PAYLOAD','WRITE_UNKNOWN',NULL,NULL,NULL,1,
                   'synthetic-workerd-r2-v1',1,1,?,NULL)`,
          writeId,
          mediaId,
          r2Key,
          now,
        );
      }
    });
    const body = new TextEncoder().encode("blocked by physical debt");
    const digest = hex(new Uint8Array(await crypto.subtle.digest(
      "SHA-256",
      body,
    )));
    await runInDurableObject(gateway.stub, async (instance) => {
      let pulls = 0;
      await expectRpcError(instance.uploadAppMedia({
        ...gateway.access,
        ...admission,
        media: {
          mediaActionId: crypto.randomUUID(),
          clientMessageId: crypto.randomUUID(),
          channelId: channel.channelId,
          mediaKind: "document",
          mime: "application/octet-stream",
          filename: "blocked.bin",
          size: body.byteLength,
          declaredSha256: digest,
        },
        body: trackedBody(body, () => pulls += 1),
      }), "media_writer_capacity_exhausted");
      expect(pulls).toBe(0);
    });
    // Unknown media actions remain retained receipts even after content expiry.
    await gateway.stub.testSetRetainedReceiptLimit(MAX_USER_SUBMISSIONS + MAX_MEDIA_UNKNOWN_WRITERS_PER_GATEWAY);
    const accepted = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "expired-media-slot-reused",
      text: "one logical slot remains",
    });
    expect(accepted.sequence).toBeGreaterThan(0);
    await expectRpcError(gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "expired-media-capacity-reached",
      text: "logical quota is full",
    }), "idempotency_quota_exceeded");
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM media_actions
         WHERE media_action_id IN (${expiredActionIds.map(() => "?").join(",")})
           AND expires_at<=?`,
        ...expiredActionIds,
        Date.now(),
      ).one().count).toBe(MAX_MEDIA_UNKNOWN_WRITERS_PER_GATEWAY);
      expect(state.storage.sql.exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM media_object_writes AS write
         JOIN media_objects AS object ON object.media_id=write.media_id
         JOIN media_actions AS action
           ON action.media_action_id=object.media_action_id
         WHERE write.state='WRITE_UNKNOWN'
           AND action.expires_at<=? AND object.expires_at<=?`,
        Date.now(),
        Date.now(),
      ).one().count).toBe(MAX_MEDIA_UNKNOWN_WRITERS_PER_GATEWAY);
      expect(state.storage.sql.exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM media_object_writes
         WHERE state='WRITE_UNKNOWN'`,
      ).one().count).toBe(MAX_MEDIA_UNKNOWN_WRITERS_PER_GATEWAY);
    });
  }, 15_000);
});

async function isSettled(promise: PromiseLike<unknown>): Promise<boolean> {
  const marker = Symbol("pending");
  return await Promise.race([
    Promise.resolve(promise).then(
      () => true,
      () => true,
    ),
    new Promise<typeof marker>((resolve) => {
      setTimeout(() => resolve(marker), 20);
    }),
  ]) !== marker;
}

type TestGateway = Awaited<ReturnType<typeof enrollGateway>>;

interface MediaAdmission {
  deviceId: string;
  deviceGeneration: string;
  capabilityRevision: number;
  acceptedCapabilities: AppProtocolCapability[];


}

interface MediaFixture {
  kind: StoredMediaKind;
  mime: string;
  filename: string;
  caption: string;
  body: Uint8Array;
  hermesKind: "photo" | "video" | "document" | "voice" | "audio";
}

interface PreparedMedia {
  action: SendMediaAction;
  fixture: MediaFixture;
  sha256: string;
}

interface AcceptedPreparedMedia extends PreparedMedia {
  acceptedEventId: string;
  acceptedSequence: number;
}

async function readSendMutationState(
  gateway: TestGateway,
  action: SendMediaAction,
): Promise<Record<string, unknown>> {
  return runInDurableObject(gateway.stub, (_instance, state) => ({
    submissions: state.storage.sql.exec<{ count: number }>(
      "SELECT COUNT(*) AS count FROM user_submissions",
    ).one().count,
    messages: state.storage.sql.exec<{ count: number }>(
      "SELECT COUNT(*) AS count FROM messages",
    ).one().count,
    queue: state.storage.sql.exec<{ count: number }>(
      "SELECT COUNT(*) AS count FROM inbound_queue",
    ).one().count,
    events: state.storage.sql.exec<{ count: number }>(
      "SELECT COUNT(*) AS count FROM app_events",
    ).one().count,
    links: state.storage.sql.exec<{ count: number }>(
      "SELECT COUNT(*) AS count FROM media_links WHERE media_id=?",
      action.mediaId,
    ).one().count,
    eventCursor: state.storage.sql.exec<{ sequence: number }>(
      `SELECT COALESCE((SELECT seq FROM sqlite_sequence
       WHERE name='app_events'),0) AS sequence`,
    ).one().sequence,
    deviceCursor: state.storage.sql.exec<{ cursor: number }>(
      "SELECT COALESCE(MAX(last_ack_cursor),0) AS cursor FROM devices",
    ).one().cursor,
    action: state.storage.sql.exec<{
      state: string;
      revision: number;
      submission_event_sequence: number | null;
    }>(
      `SELECT state,revision,submission_event_sequence FROM media_actions
       WHERE media_action_id=?`,
      action.mediaActionId,
    ).one(),
  }));
}

async function readStockConversionState(
  gateway: TestGateway,
  mediaId: string,
): Promise<Record<string, unknown>> {
  return runInDurableObject(gateway.stub, (_instance, state) => ({
    messages: state.storage.sql.exec<{ count: number }>(
      "SELECT COUNT(*) AS count FROM messages",
    ).one().count,
    events: state.storage.sql.exec<{ count: number }>(
      "SELECT COUNT(*) AS count FROM app_events",
    ).one().count,
    eventCursor: state.storage.sql.exec<{ sequence: number }>(
      `SELECT COALESCE((SELECT seq FROM sqlite_sequence
       WHERE name='app_events'),0) AS sequence`,
    ).one().sequence,
    links: state.storage.sql.exec<{ count: number }>(
      "SELECT COUNT(*) AS count FROM media_links WHERE media_id=?",
      mediaId,
    ).one().count,
    object: state.storage.sql.exec<{
      state: string;
      revision: number;
    }>(
      "SELECT state,revision FROM media_objects WHERE media_id=?",
      mediaId,
    ).one(),
    action: state.storage.sql.exec<{
      state: string;
      revision: number;
    }>(
      `SELECT state,revision FROM media_actions
       WHERE media_id=?`,
      mediaId,
    ).one(),
  }));
}

async function seedReferencedMediaInventory(
  gateway: TestGateway,
  admission: MediaAdmission,
  sizes: readonly number[],
  prefix: string,
): Promise<void> {
  await runInDurableObject(gateway.stub, (_instance, state) => {
    const now = Date.now();
    for (const [index, size] of sizes.entries()) {
      const mediaId = `${prefix}-media-${index}`;
      const actionId = `${prefix}-action-${index}`;
      state.storage.sql.exec(
        `INSERT INTO media_actions
         (media_action_id,media_id,intent_fingerprint,state,aad_version,
          key_version,nonce,ciphertext,device_id,device_generation,
          created_at,expires_at,revision)
         VALUES (?,?,'capacity-fixture','committed',NULL,NULL,NULL,NULL,
                 ?,?,?,?,1)`,
        actionId,
        mediaId,
        admission.deviceId,
        admission.deviceGeneration,
        now,
        now + 60_000,
      );
      state.storage.sql.exec(
        `INSERT INTO media_objects
         (media_id,media_action_id,r2_key,state,direction,plaintext_size,
          encoded_size,physical_attempt_id,envelope_key_version,r2_etag,
          created_at,expires_at,revision)
         VALUES (?,?,?,'READY_REFERENCED','hermes_to_app',?,?,?,1,?,?,?,1)`,
        mediaId,
        actionId,
        `${prefix}-key-${index}`,
        size,
        size + 80,
        `${prefix}-attempt-${index}`,
        `${prefix}-etag-${index}`,
        now,
        now + 60_000,
      );
      state.storage.sql.exec(
        `INSERT INTO media_links(media_id,link_kind,link_id,expires_at)
         VALUES (?,'app_event',?,?)`,
        mediaId,
        `${prefix}-event-${index}`,
        now + 60_000,
      );
    }
  });
}

async function expectReferencedInventory(
  gateway: TestGateway,
  expected: { count: number; bytes: number },
): Promise<void> {
  await runInDurableObject(gateway.stub, (_instance, state) => {
    expect(state.storage.sql.exec<{ count: number; bytes: number }>(
      `SELECT COUNT(*) AS count,COALESCE(SUM(plaintext_size),0) AS bytes
       FROM media_objects WHERE state='READY_REFERENCED'`,
    ).one()).toEqual(expected);
  });
}

function boundedMediaSizes(totalBytes: number): number[] {
  const sizes: number[] = [];
  for (let remaining = totalBytes; remaining > 0;) {
    const size = Math.min(remaining, MAX_MEDIA_PLAINTEXT_BYTES);
    sizes.push(size);
    remaining -= size;
  }
  return sizes;
}

async function uploadStockMedia(
  gateway: TestGateway,
  token: string,
  body: Uint8Array,
  filename: string,
): Promise<{ id: string; size: number }> {
  const response = await SELF.fetch("https://relay.test/relay/media", {
    method: "POST",
    headers: {
      authorization: `Bearer ${token}`,
        "cf-connecting-ip": fixtureClientIp(gateway.accountId),
      "content-type": "application/pdf",
      "content-length": String(body.byteLength),
      "x-media-filename": filename,
    },
    body,
  });
  expect(response.status).toBe(201);
  return await response.json() as { id: string; size: number };
}

function stockMediaOutbound(
  channelId: string,
  ownerId: string,
  mediaId: string,
  filename: string,
): Record<string, unknown> {
  return {
    type: "outbound",
    requestId: crypto.randomUUID().replaceAll("-", ""),
    action: {
      op: "send_media",
      chat_id: channelId,
      content: "capacity boundary",
      media_kind: "document",
      source_url: `https://relay.test/relay/media/${mediaId}`,
      filename,
      metadata: { user_id: ownerId },
    },
  };
}

interface InboundFrame {
  type: "inbound";
  bufferId: string;
  event: {
    text: string;
    message_type: string;
    message_id: string;
    source: {
      platform: string;
      chat_id: string;
      chat_type: string;
      chat_name: string;
      user_id: string;
      user_name: string;
      message_id: string;
      thread_id: string | null;
      chat_topic: null;
    };
    [key: string]: unknown;
  };
}

async function enableMediaReplies(
  gateway: TestGateway,
): Promise<MediaAdmission> {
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
    capabilities: ["interactive_prompts", "private_media", "reply_references"],
  });
  return {
    deviceId,
    deviceGeneration: device.deviceGeneration,
    capabilityRevision: profile.capabilityRevision,
    acceptedCapabilities: [...mediaReplyCapabilities],
  };
}

async function prepareAppMedia(
  gateway: TestGateway,
  admission: MediaAdmission,
  channelId: string,
  fixture: MediaFixture,
): Promise<PreparedMedia> {
  const mediaActionId = crypto.randomUUID();
  const clientMessageId = crypto.randomUUID();
  const sha256 = hex(new Uint8Array(await crypto.subtle.digest(
    "SHA-256",
    fixture.body,
  )));
  const uploaded = await gateway.stub.uploadAppMedia({
    ...gateway.access,
    ...admission,
    media: {
      mediaActionId,
      clientMessageId,
      channelId,
      mediaKind: fixture.kind,
      mime: fixture.mime,
      filename: fixture.filename,
      size: fixture.body.byteLength,
      declaredSha256: sha256,
    },
    body: byteStream(fixture.body),
  });
  const mediaId = uploaded.status.mediaId;
  if (mediaId === null) throw new Error("test_media_id_missing");
  return {
    action: {
      type: "send_media",
      channelId,
      clientMessageId,
      mediaActionId,
      mediaId,
      mediaKind: fixture.kind,
      caption: fixture.caption,
    },
    fixture,
    sha256,
  };
}

async function makeReplyTargetUnavailable(
  gateway: TestGateway,
  messageId: string,
  state: "deleted" | "expired" | "unavailable",
): Promise<void> {
  await runInDurableObject(gateway.stub, (_instance, durable) => {
    if (state === "deleted") {
      durable.storage.sql.exec(
        "DELETE FROM messages WHERE message_id = ?",
        messageId,
      );
      return;
    }
    if (state === "expired") {
      durable.storage.sql.exec(
        "UPDATE messages SET expires_at = ? WHERE message_id = ?",
        Date.now() - 1,
        messageId,
      );
      return;
    }
    durable.storage.sql.exec(
      `UPDATE messages SET key_version = NULL, nonce = NULL, ciphertext = NULL
       WHERE message_id = ?`,
      messageId,
    );
  });
}

async function expectNoCommittedReply(
  gateway: TestGateway,
  channelId: string,
  clientMessageId: string,
  result: PromiseLike<unknown>,
): Promise<void> {
  let failure: unknown;
  try {
    await result;
  } catch (error) {
    failure = error;
  }
  expect(failure).toMatchObject({ message: "reply_target_unavailable" });
  expect(await runInDurableObject(gateway.stub, (_instance, durable) => ({
    submissions: durable.storage.sql.exec<{ count: number }>(
      `SELECT COUNT(*) AS count FROM user_submissions
       WHERE channel_id = ? AND client_message_id = ?`,
      channelId,
      clientMessageId,
    ).one().count,
    messages: durable.storage.sql.exec<{ count: number }>(
      `SELECT COUNT(*) AS count FROM messages
       WHERE channel_id = ? AND message_id = ?`,
      channelId,
      clientMessageId,
    ).one().count,
    events: durable.storage.sql.exec<{ count: number }>(
      `SELECT COUNT(*) AS count FROM app_events
       WHERE channel_id = ? AND message_id = ?`,
      channelId,
      clientMessageId,
    ).one().count,
    queue: durable.storage.sql.exec<{ count: number }>(
      `SELECT COUNT(*) AS count FROM inbound_queue
       WHERE channel_id = ? AND client_message_id = ?`,
      channelId,
      clientMessageId,
    ).one().count,
  }))).toEqual({ submissions: 0, messages: 0, events: 0, queue: 0 });
}

async function expectCommittedReplyIdentity(
  gateway: TestGateway,
  accepted: {
    channelId: string;
    messageId: string;
    eventId: string;
    bufferId: string;
  },
): Promise<void> {
  expect(await runInDurableObject(gateway.stub, (_instance, durable) => ({
    message: durable.storage.sql.exec<{ message_id: string }>(
      `SELECT message_id FROM messages
       WHERE channel_id = ? AND message_id = ?`,
      accepted.channelId,
      accepted.messageId,
    ).one(),
    event: durable.storage.sql.exec<{
      event_id: string;
      message_id: string;
    }>(
      `SELECT event_id, message_id FROM app_events
       WHERE channel_id = ? AND message_id = ?`,
      accepted.channelId,
      accepted.messageId,
    ).one(),
    queue: durable.storage.sql.exec<{
      buffer_id: string;
      client_message_id: string;
    }>(
      `SELECT buffer_id, client_message_id FROM inbound_queue
       WHERE channel_id = ? AND client_message_id = ?`,
      accepted.channelId,
      accepted.messageId,
    ).one(),
  }))).toEqual({
    message: { message_id: accepted.messageId },
    event: {
      event_id: accepted.eventId,
      message_id: accepted.messageId,
    },
    queue: {
      buffer_id: accepted.bufferId,
      client_message_id: accepted.messageId,
    },
  });
}

async function readMediaPages(
  gateway: TestGateway,
  admission: MediaAdmission,
  afterCursor: number,
  expectedCount: number,
  acceptedCapabilities: readonly AppProtocolCapability[],
): Promise<{ events: AppEventV2[]; pageSizes: number[] }> {
  const events: AppEventV2[] = [];
  const pageSizes: number[] = [];
  let cursor = afterCursor;
  while (events.length < expectedCount) {
    const page = await gateway.stub.readEventsV2({
      ...gateway.access,
      deviceId: admission.deviceId,
      deviceGeneration: admission.deviceGeneration,
      capabilityRevision: admission.capabilityRevision,
      acceptedCapabilities: [...acceptedCapabilities],
      afterCursor: cursor,
      limit: 100,
    });
    expect(page.kind).toBe("events");
    if (page.kind !== "events") throw new Error("media_page_missing");
    const encodedSize = new TextEncoder().encode(JSON.stringify(page)).byteLength;
    expect(encodedSize).toBeLessThanOrEqual(128 * 1024);
    expect(page.nextCursor).toBeGreaterThan(cursor);
    pageSizes.push(encodedSize);
    events.push(...page.events);
    cursor = page.nextCursor;
    if (events.length > expectedCount) throw new Error("unexpected_media_event");
  }
  return { events, pageSizes };
}

async function settleHermes(
  gateway: TestGateway,
  hermes: SocketDriver,
  primaryFailure: unknown,
): Promise<void> {
  let deadline: ReturnType<typeof setTimeout> | undefined;
  try {
    await gateway.stub.getStatus(gateway.access);
    const closed = hermes.closed();
    await runInDurableObject(gateway.stub, (_instance, durable) => {
      for (const socket of durable.getWebSockets("hermes")) {
        socket.close(1000, "test_done");
      }
    });
    const closeResult = await Promise.race([
      closed,
      new Promise<never>((_resolve, reject) => {
        deadline = setTimeout(() => {
          reject(new Error("hermes_socket_settlement_timeout"));
        }, 500);
      }),
    ]);
    expect(closeResult).toEqual({ code: 1000, reason: "test_done" });
  } catch (cleanupFailure) {
    if (primaryFailure === undefined) throw cleanupFailure;
    if (primaryFailure instanceof Error && primaryFailure.cause === undefined) {
      primaryFailure.cause = cleanupFailure;
    }
  } finally {
    if (deadline !== undefined) clearTimeout(deadline);
    hermes.close();
  }
}

function eventIdentity(event: AppEventV2) {
  return {
    eventId: event.eventId,
    sequence: event.sequence,
    createdAt: event.createdAt,
    type: event.type,
    direction: event.direction,
    gatewayId: event.gatewayId,
    channelId: event.channelId,
    messageId: event.messageId,
  };
}

function negativeFixture(name: string): MediaFixture {
  return {
    kind: "document",
    mime: "application/pdf",
    filename: `${name}.pdf`,
    caption: `negative ${name}`,
    body: new TextEncoder().encode(`negative ${name} bytes`),
    hermesKind: "document",
  };
}

function byteStream(value: Uint8Array): ReadableStream<Uint8Array> {
  return new ReadableStream({
    start(controller) {
      controller.enqueue(value);
      controller.close();
    },
  });
}

function trackedBody(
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

function hex(bytes: Uint8Array): string {
  return Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
}
