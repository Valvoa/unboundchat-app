// SPDX-License-Identifier: MIT
import {
  isValidEmoji,
} from "../app-event-projector";
import {
  isStockScopeMetadata,
  exactObject,
} from "../prompt-protocol";
import {
  jsonLine,
} from "../protocol";
import {
  isValidMessageId,
} from "./validation";
import {
  type OutboundRequestRow,
} from "./rows";


export interface StockThreadCreateAction extends Record<string, unknown> {
  op: "thread_create";
  chat_id: string;
  thread_name: string;
  metadata: { user_id?: string };
}

export interface StockThreadRenameAction extends Record<string, unknown> {
  op: "thread_rename";
  chat_id: string;
  message_id: string;
  thread_name: string;
  metadata: { user_id?: string; thread_id?: string };
  only_if_connector_created?: true;
  only_if_current_name?: string;
}

export const genericFailure = {
  success: false,
  error: { code: "invalid_action", message: "Action rejected" },
} as const;

export function isValidStockOutboundTextContent(value: unknown): value is string {
  return typeof value === "string" &&
    value.length >= 1 &&
    value.length <= 10_000 &&
    new TextEncoder().encode(value).byteLength <= 32 * 1_024;
}

/** Frames whose only effect is a transient indicator. They are exactly the
 * frames `handleOutbound` routes to `handleTyping`. */
export function isCosmeticHermesFrame(frame: unknown): boolean {
  if (frame === null || typeof frame !== "object" || Array.isArray(frame)) {
    return false;
  }
  const action: unknown = Reflect.get(frame, "action");
  return Reflect.get(frame, "type") === "outbound" && action !== null &&
    typeof action === "object" && Reflect.get(action, "op") === "typing";
}

export function legacyTypingProjection(value: unknown): {
  type: "typing";
  channelId: string;
} | null {
  if (value === null || typeof value !== "object" || Array.isArray(value)) {
    return null;
  }
  const type = Reflect.get(value, "type");
  const channelId = Reflect.get(value, "channelId");
  return (type === "transient_status" || type === "transient_status_clear") &&
      typeof channelId === "string"
    ? { type: "typing", channelId }
    : null;
}

/** Only fixed stock key tokens may enter preparation refusal logs. */
export function refusedStockMediaMetadataKey(action: Record<string, unknown>, ownerId: string, resolvedChatType?: string): string {
  const metadata = action.metadata;
  if (metadata === null || typeof metadata !== "object" || Array.isArray(metadata)) return "other";
  const key = Object.keys(metadata).find(key => !isStockOutboundOperationMetadata({
    ...action, metadata: { [key]: Reflect.get(metadata, key) },
  }, ownerId, resolvedChatType));
  switch (key) {
    case "_relay_logical_platform": case "scope_id": case "profile":
    case "hermes_profile": case "parent_chat_id": case "chat_type":
    case "format_hints": case "job_id": case "notify": case "user_id": case "thread_id":
      return key;
    default: return "other";
  }
}

export function isStockOutboundOperationMetadata(
  action: Record<string, unknown>,
  ownerId: string,
  resolvedChatType?: string,
): boolean {
  const value = action.metadata ?? {};
  if (value === null || typeof value !== "object" || Array.isArray(value)) {
    return false;
  }
  const delivery = action.op === "send" || action.op === "edit" ||
    action.op === "send_media";
  const textSend = action.op === "send" &&
    isValidStockOutboundTextContent(action.content);
  const textLane = (action.op === "send" || action.op === "edit" ||
    action.op === "draft") && isValidStockOutboundTextContent(action.content);
  const keys = Object.keys(value);
  if (keys.some((key) =>
    key !== "user_id" && key !== "thread_id" &&
    !(action.op === "send_media" && key === "_relay_logical_platform" &&
      Reflect.get(value, key) === "relay") &&
    !(delivery && key === "notify") &&
    !((action.op === "send" || action.op === "send_media") && key === "chat_type") &&
    !(textLane && key === "format_hints") &&
    !(textSend && key === "is_approval_prompt") &&
    !(textSend &&
      (key === "expect_edits" || key === "reply_to_message_id" ||
        key === "job_id")) &&
      !(action.op === "send_media" && key === "job_id")
  )) return false;
  if (stockRoutingMetadata(value, ownerId) === null) return false;
  const notify = Reflect.get(value, "notify");
  const expectEdits = Reflect.get(value, "expect_edits");
  const replyToMessageId = Reflect.get(value, "reply_to_message_id");
  const jobId = Reflect.get(value, "job_id");
  const chatType = Reflect.get(value, "chat_type");
  const formatHints = Reflect.get(value, "format_hints");
  const approvalPrompt = Reflect.get(value, "is_approval_prompt");
  // These stock hints never select a route, rendering mode or approval authority.
  return (chatType === undefined ||
      (chatType === "dm" || chatType === "group" || chatType === "thread") &&
      (resolvedChatType === undefined || chatType === resolvedChatType)) &&
    (formatHints === undefined || formatHints !== null &&
      typeof formatHints === "object" && !Array.isArray(formatHints) &&
      Object.keys(formatHints).length > 0 &&
      Object.keys(formatHints).every(key =>
        (key === "rich_blocks" || key === "markdown_blocks") &&
        Reflect.get(formatHints, key) === true)) &&
    (approvalPrompt === undefined || approvalPrompt === true) &&
    (notify === undefined || delivery && typeof notify === "boolean") &&
    (expectEdits === undefined ||
      textSend && typeof expectEdits === "boolean") &&
    (replyToMessageId === undefined ||
      textSend && isValidMessageId(replyToMessageId)) &&
    (jobId === undefined ||
      (textSend || action.op === "send_media") && isValidMessageId(jobId));
}

export function isStockSendMediaAction(action: Record<string, unknown>): boolean {
  const allowed = new Set([
    "op",
    "chat_id",
    "media_kind",
    "source_url",
    "content",
    "filename",
    "reply_to",
    "message_id",
    "metadata",
  ]);
  return Object.keys(action).every((key) => allowed.has(key)) &&
    action.op === "send_media" && typeof action.chat_id === "string" &&
    typeof action.media_kind === "string" &&
    typeof action.source_url === "string" && typeof action.content === "string";
}

export function stockRoutingMetadata(
  value: unknown,
  ownerId: string,
): { user_id?: string; thread_id?: string } | null {
  if (value === null || typeof value !== "object" || Array.isArray(value)) {
    return null;
  }
  const userId = Reflect.get(value, "user_id");
  const threadId = Reflect.get(value, "thread_id");
  if (
    userId !== undefined && userId !== ownerId ||
    threadId !== undefined && !isValidMessageId(threadId)
  ) return null;
  return {
    ...(typeof userId === "string" ? { user_id: userId } : {}),
    ...(typeof threadId === "string" ? { thread_id: threadId } : {}),
  };
}

export function isStockReactionAction(
  value: Record<string, unknown>,
  ownerId: string,
): value is {
  op: "react";
  chat_id: string;
  message_id: string;
  emoji: string;
  remove: boolean;
  metadata: { user_id?: string };
} {
  const keys = Object.keys(value).sort();
  const expected = ["chat_id", "emoji", "message_id", "metadata", "op", "remove"];
  const metadata = value.metadata;
  return keys.length === expected.length &&
    keys.every((key, index) => key === expected[index]) &&
    value.op === "react" &&
    typeof value.chat_id === "string" &&
    isValidMessageId(value.message_id) &&
    isValidEmoji(value.emoji) &&
    typeof value.remove === "boolean" &&
    isStockScopeMetadata(metadata, ownerId, false);
}

export function isStockThreadCreateAction(
  value: Record<string, unknown>,
  ownerId: string,
): value is StockThreadCreateAction {
  return exactObject(value, ["op", "chat_id", "thread_name", "metadata"]) &&
    value.op === "thread_create" &&
    isValidMessageId(value.chat_id) &&
    isStockThreadName(value.thread_name) &&
    isStockScopeMetadata(value.metadata, ownerId, false);
}

export function isStockThreadRenameAction(
  value: Record<string, unknown>,
  ownerId: string,
): value is StockThreadRenameAction {
  const base = ["op", "chat_id", "message_id", "thread_name", "metadata"];
  const connectorGuard = exactObject(value, [
    ...base,
    "only_if_connector_created",
  ]);
  const currentNameGuard = exactObject(value, [
    ...base,
    "only_if_current_name",
  ]);
  if (!(exactObject(value, base) || connectorGuard || currentNameGuard)) {
    return false;
  }
  return value.op === "thread_rename" &&
    isValidMessageId(value.chat_id) &&
    isValidMessageId(value.message_id) &&
    isStockThreadName(value.thread_name) &&
    isStockScopeMetadata(value.metadata, ownerId, true) &&
    (!connectorGuard || value.only_if_connector_created === true) &&
    (!currentNameGuard || scalarTextWithin(value.only_if_current_name, 120));
}

function isStockThreadName(value: unknown): value is string {
  return scalarTextWithin(value, 100) && value === value.trim();
}

function scalarTextWithin(value: unknown, maximum: number): value is string {
  if (typeof value !== "string") return false;
  const characters = Array.from(value);
  return characters.length > 0 && characters.length <= maximum &&
    characters.every((character) => {
      const code = character.codePointAt(0)!;
      return code < 0xd800 || code > 0xdfff;
    });
}

export function parseOutboundResult(value: string): unknown {
  try {
    return JSON.parse(value) as unknown;
  } catch (error) {
    void error;
    return genericFailure;
  }
}

export function hermesOutboundResultFrame(
  requestId: string,
  result: unknown,
): string {
  return jsonLine({
    type: "outbound_result",
    requestId,
    result: hermesOutboundWireResult(result),
  });
}

function hermesOutboundWireResult(result: unknown): unknown {
  if (!exactObject(result, ["success", "error"]) || result.success !== false) {
    return result;
  }
  const error = result.error;
  return exactObject(error, ["code", "message"]) &&
      error.code === "invalid_action" && error.message === "Action rejected"
    ? { success: false, error: "Action rejected" }
    : result;
}

export function isLegacyOutboundPlaceholder(row: OutboundRequestRow): boolean {
  return row.channel_id === null &&
    row.result_json === JSON.stringify(genericFailure);
}
