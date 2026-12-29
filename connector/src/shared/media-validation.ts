// SPDX-License-Identifier: MIT
import { requireValue } from "./errors";
import { MAX_MEDIA_MIME_BYTES } from "../../../relay/src/limits";
/** Minimal private-media.ts validators: its payload type imports are hosted-only.
 * Keep stock's MIME-parameter normalization and kind allowlist.
 */
export function mediaMime(value: string): string {
  const mime = value.split(";", 1)[0]!.trim().toLowerCase();
  requireValue(mime.length > 0 && mime.length <= MAX_MEDIA_MIME_BYTES && /^[a-z0-9!#$&^_.+-]+\/[a-z0-9!#$&^_.+-]+$/.test(mime) && !mime.startsWith("multipart/") && !mime.startsWith("message/"), "unsupported_media_type", 415);
  return mime;
}
export function mediaKind(kind: string, mime: string): void {
  const valid = kind === "image" ? ["image/png", "image/jpeg", "image/gif", "image/webp", "image/avif"].includes(mime) : kind === "video" ? mime.startsWith("video/") : kind === "audio" || kind === "voice" ? mime.startsWith("audio/") : kind === "document" && (mime.startsWith("text/") || mime.startsWith("application/"));
  requireValue(valid, "invalid_media_kind");
}
