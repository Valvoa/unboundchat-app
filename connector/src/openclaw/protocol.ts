// SPDX-License-Identifier: MIT
export class OpenClawError extends Error {
  constructor(readonly code: string, readonly outcome: "rejected" | "unknown" = "rejected") { super(code); }
}
export function object(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}
export function check(value: unknown, code = "openclaw_invalid_frame"): asserts value {
  if (!value) throw new OpenClawError(code);
}
export const text = (value: unknown): value is string => typeof value === "string" && value.length > 0;
export const integer = (value: unknown): value is number => typeof value === "number" && Number.isSafeInteger(value) && value >= 0;
export interface GatewayEvent { type: "event"; event: string; payload?: unknown; seq?: number }
export interface GatewayResponse { type: "res"; id: string; ok: boolean; payload?: unknown; error?: { code: string; message: string; details?: Record<string, unknown>; retryable?: boolean; retryAfterMs?: number } }
/** The envelope is closed; message bodies deliberately stay open (v4 schema).
 * https://github.com/openclaw/openclaw/blob/v2026.10.5/packages/gateway-protocol/src/schema/logs-chat.ts#L409 */
export function parseFrame(raw: unknown): GatewayEvent | GatewayResponse {
  check(typeof raw === "string", "openclaw_invalid_frame");
  let value: unknown;
  try { value = JSON.parse(raw); } catch (error) { throw new OpenClawError("openclaw_invalid_json"); }
  check(object(value));
  if (value.type === "res") {
    check(Object.keys(value).every(k => ["type", "id", "ok", "payload", "error"].includes(k)) && text(value.id) && typeof value.ok === "boolean");
    if (!value.ok) check(object(value.error) && text(value.error.code) && typeof value.error.message === "string" && (value.error.details === undefined || object(value.error.details)) && (value.error.retryable === undefined || typeof value.error.retryable === "boolean") && (value.error.retryAfterMs === undefined || integer(value.error.retryAfterMs)));
    return value as unknown as GatewayResponse;
  }
  if (value.type === "event") {
    check(Object.keys(value).every(k => ["type", "event", "payload", "seq", "stateVersion", "recipientProfileId"].includes(k)) && text(value.event) && (value.seq === undefined || integer(value.seq)));
    return value as unknown as GatewayEvent;
  }
  throw new OpenClawError("openclaw_unknown_frame");
}
export interface Hello {
  type: "hello-ok"; protocol: 4;
  server: { version: string; connId: string };
  features: { methods: string[]; events: string[] };
  auth: { role: string; scopes: string[]; deviceToken?: string };
  policy: { maxPayload: number; maxBufferedBytes: number; tickIntervalMs: number; attachments?: Record<string, unknown> };
}
export function hello(value: unknown): Hello {
  check(object(value) && value.type === "hello-ok" && value.protocol === 4, "openclaw_protocol_mismatch");
  check(object(value.server) && text(value.server.version) && text(value.server.connId) && object(value.features) && Array.isArray(value.features.methods) && value.features.methods.every(text) && Array.isArray(value.features.events) && value.features.events.every(text));
  check(object(value.auth) && value.auth.role === "operator" && Array.isArray(value.auth.scopes) && value.auth.scopes.every(text) && (value.auth.deviceToken === undefined || text(value.auth.deviceToken)));
  check(object(value.policy) && integer(value.policy.maxPayload) && value.policy.maxPayload > 0 && integer(value.policy.maxBufferedBytes) && value.policy.maxBufferedBytes > 0 && integer(value.policy.tickIntervalMs) && value.policy.tickIntervalMs > 0);
  return value as unknown as Hello;
}

export type OperationalCode = "openclaw_connected" | "openclaw_disconnected" | "openclaw_pairing_pending" | "openclaw_reconnect" | "openclaw_timeout_unknown" | "openclaw_invalid_frame" | "openclaw_invalid_json" | "openclaw_unknown_frame" | "openclaw_unknown_event" | "openclaw_callback_failed" | "openclaw_recovery_failed" | "openclaw_delivery_failed" | "openclaw_compaction_failed" | "openclaw_history_unmapped"
  | "openclaw_root_route_preserved" | "openclaw_root_route_restored"
  | "openclaw_action_started" | "openclaw_action_ok" | "openclaw_action_failed" | "openclaw_action_unknown"
  | "openclaw_history_full_started" | "openclaw_history_delta_started" | "openclaw_history_page_ok"
  | "openclaw_history_cursor_reset" | "openclaw_invalid_history_page" | "openclaw_invalid_run_ownership"
  | "openclaw_import_coalesced" | "openclaw_import_started" | "openclaw_import_ok" | "openclaw_import_failed" | "openclaw_import_unknown" | "openclaw_recovery_unknown"
  | "openclaw_media_started" | "openclaw_media_ok" | "openclaw_media_failed" | "openclaw_media_unknown"
  | "openclaw_run_ownership_unknown" | "openclaw_run_outcome_unknown" | "openclaw_run_reconciled" | "openclaw_stop_started" | "openclaw_stop_ok" | "openclaw_stop_failed" | "openclaw_stop_unknown"
  | "openclaw_metadata_deferred" | "openclaw_metadata_flushed" | "openclaw_metadata_failed"
  | "openclaw_send_placement_retry" | "openclaw_send_placement_failed"
  | "openclaw_rich_unmapped" | "openclaw_run_failed" | "openclaw_run_aborted"
  | "openclaw_app_event_unrepresentable" | "openclaw_message_unrepresentable" | "openclaw_history_message_skipped"
  | "openclaw_approval_unrepresentable" | "openclaw_empty_text_skipped"
  | "openclaw_conversation_unrepresentable" | "openclaw_artifact_expired" | "openclaw_cron_job_id_bounded"
  | "openclaw_error_type_gateway" | "openclaw_error_type_native" | "openclaw_error_type_other"
  | "openclaw_unsafe_artifact_url" | "openclaw_attachment_too_large" | "openclaw_invalid_artifact"
  | "openclaw_media_owner_required" | "openclaw_media_integrity" | "openclaw_media_recipient_unavailable"
  | "openclaw_media_storage_overflow" | "openclaw_approval_review_unavailable"
  | "openclaw_approval_resolve_failed" | "openclaw_approval_resolve_unknown" | "openclaw_approval_resolve_ok"
  | "openclaw_approval_expired" | "openclaw_approval_execution_failed" | "openclaw_approval_denied"
  | "openclaw_approval_repeat_held" | "openclaw_approval_repeat_honoured" | "openclaw_approval_repeat_released"
  | "openclaw_approval_repeat_absent" | "openclaw_approval_repeat_failed"
  | "openclaw_approval_denial_shortened" | "openclaw_approval_denial_unrepresentable"
  | "openclaw_rpc_not_linked" | "openclaw_rpc_not_paired" | "openclaw_rpc_agent_timeout"
  | "openclaw_rpc_invalid_request" | "openclaw_rpc_forbidden" | "openclaw_rpc_approval_not_found"
  | "openclaw_rpc_unavailable" | "openclaw_rpc_other";
/** No free text, RPC payloads, remote errors, URLs or identifiers enter logs. */
export type OperationalLog = (event: { code: OperationalCode; count: number }) => void;
