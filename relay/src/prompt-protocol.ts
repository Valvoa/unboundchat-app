// SPDX-License-Identifier: MIT
import { isUuid } from "./auth";
import type { GatewayAccess } from "./types";
import type { AppProtocolCapability } from "./app-protocol";

const promptStates = ["open", "submitted", "acknowledged", "response_window_closed", "outdated", "outcome_unknown"] as const;
export type PromptState = typeof promptStates[number];
export type OwnerEvidence = "matching" | "unknown" | "different";
interface PromptOption {
  id: string;
  label: string;
  style?: "primary" | "danger";
}
export interface PromptSnapshot {
  version: 1;
  body: string;
  promptId: string;
  kind: "approval" | "clarify";
  options: PromptOption[];
  state: PromptState;
  ownerEvidence: OwnerEvidence;
  selectedOptionId: string | null;
}
export interface StockPromptAction {
  op: "prompt";
  chat_id: string;
  content: string;
  prompt_kind: "approval" | "clarify";
  prompt_id: string;
  options: PromptOption[];
  reply_to: null;
  metadata: { user_id?: string; thread_id?: string };
  timeout_s?: number;
}
export interface AnswerPromptAction {
  type: "answer_prompt";
  channelId: string;
  answerId: string;
  promptMessageId: string;
  promptId: string;
  optionId: string;
}
export interface StopRunAction {
  type: "stop_run";
  channelId: string;
  clientActionId: string;
}
export interface ControlAdmission extends GatewayAccess {
  deviceId: string;
  deviceGeneration: string;
  capabilityRevision: number;
  acceptedCapabilities: readonly AppProtocolCapability[];
}
export interface PromptAnswerResult {
  protocolVersion: 2;
  type: "prompt_answer_accepted";
  gatewayId: string;
  channelId: string;
  promptMessageId: string;
  promptId: string;
  answerId: string;
  optionId: string;
  state: "submitted";
  bufferId: string;
  eventId: string;
  sequence: number;
}
export interface StopResult {
  protocolVersion: 2;
  type: "stop_requested";
  gatewayId: string;
  channelId: string;
  clientActionId: string;
  state: "requested";
}
export interface PromptResponse {
  prompt_id: string;
  option_id: string;
  prompt_message_id: string;
}
export function exactObject(value: unknown, keys: readonly string[]): value is Record<string, unknown> {
  if (value === null || typeof value !== "object" || Array.isArray(value)) return false;
  const actual = Object.keys(value).sort();
  const expected = [...keys].sort();
  return actual.length === expected.length && actual.every((key, i) => key === expected[i]);
}
export function scalarText(value: unknown, max: number): value is string {
  if (typeof value !== "string") return false;
  const chars = Array.from(value);
  return chars.length > 0 && chars.length <= max && chars.every((c) => {
    const code = c.codePointAt(0)!;
    return code < 0xd800 || code > 0xdfff;
  });
}
function promptId(value: unknown): value is string {
  return typeof value === "string" && /^[0-9a-f]{6}\.[0-9a-f]{8}$/.test(value);
}
function optionId(value: unknown): value is string {
  return typeof value === "string" && /^[A-Za-z0-9_.-]{1,32}$/.test(value);
}
function messageId(value: unknown): value is string {
  return typeof value === "string" && value.length > 0 && value.length <= 200;
}
export function isAnswerPromptAction(value: unknown): value is AnswerPromptAction {
  return exactObject(value, ["type", "channelId", "answerId", "promptMessageId", "promptId", "optionId"]) &&
    value.type === "answer_prompt" && messageId(value.channelId) && isUuid(value.answerId) &&
    messageId(value.promptMessageId) && promptId(value.promptId) && optionId(value.optionId);
}
export function isStopRunAction(value: unknown): value is StopRunAction {
  return exactObject(value, ["type", "channelId", "clientActionId"]) &&
    value.type === "stop_run" && messageId(value.channelId) && isUuid(value.clientActionId);
}
function validPromptOptions(kind: unknown, value: unknown): value is PromptOption[] {
  if (!Array.isArray(value) || value.length < 1 || value.length > 5) return false;
  for (const item of value) {
    if (!(exactObject(item, ["id", "label"]) || exactObject(item, ["id", "label", "style"])) ||
        !optionId(item.id) || !scalarText(item.label, 75) ||
        (Object.hasOwn(item, "style") && item.style !== "primary" && item.style !== "danger")) return false;
  }
  const options = value as PromptOption[];
  const form = (id: string, label: string, style?: string) => ({ id, label, ...(style === undefined ? {} : { style }) });
  const same = (expected: unknown[]) => JSON.stringify(options) === JSON.stringify(expected) ||
    options.every((o, i) => {
      const e = expected[i] as PromptOption | undefined;
      return e !== undefined && o.id === e.id && o.label === e.label && o.style === e.style;
    }) && options.length === expected.length;
  if (kind === "approval") {
    const once = form("once", "Allow Once", "primary");
    const session = form("session", "Allow Session");
    const always = form("always", "Always Allow");
    const deny = form("deny", "Deny", "danger");
    return same([once, deny]) || same([once, session, deny]) || same([once, session, always, deny]) ||
      same([form("once", "Approve Once", "primary"), form("always", "Always Approve"), form("cancel", "Cancel", "danger")]);
  }
  if (kind !== "clarify") return false;
  return options.length >= 2 && options.every((o, i) => o.style === undefined &&
    (i === options.length - 1
      ? o.id === "other" && o.label === "✏️ Other (type your answer)"
      : o.id === `c${i}` && i < 4));
}

/** Stock localizes reserved button labels; the app contract keeps fixed labels.
 * IDs and styles still select the stock approval and clarify forms.
 * Choice text belongs to the agent and must survive unchanged. */
export function canonicalStockPromptOptions(kind: unknown, value: unknown): PromptOption[] | null {
  if (!Array.isArray(value) || value.length < 2 || value.length > 5) return null;
  for (const option of value) {
    if (!(exactObject(option, ["id", "label"]) || exactObject(option, ["id", "label", "style"])) ||
        !optionId(option.id) || !scalarText(option.label, 75) ||
        (Object.hasOwn(option, "style") && option.style !== "primary" && option.style !== "danger")) return null;
  }
  const options = value as PromptOption[];
  const slash = options.some(option => option.id === "cancel");
  const labels: Record<string, string> = slash
    ? { once: "Approve Once", always: "Always Approve", cancel: "Cancel" }
    : { once: "Allow Once", session: "Allow Session", always: "Always Allow", deny: "Deny" };
  const canonical = options.map(option => ({ ...option, label: kind === "clarify"
    ? option.id === "other" ? "✏️ Other (type your answer)" : option.label
    : labels[option.id] ?? option.label }));
  return validPromptOptions(kind, canonical) ? canonical : null;
}
export function isStockPromptAction(value: unknown, ownerId: string): value is StockPromptAction {
  const keys = ["op", "chat_id", "content", "prompt_kind", "prompt_id", "options", "reply_to", "metadata"];
  if (!exactObject(value, keys) && !exactObject(value, [...keys, "timeout_s"])) return false;
  return value.op === "prompt" && messageId(value.chat_id) && scalarText(value.content, 4096) &&
    promptId(value.prompt_id) && canonicalStockPromptOptions(value.prompt_kind, value.options) !== null && value.reply_to === null &&
    isStockScopeMetadata(value.metadata, ownerId, true) &&
    (!Object.hasOwn(value, "timeout_s") || Number.isInteger(value.timeout_s) &&
      (value.timeout_s as number) >= 1 && (value.timeout_s as number) <= 3600);
}

export function isStockScopeMetadata(
  value: unknown,
  ownerId: string,
  allowThread: boolean,
): value is { user_id?: string; thread_id?: string } {
  if (value === null || typeof value !== "object" || Array.isArray(value)) {
    return false;
  }
  const keys = Object.keys(value);
  if (keys.some((key) => key !== "user_id" && key !== "thread_id")) {
    return false;
  }
  const userId = Reflect.get(value, "user_id");
  const threadId = Reflect.get(value, "thread_id");
  return (userId === undefined || userId === ownerId) &&
    (threadId === undefined || allowThread && messageId(threadId));
}
export function validatePromptSnapshot(value: unknown): asserts value is PromptSnapshot {
  if (!exactObject(value, ["version", "body", "promptId", "kind", "options", "state", "ownerEvidence", "selectedOptionId"]) ||
      value.version !== 1 || !scalarText(value.body, 4096) || !promptId(value.promptId) ||
      !validPromptOptions(value.kind, value.options) || !promptStates.includes(value.state as PromptState) ||
      !["matching", "unknown", "different"].includes(value.ownerEvidence as string) ||
      (value.selectedOptionId !== null && !(value.options as PromptOption[]).some((o) => o.id === value.selectedOptionId))) {
    throw new Error("invalid_rich_payload");
  }
}
export function validatePromptResponse(value: unknown): asserts value is PromptResponse {
  if (!exactObject(value, ["prompt_id", "option_id", "prompt_message_id"]) ||
      !promptId(value.prompt_id) || !optionId(value.option_id) || !messageId(value.prompt_message_id)) {
    throw new Error("invalid_rich_payload");
  }
}
export function promptFallback(body: string, kind: "approval" | "clarify", options: readonly PromptOption[]): string {
  let instructions: string;
  if (kind === "clarify") {
    instructions = options.filter((o) => o.id !== "other").map((o, i) => `${i + 1}. ${o.label}`).join("\n") +
      "\nReply with a choice number, or type another answer.";
  } else {
    const slash = options.some((o) => o.id === "cancel");
    const commands: Record<string, string> = slash
      ? { once: "/approve", always: "/always", cancel: "/cancel" }
      : { once: "/approve", session: "/approve session", always: "/approve always", deny: "/deny" };
    instructions = options.map((o) => `${commands[o.id]} — ${o.label}`).join("\n");
  }
  const suffix = `\n\n${instructions}`;
  return Array.from(body).slice(0, 4096 - Array.from(suffix).length).join("") + suffix;
}
