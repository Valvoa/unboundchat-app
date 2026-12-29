// SPDX-License-Identifier: MIT
import { withIdleTimeout } from "./upstream_timeouts.ts";

/** OpenRouter's moderation body is a short reason list plus a flagged excerpt
 * of at most 100 characters; a larger body is not that answer. */
export const MAX_UPSTREAM_ERROR_BODY_BYTES = 16 * 1024;
/** The error body arrives with its headers; a stalled one is not waited for. */
export const UPSTREAM_ERROR_BODY_IDLE_MS = 5_000;

/**
 * Whether an upstream error is OpenRouter's moderation refusal: an HTTP 403
 * whose body carries a non-empty `error.metadata.reasons` list. A 403 also
 * comes for a regional restriction or a spent key limit; those stay operator
 * failures. Only a 403 body is read, in memory and bounded; its text, reasons
 * and flagged input never leave this function. Every other body is cancelled.
 */
export async function isUpstreamModerationRefusal(
  response: Response,
  idleMs = UPSTREAM_ERROR_BODY_IDLE_MS,
): Promise<boolean> {
  if (response.status !== 403 || !response.body) {
    await response.body?.cancel();
    return false;
  }
  const reader = withIdleTimeout(response.body, idleMs).getReader();
  const decoder = new TextDecoder();
  let text = "";
  let byteCount = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      byteCount += value.byteLength;
      if (byteCount > MAX_UPSTREAM_ERROR_BODY_BYTES) return false;
      text += decoder.decode(value, { stream: true });
    }
    text += decoder.decode();
    const reasons = JSON.parse(text)?.error?.metadata?.reasons;
    return Array.isArray(reasons) && reasons.length > 0;
  } catch {
    // An unreadable, stalled or non-JSON body is not a moderation marker.
    return false;
  } finally {
    await reader.cancel().catch(() => {});
  }
}
