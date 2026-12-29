// SPDX-License-Identifier: MIT
import {
  MAX_JSON_BODY_BYTES,
  MAX_APP_EVENTS,
} from "../limits";
import {
  cloudErrorStatuses,
} from "../grants/cloud-plan";
import {
  type StoredMediaKind,
} from "../app-event-projector";
import {
  exactObject,
} from "../prompt-protocol";
import {
  type StoredContentIdentity,
  type MediaActionMetadata,
  type MediaActionRow,
  nullableBuffersEqual,
  type MediaObjectRow,
  type MediaDispositionInput,
  type MetaRow,
  type DeviceRow,
  type MediaAckReplayReceiptV1,
  type EventRecipientRow,
  type ValidatedMediaDisposition,
} from "./rows";
import {
  isOpaqueUuid,
} from "./validation";

export const MEDIA_ACK_REPLAY_TTL_MS = 28 * 24 * 60 * 60_000;
export const MAX_MEDIA_ACK_REPLAY_BYTES = MAX_JSON_BODY_BYTES + 512;

export function unauthorizedHermes(): Response {
  return Response.json(
    { error: "unauthorized" },
    { status: 401, headers: { "cache-control": "no-store" } },
  );
}

export function mediaJsonError(
  code: string,
  status: number,
  headers?: Record<string, string>,
): Response {
  return Response.json({ error: code }, {
    status,
    headers: { "cache-control": "no-store", ...headers },
  });
}

/**
 * The stock upload route's answers. Stock only logs `HTTP Error <status>:
 * <reason>`, never the body, so a full media quota gets its own status there:
 * 507 says what happened, where the shared 503 + `retry-after: 1` claims a
 * retry would help when the quota frees only as older media expires. The app
 * routes keep `mediaErrorResponse` unchanged.
 */
export function stockUploadErrorResponse(error: unknown): Response {
  return errorMessage(error) === "media_quota_exceeded"
    ? mediaJsonError("media_quota_exceeded", 507)
    : mediaErrorResponse(error);
}

export function mediaErrorResponse(error: unknown): Response {
  const code = errorMessage(error);
  if (Object.hasOwn(cloudErrorStatuses, code)) return mediaJsonError(code, cloudErrorStatuses[code as keyof typeof cloudErrorStatuses]);
  if (code === "account_access_denied" || code === "device_not_found") {
    return mediaJsonError("not_found", 404);
  }
  if (code === "media_unavailable" || code === "media_not_found") {
    return mediaJsonError(code, 404);
  }
  if (code === "range_not_supported") return mediaJsonError(code, 416);
  if (code === "content_length_required") return mediaJsonError(code, 411);
  if (code === "media_too_large") return mediaJsonError(code, 413);
  if (code === "unsupported_media_type") return mediaJsonError(code, 415);
  if (code === "unsupported_capabilities") return mediaJsonError(code, 406);
  if (code === "device_generation_mismatch" ||
      code === "stale_capability_profile") {
    return mediaJsonError(code, 409);
  }
  if (code.startsWith("invalid_") || code === "media_body_length_mismatch") {
    return mediaJsonError(code, 422);
  }
  if (code === "media_admission_busy") {
    return mediaJsonError(code, 429, { "retry-after": "1" });
  }
  return mediaJsonError("temporarily_unavailable", 503, {
    "retry-after": "1",
  });
}

export function mediaMetadataIdentity(
  mediaActionId: string,
  _channelId: string,
  _clientMessageId: string,
  createdAt: number,
  expiresAt: number,
  revision: number,
): StoredContentIdentity {
  return {
    kind: "media_metadata",
    recordId: mediaActionId,
    direction: "gateway_metadata",
    channelId: "",
    messageId: "",
    eventType: "media_action_metadata",
    createdAt,
    expiresAt,
    revision,
  };
}

export function stockMediaKind(mime: string): StoredMediaKind {
  if (mime.startsWith("image/")) return "image";
  if (mime.startsWith("video/")) return "video";
  if (mime.startsWith("audio/")) return "audio";
  return "document";
}

export function parseStockMediaSource(
  value: unknown,
  origin: string | null,
): string | null {
  if (typeof value !== "string" || origin === null) return null;
  try {
    const url = new URL(value);
    if (url.origin !== origin || url.username !== "" || url.password !== "" ||
        url.search !== "" || url.hash !== "") return null;
    const match = /^\/relay\/media\/([0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12})$/i
      .exec(url.pathname);
    return match?.[1] ?? null;
  } catch (error) {
    void error;
    return null;
  }
}

export function parseMediaKeyVersion(value: string): number {
  if (!/^(?:0|[1-9]\d{0,8})$/.test(value)) {
    throw new Error("invalid_data_key_version");
  }
  return Number(value);
}

export function parseMediaActionMetadata(value: string): MediaActionMetadata {
  let parsed: unknown;
  try {
    parsed = JSON.parse(value);
  } catch (error) {
    void error;
    throw new Error("retained_content_unavailable");
  }
  if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed) ||
      !exactObject(parsed, [
        "acceptedResult",
        "sendIntent",
        "uploadIntent",
        "verifiedSha256",
      ])) {
    throw new Error("retained_content_unavailable");
  }
  return parsed as unknown as MediaActionMetadata;
}

export function sameMediaActionMetadata(
  left: MediaActionRow,
  right: MediaActionRow,
): boolean {
  return left.media_action_id === right.media_action_id &&
    left.media_id === right.media_id && left.state === right.state &&
    left.intent_fingerprint === right.intent_fingerprint &&
    left.fingerprint_key_version === right.fingerprint_key_version &&
    left.aad_version === right.aad_version &&
    left.key_version === right.key_version &&
    nullableBuffersEqual(left.nonce, right.nonce) &&
    nullableBuffersEqual(left.ciphertext, right.ciphertext) &&
    left.device_id === right.device_id &&
    left.device_generation === right.device_generation &&
    left.submission_event_sequence === right.submission_event_sequence &&
    left.created_at === right.created_at &&
    left.expires_at === right.expires_at &&
    left.revision === right.revision;
}

export function sameMediaActionDownloadIdentity(
  left: MediaActionRow,
  right: MediaActionRow,
): boolean {
  return left.media_action_id === right.media_action_id &&
    left.media_id === right.media_id &&
    left.intent_fingerprint === right.intent_fingerprint &&
    left.fingerprint_key_version === right.fingerprint_key_version &&
    left.aad_version === right.aad_version &&
    left.key_version === right.key_version &&
    nullableBuffersEqual(left.nonce, right.nonce) &&
    nullableBuffersEqual(left.ciphertext, right.ciphertext) &&
    left.device_id === right.device_id &&
    left.device_generation === right.device_generation &&
    left.created_at === right.created_at &&
    left.expires_at === right.expires_at &&
    left.revision === right.revision;
}

export function sameMediaObjectContentIdentity(
  left: MediaObjectRow,
  right: MediaObjectRow,
): boolean {
  return left.media_id === right.media_id &&
    left.media_action_id === right.media_action_id &&
    left.r2_key === right.r2_key && left.direction === right.direction &&
    left.plaintext_size === right.plaintext_size &&
    left.encoded_size === right.encoded_size &&
    left.physical_attempt_id === right.physical_attempt_id &&
    left.envelope_key_version === right.envelope_key_version &&
    left.r2_etag === right.r2_etag && left.created_at === right.created_at;
}

export function sameMediaObjectAttemptIdentity(
  left: MediaObjectRow,
  right: MediaObjectRow,
): boolean {
  return left.media_id === right.media_id &&
    left.media_action_id === right.media_action_id &&
    left.r2_key === right.r2_key && left.direction === right.direction &&
    left.plaintext_size === right.plaintext_size &&
    left.encoded_size === right.encoded_size &&
    left.physical_attempt_id === right.physical_attempt_id &&
    left.envelope_key_version === right.envelope_key_version &&
    left.created_at === right.created_at &&
    left.expires_at === right.expires_at && left.revision === right.revision;
}

export function errorMessage(value: unknown): string {
  return value instanceof Error ? value.message : "media_outcome_unknown";
}

export function normalizeMediaAckIntentDispositions(
  supplied: readonly MediaDispositionInput[] | undefined,
): MediaDispositionInput[] {
  if (supplied === undefined) return [];
  if (!Array.isArray(supplied) || supplied.length > MAX_APP_EVENTS) {
    throw new Error("invalid_media_dispositions");
  }
  return supplied.map((value) => {
    if (value === null || typeof value !== "object" ||
        !isOpaqueUuid(value.eventId) || !isOpaqueUuid(value.mediaId)) {
      throw new Error("invalid_media_dispositions");
    }
    if (value.disposition === "saved") {
      if (!exactObject(value, [
        "disposition",
        "eventId",
        "mediaId",
        "sha256",
        "size",
      ]) || typeof value.size !== "number" ||
          !Number.isSafeInteger(value.size) || value.size < 1 ||
          typeof value.sha256 !== "string" ||
          !/^[0-9a-f]{64}$/.test(value.sha256)) {
        throw new Error("invalid_media_dispositions");
      }
      return {
        eventId: value.eventId,
        mediaId: value.mediaId,
        disposition: "saved",
        size: value.size,
        sha256: value.sha256,
      };
    }
    if (value.disposition !== "failed" ||
        !exactObject(value, [
          "disposition",
          "eventId",
          "mediaId",
          "reason",
        ]) || value.reason !== "user_declined") {
      throw new Error("invalid_media_dispositions");
    }
    return {
      eventId: value.eventId,
      mediaId: value.mediaId,
      disposition: "failed",
      reason: "user_declined",
    };
  });
}

export function mediaAckIntent(
  lifecycle: MetaRow,
  input: {
    deviceId: string;
    deviceGeneration?: string;
    throughCursor: number;
  },
  dispositions: readonly MediaDispositionInput[],
): unknown {
  return {
    accountId: lifecycle.account_id,
    accountGeneration: lifecycle.account_generation,
    gatewayId: lifecycle.gateway_id,
    gatewayGeneration: lifecycle.gateway_generation,
    deviceId: input.deviceId,
    deviceGeneration: input.deviceGeneration,
    throughCursor: input.throughCursor,
    mediaDispositions: dispositions,
  };
}

export function parseMediaAckReplayReceipt(
  device: DeviceRow,
  now: number,
): MediaAckReplayReceiptV1 | null {
  const serialized = device.media_ack_replay_json;
  const expiresAt = device.media_ack_replay_expires_at;
  if (serialized === null && expiresAt === 0) return null;
  if (serialized === null || !Number.isSafeInteger(expiresAt) ||
      new TextEncoder().encode(serialized).byteLength >
        MAX_MEDIA_ACK_REPLAY_BYTES) {
    return null;
  }
  let value: unknown;
  try {
    value = JSON.parse(serialized);
  } catch (error) {
    void error;
    // Returning null makes the caller reject the retry visibly.
    return null;
  }
  if (!exactObject(value, [
    "beforeCursor",
    "commitTime",
    "deviceGeneration",
    "eventEvidenceDigest",
    "formatVersion",
    "intentDigest",
    "originalAdmittedRevision",
    "responseDispositions",
    "throughCursor",
  ]) || value.formatVersion !== 1 ||
      !isOpaqueUuid(value.deviceGeneration) ||
      !Number.isSafeInteger(value.originalAdmittedRevision) ||
      (value.originalAdmittedRevision as number) < 0 ||
      !Number.isSafeInteger(value.beforeCursor) ||
      !Number.isSafeInteger(value.throughCursor) ||
      (value.beforeCursor as number) < 0 ||
      (value.throughCursor as number) <= (value.beforeCursor as number) ||
      (value.throughCursor as number) > device.last_ack_cursor ||
      !Number.isSafeInteger(value.commitTime) ||
      (value.commitTime as number) < device.created_at ||
      (value.commitTime as number) > now ||
      expiresAt !== (value.commitTime as number) + MEDIA_ACK_REPLAY_TTL_MS ||
      expiresAt <= now ||
      typeof value.intentDigest !== "string" ||
      !/^[0-9a-f]{64}$/.test(value.intentDigest) ||
      typeof value.eventEvidenceDigest !== "string" ||
      !/^[0-9a-f]{64}$/.test(value.eventEvidenceDigest) ||
      !Array.isArray(value.responseDispositions) ||
      value.responseDispositions.length < 1 ||
      value.responseDispositions.length > MAX_APP_EVENTS ||
      value.responseDispositions.some((item) =>
        !exactObject(item, ["disposition", "eventId", "mediaId"]) ||
        !isOpaqueUuid(item.eventId) || !isOpaqueUuid(item.mediaId) ||
        (item.disposition !== "saved" && item.disposition !== "failed")
      )) {
    return null;
  }
  return value as unknown as MediaAckReplayReceiptV1;
}

export function mediaAckResponseMatchesInput(
  response: readonly MediaAckReplayReceiptV1["responseDispositions"][number][],
  supplied: readonly MediaDispositionInput[],
): boolean {
  return response.length === supplied.length && response.every((item, index) => {
    const expected = supplied[index];
    return expected !== undefined && item.eventId === expected.eventId &&
      item.mediaId === expected.mediaId &&
      item.disposition === expected.disposition;
  });
}

export function validateMediaDispositions(
  supplied: readonly MediaDispositionInput[] | undefined,
  expected: ReadonlyMap<string, {
    row: EventRecipientRow & { event_id: string };
    size: number;
    sha256: string;
  }>,
): ValidatedMediaDisposition[] {
  if (expected.size === 0) {
    if (supplied !== undefined && supplied.length !== 0) {
      throw new Error("invalid_media_dispositions");
    }
    return [];
  }
  if (supplied === undefined || supplied.length !== expected.size) {
    throw new Error("media_disposition_required");
  }
  const seen = new Set<string>();
  const result: ValidatedMediaDisposition[] = [];
  for (const value of supplied) {
    const expectedValue = expected.get(value.eventId);
    if (expectedValue === undefined || seen.has(value.eventId) ||
        value.mediaId !== expectedValue.row.media_id) {
      throw new Error("invalid_media_dispositions");
    }
    seen.add(value.eventId);
    if (value.disposition === "saved") {
      if (!exactObject(value, ["disposition", "eventId", "mediaId", "sha256", "size"]) ||
          value.size !== expectedValue.size ||
          value.sha256 !== expectedValue.sha256) {
        throw new Error("invalid_media_dispositions");
      }
      result.push({
        eventId: value.eventId,
        eventSequence: expectedValue.row.event_sequence,
        mediaId: value.mediaId,
        disposition: "saved",
        size: value.size,
        sha256: value.sha256,
      });
      continue;
    }
    if (value.disposition !== "failed" ||
        !exactObject(value, ["disposition", "eventId", "mediaId", "reason"]) ||
        value.reason !== "user_declined") {
      throw new Error("invalid_media_dispositions");
    }
    result.push({
      eventId: value.eventId,
      eventSequence: expectedValue.row.event_sequence,
      mediaId: value.mediaId,
      disposition: "failed",
    });
  }
  return result;
}

export function mediaRecipientFence(
  value: EventRecipientRow & { event_id: string },
): {
  sequence: number;
  eventId: string;
  deviceId: string;
  deviceGeneration: string;
  capabilityRevision: number;
  responsibility: "fallback_only" | "media_required";
  mediaId: string | null;
} {
  return {
    sequence: value.event_sequence,
    eventId: value.event_id,
    deviceId: value.device_id,
    deviceGeneration: value.device_generation,
    capabilityRevision: value.capability_revision_at_event,
    responsibility: value.responsibility,
    mediaId: value.media_id,
  };
}
