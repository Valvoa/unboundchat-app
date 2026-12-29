// SPDX-License-Identifier: MIT
import { hash } from "../shared/security";
import { record } from "../shared/errors";
import { matches } from "./validation";
import type { Schema } from "./catalog";
import type { PhoneReceipt } from "./transport";

export interface PhoneBlob {
  media_id: string; mime: string; size_bytes: number; sha256: string; expires_at_ms: number;
}
const blobSchema: Schema = { type: "object", additionalProperties: false,
  required: ["media_id", "mime", "size_bytes", "sha256", "expires_at_ms"], properties: {
    media_id: { type: "string", minLength: 1, maxLength: 200 },
    mime: { type: "string", minLength: 1, maxLength: 200 },
    size_bytes: { type: "integer", minimum: 0, maximum: Number.MAX_SAFE_INTEGER },
    sha256: { type: "string", pattern: "^[0-9a-f]{64}$" },
    expires_at_ms: { type: "integer", minimum: 0, maximum: Number.MAX_SAFE_INTEGER },
  } };
export function blobs(value: unknown): PhoneBlob[] {
  if (Array.isArray(value)) return value.flatMap(blobs);
  if (!record(value)) return [];
  if (Object.hasOwn(value, "media_id")) return matches(blobSchema, value) ? [value as unknown as PhoneBlob] : [];
  return Object.values(value).flatMap(blobs);
}
export function validMediaResult(tool: string, value: unknown): boolean {
  if (tool === "phone_camera_capture") return matches(blobSchema, value);
  if (tool === "phone_photos_pick") return Array.isArray(value) && value.length <= 10 && value.every(item => matches(blobSchema, item));
  if (Array.isArray(value)) return value.every(item => validMediaResult("", item));
  if (!record(value)) return true;
  if (Object.hasOwn(value, "media_id")) return matches(blobSchema, value);
  return Object.values(value).every(item => validMediaResult("", item));
}
export function mediaUri(bindingId: string, requestId: string, mediaId: string) {
  return `unbound-phone://${hash(bindingId).slice(0, 16)}/${encodeURIComponent(requestId)}/${encodeURIComponent(mediaId)}`;
}
export function mediaLinks(bindingId: string, receipt: PhoneReceipt) {
  return blobs(receipt.result).map(blob => ({ type: "resource_link", uri: mediaUri(bindingId, receipt.request_id, blob.media_id),
    name: blob.media_id, mimeType: blob.mime, size: blob.size_bytes }));
}
export const MAX_MCP_MEDIA_BYTES = 1024 * 1024;
