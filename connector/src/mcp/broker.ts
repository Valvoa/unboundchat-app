// SPDX-License-Identifier: MIT
import { record, requireValue } from "../shared/errors";
import { stableJson } from "../shared/wire";
import { PhoneStore, terminal, toolError, validAnswer } from "./store";
import type { PhoneAnswer, PhoneAppPort, PhoneAppTransport, PhoneReceipt, PhoneRequestEvent } from "./transport";
import { validMediaResult } from "./media";

export class PhoneBroker implements PhoneAppPort {
  private online = new Set<string>();
  private waiters = new Set<() => void>();
  private stopped = false;
  constructor(readonly store: PhoneStore, private transport: PhoneAppTransport | undefined, readonly waitMs: number, readonly now: () => number) {
    transport?.attachPhone(store.bindingId, this);
  }
  private scope(bindingId: string, phoneId: string) {
    requireValue(!this.stopped && bindingId === this.store.bindingId && /^[0-9a-f]{32}$/.test(phoneId), "phone_scope_denied", 403);
    this.store.core.binding(bindingId);
  }
  setOnline(bindingId: string, phoneId: string, online: boolean) {
    this.scope(bindingId, phoneId);
    requireValue(!online || this.online.has(phoneId) || this.online.size < 10, "phone_quota_exceeded", 429);
    if (online) this.online.add(phoneId); else this.online.delete(phoneId);
    this.store.core.log(online ? "phone_online" : "phone_offline");
    if (online) {
      for (const row of this.store.rows()) {
        const event = JSON.parse(row.event) as PhoneRequestEvent;
        if (event.phone_id === phoneId) this.dispatch(event);
      }
    }
    this.signal();
  }
  isOnline(phoneId: string) { return !!this.transport && this.online.has(phoneId); }
  phones() { return [...this.online].map(phone_id => ({ phone_id, available: this.isOnline(phone_id) })); }
  pending(bindingId: string, phoneId: string, after: number, limit: number) {
    this.scope(bindingId, phoneId);
    requireValue(Number.isSafeInteger(after) && after >= 0 && Number.isInteger(limit) && limit >= 1 && limit <= 50, "invalid_phone_page");
    const items: PhoneRequestEvent[] = [];
    for (const row of this.store.rows()) {
      const event = JSON.parse(row.event) as PhoneRequestEvent;
      if (event.phone_id !== phoneId || event.sequence <= after || !this.store.enabled(event.tool)) continue;
      const receipt = this.store.get(event.request_id, this.now())!;
      if (terminal(receipt)) continue;
      // Paging is itself a delivery. Once fetched, cancellation cannot claim no effect.
      this.store.markSent(event.request_id);
      items.push(event);
      if (items.length === limit) break;
    }
    return { items, next: items.at(-1)?.sequence ?? after };
  }
  dispatch(event: PhoneRequestEvent) {
    if (!this.isOnline(event.phone_id) || !this.store.enabled(event.tool)) return;
    const row = this.store.row(event.request_id)!;
    if (row.sent || terminal(this.store.get(event.request_id, this.now())!)) return;
    // Persist before handoff. A crash can lose the hint; durable paging keeps the request reachable.
    this.store.markSent(event.request_id);
    try { this.transport!.publishPhone(event); this.store.core.log("phone_request_dispatched"); }
    catch (error) { this.store.core.log("phone_transport_unavailable"); }
  }
  complete(bindingId: string, phoneId: string, requestId: string, answer: PhoneAnswer) {
    this.scope(bindingId, phoneId);
    const row = this.store.row(requestId);
    requireValue(row, "phone_request_not_found", 404);
    const event = JSON.parse(row.event) as PhoneRequestEvent;
    requireValue(event.phone_id === phoneId, "phone_scope_denied", 403);
    requireValue(validAnswer(answer), "invalid_phone_answer");
    const json = JSON.stringify(answer);
    requireValue(Buffer.byteLength(json) <= 65536, "phone_answer_too_large", 413);
    const current = this.store.get(requestId, this.now())!;
    const next = { ...answer, request_id: requestId, expires_at_ms: event.expires_at_ms };
    if (terminal(current)) {
      requireValue(stableJson(current) === stableJson(next), "phone_result_conflict", 409);
      return;
    }
    requireValue(this.store.enabled(event.tool), "phone_tool_disabled", 403);
    requireValue(row.sent === 1, "phone_request_not_delivered", 409);
    requireValue(answer.state !== "queued" && (current.state !== "executing" || !["queued", "awaiting_user"].includes(answer.state)), "invalid_phone_transition", 409);
    // Results carry opaque media IDs/handles, never phone paths or content URIs.
    requireValue(!hasUnsafeReference(answer.result), "unsafe_phone_reference");
    requireValue(answer.state !== "succeeded" || validMediaResult(event.tool, answer.result), "invalid_phone_media");
    this.store.core.transaction(() => {
      this.store.admitAnswer(requestId, next);
      this.store.save(requestId, next);
      this.store.core.log(terminal(answer) ? "phone_request_settled" : "phone_request_progress");
    });
    this.signal();
  }
  cancel(requestId: string): PhoneReceipt {
    const current = this.store.get(requestId, this.now());
    if (!current) return toolError("not_found", requestId);
    if (terminal(current)) return current;
    if (this.store.row(requestId)!.sent) return { ...current, error: { code: "too_late", retryable: false, retry_after_ms: 0 } };
    const cancelled = { ...toolError("cancelled", requestId, current.expires_at_ms), state: "cancelled" as const };
    this.store.save(requestId, cancelled);
    this.store.core.log("phone_request_cancelled");
    this.signal();
    return cancelled;
  }
  async call(tool: string, args: Record<string, unknown>): Promise<PhoneReceipt> {
    const created = this.store.create(tool, args, this.now());
    if (created.event) this.dispatch(created.event);
    if (terminal(created.receipt)) return created.receipt;
    const requestId = created.receipt.request_id;
    const offline = (): PhoneReceipt => this.store.row(requestId)!.sent
      ? toolError("device_offline", requestId, created.receipt.expires_at_ms, true)
      : { ...this.store.get(requestId, this.now())!, error: { code: "device_offline", retryable: true, retry_after_ms: 1000 } };
    if (!this.isOnline(args.phone_id as string)) return offline();
    const current = this.store.get(requestId, this.now())!;
    if (terminal(current) || current.state === "awaiting_user") return current;
    if (this.waiters.size >= 128) return toolError("quota_exceeded", requestId, current.expires_at_ms, true);
    return new Promise(resolve => {
      const finish = (receipt: PhoneReceipt) => { clearTimeout(timer); this.waiters.delete(changed); resolve(receipt); };
      const changed = () => {
        const receipt = this.store.get(requestId, this.now())!;
        if (terminal(receipt) || receipt.state === "awaiting_user") finish(receipt);
        else if (!this.isOnline(args.phone_id as string)) finish(offline());
      };
      const timer = setTimeout(() => {
        this.store.core.log("phone_request_timed_out");
        finish(toolError("timed_out", requestId, current.expires_at_ms, true));
      }, Math.min(this.waitMs, Math.max(1, current.expires_at_ms - this.now())));
      this.waiters.add(changed);
      changed();
    });
  }
  signal() { for (const waiter of [...this.waiters]) waiter(); }
  stop() {
    this.online.clear();
    this.signal();
    this.stopped = true;
    this.transport?.detachPhone?.(this.store.bindingId);
  }
}
function hasUnsafeReference(value: unknown): boolean {
  if (Array.isArray(value)) return value.some(hasUnsafeReference);
  if (!record(value)) return false;
  return Object.entries(value).some(([key, child]) => ["path", "file_path", "uri", "content_uri"].includes(key) || hasUnsafeReference(child));
}
