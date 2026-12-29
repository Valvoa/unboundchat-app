// SPDX-License-Identifier: MIT
/** Frozen Phase 1 wire contract. This module does not admit or route work. */
import { isUuid, isGatewayId } from "./operation-protocol";

export const CONVERSATION_THREADS_CAPABILITY = "conversation_threads";
export const MAX_LIVE_CONVERSATIONS_PER_GATEWAY = 256;
export const MAX_KNOWN_CONVERSATION_IDENTITIES_PER_GATEWAY = 4096;
export const MAX_CONVERSATION_MISSED_COUNT_ROWS = 3200;
export const MAX_CONVERSATION_TITLE_SCALARS = 120;
export const DEFAULT_CONVERSATION_PAGE_SIZE = 50;
export const MAX_CONVERSATION_PAGE_SIZE = 100;
export const CONVERSATION_RELAY_MIGRATION = 19;
export const CONVERSATION_DRIFT_SCHEMA = 67;
export const CONVERSATION_NOT_FOUND = "conversation_not_found";
export const CONVERSATION_DELETED = "conversation_deleted";
export const REVISION_CONFLICT = "revision_conflict";
export const IDEMPOTENCY_CONFLICT = "idempotency_conflict";
export const TOPOLOGY_CHANGED = "topology_changed";
export const CONVERSATION_QUOTA_EXCEEDED = "conversation_quota_exceeded";
export const CONVERSATION_IDENTITY_QUOTA_EXCEEDED = "conversation_identity_quota_exceeded";
export const conversationErrorStatuses = {
  "conversation_not_found": 404,
  "conversation_deleted": 410,
  "revision_conflict": 409,
  "idempotency_conflict": 409,
  "topology_changed": 409,
  "conversation_quota_exceeded": 429,
  "conversation_identity_quota_exceeded": 429
} as const;
export const conversationRequiredCapabilities = ["typed_text_actions", "typed_text_events", "history_gaps", "conversation_threads"] as const;
const capabilities = ["typed_text_actions", "typed_text_events", "history_gaps", "conversation_threads", "history_gap_counts", "interactive_prompts", "linked_threads", "live_stop", "long_text", "private_media", "reaction_snapshots", "reply_references", "rich_text_events", "transient_status", "ui_blocks_v1", "ui_blocks_v2", "ui_blocks_v3"];

export interface ConversationAddress {
  "channelId": string;
  "conversationId": string;
}

export interface ConversationDescriptor {
  "channelId": string;
  "conversationId": string;
  "gatewayId": string;
  "threadId": string | null;
  "legacyChannelId": string | null;
  "parentConversationId": string | null;
  "title": string | null;
  "origin": "legacy" | "user" | "agent_thread" | "cron";
  "jobId": string | null;
  "lifecycle": "active" | "deleted";
  "createdAt": number;
  "updatedAt": number;
  "revision": number;
}

export interface SendTextAction {
  "type": "send_text";
  "channelId": string;
  "conversationId": string;
  "clientMessageId": string;
  "text": string;
}

export interface SendReplyAction {
  "type": "send_reply";
  "channelId": string;
  "conversationId": string;
  "clientMessageId": string;
  "text": string;
  "replyToMessageId": string;
}

export interface SendMediaAction {
  "type": "send_media";
  "channelId": string;
  "conversationId": string;
  "clientMessageId": string;
  "mediaActionId": string;
  "mediaId": string;
  "mediaKind": "image" | "video" | "document" | "voice" | "audio";
  "caption": string;
  "replyToMessageId"?: string;
}

export interface StopRunAction {
  "type": "stop_run";
  "channelId": string;
  "conversationId": string;
  "clientActionId": string;
}

export interface AnswerPromptAction {
  "type": "answer_prompt";
  "channelId": string;
  "conversationId": string;
  "answerId": string;
  "promptMessageId": string;
  "promptId": string;
  "optionId": string;
}

export interface MessageAccepted {
  "protocolVersion": 3;
  "gatewayId": string;
  "channelId": string;
  "conversationId": string;
  "type": "message_accepted";
  "messageId": string;
  "bufferId": string;
  "eventId": string;
  "sequence": number;
}

export interface PromptAnswerAccepted {
  "protocolVersion": 3;
  "gatewayId": string;
  "channelId": string;
  "conversationId": string;
  "type": "prompt_answer_accepted";
  "promptMessageId": string;
  "promptId": string;
  "answerId": string;
  "optionId": string;
  "state": "submitted";
  "bufferId": string;
  "eventId": string;
  "sequence": number;
}

export interface StopRequested {
  "protocolVersion": 3;
  "gatewayId": string;
  "channelId": string;
  "conversationId": string;
  "type": "stop_requested";
  "clientActionId": string;
  "state": "requested";
}

export interface PatchConversationRequest {
  "channelId": string;
  "clientActionId": string;
  "expectedRevision": number;
  "title": string | null;
}

export interface DeleteConversationRequest {
  "channelId": string;
  "clientActionId": string;
  "expectedRevision": number;
}

export interface ConversationListPage {
  "protocolVersion": 3;
  "deviceGeneration": string;
  "capabilityRevision": number;
  "topologyRevision": number;
  "conversations": readonly ConversationDescriptor[];
  "nextAfter": number | null;
}

export interface MissedConversationCount {
  "channelId": string;
  "conversationId": string;
  "messageCount": number;
}

export interface HistoryGap {
  "fromExclusive": number;
  "throughCursor": number;
  "reason": "history_unavailable";
  "countsComplete": boolean;
  "missed"?: readonly MissedConversationCount[];
}

export interface DurableEvent {
  "eventId": string;
  "sequence": number;
  "createdAt": number;
  "type": "message_created" | "message_edited";
  "gatewayId": string;
  "channelId": string;
  "conversationId": string;
  "messageId": string;
  "direction": "app_to_hermes" | "hermes_to_app";
  "content": string;
  "metadata": BaseMetadata | RichMetadata | PromptMetadata | MediaMetadata;
  "conversation": ConversationDescriptor;
}

export interface EventPage {
  "protocolVersion": 3;
  "kind": "events" | "empty" | "gap";
  "deviceGeneration": string;
  "events": readonly DurableEvent[];
  "gap"?: HistoryGap;
  "nextCursor": number;
}

export interface AckRequest {
  "throughCursor": number;
  "mediaDispositions"?: readonly MediaDispositionInput[];
}

export interface AckResult {
  "protocolVersion": 3;
  "deviceGeneration": string;
  "throughCursor": number;
  "mediaDispositions"?: readonly MediaDisposition[];
}

export interface MediaDisposition {
  "eventId": string;
  "mediaId": string;
  "disposition": "saved" | "failed";
}

export interface MediaUploadIntent {
  "accountGeneration": string;
  "gatewayGeneration": string;
  "deviceId": string;
  "deviceGeneration": string;
  "channelId": string;
  "conversationId": string;
  "clientMessageId": string;
  "direction": "app_to_hermes";
  "mediaKind": "image" | "video" | "document" | "voice" | "audio";
  "mime": string;
  "filename": string;
  "size": number;
  "declaredSha256": string;
}

export interface MediaActionStatus {
  "protocolVersion": 3;
  "type": "media_action_status";
  "gatewayId": string;
  "mediaActionId": string;
  "mediaId": string | null;
  "state": "in_progress" | "outcome_unknown" | "cleanup_pending" | "retryable" | "ready" | "cancel_pending" | "cancelled" | "committed";
  "uploadIntent": MediaUploadIntent | null;
  "sendIntent": SendMediaAction | null;
  "verifiedSha256": string | null;
  "acceptedResult": MessageAccepted | null;
}

export interface TransientStatus {
  "version": 2;
  "type": "transient_status";
  "channelId": string;
  "conversationId": string;
  "status": "typing" | "working";
  "expiresAt": number;
  "turnId"?: string;
}

export interface TransientStatusClear {
  "version": 2;
  "type": "transient_status_clear";
  "channelId": string;
  "conversationId": string;
}

export interface TransientStatusReset {
  "version": 2;
  "type": "transient_status_reset";
}

export interface TopologyChanged {
  "version": 2;
  "type": "topology_changed";
  "topologyRevision": number;
}

export interface LiveFrame {
  "type": "live";
  "event": TransientStatus | TransientStatusClear | TransientStatusReset | TopologyChanged;
}

export interface DurableFrame {
  "type": "event";
  "event": DurableEvent;
}

export interface DeviceRegistrationRequest {
  "deviceId": string;
}

export interface DeviceRegistration {
  "protocolVersion": 3;
  "deviceId": string;
  "createdAt": number;
  "deviceGeneration": string;
}

export interface CapabilityProfileRequest {
  "deviceGeneration": string;
  "expectedRevision": number;
  "capabilities": readonly string[];
}

export interface CapabilityProfile {
  "protocolVersion": 3;
  "deviceId": string;
  "deviceGeneration": string;
  "capabilityRevision": number;
  "capabilities": readonly string[];
  "changed"?: boolean;
}

export interface ProtocolDescriptor {
  "protocolVersion": 3;
  "capabilities": readonly string[];
  "actions": readonly string[];
  "eventTypes": readonly string[];
}

export interface ScopedQuery {
  "protocolVersion": 3;
  "accept": string;
  "deviceId": string;
  "deviceGeneration": string;
  "capabilityRevision": number;
}

export interface ConversationListQuery {
  "protocolVersion": 3;
  "accept": string;
  "deviceId": string;
  "deviceGeneration": string;
  "capabilityRevision": number;
  "after": number;
  "limit"?: number;
  "topologyRevision"?: number;
}

export interface EventsQuery {
  "protocolVersion": 3;
  "accept": string;
  "deviceId": string;
  "deviceGeneration": string;
  "capabilityRevision": number;
  "after": number;
  "limit"?: number;
}

export interface MediaDownloadQuery {
  "protocolVersion": 3;
  "accept": string;
  "deviceId": string;
  "deviceGeneration": string;
  "capabilityRevision": number;
  "eventId": string;
  "channelId": string;
  "conversationId": string;
}

export interface PreviewReadQuery {
  "protocolVersion": 3;
  "accept": string;
  "deviceId": string;
  "deviceGeneration": string;
  "capabilityRevision": number;
  "cursor": number;
  "eventId": string;
  "channelId": string;
  "conversationId": string;
}

export interface UploadHeaders {
  "x-hermes-channel-id": string;
  "x-hermes-conversation-id": string;
  "x-client-message-id": string;
  "x-media-action-id": string;
  "x-media-kind": "image" | "video" | "document" | "voice" | "audio";
  "content-type": string;
  "content-length": string;
  "x-media-sha256": string;
  "x-media-filename-utf8": string;
}

export interface ConversationError {
  "error": "conversation_not_found" | "conversation_deleted" | "revision_conflict" | "idempotency_conflict" | "topology_changed" | "conversation_quota_exceeded" | "conversation_identity_quota_exceeded";
}

export interface BaseMetadata {
  "version": 1;
  "contentKind": "text";
  "textFormat": "plain";
}

export interface RichMetadata {
  "version": 2;
  "contentKind": "text";
  "textFormat": "plain" | "markdown";
  "replyToMessageId"?: string | null;
  "reactions"?: readonly Reaction[];
}

export interface PromptMetadata {
  "version": 2;
  "contentKind": "prompt";
  "textFormat": "plain";
  "prompt": PromptSnapshot;
}

export interface MediaMetadata {
  "version": 3;
  "contentKind": "media";
  "textFormat": "plain";
  "media": MediaDescriptor;
  "recipient": MediaRecipient;
  "replyToMessageId"?: string | null;
  "reactions"?: readonly Reaction[];
}

export interface Reaction {
  "actor": "hermes";
  "emoji": string;
}

export interface PromptSnapshot {
  /** Encrypted native clarify extension; absent on stock relay cards. */
  "multiSelect"?: boolean;
  "version": 1;
  "body": string;
  "promptId": string;
  "kind": "approval" | "clarify";
  "options": readonly PromptOption[];
  "state": "open" | "submitted" | "acknowledged" | "response_window_closed" | "outdated" | "outcome_unknown";
  "ownerEvidence": "matching" | "unknown" | "different";
  "selectedOptionId": string | null;
}

export interface PromptOption {
  "id": string;
  "label": string;
  "style"?: "primary" | "danger";
}

export interface MediaDescriptor {
  "mediaId": string;
  "kind": "image" | "video" | "document" | "voice" | "audio";
  "mime": string;
  "filename": string;
  "size": number;
  "sha256": string;
}

export interface MediaRecipient {
  "deviceId": string;
  "deviceGeneration": string;
  "capabilityRevisionAtEvent": number;
  "responsibility": "fallback_only" | "media_required";
}

export type MediaDispositionInput = MediaSavedDisposition | MediaFailedDisposition;
export interface MediaSavedDisposition {
  eventId: string; mediaId: string; disposition: "saved"; size: number; sha256: string;
}
export interface MediaFailedDisposition {
  eventId: string; mediaId: string; disposition: "failed"; reason: "user_declined";
}
export type ConversationOrigin = ConversationDescriptor["origin"];
export type ConversationLifecycle = ConversationDescriptor["lifecycle"];
export type ConversationAction = SendTextAction | SendReplyAction | SendMediaAction | StopRunAction | AnswerPromptAction;
export type PatchConversationResult = ConversationDescriptor;
export type DeleteConversationResult = ConversationDescriptor;
export type NativeControlSubmissionState = "submitted" | "requested" | "unconfirmed" | "failed";

const schemas: Record<string, string> = {
  ConversationAddress: "channelId:uuid conversationId:uuid",
  ConversationDescriptor: "channelId:uuid conversationId:uuid gatewayId:gateway threadId:uuid? legacyChannelId:uuid? parentConversationId:uuid? title:title? origin:=legacy|user|agent_thread|cron jobId:id? lifecycle:=active|deleted createdAt:uint updatedAt:uint revision:positive",
  SendTextAction: "type:=send_text channelId:uuid conversationId:uuid clientMessageId:uuid text:text",
  SendReplyAction: "type:=send_reply channelId:uuid conversationId:uuid clientMessageId:uuid text:text replyToMessageId:id",
  SendMediaAction: "type:=send_media channelId:uuid conversationId:uuid clientMessageId:uuid mediaActionId:uuid mediaId:uuid mediaKind:kind caption:caption replyToMessageId~:id",
  StopRunAction: "type:=stop_run channelId:uuid conversationId:uuid clientActionId:uuid",
  AnswerPromptAction: "type:=answer_prompt channelId:uuid conversationId:uuid answerId:uuid promptMessageId:id promptId:promptId optionId:optionId",
  MessageAccepted: "protocolVersion:#3 gatewayId:gateway channelId:uuid conversationId:uuid type:=message_accepted messageId:id bufferId:uuid eventId:uuid sequence:positive",
  PromptAnswerAccepted: "protocolVersion:#3 gatewayId:gateway channelId:uuid conversationId:uuid type:=prompt_answer_accepted promptMessageId:id promptId:promptId answerId:uuid optionId:optionId state:=submitted bufferId:uuid eventId:uuid sequence:positive",
  StopRequested: "protocolVersion:#3 gatewayId:gateway channelId:uuid conversationId:uuid type:=stop_requested clientActionId:uuid state:=requested",
  PatchConversationRequest: "channelId:uuid clientActionId:uuid expectedRevision:positive title:title?",
  DeleteConversationRequest: "channelId:uuid clientActionId:uuid expectedRevision:positive",
  ConversationListPage: "protocolVersion:#3 deviceGeneration:uuid capabilityRevision:uint topologyRevision:uint conversations:[ConversationDescriptor] nextAfter:uint?",
  MissedConversationCount: "channelId:uuid conversationId:uuid messageCount:positive",
  HistoryGap: "fromExclusive:uint throughCursor:positive reason:=history_unavailable countsComplete:bool missed~:[MissedConversationCount]",
  DurableEvent: "eventId:uuid sequence:positive createdAt:uint type:=message_created|message_edited gatewayId:gateway channelId:uuid conversationId:uuid messageId:id direction:=app_to_hermes|hermes_to_app content:content metadata:Metadata conversation:ConversationDescriptor",
  EventPage: "protocolVersion:#3 kind:=events|empty|gap deviceGeneration:uuid events:[DurableEvent] gap~:HistoryGap nextCursor:uint",
  AckRequest: "throughCursor:uint mediaDispositions~:[MediaDispositionInput]",
  AckResult: "protocolVersion:#3 deviceGeneration:uuid throughCursor:uint mediaDispositions~:[MediaDisposition]",
  MediaSavedDisposition: "eventId:uuid mediaId:uuid disposition:=saved size:size sha256:hash",
  MediaFailedDisposition: "eventId:uuid mediaId:uuid disposition:=failed reason:=user_declined",
  MediaDisposition: "eventId:uuid mediaId:uuid disposition:=saved|failed",
  MediaUploadIntent: "accountGeneration:uuid gatewayGeneration:uuid deviceId:uuid deviceGeneration:uuid channelId:uuid conversationId:uuid clientMessageId:uuid direction:=app_to_hermes mediaKind:kind mime:mime filename:filename size:size declaredSha256:hash",
  MediaActionStatus: "protocolVersion:#3 type:=media_action_status gatewayId:gateway mediaActionId:uuid mediaId:uuid? state:=in_progress|outcome_unknown|cleanup_pending|retryable|ready|cancel_pending|cancelled|committed uploadIntent:MediaUploadIntent? sendIntent:SendMediaAction? verifiedSha256:hash? acceptedResult:MessageAccepted?",
  TransientStatus: "version:#2 type:=transient_status channelId:uuid conversationId:uuid status:=typing|working expiresAt:uint turnId~:turnId",
  TransientStatusClear: "version:#2 type:=transient_status_clear channelId:uuid conversationId:uuid",
  TransientStatusReset: "version:#2 type:=transient_status_reset",
  TopologyChanged: "version:#2 type:=topology_changed topologyRevision:uint",
  LiveFrame: "type:=live event:LiveEvent",
  DurableFrame: "type:=event event:DurableEvent",
  DeviceRegistrationRequest: "deviceId:uuid",
  DeviceRegistration: "protocolVersion:#3 deviceId:uuid createdAt:uint deviceGeneration:uuid",
  CapabilityProfileRequest: "deviceGeneration:uuid expectedRevision:uint capabilities:capabilities",
  CapabilityProfile: "protocolVersion:#3 deviceId:uuid deviceGeneration:uuid capabilityRevision:uint capabilities:capabilities changed~:bool",
  ProtocolDescriptor: "protocolVersion:#3 capabilities:capabilities actions:actions eventTypes:eventTypes",
  ScopedQuery: "protocolVersion:#3 accept:offer deviceId:uuid deviceGeneration:uuid capabilityRevision:uint",
  ConversationListQuery: "protocolVersion:#3 accept:offer deviceId:uuid deviceGeneration:uuid capabilityRevision:uint after:uint limit~:limit topologyRevision~:uint",
  EventsQuery: "protocolVersion:#3 accept:offer deviceId:uuid deviceGeneration:uuid capabilityRevision:uint after:uint limit~:limit",
  MediaDownloadQuery: "protocolVersion:#3 accept:offer deviceId:uuid deviceGeneration:uuid capabilityRevision:uint eventId:uuid channelId:uuid conversationId:uuid",
  PreviewReadQuery: "protocolVersion:#3 accept:offer deviceId:uuid deviceGeneration:uuid capabilityRevision:uint cursor:positive eventId:uuid channelId:uuid conversationId:uuid",
  UploadHeaders: "x-hermes-channel-id:uuid x-hermes-conversation-id:uuid x-client-message-id:uuid x-media-action-id:uuid x-media-kind:kind content-type:mime content-length:decimalSize x-media-sha256:hash x-media-filename-utf8:base64url",
  ConversationError: "error:=conversation_not_found|conversation_deleted|revision_conflict|idempotency_conflict|topology_changed|conversation_quota_exceeded|conversation_identity_quota_exceeded",
  BaseMetadata: "version:#1 contentKind:=text textFormat:=plain",
  RichMetadata: "version:#2 contentKind:=text textFormat:=plain|markdown replyToMessageId~:id? reactions~:[Reaction]",
  PromptMetadata: "version:#2 contentKind:=prompt textFormat:=plain prompt:PromptSnapshot",
  MediaMetadata: "version:#3 contentKind:=media textFormat:=plain media:MediaDescriptor recipient:MediaRecipient replyToMessageId~:id? reactions~:[Reaction]",
  Reaction: "actor:=hermes emoji:emoji",
  PromptSnapshot: "multiSelect~:bool version:#1 body:text promptId:promptId kind:=approval|clarify options:[PromptOption] state:=open|submitted|acknowledged|response_window_closed|outdated|outcome_unknown ownerEvidence:=matching|unknown|different selectedOptionId:optionId?",
  PromptOption: "id:optionId label:label style~:=primary|danger",
  MediaDescriptor: "mediaId:uuid kind:kind mime:mime filename:filename size:size sha256:hash",
  MediaRecipient: "deviceId:uuid deviceGeneration:uuid capabilityRevisionAtEvent:uint responsibility:=fallback_only|media_required",
};
type ObjectValue = Record<string, unknown>;
function object(value: unknown): value is ObjectValue {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}
function scalar(value: unknown, max: number, min = 1): value is string {
  if (typeof value !== "string") return false;
  const chars = Array.from(value);
  return chars.length >= min && chars.length <= max && chars.every(c => {
    const point = c.codePointAt(0)!;
    return point < 0xd800 || point > 0xdfff;
  });
}
/** An opaque live turn ID, bounded in UTF-16 code units. */
export function isTurnId(value: unknown): value is string {
  return typeof value === "string" && value.length <= 200 && scalar(value, 200);
}
function matches(value: unknown, pattern: RegExp): boolean {
  return typeof value === "string" && pattern.test(value);
}
function integer(value: unknown, min = 0, max = Number.MAX_SAFE_INTEGER): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= min && value <= max;
}
function uniqueNames(value: unknown, allowed: readonly string[]): value is string[] {
  return Array.isArray(value) && value.length <= 32 &&
    value.every(v => typeof v === "string" && allowed.includes(v)) &&
    new Set(value).size === value.length;
}
function ruleValid(rule: string, value: unknown): boolean {
  if (rule.endsWith("?")) return value === null || ruleValid(rule.slice(0, -1), value);
  if (rule.startsWith("[")) return Array.isArray(value) && value.length <= 4096 &&
    value.every(v => ruleValid(rule.slice(1, -1), v));
  if (rule.startsWith("=")) return rule.slice(1).split("|").includes(value as string);
  if (rule.startsWith("#")) return value === Number(rule.slice(1));
  switch (rule) {
    case "uuid": return isUuid(value);
    case "gateway": return typeof value === "string" && isGatewayId(value);
    case "title": return scalar(value, MAX_CONVERSATION_TITLE_SCALARS);
    case "id": return scalar(value, 200);
    case "turnId": return isTurnId(value);
    case "text": return scalar(value, 4096);
    case "caption": return scalar(value, 4096, 0);
    case "content": return scalar(value, 10000, 0) && (value as string).length <= 10000 && new TextEncoder().encode(value as string).length <= 32768;
    case "label": return scalar(value, 75);
    case "emoji": return scalar(value, 32) && new TextEncoder().encode(value as string).length <= 128;
    case "uint": return integer(value);
    case "positive": return integer(value, 1);
    case "size": return integer(value, 1, 25 * 1024 * 1024);
    case "limit": return integer(value, 1, 100);
    case "bool": return typeof value === "boolean";
    case "hash": return matches(value, /^[0-9a-f]{64}$/);
    case "promptId": return matches(value, /^[0-9a-f]{6}\.[0-9a-f]{8}$/);
    case "optionId": return matches(value, /^[A-Za-z0-9_.-]{1,32}$/);
    case "mime": return matches(value, /^[a-z0-9!#$&^_.+-]+\/[a-z0-9!#$&^_.+-]+$/) && (value as string).length <= 127;
    case "filename": return scalar(value, 255) && !/[\x00-\x1f\x7f/\\]/.test(value as string) && new TextEncoder().encode(value as string).length <= 1024;
    case "base64url": return matches(value, /^[A-Za-z0-9_-]+$/) && (value as string).length <= 1366;
    case "decimalSize": return matches(value, /^[1-9][0-9]*$/) && integer(Number(value), 1, 25 * 1024 * 1024);
    case "kind": return ["image", "video", "document", "voice", "audio"].includes(value as string);
    case "capabilities": return uniqueNames(value, capabilities);
    case "actions": return uniqueNames(value, ["send_text", "send_reply", "send_media", "stop_run", "answer_prompt"]);
    case "eventTypes": return uniqueNames(value, ["message_created", "message_edited"]);
    case "offer": return typeof value === "string" && value.length <= 4096 &&
      uniqueNames(value.split(","), capabilities) && conversationRequiredCapabilities.every(c => value.split(",").includes(c));
    case "MediaDispositionInput": return ["MediaSavedDisposition", "MediaFailedDisposition"].some(n => isV3Contract(n, value));
    case "Metadata": return ["BaseMetadata", "RichMetadata", "PromptMetadata", "MediaMetadata"].some(n => isV3Contract(n, value));
    case "LiveEvent": return ["TransientStatus", "TransientStatusClear", "TransientStatusReset", "TopologyChanged"].some(n => isV3Contract(n, value));
    default: return isV3Contract(rule, value);
  }
}
/** Strict JSON validator; authority and current lifecycle checks belong to admission. */
export function isV3Contract(name: string, value: unknown): boolean {
  const schema = schemas[name];
  if (!schema || !object(value)) return false;
  const fields = schema.split(" ").map(field => {
    const colon = field.indexOf(":");
    const key = field.slice(0, colon);
    return { key: key.replace(/~$/, ""), optional: key.endsWith("~"), rule: field.slice(colon + 1) };
  });
  if (Object.keys(value).some(key => !fields.some(f => f.key === key))) return false;
  if (!fields.every(f => Object.hasOwn(value, f.key) ? ruleValid(f.rule, value[f.key]) : f.optional)) return false;
  return relationsValid(name, value);
}
function relationsValid(name: string, v: ObjectValue): boolean {
  switch (name) {
    case "ConversationDescriptor":
      return (v.updatedAt as number) >= (v.createdAt as number) &&
        (v.lifecycle !== "deleted" || v.title === null && v.jobId === null) &&
        (v.legacyChannelId === null ? v.threadId === v.conversationId : v.legacyChannelId === v.conversationId) &&
        (v.threadId !== null || v.legacyChannelId === v.channelId) &&
        (v.origin !== "legacy" || v.legacyChannelId !== null);
    case "ConversationListPage": return (v.conversations as unknown[]).length <= 100 &&
      new Set((v.conversations as ConversationDescriptor[]).map(d => d.conversationId)).size === (v.conversations as unknown[]).length;
    case "ConversationListQuery": return v.after === 0 || Object.hasOwn(v, "topologyRevision");
    case "HistoryGap": return (v.throughCursor as number) > (v.fromExclusive as number) &&
      (v.countsComplete === true || !Object.hasOwn(v, "missed")) &&
      (!Object.hasOwn(v, "missed") || (v.missed as unknown[]).length <= MAX_CONVERSATION_MISSED_COUNT_ROWS);
    case "EventPage": {
      const events = v.events as DurableEvent[];
      if (v.kind === "gap") return events.length === 0 && object(v.gap) && v.nextCursor === v.gap.throughCursor;
      if (Object.hasOwn(v, "gap")) return false;
      return v.kind === "empty" ? events.length === 0 : events.length > 0 &&
        events.every((e, i) => i === 0 || e.sequence === events[i - 1]!.sequence + 1) && v.nextCursor === events.at(-1)!.sequence;
    }
    case "DurableEvent": {
      const d = v.conversation as ConversationDescriptor;
      return v.channelId === d.channelId && v.conversationId === d.conversationId && v.gatewayId === d.gatewayId;
    }
    case "MediaActionStatus": {
      const u = v.uploadIntent as MediaUploadIntent | null, send = v.sendIntent as SendMediaAction | null;
      const accepted = v.acceptedResult as MessageAccepted | null;
      return (v.state !== "committed" || accepted !== null && send !== null && u !== null) &&
        (v.state === "committed" || accepted === null) &&
        (!send || send.mediaActionId === v.mediaActionId && send.mediaId === v.mediaId) &&
        (!u || !send || u.channelId === send.channelId && u.conversationId === send.conversationId && u.clientMessageId === send.clientMessageId && u.mediaKind === send.mediaKind) &&
        (!accepted || !send || accepted.channelId === send.channelId && accepted.conversationId === send.conversationId && accepted.messageId === send.clientMessageId && accepted.gatewayId === v.gatewayId) &&
        (!u || v.verifiedSha256 === null || v.verifiedSha256 === u.declaredSha256);
    }
    case "AckRequest": case "AckResult": return !Object.hasOwn(v, "mediaDispositions") || (v.mediaDispositions as unknown[]).length > 0;
    case "RichMetadata": case "MediaMetadata": return !Object.hasOwn(v, "reactions") || (v.reactions as Reaction[]).length <= 32 && (v.reactions as Reaction[]).every((r, i, a) => i === 0 || a[i - 1]!.emoji < r.emoji);
    case "PromptSnapshot": {
      const options = v.options as PromptOption[];
      if (options.length < (v.kind === "clarify" && Object.hasOwn(v, "multiSelect") ? 1 : 2) || options.length > 5 || new Set(options.map(o => o.id)).size !== options.length ||
        v.selectedOptionId !== null && !options.some(o => o.id === v.selectedOptionId)) return false;
      if (v.kind === "clarify") return options.every((o, i) => !Object.hasOwn(o, "style") &&
        (i === options.length - 1 ? o.id === "other" && o.label === "✏️ Other (type your answer)" : o.id === `c${i}` && i < 4));
      if (Object.hasOwn(v, "multiSelect")) return false;
      // Native control owns the available IDs. Stock may translate labels and
      // independently restrict either grant scope; labels remain bounded by
      // PromptOption's scalar-text rule above.
      if (options.length <= 4 && ["once", "deny"].every(id => options.some(o => o.id === id)) &&
        options.every(o => ["once", "session", "always", "deny"].includes(o.id) &&
          o.style === (o.id === "once" ? "primary" : o.id === "deny" ? "danger" : undefined))) return true;
      const variants = [
        [["once", "Approve Once", "primary"], ["always", "Always Approve"], ["cancel", "Cancel", "danger"]],
      ];
      return variants.some(a => a.length === options.length && a.every((o, i) => o[0] === options[i]!.id && o[1] === options[i]!.label && o[2] === options[i]!.style));
    }
    case "ProtocolDescriptor": {
      const c = v.capabilities as string[], a = v.actions as string[];
      return conversationRequiredCapabilities.every(n => c.includes(n)) && a.includes("send_text") &&
        ["message_created", "message_edited"].every(n => (v.eventTypes as string[]).includes(n)) &&
        [["send_reply", "reply_references"], ["send_media", "private_media"], ["answer_prompt", "interactive_prompts"], ["stop_run", "live_stop"]].every(([action, capability]) => a.includes(action!) === c.includes(capability!));
    }
    default: return true;
  }
}

export function isConversationAddress(value: unknown): value is ConversationAddress {
  return isV3Contract("ConversationAddress", value);
}

export function isConversationDescriptor(value: unknown): value is ConversationDescriptor {
  return isV3Contract("ConversationDescriptor", value);
}

export function isSendTextAction(value: unknown): value is SendTextAction {
  return isV3Contract("SendTextAction", value);
}

export function isSendReplyAction(value: unknown): value is SendReplyAction {
  return isV3Contract("SendReplyAction", value);
}

export function isSendMediaAction(value: unknown): value is SendMediaAction {
  return isV3Contract("SendMediaAction", value);
}

export function isStopRunAction(value: unknown): value is StopRunAction {
  return isV3Contract("StopRunAction", value);
}

export function isAnswerPromptAction(value: unknown): value is AnswerPromptAction {
  return isV3Contract("AnswerPromptAction", value);
}

export function isMessageAccepted(value: unknown): value is MessageAccepted {
  return isV3Contract("MessageAccepted", value);
}

export function isPromptAnswerAccepted(value: unknown): value is PromptAnswerAccepted {
  return isV3Contract("PromptAnswerAccepted", value);
}

export function isStopRequested(value: unknown): value is StopRequested {
  return isV3Contract("StopRequested", value);
}

export function isPatchConversationRequest(value: unknown): value is PatchConversationRequest {
  return isV3Contract("PatchConversationRequest", value);
}

export function isDeleteConversationRequest(value: unknown): value is DeleteConversationRequest {
  return isV3Contract("DeleteConversationRequest", value);
}

export function isConversationListPage(value: unknown): value is ConversationListPage {
  return isV3Contract("ConversationListPage", value);
}

export function isMissedConversationCount(value: unknown): value is MissedConversationCount {
  return isV3Contract("MissedConversationCount", value);
}

export function isHistoryGap(value: unknown): value is HistoryGap {
  return isV3Contract("HistoryGap", value);
}

export function isDurableEvent(value: unknown): value is DurableEvent {
  return isV3Contract("DurableEvent", value);
}

export function isEventPage(value: unknown): value is EventPage {
  return isV3Contract("EventPage", value);
}

export function isAckRequest(value: unknown): value is AckRequest {
  return isV3Contract("AckRequest", value);
}

export function isAckResult(value: unknown): value is AckResult {
  return isV3Contract("AckResult", value);
}

export function isMediaDisposition(value: unknown): value is MediaDisposition {
  return isV3Contract("MediaDisposition", value);
}

export function isMediaUploadIntent(value: unknown): value is MediaUploadIntent {
  return isV3Contract("MediaUploadIntent", value);
}

export function isMediaActionStatus(value: unknown): value is MediaActionStatus {
  return isV3Contract("MediaActionStatus", value);
}

export function isTransientStatus(value: unknown): value is TransientStatus {
  return isV3Contract("TransientStatus", value);
}

export function isTransientStatusClear(value: unknown): value is TransientStatusClear {
  return isV3Contract("TransientStatusClear", value);
}

export function isTransientStatusReset(value: unknown): value is TransientStatusReset {
  return isV3Contract("TransientStatusReset", value);
}

export function isTopologyChanged(value: unknown): value is TopologyChanged {
  return isV3Contract("TopologyChanged", value);
}

export function isLiveFrame(value: unknown): value is LiveFrame {
  return isV3Contract("LiveFrame", value);
}

export function isDurableFrame(value: unknown): value is DurableFrame {
  return isV3Contract("DurableFrame", value);
}

export function isDeviceRegistrationRequest(value: unknown): value is DeviceRegistrationRequest {
  return isV3Contract("DeviceRegistrationRequest", value);
}

export function isDeviceRegistration(value: unknown): value is DeviceRegistration {
  return isV3Contract("DeviceRegistration", value);
}

export function isCapabilityProfileRequest(value: unknown): value is CapabilityProfileRequest {
  return isV3Contract("CapabilityProfileRequest", value);
}

export function isCapabilityProfile(value: unknown): value is CapabilityProfile {
  return isV3Contract("CapabilityProfile", value);
}

export function isProtocolDescriptor(value: unknown): value is ProtocolDescriptor {
  return isV3Contract("ProtocolDescriptor", value);
}

export function isScopedQuery(value: unknown): value is ScopedQuery {
  return isV3Contract("ScopedQuery", value);
}

export function isConversationListQuery(value: unknown): value is ConversationListQuery {
  return isV3Contract("ConversationListQuery", value);
}

export function isEventsQuery(value: unknown): value is EventsQuery {
  return isV3Contract("EventsQuery", value);
}

export function isMediaDownloadQuery(value: unknown): value is MediaDownloadQuery {
  return isV3Contract("MediaDownloadQuery", value);
}

export function isPreviewReadQuery(value: unknown): value is PreviewReadQuery {
  return isV3Contract("PreviewReadQuery", value);
}

export function isUploadHeaders(value: unknown): value is UploadHeaders {
  return isV3Contract("UploadHeaders", value);
}

export function isConversationError(value: unknown): value is ConversationError {
  return isV3Contract("ConversationError", value);
}

export function isBaseMetadata(value: unknown): value is BaseMetadata {
  return isV3Contract("BaseMetadata", value);
}

export function isRichMetadata(value: unknown): value is RichMetadata {
  return isV3Contract("RichMetadata", value);
}

export function isPromptMetadata(value: unknown): value is PromptMetadata {
  return isV3Contract("PromptMetadata", value);
}

export function isMediaMetadata(value: unknown): value is MediaMetadata {
  return isV3Contract("MediaMetadata", value);
}

export function isReaction(value: unknown): value is Reaction {
  return isV3Contract("Reaction", value);
}

export function isPromptSnapshot(value: unknown): value is PromptSnapshot {
  return isV3Contract("PromptSnapshot", value);
}

export function isPromptOption(value: unknown): value is PromptOption {
  return isV3Contract("PromptOption", value);
}

export function isMediaDescriptor(value: unknown): value is MediaDescriptor {
  return isV3Contract("MediaDescriptor", value);
}

export function isMediaRecipient(value: unknown): value is MediaRecipient {
  return isV3Contract("MediaRecipient", value);
}

export function isConversationAction(value: unknown): value is ConversationAction {
  return [isSendTextAction, isSendReplyAction, isSendMediaAction, isStopRunAction, isAnswerPromptAction].some(check => check(value));
}
