// SPDX-License-Identifier: MIT
import {
  type AlarmPlan,
  type AlarmFamily,
} from "../gateway-alarm-evidence";
import {
  MAX_CHANNEL_NAME_LENGTH,
  MIN_PUSH_TOKEN_BYTES,
  MAX_PUSH_TOKEN_BYTES,
  MAX_CLIENT_MESSAGE_ID_LENGTH,
  MAX_APP_RESPONSE_BYTES,
} from "../limits";
import {
  parseWebPushTarget,
} from "../webpush-endpoint";
import {
  type GatewayAccess,
  type GatewayInitialization,
  type AppEvent,
  type EventPage,
  type EventPageV2,
} from "../types";
import {
  isGatewayId,
  MAX_MESSAGE_LENGTH,
  MAX_FRAME_BYTES,
  jsonLine,
} from "../protocol";
import {
  type TerminalGatewayProof,
  type TerminalCleanupInput,
  type TerminalMediaAbsenceProof,
} from "../terminal-account-purge";
import {
  validMediaAbsenceAuthority,
} from "../media-inventory-qualification";
import {
  type ActivationFence,
} from "../relay-account";
import {
  type PushRetryFloor,
} from "../push";
import {
  isSaneHealthInteger,
} from "../operation-health";
import {
  type DevicePushPayload,
  type MetaRow,
  type GatewayTombstone,
  type OperationHealthStoredRange,
} from "./rows";

const PUSH_MAXIMUM_BACKOFF_MS = 5 * 60_000;
export const MAX_PROMPT_DELIVERY_CONNECTIONS = 8;
export function minimumAlarmDue(
  plan: AlarmPlan,
  families: readonly AlarmFamily[],
): number | null {
  let due: number | null = null;
  for (const family of families) {
    const candidate = plan[family].due;
    if (candidate !== null && (due === null || candidate < due)) due = candidate;
  }
  return due;
}

export function validateDisplayName(value: unknown): string {
  if (typeof value !== "string") throw new Error("invalid_channel");
  const trimmed = value.trim();
  if (trimmed.length < 1 || trimmed.length > MAX_CHANNEL_NAME_LENGTH) {
    throw new Error("invalid_channel");
  }
  return trimmed;
}

export function validatePushProvider(value: unknown): "fcm" | "apns" | "unifiedpush" {
  if (value !== "fcm" && value !== "apns" && value !== "unifiedpush") {
    throw new Error("invalid_push_token");
  }
  return value;
}

export function validatePushToken(provider: "fcm" | "apns" | "unifiedpush", value: unknown): void {
  if (typeof value !== "string") throw new Error("invalid_push_token");
  if (provider === "unifiedpush") {
    try { parseWebPushTarget(value); } catch (error) { throw new Error("invalid_push_token", { cause: error }); }
    return;
  }
  const bytes = new TextEncoder().encode(value).byteLength;
  if (bytes < MIN_PUSH_TOKEN_BYTES || bytes > MAX_PUSH_TOKEN_BYTES) {
    throw new Error("invalid_push_token");
  }
  if (provider === "apns") {
    if (value.length % 2 !== 0 || !/^[0-9a-f]+$/i.test(value)) {
      throw new Error("invalid_push_token");
    }
    return;
  }
  if (!/^[\x21-\x7e]+$/.test(value)) throw new Error("invalid_push_token");
}

export function isExactPushPayload(value: unknown): value is DevicePushPayload {
  if (value === null || typeof value !== "object" || Array.isArray(value)) return false;
  const keys = Object.keys(value);
  const provider = Reflect.get(value, "provider");
  if (typeof Reflect.get(value, "token") !== "string" ||
      !keys.includes("provider") || !keys.includes("token")) return false;
  if (keys.length === 2) return provider === "fcm" || provider === "apns" || provider === "unifiedpush";
  return provider === "apns" && keys.length === 4 && keys.includes("environment") && keys.includes("topic") &&
    (Reflect.get(value, "environment") === "sandbox" || Reflect.get(value, "environment") === "production") &&
    typeof Reflect.get(value, "topic") === "string" && /^[A-Za-z0-9][A-Za-z0-9.-]{0,199}$/.test(Reflect.get(value, "topic"));
}

export function isOpaqueUuid(value: unknown): value is string {
  return (
    typeof value === "string" &&
    /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(
      value,
    )
  );
}

export function isUuidLike(value: unknown): value is string {
  return isOpaqueUuid(value);
}

export function sameAccess(meta: MetaRow, access: GatewayAccess): boolean {
  return (
    meta.account_id === access.accountId &&
    meta.account_generation === access.accountGeneration &&
    meta.gateway_id === access.gatewayId &&
    meta.gateway_generation === access.gatewayGeneration
  );
}

export function validGatewayAccess(access: GatewayAccess): boolean {
  return isOpaqueUuid(access.accountId) &&
    isOpaqueUuid(access.accountGeneration) &&
    isGatewayId(access.gatewayId) &&
    isOpaqueUuid(access.gatewayGeneration);
}

export function gatewayTombstoneMatches(
  tombstone: GatewayTombstone,
  access: GatewayAccess,
): boolean {
  if (tombstone.gatewayId !== access.gatewayId ||
      tombstone.gatewayGeneration !== access.gatewayGeneration) {
    return false;
  }
  if (tombstone.accountId === null || tombstone.accountGeneration === null) {
    return true;
  }
  return tombstone.accountId === access.accountId &&
    tombstone.accountGeneration === access.accountGeneration;
}

export function gatewayTombstoneOutcome(
  tombstone: GatewayTombstone,
  access: GatewayAccess,
  operationId: string,
): TerminalGatewayProof["outcome"] {
  if (!gatewayTombstoneMatches(tombstone, access)) return "MISMATCH";
  if (tombstone.accountId === null || tombstone.accountGeneration === null) {
    return "UNQUALIFIED";
  }
  void operationId;
  return "VERIFIED";
}

export function gatewayTerminalProof(
  input: GatewayAccess & TerminalCleanupInput,
  outcome: TerminalGatewayProof["outcome"],
  payloadAbsent: boolean,
  mediaAbsence: TerminalMediaAbsenceProof | null,
): TerminalGatewayProof {
  return {
    childProofVersion: 1,
    proofKind: "gateway_payload",
    accountId: input.accountId,
    accountGeneration: input.accountGeneration,
    gatewayId: input.gatewayId,
    gatewayGeneration: input.gatewayGeneration,
    operationId: input.operationId,
    currentOperationId: input.operationId,
    originalCleanupOperationId: input.operationId,
    outcome,
    payloadAbsent,
    mediaAbsence,
  };
}

export function gatewayTerminalProofFromTombstone(
  input: GatewayAccess & TerminalCleanupInput,
  outcome: TerminalGatewayProof["outcome"],
  tombstone: GatewayTombstone,
): TerminalGatewayProof {
  const stored = tombstone.terminalProof;
  if (outcome !== "VERIFIED" || stored === null ||
      stored.outcome !== "VERIFIED" || !stored.payloadAbsent ||
      stored.mediaAbsence === null ||
      stored.accountId !== input.accountId ||
      stored.accountGeneration !== input.accountGeneration ||
      stored.gatewayId !== input.gatewayId ||
      stored.gatewayGeneration !== input.gatewayGeneration) {
    return gatewayTerminalProof(input, outcome === "MISMATCH" ? "MISMATCH" : "UNQUALIFIED", false, null);
  }
  return {
    ...stored,
    operationId: input.operationId,
    currentOperationId: input.operationId,
    originalCleanupOperationId: stored.originalCleanupOperationId,
  };
}

export function parseStoredTerminalGatewayProof(
  value: string | null,
): TerminalGatewayProof | null {
  if (value === null) return null;
  try {
    const proof = JSON.parse(value) as Partial<TerminalGatewayProof>;
    if (proof.childProofVersion !== 1 || proof.proofKind !== "gateway_payload" ||
        proof.outcome !== "VERIFIED" || proof.payloadAbsent !== true ||
        !validMediaAbsenceAuthority(proof.mediaAbsence) ||
        !isUuidLike(proof.accountId) || !isUuidLike(proof.accountGeneration) ||
        !isGatewayId(proof.gatewayId ?? "") || !isUuidLike(proof.gatewayGeneration) ||
        !isUuidLike(proof.originalCleanupOperationId)) return null;
    return proof as TerminalGatewayProof;
  } catch (error) {
    void error;
    return null;
  }
}

export function sameActivation(meta: MetaRow, input: ActivationFence): boolean {
  return sameAccess(meta, input) && meta.activation_id === input.activationId;
}

export function initializationErrors(input: GatewayInitialization): string[] {
  const errors: string[] = [];
  if (!isUuidLike(input.accountId)) errors.push("account_id");
  if (!isUuidLike(input.accountGeneration)) errors.push("account_generation");
  if (!isGatewayId(input.gatewayId)) errors.push("gateway_id");
  if (!isUuidLike(input.gatewayGeneration)) errors.push("gateway_generation");
  if (!isUuidLike(input.activationId)) errors.push("activation_id");
  if (typeof input.secret !== "string" || input.secret.length < 20) {
    errors.push("secret");
  }
  if (typeof input.deliveryKey !== "string" || input.deliveryKey.length < 20) {
    errors.push("delivery_key");
  }
  if (typeof input.tenant !== "string" || input.tenant.length < 10) {
    errors.push("tenant");
  }
  if (typeof input.ownerId !== "string" || input.ownerId.length < 1) {
    errors.push("owner_id");
  }
  return errors;
}

export function isValidMessageContent(value: unknown): value is string {
  if (typeof value !== "string") return false;
  let characters = 0;
  for (const character of value) {
    void character;
    characters += 1;
    if (characters > MAX_MESSAGE_LENGTH) return false;
  }
  return characters > 0;
}

export function isValidMessageId(value: unknown): value is string {
  return typeof value === "string" &&
    value.length >= 1 && value.length <= MAX_CLIENT_MESSAGE_ID_LENGTH;
}

export function promptDeliveryConnections(value: string): string[] {
  let parsed: unknown;
  try {
    parsed = JSON.parse(value);
  } catch (error) {
    void error;
    throw new Error("retained_content_unavailable");
  }
  if (!Array.isArray(parsed) || parsed.length > MAX_PROMPT_DELIVERY_CONNECTIONS ||
      parsed.some((nonce) => !isOpaqueUuid(nonce)) || new Set(parsed).size !== parsed.length) {
    throw new Error("retained_content_unavailable");
  }
  return parsed as string[];
}

export function isPromptOutboundRejection(error: unknown): boolean {
  return error instanceof Error && [
    "app_event_quota_exceeded",
    "undelivered_byte_quota_exceeded",
    "outbound_temporarily_unavailable",
    "channel_not_found",
    "stale_connection",
    "account_access_denied",
  ].includes(error.message);
}

export function urlPath(value: string): string {
  return new URL(value).pathname;
}

export function frameByteLength(message: string | ArrayBuffer): number {
  if (message instanceof ArrayBuffer) return message.byteLength;
  if (message.length > MAX_FRAME_BYTES) return MAX_FRAME_BYTES + 1;
  return new TextEncoder().encode(message).byteLength;
}

export function boundedAppJsonLine(value: unknown): string {
  const line = jsonLine(value);
  if (new TextEncoder().encode(line).byteLength > MAX_APP_RESPONSE_BYTES) {
    throw new Error("app_response_too_large");
  }
  return line;
}

export function boundedLegacyEventPage(
  events: AppEvent[],
  afterCursor: number,
): EventPage {
  let accepted: AppEvent[] = [];
  for (let length = 1; length <= events.length; length += 1) {
    const candidate = events.slice(0, length);
    const page = {
      events: candidate,
      nextCursor: candidate.at(-1)?.sequence ?? afterCursor,
    };
    if (
      new TextEncoder().encode(JSON.stringify(page)).byteLength >
        MAX_APP_RESPONSE_BYTES
    ) break;
    accepted = candidate;
  }
  if (events.length > 0 && accepted.length === 0) {
    throw new Error("app_response_too_large");
  }
  return {
    events: accepted,
    nextCursor: accepted.at(-1)?.sequence ?? afterCursor,
  };
}

export function boundedV2EventPage(
  page: Extract<EventPageV2, { kind: "events" }>,
): Extract<EventPageV2, { kind: "events" }> {
  let accepted: typeof page.events = [page.events[0]];
  for (let length = 1; length <= page.events.length; length += 1) {
    const candidate = page.events.slice(0, length) as typeof page.events;
    const response = {
      ...page,
      events: candidate,
      nextCursor: candidate.at(-1)!.sequence,
    };
    if (
      new TextEncoder().encode(JSON.stringify(response)).byteLength >
        MAX_APP_RESPONSE_BYTES
    ) break;
    accepted = candidate;
  }
  const response = {
    ...page,
    events: accepted,
    nextCursor: accepted.at(-1)!.sequence,
  };
  if (
    new TextEncoder().encode(JSON.stringify(response)).byteLength >
      MAX_APP_RESPONSE_BYTES
  ) {
    throw new Error("app_response_too_large");
  }
  return response;
}

export function pushRetryDelayMs(floor: PushRetryFloor, failureCount: number): number {
  const boundedCount = Number.isSafeInteger(failureCount)
    ? Math.min(31, Math.max(0, failureCount))
    : 31;
  const initial = floor === "quota" ? 60_000 : 1_000;
  return Math.min(
    PUSH_MAXIMUM_BACKOFF_MS,
    initial * 2 ** Math.min(boundedCount, 9),
  );
}

export function saturatingEpochAdd(epochMs: number, delayMs: number): number {
  if (
    !Number.isSafeInteger(epochMs) ||
    !Number.isSafeInteger(delayMs) ||
    epochMs < 0 ||
    delayMs < 0 ||
    epochMs > Number.MAX_SAFE_INTEGER - delayMs
  ) return Number.MAX_SAFE_INTEGER;
  return epochMs + delayMs;
}

export function validOperationHealthStoredRange(
  range: OperationHealthStoredRange,
): boolean {
  return isSaneHealthInteger(range.row_count) &&
    isSaneHealthInteger(range.invalid_count) &&
    (range.row_count === 0
      ? range.minimum === null && range.maximum === null
      : isSaneHealthInteger(range.minimum) &&
        isSaneHealthInteger(range.maximum) &&
        range.minimum <= range.maximum);
}

export function validOperationHealthRange(
  minimum: number | null,
  maximum: number | null,
  observedAt: number,
): boolean {
  return isSaneHealthInteger(minimum) && isSaneHealthInteger(maximum) &&
    minimum <= maximum && maximum <= observedAt;
}
