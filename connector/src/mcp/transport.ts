// SPDX-License-Identifier: MIT
/** A negotiated phone channel beside AppTransport's frozen v3 chat events.
 * Only an authenticated app adapter may call this port. Do not expose it on HTTP.
 */
export type PhoneState = "queued" | "awaiting_user" | "executing" | "succeeded" | "denied" | "cancelled" | "expired" | "outcome_unknown";
export type PhoneEffect = "none" | "confirmed" | "unknown";
export interface PhoneError { code: string; retryable: boolean; retry_after_ms: number }
export interface PhoneAnswer {
  state: PhoneState;
  effect: PhoneEffect;
  result: unknown;
  error: PhoneError | null;
}
export interface PhoneReceipt extends PhoneAnswer { request_id: string; expires_at_ms: number }
export interface PhoneRequestEvent {
  type: "phone_request";
  version: 1;
  sequence: number;
  binding_id: string;
  request_id: string;
  idempotency_key: string;
  payload_hash: string;
  tool: string;
  phone_id: string;
  conversation_id: string | null;
  /** Stock Hermes cannot prove a chat route. This field must never grant permission. */
  context_verified: false;
  arguments: Record<string, unknown>;
  created_at_ms: number;
  expires_at_ms: number;
  execution_budget_ms: number;
}
export interface PhoneAppPort {
  setOnline(bindingId: string, phoneId: string, online: boolean): void;
  pending(bindingId: string, phoneId: string, after: number, limit: number): { items: PhoneRequestEvent[]; next: number };
  complete(bindingId: string, phoneId: string, requestId: string, answer: PhoneAnswer): void;
}
/** Implement alongside AppTransport. Paging is durable; publish is only a hint.
 * The phone must journal idempotency_key + payload_hash before any OS effect.
 */
export interface PhoneAppTransport {
  attachPhone(bindingId: string, port: PhoneAppPort): void;
  detachPhone?(bindingId: string): void;
  publishPhone(event: PhoneRequestEvent): void;
  /** Resolve only encrypted media owned by this binding/phone. No HTTP URLs or OS paths. */
  readPhoneMedia?(bindingId: string, phoneId: string, mediaId: string, maxBytes: number): Promise<Uint8Array>;
}
