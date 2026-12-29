// SPDX-License-Identifier: MIT
import { describe, expect, it } from "vitest";
import {
  decodeStoredInboundPayload,
  decodeStoredRichPayload,
  encodeStoredRichPayload,
  projectAppEvent,
  validateReactionSnapshot,
  type StoredAppEvent,
} from "../src/app-event-projector";

const baseCapabilities = [
  "typed_text_actions",
  "typed_text_events",
  "history_gaps",
] as const;
const identity = {
  eventId: "event-fixed",
  sequence: 42,
  createdAt: 1_788_000_000_000,
  type: "message_edited" as const,
  direction: "hermes_to_app" as const,
  gatewayId: "gw-fixed",
  channelId: "channel-fixed",
  messageId: "message-fixed",
  content: "saved fallback",
};

function pickProjectionIdentity(event: StoredAppEvent["event"]) {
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

describe("encrypted app event projection", () => {
  it("treats valid-looking AAD-v1/v2 plaintext as wholly literal", () => {
    const validLookingRichJson = JSON.stringify({
      storageVersion: 1,
      fallbackText: "FAKE",
      rich: {
        textFormat: "markdown",
        replyToMessageId: "fake",
        reactions: [{ actor: "hermes", emoji: "🔥" }],
      },
    });
    for (const legacy of [
      { storageFormat: "legacy_text" as const, plaintext: validLookingRichJson },
      { storageFormat: "legacy_text" as const, plaintext: validLookingRichJson },
    ]) {
      expect(decodeStoredRichPayload(legacy)).toEqual({
        storageVersion: 1,
        fallbackText: validLookingRichJson,
        rich: null,
      });
      expect(decodeStoredInboundPayload(legacy)).toEqual({
        storageVersion: 1,
        fallbackText: validLookingRichJson,
        rich: null,
      });
    }
  });

  it("strictly decodes AAD-v3 once and never recursively parses fallback text", () => {
    const nestedJson = JSON.stringify({
      storageVersion: 1,
      fallbackText: "INNER",
      rich: null,
    });
    const outer = encodeStoredRichPayload({
      storageVersion: 1,
      fallbackText: nestedJson,
      rich: {
        textFormat: "plain",
        replyToMessageId: null,
        reactions: [],
      },
    });
    expect(decodeStoredRichPayload({
      storageFormat: "rich_payload_v1",
      plaintext: outer,
    })).toEqual({
      storageVersion: 1,
      fallbackText: nestedJson,
      rich: {
        textFormat: "plain",
        replyToMessageId: null,
        reactions: [],
      },
    });

    for (const plaintext of [
      "not-json",
      JSON.stringify({ storageVersion: 2, fallbackText: "bad", rich: null }),
      JSON.stringify({
        storageVersion: 1,
        fallbackText: "bad",
        rich: null,
        extra: true,
      }),
      JSON.stringify({
        storageVersion: 1,
        fallbackText: "bad",
        rich: { textFormat: "html" },
      }),
    ]) {
      expect(() => decodeStoredRichPayload({
        storageFormat: "rich_payload_v1",
        plaintext,
      }), plaintext).toThrow("invalid_rich_payload");
    }
  });

  it("keeps all event identity fields through the complete capability matrix", () => {
    const stored: StoredAppEvent = {
      event: identity,
      payload: {
        storageVersion: 1,
        fallbackText: identity.content,
        rich: {
          textFormat: "markdown",
          replyToMessageId: "target-fixed",
          reactions: [{ actor: "hermes", emoji: "✅" }],
        },
      },
    };
    expect(projectAppEvent(stored, 1)).toEqual(identity);

    const cases = [
      {
        capabilities: baseCapabilities,
        metadata: { version: 1, contentKind: "text", textFormat: "plain" },
      },
      {
        capabilities: [...baseCapabilities, "rich_text_events"] as const,
        metadata: { version: 2, contentKind: "text", textFormat: "markdown" },
      },
      {
        capabilities: [...baseCapabilities, "reply_references"] as const,
        metadata: {
          version: 2,
          contentKind: "text",
          textFormat: "plain",
          replyToMessageId: "target-fixed",
        },
      },
      {
        capabilities: [...baseCapabilities, "reaction_snapshots"] as const,
        metadata: {
          version: 2,
          contentKind: "text",
          textFormat: "plain",
          reactions: [{ actor: "hermes", emoji: "✅" }],
        },
      },
      {
        capabilities: [
          ...baseCapabilities,
          "reaction_snapshots",
          "reply_references",
          "rich_text_events",
        ] as const,
        metadata: {
          version: 2,
          contentKind: "text",
          textFormat: "markdown",
          replyToMessageId: "target-fixed",
          reactions: [{ actor: "hermes", emoji: "✅" }],
        },
      },
    ];
    for (const testCase of cases) {
      expect(projectAppEvent(stored, 2, testCase.capabilities)).toEqual({
        ...identity,
        metadata: testCase.metadata,
      });
    }
  });

  it("distinguishes unavailable metadata from explicit null and empty snapshots", () => {
    const capabilities = [
      ...baseCapabilities,
      "reaction_snapshots",
      "reply_references",
      "rich_text_events",
    ] as const;
    const project = (rich: import("../src/app-event-projector").StoredTextPayloadV1["rich"]) =>
      projectAppEvent({
        event: identity,
        payload: { storageVersion: 1, fallbackText: identity.content, rich },
      }, 2, capabilities).metadata;

    expect(project({ textFormat: "markdown" })).toEqual({
      version: 2,
      contentKind: "text",
      textFormat: "markdown",
    });
    expect(project({
      textFormat: "markdown",
      replyToMessageId: null,
      reactions: [],
    })).toEqual({
      version: 2,
      contentKind: "text",
      textFormat: "markdown",
      replyToMessageId: null,
      reactions: [],
    });
  });

  it("requires unique sorted bounded Hermes reaction pairs", () => {
    expect(validateReactionSnapshot([
      { actor: "hermes", emoji: "a" },
      { actor: "hermes", emoji: "b" },
    ])).toEqual([
      { actor: "hermes", emoji: "a" },
      { actor: "hermes", emoji: "b" },
    ]);
    for (const value of [
      [{ actor: "owner", emoji: "a" }],
      [{ actor: "hermes", emoji: "b" }, { actor: "hermes", emoji: "a" }],
      [{ actor: "hermes", emoji: "a" }, { actor: "hermes", emoji: "a" }],
      [{ actor: "hermes", emoji: "" }],
      [{ actor: "hermes", emoji: "x".repeat(33) }],
      Array.from({ length: 33 }, (_, index) => ({
        actor: "hermes",
        emoji: String(index).padStart(2, "0"),
      })),
    ]) {
      expect(() => validateReactionSnapshot(value)).toThrow(
        "invalid_rich_payload",
      );
    }
  });

  it("keeps one media event identity across fallback and media projections", () => {
    const media = {
      mediaId: "11111111-1111-4111-8111-111111111111",
      kind: "image" as const,
      mime: "image/png",
      filename: "photo.png",
      size: 42,
      sha256: "a".repeat(64),
    };
    const stored: StoredAppEvent = {
      event: { ...identity, content: "caption" },
      payload: {
        storageVersion: 2,
        contentKind: "media",
        caption: "caption",
        fallbackText: "caption",
        media,
        rich: {
          textFormat: "plain",
          replyToMessageId: "media-target-fixed",
          reactions: [],
        },
      },
      recipient: {
        deviceId: "33333333-3333-4333-8333-333333333333",
        deviceGeneration: "22222222-2222-4222-8222-222222222222",
        capabilityRevisionAtEvent: 7,
        responsibility: "media_required",
      },
    };
    const mediaIdentity = { ...identity, content: "caption" };
    expect(projectAppEvent(stored, 1)).toEqual(mediaIdentity);
    const fallback = projectAppEvent(stored, 2, [
      ...baseCapabilities,
      "reply_references",
    ]);
    expect(fallback).toEqual({
      ...mediaIdentity,
      metadata: {
        version: 2,
        contentKind: "text",
        textFormat: "plain",
        replyToMessageId: "media-target-fixed",
      },
    });
    const full = projectAppEvent(stored, 2, [
      ...baseCapabilities,
      "private_media",
      "reply_references",
    ]);
    expect(full).toEqual({
      ...mediaIdentity,
      metadata: {
        version: 3,
        contentKind: "media",
        textFormat: "plain",
        media,
        recipient: stored.recipient,
        replyToMessageId: "media-target-fixed",
      },
    });
    expect(pickProjectionIdentity(full)).toEqual(pickProjectionIdentity(fallback));
  });

  it("keeps one maximum-size projected media event below the page budget", () => {
    const caption = "m".repeat(4096);
    const media = {
      mediaId: "11111111-1111-4111-8111-111111111111",
      kind: "document" as const,
      mime: "application/octet-stream",
      filename: "f".repeat(251) + ".bin",
      size: 25 * 1024 * 1024,
      sha256: "b".repeat(64),
    };
    const event = projectAppEvent({
      event: { ...identity, content: caption },
      payload: {
        storageVersion: 2,
        contentKind: "media",
        caption,
        fallbackText: caption,
        media,
        rich: {
          textFormat: "plain",
          replyToMessageId: "media-target-fixed",
          reactions: [],
        },
      },
      recipient: {
        deviceId: "33333333-3333-4333-8333-333333333333",
        deviceGeneration: "22222222-2222-4222-8222-222222222222",
        capabilityRevisionAtEvent: 7,
        responsibility: "media_required",
      },
    }, 2, [
      ...baseCapabilities,
      "private_media",
      "reply_references",
    ]);
    const page = {
      protocolVersion: 2,
      deviceGeneration: "22222222-2222-4222-8222-222222222222",
      kind: "events",
      events: [event],
      nextCursor: identity.sequence,
    };
    expect(new TextEncoder().encode(JSON.stringify(page)).byteLength)
      .toBeLessThanOrEqual(128 * 1024);
  });

  it("rejects malformed authenticated media instead of coercing it to text", () => {
    const media = {
      storageVersion: 2,
      contentKind: "media",
      caption: "",
      fallbackText: "[Image]",
      media: {
        mediaId: "11111111-1111-4111-8111-111111111111",
        kind: "image",
        mime: "image/png",
        filename: "photo.png",
        size: 1,
        sha256: "a".repeat(64),
      },
      rich: { textFormat: "plain", replyToMessageId: null, reactions: [] },
    };
    for (const malformed of [
      { ...media, extra: true },
      { ...media, media: { ...media.media, filename: "../photo.png" } },
      { ...media, media: { ...media.media, mime: "image/png; charset=utf-8" } },
      { ...media, media: { ...media.media, kind: "voice" } },
      { ...media, fallbackText: "photo.png" },
    ]) {
      expect(() => decodeStoredRichPayload({
        storageFormat: "media_payload_v1",
        plaintext: JSON.stringify(malformed),
      })).toThrowError("invalid_rich_payload");
    }
  });
});

describe("authenticated prompt variants", () => {
  const prompt = {
    version: 1 as const, body: "Full prompt body", promptId: "abcdef.12345678", kind: "approval" as const,
    options: [{ id: "once", label: "Allow Once", style: "primary" as const }, { id: "deny", label: "Deny", style: "danger" as const }],
    state: "open" as const, ownerEvidence: "matching" as const, selectedOptionId: null,
  };
  it("keeps old stored text byte shape and rejects cross-kind or loose envelopes", () => {
    expect(encodeStoredRichPayload({ storageVersion: 1, fallbackText: "literal", rich: null }))
      .toBe('{"storageVersion":1,"fallbackText":"literal","rich":null}');
    const payload = { storageVersion: 1 as const, contentKind: "prompt" as const, fallbackText: "Useful fallback", prompt };
    const encoded = encodeStoredRichPayload(payload);
    expect(decodeStoredRichPayload({ storageFormat: "rich_payload_v1", plaintext: encoded })).toEqual(payload);
    expect(decodeStoredRichPayload({ storageFormat: "legacy_text", plaintext: encoded }).fallbackText).toBe(encoded);
    expect(() => decodeStoredInboundPayload({ storageFormat: "rich_payload_v1", plaintext: encoded })).toThrow("invalid_rich_payload");
    for (const value of [{ ...payload, rich: null }, { ...payload, prompt: { ...prompt, extra: true } },
      { ...payload, prompt: { ...prompt, ownerEvidence: "trusted" } }, { ...payload, prompt: { ...prompt, state: "success" } }]) {
      expect(() => decodeStoredRichPayload({ storageFormat: "rich_payload_v1", plaintext: JSON.stringify(value) })).toThrow("invalid_rich_payload");
    }
    const response = { storageVersion: 1, contentKind: "prompt_response", fallbackText: "/once",
      promptResponse: { prompt_id: prompt.promptId, option_id: "once", prompt_message_id: "message" } };
    expect(decodeStoredInboundPayload({ storageFormat: "rich_payload_v1", plaintext: JSON.stringify(response) })).toEqual(response);
    expect(() => decodeStoredRichPayload({ storageFormat: "rich_payload_v1", plaintext: JSON.stringify(response) })).toThrow("invalid_rich_payload");
    expect(() => decodeStoredInboundPayload({ storageFormat: "rich_payload_v1", plaintext: JSON.stringify({ ...response, fallbackText: "ordinary work" }) }))
      .toThrow("invalid_rich_payload");
  });
  it("projects full prompt metadata only to prompt clients with the exact same event identity", () => {
    const payload = { storageVersion: 1 as const, contentKind: "prompt" as const, fallbackText: identity.content, prompt };
    const stored = { event: identity, payload };
    expect(projectAppEvent(stored, 1)).toEqual(identity);
    expect(projectAppEvent(stored, 2, [...baseCapabilities, "rich_text_events"])).toEqual({ ...identity,
      metadata: { version: 1, contentKind: "text", textFormat: "plain" } });
    expect(projectAppEvent(stored, 2, [...baseCapabilities, "interactive_prompts"])).toEqual({ ...identity,
      metadata: { version: 2, contentKind: "prompt", textFormat: "plain", prompt } });
  });
});

import { boundedConversationEventPage, boundedConversationListPage } from "../src/app-event-projector";
import type { ConversationDescriptor, EventPage } from "../src/conversation-protocol";
import { MAX_APP_RESPONSE_BYTES } from "../src/limits";

it("keeps v3 descriptor pages within the existing wire budget without skipping rows",() => {
  const descriptor:ConversationDescriptor={gatewayId:"gw-fixed",channelId:crypto.randomUUID(),conversationId:crypto.randomUUID(),
    threadId:crypto.randomUUID(),legacyChannelId:null,parentConversationId:null,title:"界".repeat(120),origin:"cron",jobId:"x".repeat(200),
    lifecycle:"active",createdAt:1,updatedAt:1,revision:1};
  const rows=Array.from({length:200},()=>({...descriptor,conversationId:crypto.randomUUID()}));
  const page=boundedConversationListPage({protocolVersion:3,deviceGeneration:crypto.randomUUID(),capabilityRevision:1,
    topologyRevision:1,conversations:rows,nextAfter:null},10);
  expect(page.conversations.length).toBeGreaterThan(0);
  expect(page.conversations.length).toBeLessThan(rows.length);
  expect(page.conversations).toEqual(rows.slice(0,page.conversations.length));
  expect(page.nextAfter).toBe(10+page.conversations.length);
  expect(new TextEncoder().encode(JSON.stringify(page)).length).toBeLessThanOrEqual(MAX_APP_RESPONSE_BYTES);
});

it("omits oversized missed detail as a whole and preserves its loss interval",() => {
  const page:EventPage={protocolVersion:3,kind:"gap",deviceGeneration:crypto.randomUUID(),events:[],nextCursor:100,
    gap:{fromExclusive:0,throughCursor:100,reason:"history_unavailable",countsComplete:true,missed:Array.from({length:3200},()=>({
      channelId:crypto.randomUUID(),conversationId:crypto.randomUUID(),messageCount:1,
    }))}};
  const bounded=boundedConversationEventPage(page);
  expect(bounded).toEqual({...page,gap:{fromExclusive:0,throughCursor:100,reason:"history_unavailable",countsComplete:false}});
});
