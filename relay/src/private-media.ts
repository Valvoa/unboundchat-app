// SPDX-License-Identifier: MIT
/// <reference types="node" />
import { createHash } from "node:crypto";
import {
  MAX_MEDIA_CONTROLS_PER_GATEWAY,
  MAX_MEDIA_CONTROLS_PER_ISOLATE,
  MAX_MEDIA_FILENAME_BYTES,
  MAX_MEDIA_FILENAME_SCALARS,
  MAX_MEDIA_MIME_BYTES,
  MAX_MEDIA_PLAINTEXT_BYTES,
  MAX_MEDIA_STREAMS_PER_GATEWAY,
  MAX_MEDIA_STREAMS_PER_ISOLATE,
  MIN_MEDIA_PLAINTEXT_BYTES,
  MEDIA_REPLAY_READ_IDLE_MS,
  MEDIA_REPLAY_READ_TOTAL_MS,
} from "./limits";
import type { StoredMediaKind } from "./app-event-projector";
import type { SubmitUserMessageResult } from "./types";

const encoder = new TextEncoder();
const strictDecoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: false });

export interface MediaUploadIntent {
  rootChannelId?: string;
  accountGeneration: string;
  gatewayGeneration: string;
  deviceId: string;
  deviceGeneration: string;
  channelId: string;
  clientMessageId: string;
  direction: "app_to_hermes";
  mediaKind: StoredMediaKind;
  mime: string;
  filename: string;
  size: number;
  declaredSha256: string;
}

export interface MediaSendIntent {
  type: "send_media";
  channelId: string;
  clientMessageId: string;
  mediaActionId: string;
  mediaId: string;
  mediaKind: StoredMediaKind;
  caption: string;
  replyToMessageId?: string;
}

export type MediaActionState =
  | "in_progress"
  | "outcome_unknown"
  | "cleanup_pending"
  | "retryable"
  | "ready"
  | "cancel_pending"
  | "cancelled"
  | "committed";

export interface MediaActionStatus {
  protocolVersion: 2;
  type: "media_action_status";
  gatewayId: string;
  mediaActionId: string;
  mediaId: string | null;
  state: MediaActionState;
  uploadIntent: MediaUploadIntent | null;
  sendIntent: MediaSendIntent | null;
  verifiedSha256: string | null;
  acceptedResult: (SubmitUserMessageResult & {
    protocolVersion: 2;
    type: "message_accepted";
  }) | null;
}

export interface ParsedAppMediaHeaders {
  conversationId?: string;
  mediaActionId: string;
  clientMessageId: string;
  channelId: string;
  mediaKind: StoredMediaKind;
  mime: string;
  filename: string;
  size: number;
  declaredSha256: string;
}

export interface ParsedStockMediaHeaders {
  mime: string;
  filename: string;
  size: number;
}

interface AdmissionState {
  isolate: number;
  gateways: Map<string, number>;
}

const streamAdmission: AdmissionState = { isolate: 0, gateways: new Map() };
const controlAdmission: AdmissionState = { isolate: 0, gateways: new Map() };

export function mediaEnvironmentAvailable(env: Env): boolean {
  return Reflect.get(env, "HERMES_PRIVATE_MEDIA_ENABLED") === "true" &&
    typeof Reflect.get(env, "HERMES_MEDIA_QUALIFICATION_ID") === "string" &&
    (Reflect.get(env, "HERMES_MEDIA_QUALIFICATION_ID") as string).length > 0 &&
    typeof Reflect.get(env, "HERMES_MEDIA_PUBLIC_ORIGIN") === "string" &&
    validOrigin(Reflect.get(env, "HERMES_MEDIA_PUBLIC_ORIGIN") as string) &&
    mediaBucket(env) !== null;
}

/** Self-serve admission stays off unless a deployment opts in with the exact
 * string "true": an accidental truthy value must never admit a gateway. */
export function mediaSelfServeAdmissionEnabled(env: Env): boolean {
  return Reflect.get(env, "HERMES_MEDIA_SELF_SERVE_ADMISSION") === "true";
}

export function mediaBucket(env: Env): R2Bucket | null {
  const candidate = Reflect.get(env, "HERMES_MEDIA_BUCKET");
  return candidate !== null && typeof candidate === "object" &&
      typeof Reflect.get(candidate, "put") === "function" &&
      typeof Reflect.get(candidate, "get") === "function"
    ? candidate as R2Bucket
    : null;
}

export function mediaQualificationId(env: Env): string | null {
  const value = Reflect.get(env, "HERMES_MEDIA_QUALIFICATION_ID");
  return typeof value === "string" && /^[A-Za-z0-9._:-]{1,200}$/.test(value)
    ? value
    : null;
}

export function mediaPublicOrigin(env: Env): string | null {
  const value = Reflect.get(env, "HERMES_MEDIA_PUBLIC_ORIGIN");
  return typeof value === "string" && validOrigin(value) ? value : null;
}

export function acquireMediaStream(gatewayGeneration: string): (() => void) | null {
  return acquire(
    streamAdmission,
    gatewayGeneration,
    MAX_MEDIA_STREAMS_PER_ISOLATE,
    MAX_MEDIA_STREAMS_PER_GATEWAY,
  );
}

export function acquireMediaControl(gatewayGeneration: string): (() => void) | null {
  return acquire(
    controlAdmission,
    gatewayGeneration,
    MAX_MEDIA_CONTROLS_PER_ISOLATE,
    MAX_MEDIA_CONTROLS_PER_GATEWAY,
  );
}

export async function hashExactMediaBody(
  source: ReadableStream<Uint8Array> | null,
  expectedSize: number,
): Promise<{ size: number; sha256: string }> {
  if (source === null) throw new Error("media_body_length_mismatch");
  const reader = source.getReader();
  const hash = createHash("sha256");
  const operationId = crypto.randomUUID();
  const startedAt = Date.now();
  const deadlineAt = startedAt + MEDIA_REPLAY_READ_TOTAL_MS;
  console.log(JSON.stringify({ code: "media.replay_read.started", operationId }));
  let size = 0;
  try {
    while (true) {
      const remaining = deadlineAt - Date.now();
      if (remaining <= 0) throw new Error("media_body_read_timeout");
      let idleTimer: ReturnType<typeof setTimeout> | undefined;
      // A single pending timer avoids retaining one reaction on a shared total
      // deadline promise for every chunk of a long replay.
      const deadline = new Promise<never>((_resolve, reject) => {
        idleTimer = setTimeout(
          () => reject(new Error("media_body_read_timeout")),
          Math.min(MEDIA_REPLAY_READ_IDLE_MS, remaining),
        );
      });
      let item: ReadableStreamReadResult<Uint8Array>;
      try {
        item = await Promise.race([reader.read(), deadline]);
      } finally {
        clearTimeout(idleTimer);
      }
      if (item.done) break;
      if (!(item.value instanceof Uint8Array)) {
        throw new Error("media_body_length_mismatch");
      }
      size += item.value.byteLength;
      if (size > expectedSize) throw new Error("media_body_length_mismatch");
      hash.update(item.value);
    }
    if (size !== expectedSize) throw new Error("media_body_length_mismatch");
    console.log(JSON.stringify({
      code: "media.replay_read.ok", operationId, size,
      elapsedMs: Date.now() - startedAt,
    }));
    return { size, sha256: hash.digest("hex") };
  } catch (error) {
    const message = error instanceof Error ? error.message : "";
    const cancelled = message === "media_stream_cancelled" ||
      (error instanceof Error && error.name === "AbortError");
    const errorCode = message === "media_body_read_timeout"
      ? "media_body_read_timeout" : message === "media_body_length_mismatch"
        ? "media_body_length_mismatch" : cancelled
          ? "media_stream_cancelled" : "media_body_read_failed";
    const code = errorCode === "media_body_read_timeout"
      ? "media.replay_read.timedOut" : cancelled
        ? "media.replay_read.cancelled" : "media.replay_read.failed";
    console.log(JSON.stringify({
      code, operationId, errorType: "MediaReadError", errorCode, size,
      elapsedMs: Date.now() - startedAt,
    }));
    // Admission belongs to the caller until the backing read has settled.
    const [cancel] = await Promise.allSettled([reader.cancel(error)]);
    // An already errored stream rejects cancel with its reported read error.
    if (cancel!.status === "rejected" && cancel.reason !== error) {
      console.log(JSON.stringify({
        code: "media.replay_cancel.failed", operationId,
        errorType: "MediaCancelError", errorCode: "media_source_cancel_failed",
        elapsedMs: Date.now() - startedAt,
      }));
    }
    throw error;
  } finally {
    reader.releaseLock();
  }
}

function acquire(
  state: AdmissionState,
  gatewayGeneration: string,
  isolateLimit: number,
  gatewayLimit: number,
): (() => void) | null {
  const gatewayCount = state.gateways.get(gatewayGeneration) ?? 0;
  if (state.isolate >= isolateLimit || gatewayCount >= gatewayLimit) return null;
  state.isolate++;
  state.gateways.set(gatewayGeneration, gatewayCount + 1);
  let released = false;
  return () => {
    if (released) return;
    released = true;
    state.isolate--;
    const next = (state.gateways.get(gatewayGeneration) ?? 1) - 1;
    if (next === 0) state.gateways.delete(gatewayGeneration);
    else state.gateways.set(gatewayGeneration, next);
  };
}

export function parseAppMediaHeaders(headers: Headers, protocolVersion: 2 | 3 = 2): ParsedAppMediaHeaders {
  const conversationId = protocolVersion === 3 ? exactHeader(headers,"x-hermes-conversation-id","invalid_conversation_id") : undefined;
  if (conversationId !== undefined && !/^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(conversationId)) throw new Error("invalid_conversation_id");
  if (headers.has("x-media-filename")) throw new Error("invalid_media_filename");
  const filename = decodeCanonicalMediaFilename(
    exactHeader(headers, "x-media-filename-utf8", "invalid_media_filename"),
  );
  const mime = validateMediaMime(
    exactHeader(headers, "content-type", "unsupported_media_type"),
  );
  const size = parseMediaLength(headers.get("content-length"));
  const mediaKind = validateMediaKind(
    exactHeader(headers, "x-media-kind", "invalid_media_kind"),
    mime,
  );
  const declaredSha256 = exactHeader(
    headers,
    "x-media-sha256",
    "invalid_media_sha256",
  );
  if (!/^[0-9a-f]{64}$/.test(declaredSha256)) {
    throw new Error("invalid_media_sha256");
  }
  const mediaActionId = exactHeader(
    headers,
    "x-media-action-id",
    "invalid_media_action_id",
  );
  const channelId = exactHeader(
    headers,
    "x-hermes-channel-id",
    "invalid_channel_id",
  );
  const clientMessageId = exactHeader(
    headers,
    "x-client-message-id",
    "invalid_client_message_id",
  );
  if (protocolVersion === 3) {
    for (const [value,code] of [[channelId,"invalid_channel_id"],[clientMessageId,"invalid_client_message_id"],[mediaActionId,"invalid_media_action_id"]]) {
      if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(value!)) throw new Error(code);
    }
  }
  return {
    ...(conversationId === undefined ? {} : {conversationId}),
    mediaActionId,
    clientMessageId,
    channelId,
    mediaKind,
    mime,
    filename,
    size,
    declaredSha256,
  };
}

export function parseStockMediaHeaders(headers: Headers): ParsedStockMediaHeaders {
  if (headers.has("x-media-filename-utf8")) {
    throw new Error("invalid_media_filename");
  }
  const filename = decodeStockMediaFilename(
    presentHeader(headers, "x-media-filename", "invalid_media_filename"),
  );
  return {
    filename,
    mime: validateMediaMime(
      exactHeader(headers, "content-type", "unsupported_media_type"),
    ),
    size: parseMediaLength(headers.get("content-length")),
  };
}

export function decodeCanonicalMediaFilename(value: string): string {
  if (!/^[A-Za-z0-9_-]+$/.test(value) || value.length % 4 === 1) {
    throw new Error("invalid_media_filename");
  }
  try {
    const base64 = value.replaceAll("-", "+").replaceAll("_", "/");
    const binary = atob(base64.padEnd(Math.ceil(base64.length / 4) * 4, "="));
    const bytes = Uint8Array.from(binary, (character) => character.charCodeAt(0));
    const canonical = btoa(String.fromCharCode(...bytes))
      .replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, "");
    if (canonical !== value) throw new Error("invalid_media_filename");
    return validateDecodedFilename(strictDecoder.decode(bytes));
  } catch (error) {
    void error;
    throw new Error("invalid_media_filename");
  }
}

/**
 * Reads the stock `x-media-filename` header, which is latin-1 on the wire.
 *
 * Stock sends the raw name today (`gateway/relay/media.py` sets
 * `X-Media-Filename` from the bare string), so any name that survives latin-1
 * encoding — including an ASCII name carrying a literal `%`, such as
 * `100%.txt` — already reaches us and must keep its exact bytes. A non-ASCII
 * name never arrives at all: Python's http client raises `UnicodeEncodeError`
 * and stock drops the attachment. Once upstream percent-encodes the value we
 * want that name, so:
 *
 * - `UTF-8''<pct-encoded>` (RFC 5987) declares its own encoding. A malformed
 *   escape or non-UTF-8 byte sequence there is an error, not a literal name.
 * - Otherwise a value containing `%` is decoded only when the whole value is
 *   ASCII and every escape is well formed and yields valid UTF-8. When the
 *   decode fails the value cannot have been produced by an encoder, so it is
 *   kept verbatim and judged by today's rules — that is what keeps `100%.txt`
 *   and `a%zz.txt` working byte-for-byte.
 * - A decode that *succeeds* is authoritative: the decoded name then has to
 *   pass `validateDecodedFilename`, with no fallback to the raw value. Falling
 *   back there would let `%2e%2e` or `%2Fetc` slip a rejected name through
 *   under its encoded spelling.
 *
 * The result is metadata only; it is never used to build a storage key or any
 * other path.
 */
function decodeStockMediaFilename(value: string): string {
  const declared = /^UTF-8''/i.exec(value);
  if (declared !== null) {
    const decoded = percentDecodeUtf8(value.slice(declared[0].length));
    if (decoded === null) throw new Error("invalid_media_filename");
    return validateDecodedFilename(decoded);
  }
  if (!value.includes("%")) return validateDecodedFilename(value);
  return validateDecodedFilename(percentDecodeUtf8(value) ?? value);
}

/** Strict percent-decoding of an ASCII value; null when it is not one. */
function percentDecodeUtf8(value: string): string | null {
  const bytes: number[] = [];
  for (let index = 0; index < value.length; index += 1) {
    const code = value.charCodeAt(index);
    if (code > 0x7f) return null;
    if (code !== 0x25) {
      bytes.push(code);
      continue;
    }
    const escape = value.slice(index + 1, index + 3);
    if (!/^[0-9A-Fa-f]{2}$/.test(escape)) return null;
    bytes.push(Number.parseInt(escape, 16));
    index += 2;
  }
  try {
    return strictDecoder.decode(Uint8Array.from(bytes));
  } catch (error) {
    void error;
    return null;
  }
}

function validateDecodedFilename(value: string): string {
  const bytes = encoder.encode(value);
  const scalars = Array.from(value);
  if (scalars.length < 1 || scalars.length > MAX_MEDIA_FILENAME_SCALARS ||
      bytes.byteLength > MAX_MEDIA_FILENAME_BYTES || value === "." || value === ".." ||
      /[\u0000-\u001f\u007f/\\]/u.test(value)) {
    throw new Error("invalid_media_filename");
  }
  return value;
}

/**
 * Validates a `Content-Type` and returns the bare type we store.
 *
 * Parameters are dropped rather than refused: `text/plain; charset=utf-8` is a
 * correct header, and stock forwards whatever `mimetypes` or its caller hands
 * it. Everything after the first `;` is advisory for our purposes — storage,
 * the media-kind check and the download response all want the bare type — so
 * it is stripped before the same checks as before run on what remains. A value
 * that is only parameters therefore still fails on the empty type.
 */
export function validateMediaMime(value: string): string {
  const mime = value.split(";", 1)[0]!.trim().toLowerCase();
  if (mime.length < 1 || mime.length > MAX_MEDIA_MIME_BYTES ||
      !/^[a-z0-9!#$&^_.+-]+\/[a-z0-9!#$&^_.+-]+$/.test(mime) ||
      mime.startsWith("multipart/") || mime.startsWith("message/")) {
    throw new Error("unsupported_media_type");
  }
  return mime;
}

function validateMediaKind(
  value: string,
  mime: string,
): StoredMediaKind {
  const valid = value === "image"
    ? ["image/png", "image/jpeg", "image/gif", "image/webp", "image/avif"]
      .includes(mime)
    : value === "video"
      ? mime.startsWith("video/")
      : value === "voice" || value === "audio"
        ? mime.startsWith("audio/")
        : value === "document"
          ? mime.startsWith("text/") || mime.startsWith("application/")
          : false;
  if (!valid) throw new Error("invalid_media_kind");
  return value as StoredMediaKind;
}

export function parseMediaLength(value: string | null): number {
  if (value === null) throw new Error("content_length_required");
  if (!/^(?:0|[1-9]\d*)$/.test(value)) throw new Error("invalid_media_size");
  const size = Number(value);
  if (!Number.isSafeInteger(size) || size < MIN_MEDIA_PLAINTEXT_BYTES) {
    throw new Error("invalid_media_size");
  }
  if (size > MAX_MEDIA_PLAINTEXT_BYTES) throw new Error("media_too_large");
  return size;
}

export function mediaStatusHttp(status: MediaActionStatus): {
  status: number;
  headers?: Record<string, string>;
} {
  return status.state === "in_progress" || status.state === "outcome_unknown" ||
      status.state === "cleanup_pending" || status.state === "cancel_pending"
    ? { status: 202, headers: { "retry-after": "1" } }
    : { status: 200 };
}

export function mediaMarkerBody(
  kind: "active" | "terminal",
  physicalWriteId: string,
): Uint8Array {
  const uuid = physicalWriteId.replaceAll("-", "");
  if (!/^[0-9a-f]{32}$/i.test(uuid)) throw new Error("invalid_media_write_id");
  const bytes = new Uint8Array(24);
  bytes.set(encoder.encode("UHMF"));
  bytes[4] = 1;
  bytes[5] = kind === "active" ? 1 : 2;
  bytes.set(
    Uint8Array.from(uuid.match(/../g)!, (pair) => Number.parseInt(pair, 16)),
    8,
  );
  return bytes;
}

const mediaMimeExtensions: Readonly<Record<string, string>> = {
  "text/plain": "txt",
  "text/csv": "csv",
  "text/markdown": "md",
  "application/json": "json",
  "application/xml": "xml",
  "text/xml": "xml",
  "text/html": "html",
  "application/pdf": "pdf",
  "application/msword": "doc",
  "application/vnd.openxmlformats-officedocument.wordprocessingml.document": "docx",
  "application/vnd.ms-excel": "xls",
  "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": "xlsx",
  "application/vnd.ms-powerpoint": "ppt",
  "application/vnd.openxmlformats-officedocument.presentationml.presentation": "pptx",
  "application/vnd.oasis.opendocument.text": "odt",
  "application/vnd.oasis.opendocument.spreadsheet": "ods",
  "application/rtf": "rtf",
  "text/rtf": "rtf",
  "application/zip": "zip",
  "image/png": "png",
  "image/jpeg": "jpg",
  "image/gif": "gif",
  "image/webp": "webp",
  "image/heic": "heic",
  "video/mp4": "mp4",
  "video/quicktime": "mov",
  "video/webm": "webm",
  "audio/mpeg": "mp3",
  "audio/mp4": "m4a",
  "audio/aac": "aac",
  "audio/ogg": "ogg",
  "audio/opus": "opus",
  "audio/wav": "wav",
  "audio/x-wav": "wav",
  "audio/flac": "flac",
  "audio/x-flac": "flac",
};

export function safeMediaDispositionFilename(mime: string, filename?: string): string {
  // Stock Hermes chooses tools by suffix; keep it without exposing the human name.
  // Require a non-empty basename before the last dot and 1–10 ASCII letters or
  // digits after it. Validate before lowercasing so Unicode cannot become ASCII.
  const dot = filename?.lastIndexOf(".") ?? -1;
  const suffix = dot <= 0 || filename === undefined ? "" : filename.slice(dot + 1);
  const extension = suffix.length >= 1 && suffix.length <= 10 &&
      !/[^a-zA-Z0-9]/.test(suffix)
    ? suffix.toLowerCase()
    : Object.hasOwn(mediaMimeExtensions, mime) ? mediaMimeExtensions[mime] : "bin";
  return `attachment.${extension}`;
}

function exactHeader(headers: Headers, name: string, code: string): string {
  const value = headers.get(name);
  if (value === null || value.length === 0 || value.includes(",")) {
    throw new Error(code);
  }
  return value;
}

/**
 * Like `exactHeader`, but a comma is part of the value.
 *
 * Stock sends the file name raw, and `Report 1,2.01.pdf` is an ordinary
 * name: refusing the comma dropped the attachment and left the user with
 * stock's generic "Couldn't deliver the file attachment." A repeated header
 * would reach us joined as "a, b"; that only yields an odd display name, which
 * still has to pass `validateDecodedFilename` and is never used as a path.
 */
function presentHeader(headers: Headers, name: string, code: string): string {
  const value = headers.get(name);
  if (value === null || value.length === 0) throw new Error(code);
  return value;
}

function validOrigin(value: string): boolean {
  try {
    const url = new URL(value);
    return url.protocol === "https:" && url.origin === value &&
      url.username === "" && url.password === "" &&
      url.pathname === "/" && url.search === "" && url.hash === "";
  } catch (error) {
    void error;
    return false;
  }
}
