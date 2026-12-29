// SPDX-License-Identifier: MIT
// These are rule names, never field names or values supplied by a caller.
export const MESSAGE_VALIDATION_RULES = [
  "messages_type",
  "message_count",
  "message_type",
  "role",
  "tool_call_id",
  "tool_call_role",
  "tool_call_count",
  "tool_call_shape",
  "tool_call_type",
  "tool_call_name",
  "tool_call_arguments",
  "content_type",
  "content_part_count",
  "content_part_shape",
  "content_part_type",
  "text_type",
  "conversation_size",
  "system_size",
  "image_shape",
  "file_shape",
  "file_name",
  "audio_shape",
  "audio_format",
  "attachment_data",
  "attachment_size",
  "attachment_total_size",
] as const;
export type MessageValidationRule = typeof MESSAGE_VALIDATION_RULES[number];

export const CATALOG_FAILURE_REASONS = [
  "upstream_not_found",
  "not_in_catalog",
  "price_limit",
  "catalog_stale",
  "catalog_http_error",
  "catalog_timeout",
  "catalog_fetch_failed",
  "catalog_invalid",
] as const;
export type CatalogFailureReason = typeof CATALOG_FAILURE_REASONS[number];

/** Response fields are untrusted at the observational boundary as well. */
export function boundedReasonDetail(
  reason: string,
  detail: unknown,
): string | undefined {
  if (
    typeof detail !== "string" || detail.length > 64 ||
    /[^a-z0-9_]/.test(detail)
  ) return undefined;
  if (reason === "upstream_rate_limited") {
    return detail === "status_429" ? detail : undefined;
  }
  if (reason === "upstream_forbidden") {
    return detail === "status_403" ? detail : undefined;
  }
  if (reason === "messages_invalid") {
    return MESSAGE_VALIDATION_RULES.some((rule) => rule === detail)
      ? detail
      : undefined;
  }
  if (reason === "model_unavailable") {
    return CATALOG_FAILURE_REASONS.some((rule) => rule === detail)
      ? detail
      : undefined;
  }
  if (
    reason === "upstream_http_error" || reason === "upstream_invalid_request"
  ) {
    return /^status_[45][0-9]{2}$/.test(detail) ? detail : undefined;
  }
  return undefined;
}
