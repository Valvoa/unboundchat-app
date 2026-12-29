// SPDX-License-Identifier: MIT
import { MAX_APP_RESPONSE_BYTES } from "./limits";
import { exactObject, scalarText, validatePromptSnapshot, validatePromptResponse, type PromptSnapshot, type PromptResponse } from "./prompt-protocol";
import type { AppProtocolCapability } from "./app-protocol";
import type { DecryptedContent } from "./crypto";
import type {
  AppEvent,
  AppEventV2,
  HermesReaction,
  RichTextFormat,
} from "./types";

export interface StoredRichSnapshotV1 {
  textFormat: RichTextFormat;
  replyToMessageId?: string | null;
  reactions?: readonly HermesReaction[];
}

export interface StoredTextPayloadV1 {
  storageVersion: 1;
  fallbackText: string;
  rich: StoredRichSnapshotV1 | null;
}

export interface StoredTextInboundPayloadV1 {
  storageVersion: 1;
  fallbackText: string;
  rich: {
    replyToMessageId: string;
    replyTo: {
      text: string;
      author: "Owner" | "Hermes";
      isOwn: boolean;
    };
  } | null;
}

export interface StoredPromptPayloadV1 {
  storageVersion: 1;
  contentKind: "prompt";
  fallbackText: string;
  prompt: PromptSnapshot;
  rich?: never;
}
export interface StoredPromptResponseV1 {
  storageVersion: 1;
  contentKind: "prompt_response";
  fallbackText: string;
  promptResponse: PromptResponse;
  rich?: never;
}
export type StoredMediaKind =
  | "image"
  | "video"
  | "document"
  | "voice"
  | "audio";

export interface StoredMediaRefV1 {
  mediaId: string;
  kind: StoredMediaKind;
  mime: string;
  filename: string;
  size: number;
  sha256: string;
}

export interface StoredMediaRichSnapshotV1 {
  textFormat: "plain";
  replyToMessageId: string | null;
  reactions: readonly HermesReaction[];
}

export interface StoredMediaEventPayloadV2 {
  storageVersion: 2;
  contentKind: "media";
  caption: string;
  fallbackText: string;
  rich: StoredMediaRichSnapshotV1;
  media: StoredMediaRefV1;
}

export interface StoredMediaInboundPayloadV2 {
  storageVersion: 2;
  contentKind: "media";
  caption: string;
  fallbackText: string;
  rich: {
    replyToMessageId: string;
    replyTo: {
      text: string;
      author: "Owner" | "Hermes";
      isOwn: boolean;
    };
  } | null;
  media: StoredMediaRefV1;
}

export type StoredRichPayloadV1 =
  | StoredTextPayloadV1
  | StoredPromptPayloadV1
  | StoredMediaEventPayloadV2;
export type StoredInboundPayloadV1 = (StoredTextInboundPayloadV1 | StoredPromptResponseV1 | StoredMediaInboundPayloadV2);

export interface StoredAppEvent {
  event: AppEvent;
  payload: StoredRichPayloadV1;
  recipient?: {
    deviceId: string;
    deviceGeneration: string;
    capabilityRevisionAtEvent: number;
    responsibility: "fallback_only" | "media_required";
  };
}

const maximumMessageCharacters = 4_096;
const maximumOutboundTextCodeUnits = 10_000;
const maximumOutboundTextBytes = 32 * 1_024;
const maximumMessageIdCharacters = 200;
const maximumReactionCount = 32;
const maximumEmojiCharacters = 32;
const maximumEmojiBytes = 128;

export function encodeStoredRichPayload(value: StoredRichPayloadV1): string {
  if ("contentKind" in value && value.contentKind === "media") {
    validateStoredMediaEventPayload(value);
  } else {
    validateStoredRichPayload(value);
  }
  return JSON.stringify(value);
}

export function encodeStoredInboundPayload(value: StoredInboundPayloadV1): string {
  if ("contentKind" in value && value.contentKind === "media") validateStoredMediaInboundPayload(value);
  else validateStoredInboundPayload(value);
  return JSON.stringify(value);
}

export function decodeStoredRichPayload(
  decrypted: DecryptedContent,
): StoredRichPayloadV1 {
  if (decrypted.storageFormat === "legacy_text") {
    return {
      storageVersion: 1,
      fallbackText: decrypted.plaintext,
      rich: null,
    };
  }
  const value = parseJsonObject(decrypted.plaintext);
  if (decrypted.storageFormat === "media_payload_v1") {
    validateStoredMediaEventPayload(value);
    return value;
  }
  validateStoredRichPayload(value);
  return value;
}

export function decodeStoredInboundPayload(
  decrypted: DecryptedContent,
): StoredInboundPayloadV1 {
  if (decrypted.storageFormat === "legacy_text") {
    return {
      storageVersion: 1,
      fallbackText: decrypted.plaintext,
      rich: null,
    };
  }
  const value = parseJsonObject(decrypted.plaintext);
  if (value.storageVersion === 3) {
    if (!exactObject(value, ["storageVersion", "contentKind", "payload", "transferBinding"]) || value.contentKind !== "governed_inbound") throw new Error("invalid_rich_payload");
    // Retired grants never gate old queue debt. Validate only the stored content.
    const payload = value.payload;
    if (decrypted.storageFormat === "media_payload_v1") validateStoredMediaInboundPayload(payload);
    else validateStoredInboundPayload(payload);
    return payload;
  }
  if (decrypted.storageFormat === "media_payload_v1") {
    validateStoredMediaInboundPayload(value);
    return value;
  }
  validateStoredInboundPayload(value);
  return value;
}

export function projectAppEvent(
  stored: StoredAppEvent,
  protocolVersion: 1,
  effectiveCapabilities?: readonly AppProtocolCapability[],
): AppEvent;
export function projectAppEvent(
  stored: StoredAppEvent,
  protocolVersion: 2,
  effectiveCapabilities: readonly AppProtocolCapability[],
): AppEventV2;
export function projectAppEvent(
  stored: StoredAppEvent,
  protocolVersion: 1 | 2,
  effectiveCapabilities: readonly AppProtocolCapability[] = [],
): AppEvent | AppEventV2 {
  const contentKind = "contentKind" in stored.payload
    ? stored.payload.contentKind
    : "text";
  const projectedEvent = contentKind === "prompt"
    ? stored.event
    : contentKind === "media"
      ? { ...stored.event, content: stored.payload.fallbackText }
      : {
        ...stored.event,
        content:
          protocolVersion === 2 && effectiveCapabilities.includes("long_text")
          ? stored.payload.fallbackText
          : legacyLimitedTextProjection(stored.payload.fallbackText),
      };
  if (protocolVersion === 1) return projectedEvent;
  if (!effectiveCapabilities.includes("typed_text_events")) {
    throw new Error("invalid_capabilities");
  }
  if ("contentKind" in stored.payload && stored.payload.contentKind === "prompt") {
    return {
      ...projectedEvent,
      metadata: effectiveCapabilities.includes("interactive_prompts")
        ? { version: 2, contentKind: "prompt", textFormat: "plain", prompt: stored.payload.prompt }
        : { version: 1, contentKind: "text", textFormat: "plain" },
    };
  }
  if ("contentKind" in stored.payload && stored.payload.contentKind === "media") {
    if (!effectiveCapabilities.includes("private_media")) {
      const rich = stored.payload.rich;
      const richEnabled = effectiveCapabilities.some((name) =>
        name === "rich_text_events" || name === "reply_references" ||
        name === "reaction_snapshots"
      );
      return {
        ...projectedEvent,
        metadata: richEnabled
          ? {
              version: 2,
              contentKind: "text",
              textFormat: "plain",
              ...(effectiveCapabilities.includes("reply_references")
                ? { replyToMessageId: rich.replyToMessageId }
                : {}),
              ...(effectiveCapabilities.includes("reaction_snapshots")
                ? { reactions: rich.reactions }
                : {}),
            }
          : { version: 1, contentKind: "text", textFormat: "plain" },
      };
    }
    if (stored.recipient === undefined) {
      throw new Error("invalid_rich_payload");
    }
    const rich = stored.payload.rich;
    return {
      ...projectedEvent,
      content: stored.payload.caption,
      metadata: {
        version: 3,
        contentKind: "media",
        textFormat: "plain",
        media: stored.payload.media,
        recipient: stored.recipient,
        ...(effectiveCapabilities.includes("reply_references")
          ? { replyToMessageId: rich.replyToMessageId }
          : {}),
        ...(effectiveCapabilities.includes("reaction_snapshots")
          ? { reactions: rich.reactions }
          : {}),
      },
    };
  }
  const richEnabled = effectiveCapabilities.some((name) =>
    name === "rich_text_events" ||
    name === "reply_references" ||
    name === "reaction_snapshots"
  );
  if (!richEnabled) {
    return {
      ...projectedEvent,
      metadata: { version: 1, contentKind: "text", textFormat: "plain" },
    };
  }
  const rich = stored.payload.rich;
  const metadata: AppEventV2["metadata"] = {
    version: 2,
    contentKind: "text",
    textFormat: effectiveCapabilities.includes("rich_text_events")
      ? rich?.textFormat ?? "plain"
      : "plain",
    ...(effectiveCapabilities.includes("reply_references") &&
        rich !== null &&
        Object.hasOwn(rich, "replyToMessageId")
      ? { replyToMessageId: rich.replyToMessageId }
      : {}),
    ...(effectiveCapabilities.includes("reaction_snapshots") &&
        rich !== null &&
        Object.hasOwn(rich, "reactions")
      ? { reactions: rich.reactions }
      : {}),
  };
  return { ...projectedEvent, metadata };
}

export function legacyLimitedTextProjection(value: string): string {
  const characters = Array.from(value);
  if (characters.length <= maximumMessageCharacters) return value;
  return `[unbound:limited_copy]\n\n${characters.slice(0, 4_072).join("")}`;
}

export function validateReactionSnapshot(value: unknown): HermesReaction[] {
  if (!Array.isArray(value) || value.length > maximumReactionCount) {
    throw new Error("invalid_rich_payload");
  }
  const reactions: HermesReaction[] = [];
  let prior = "";
  for (const item of value) {
    if (!isExactObject(item, ["actor", "emoji"])) {
      throw new Error("invalid_rich_payload");
    }
    const actor = Reflect.get(item, "actor");
    const emoji = Reflect.get(item, "emoji");
    if (actor !== "hermes" || !isValidEmoji(emoji) || emoji <= prior) {
      throw new Error("invalid_rich_payload");
    }
    prior = emoji;
    reactions.push({ actor, emoji });
  }
  return reactions;
}

export function isValidEmoji(value: unknown): value is string {
  if (typeof value !== "string") return false;
  const characters = Array.from(value).length;
  return characters >= 1 &&
    characters <= maximumEmojiCharacters &&
    new TextEncoder().encode(value).byteLength <= maximumEmojiBytes;
}

function validateStoredRichPayload(
  value: unknown,
): asserts value is StoredRichPayloadV1 {
  if (exactObject(value, ["storageVersion", "contentKind", "fallbackText", "prompt"])) {
    if (value.storageVersion !== 1 || value.contentKind !== "prompt" || !scalarText(value.fallbackText, 4096)) throw new Error("invalid_rich_payload");
    validatePromptSnapshot(value.prompt);
    return;
  }
  if (!isExactObject(value, ["fallbackText", "rich", "storageVersion"])) {
    throw new Error("invalid_rich_payload");
  }
  if (
    Reflect.get(value, "storageVersion") !== 1 ||
    !isValidStoredOutboundText(Reflect.get(value, "fallbackText"))
  ) {
    throw new Error("invalid_rich_payload");
  }
  const rich = Reflect.get(value, "rich");
  if (rich === null) return;
  if (!isOptionalRichObject(rich)) throw new Error("invalid_rich_payload");
  const format = Reflect.get(rich, "textFormat");
  if (format !== "plain" && format !== "markdown") {
    throw new Error("invalid_rich_payload");
  }
  if (Object.hasOwn(rich, "replyToMessageId")) {
    const reply = Reflect.get(rich, "replyToMessageId");
    if (reply !== null && !isValidMessageId(reply)) {
      throw new Error("invalid_rich_payload");
    }
  }
  if (Object.hasOwn(rich, "reactions")) {
    validateReactionSnapshot(Reflect.get(rich, "reactions"));
  }
}

function validateStoredMediaEventPayload(
  value: unknown,
): asserts value is StoredMediaEventPayloadV2 {
  if (!isExactObject(value, [
    "caption",
    "contentKind",
    "fallbackText",
    "media",
    "rich",
    "storageVersion",
  ])) throw new Error("invalid_rich_payload");
  if (value.storageVersion !== 2 || value.contentKind !== "media" ||
      !isValidMediaCaption(value.caption) ||
      !isValidMediaFallback(value.caption, value.fallbackText, value.media) ||
      !isValidMediaRef(value.media) ||
      !isExactObject(value.rich, [
        "reactions",
        "replyToMessageId",
        "textFormat",
      ]) || value.rich.textFormat !== "plain") {
    throw new Error("invalid_rich_payload");
  }
  const reply = value.rich.replyToMessageId;
  if (reply !== null && !isValidMessageId(reply)) {
    throw new Error("invalid_rich_payload");
  }
  validateReactionSnapshot(value.rich.reactions);
}

function validateStoredMediaInboundPayload(
  value: unknown,
): asserts value is StoredMediaInboundPayloadV2 {
  if (!isExactObject(value, [
    "caption",
    "contentKind",
    "fallbackText",
    "media",
    "rich",
    "storageVersion",
  ])) throw new Error("invalid_rich_payload");
  if (value.storageVersion !== 2 || value.contentKind !== "media" ||
      !isValidMediaCaption(value.caption) || !isValidMediaRef(value.media) ||
      !isValidMediaFallback(value.caption, value.fallbackText, value.media)) {
    throw new Error("invalid_rich_payload");
  }
  if (value.rich === null) return;
  if (!isExactObject(value.rich, ["replyTo", "replyToMessageId"]) ||
      !isValidMessageId(value.rich.replyToMessageId) ||
      !isExactObject(value.rich.replyTo, ["author", "isOwn", "text"]) ||
      !isValidText(value.rich.replyTo.text) ||
      (value.rich.replyTo.author !== "Owner" &&
        value.rich.replyTo.author !== "Hermes") ||
      typeof value.rich.replyTo.isOwn !== "boolean") {
    throw new Error("invalid_rich_payload");
  }
}

function isValidMediaRef(value: unknown): value is StoredMediaRefV1 {
  if (!isExactObject(value, [
    "filename",
    "kind",
    "mediaId",
    "mime",
    "sha256",
    "size",
  ])) return false;
  return typeof value.mediaId === "string" &&
    /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i
      .test(value.mediaId) &&
    (value.kind === "image" || value.kind === "video" ||
      value.kind === "document" || value.kind === "voice" ||
      value.kind === "audio") &&
    typeof value.mime === "string" && value.mime.length >= 1 &&
    value.mime.length <= 127 &&
    /^[a-z0-9!#$&^_.+-]+\/[a-z0-9!#$&^_.+-]+$/.test(value.mime) &&
    !value.mime.startsWith("multipart/") &&
    !value.mime.startsWith("message/") &&
    mediaKindMatchesMime(value.kind, value.mime) &&
    typeof value.filename === "string" &&
    Array.from(value.filename).length >= 1 &&
    Array.from(value.filename).length <= 255 &&
    new TextEncoder().encode(value.filename).byteLength <= 1_024 &&
    value.filename !== "." && value.filename !== ".." &&
    !/[\u0000-\u001f\u007f/\\]/u.test(value.filename) &&
    Number.isSafeInteger(value.size) && (value.size as number) >= 1 &&
    (value.size as number) <= 26_214_400 &&
    typeof value.sha256 === "string" && /^[0-9a-f]{64}$/.test(value.sha256);
}

function mediaKindMatchesMime(kind: StoredMediaKind, mime: string): boolean {
  if (kind === "image") {
    return ["image/png", "image/jpeg", "image/gif", "image/webp", "image/avif"]
      .includes(mime);
  }
  if (kind === "video") return mime.startsWith("video/");
  if (kind === "voice" || kind === "audio") return mime.startsWith("audio/");
  return mime.startsWith("text/") || mime.startsWith("application/");
}

function isValidMediaCaption(value: unknown): value is string {
  return typeof value === "string" && Array.from(value).length <= 4_096;
}

function isValidMediaFallback(
  caption: unknown,
  fallback: unknown,
  media: unknown,
): fallback is string {
  if (typeof caption !== "string" || typeof fallback !== "string" ||
      !isValidMediaRef(media)) return false;
  return fallback === (caption.length === 0 ? mediaFallbackText(media.kind) : caption);
}

export function mediaFallbackText(kind: StoredMediaKind): string {
  if (kind === "image") return "[Image]";
  if (kind === "video") return "[Video]";
  if (kind === "document") return "[Document]";
  if (kind === "voice") return "[Voice message]";
  return "[Audio file]";
}

function validateStoredInboundPayload(
  value: unknown,
): asserts value is StoredInboundPayloadV1 {
  if (exactObject(value, ["storageVersion", "contentKind", "fallbackText", "promptResponse"])) {
    if (value.storageVersion !== 1 || value.contentKind !== "prompt_response") throw new Error("invalid_rich_payload");
    validatePromptResponse(value.promptResponse);
    if (value.fallbackText !== `/${value.promptResponse.option_id}`) throw new Error("invalid_rich_payload");
    return;
  }
  if (!isExactObject(value, ["fallbackText", "rich", "storageVersion"])) {
    throw new Error("invalid_rich_payload");
  }
  if (
    Reflect.get(value, "storageVersion") !== 1 ||
    !isValidText(Reflect.get(value, "fallbackText"))
  ) {
    throw new Error("invalid_rich_payload");
  }
  const rich = Reflect.get(value, "rich");
  if (rich === null) return;
  if (!isExactObject(rich, ["replyTo", "replyToMessageId"])) {
    throw new Error("invalid_rich_payload");
  }
  const replyId = Reflect.get(rich, "replyToMessageId");
  const reply = Reflect.get(rich, "replyTo");
  if (
    !isValidMessageId(replyId) ||
    !isExactObject(reply, ["author", "isOwn", "text"]) ||
    !isValidText(Reflect.get(reply, "text")) ||
    (Reflect.get(reply, "author") !== "Owner" &&
      Reflect.get(reply, "author") !== "Hermes") ||
    typeof Reflect.get(reply, "isOwn") !== "boolean"
  ) {
    throw new Error("invalid_rich_payload");
  }
}

function parseJsonObject(value: string): Record<string, unknown> {
  try {
    const parsed: unknown = JSON.parse(value);
    if (parsed !== null && typeof parsed === "object" && !Array.isArray(parsed)) {
      return parsed as Record<string, unknown>;
    }
  } catch (error) {
    void error;
  }
  throw new Error("invalid_rich_payload");
}

function isOptionalRichObject(value: unknown): value is Record<string, unknown> {
  if (value === null || typeof value !== "object" || Array.isArray(value)) {
    return false;
  }
  const allowed = new Set(["textFormat", "replyToMessageId", "reactions"]);
  const keys = Object.keys(value);
  return keys.includes("textFormat") && keys.every((key) => allowed.has(key));
}

function isExactObject(
  value: unknown,
  expected: readonly string[],
): value is Record<string, unknown> {
  if (value === null || typeof value !== "object" || Array.isArray(value)) {
    return false;
  }
  const keys = Object.keys(value).sort();
  const sorted = [...expected].sort();
  return keys.length === sorted.length &&
    keys.every((key, index) => key === sorted[index]);
}

function isValidText(value: unknown): value is string {
  return typeof value === "string" &&
    Array.from(value).length >= 1 &&
    Array.from(value).length <= maximumMessageCharacters;
}

function isValidStoredOutboundText(value: unknown): value is string {
  return typeof value === "string" &&
    value.length >= 1 &&
    value.length <= maximumOutboundTextCodeUnits &&
    new TextEncoder().encode(value).byteLength <= maximumOutboundTextBytes;
}

function isValidMessageId(value: unknown): value is string {
  return typeof value === "string" &&
    value.length >= 1 && value.length <= maximumMessageIdCharacters;
}

/** V3 adds an authenticated address; the v1/v2 projection remains unchanged. */
export function projectConversationEvent(
  stored: StoredAppEvent,
  capabilities: readonly AppProtocolCapability[],
  conversation: import("./conversation-protocol").ConversationDescriptor,
): import("./conversation-protocol").DurableEvent {
  if (!capabilities.includes("conversation_threads") || conversation.lifecycle === "deleted") throw new Error("retained_content_unavailable");
  return { ...projectAppEvent(stored,2,capabilities),channelId:conversation.channelId,
    conversationId:conversation.conversationId,conversation };
}

/** Descriptors count against the existing response budget too. Trimming keeps
 * a contiguous prefix; loss detail is omitted as a whole when it cannot fit. */
export function boundedConversationEventPage(
  page: import("./conversation-protocol").EventPage,
): import("./conversation-protocol").EventPage {
  const bytes=(value:unknown)=>new TextEncoder().encode(JSON.stringify(value)).byteLength;
  if (page.kind === "gap") {
    if (bytes(page) <= MAX_APP_RESPONSE_BYTES) return page;
    const {missed,...range}=page.gap!;
    void missed;
    return {...page,gap:{...range,countsComplete:false}};
  }
  if (page.kind === "empty") return page;
  let accepted: typeof page.events=[];
  for (let length=1;length<=page.events.length;length++) {
    const events=page.events.slice(0,length);
    if (bytes({...page,events,nextCursor:events.at(-1)!.sequence}) > MAX_APP_RESPONSE_BYTES) break;
    accepted=events;
  }
  if (accepted.length === 0) throw new Error("app_response_too_large");
  return {...page,events:accepted,nextCursor:accepted.at(-1)!.sequence};
}

export function boundedConversationListPage(
  page: import("./conversation-protocol").ConversationListPage,
  after: number,
): import("./conversation-protocol").ConversationListPage {
  let accepted: typeof page.conversations=[];
  for (let length=1;length<=page.conversations.length;length++) {
    const conversations=page.conversations.slice(0,length);
    const nextAfter=length<page.conversations.length ? after+length : page.nextAfter;
    if (new TextEncoder().encode(JSON.stringify({...page,conversations,nextAfter})).byteLength > MAX_APP_RESPONSE_BYTES) break;
    accepted=conversations;
  }
  if (page.conversations.length > 0 && accepted.length === 0) throw new Error("app_response_too_large");
  return {...page,conversations:accepted,nextAfter:accepted.length<page.conversations.length ? after+accepted.length : page.nextAfter};
}
