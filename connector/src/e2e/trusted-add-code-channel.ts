// SPDX-License-Identifier: MIT
import { ExtensionQuotaRefusal, ExtensionReadRefusal, ExtensionRpcFence } from './extension-rpc-fence';
import { canonical, hex, random } from "./crypto";
import { exact, type Envelope } from "./wire";
import type { TrustedAddCodeChannel } from "./trusted-add-code";

type Route = Parameters<TrustedAddCodeChannel["register"]>[0];
type ReadJob = { kind: string; endpoint: string; request: any };
const quotaCodes: Record<string, string> = {
  member_binding: "trusted_add_code_quota_member_binding", member_ip: "trusted_add_code_quota_member_ip",
  poll_binding: "trusted_add_code_quota_poll_binding", cleanup_binding: "trusted_add_code_quota_cleanup_binding", cleanup_ip: "trusted_add_code_quota_cleanup_ip",
  verification_ip: "trusted_add_code_quota_verification_ip", verification_binding: "trusted_add_code_quota_verification_binding",
  creation: "trusted_add_code_quota_creation", creation_ip: "trusted_add_code_quota_creation_ip", fetch_ip: "trusted_add_code_quota_fetch_ip",
  fetch_account: "trusted_add_code_quota_fetch_account", fetch_locator: "trusted_add_code_quota_fetch_locator",
  ticket_ip: "trusted_add_code_quota_ticket_ip", ticket: "trusted_add_code_quota_ticket",
  evidence_endpoint: "trusted_add_code_quota_evidence_endpoint", evidence_plan: "trusted_add_code_quota_evidence_plan", status_pair: "trusted_add_code_quota_status_pair", notice: "trusted_add_code_quota_notice",
  admission_fence: "trusted_add_code_quota_admission_fence", route_capacity: "trusted_add_code_quota_route_capacity", live_capacity: "trusted_add_code_quota_live_capacity",
  live_binding: "trusted_add_code_quota_live_binding", live_account: "trusted_add_code_quota_live_account", ticket_attempts: "trusted_add_code_quota_ticket_attempts",
  ticket_queue: "trusted_add_code_quota_ticket_queue", read_queue: "trusted_add_code_quota_read_queue", notice_capacity: "trusted_add_code_quota_notice_capacity",
  status_capacity: "trusted_add_code_quota_status_capacity", plan_capacity: "trusted_add_code_quota_plan_capacity", origin_capacity: "trusted_add_code_quota_origin_capacity",
  mailbox_socket_capacity: "trusted_add_code_quota_mailbox_socket_capacity", read_socket_capacity: "trusted_add_code_quota_read_socket_capacity",
};
const phaseCodes: Record<string, string> = {
  add_code_work_ready: "trusted_add_code_phase_subscription_ms", add_code_offer_published: "trusted_add_code_phase_offer_ms",
  add_code_ticket_registered: "trusted_add_code_phase_route_ms", add_code_ticket_closed: "trusted_add_code_phase_cleanup_ms",
  add_code_notice_stored: "trusted_add_code_phase_notice_ms", add_code_status_registered: "trusted_add_code_phase_metadata_ms",
  add_code_plan_registered: "trusted_add_code_phase_metadata_ms", add_code_ticket_packets: "trusted_add_code_phase_ticket_ms",
  add_code_ticket_result_stored: "trusted_add_code_phase_ticket_result_ms", add_code_read_requests: "trusted_add_code_phase_read_ms",
  add_code_read_result_stored: "trusted_add_code_phase_read_result_ms",
};
/** Negotiated r6 adapter. Queue reads never consume App or frozen Pair slots. */
export class MailboxTrustedAddCodeChannel implements TrustedAddCodeChannel {
  readonly revision = 6;
  #grouped: (pair: string) => boolean = () => false;
  excludeGrouped(predicate: (pair: string) => boolean) { this.#grouped = predicate; }
  #handlers: Parameters<TrustedAddCodeChannel["listen"]>[0] | undefined;
  readonly #routes = new Map<string, Route>();
  readonly #saved = new Map<string, string>();
  #reply: { type: string; id?: string; resolve: (value: any) => void; reject: (error: Error) => void } | undefined;
  #tail: Promise<void> = Promise.resolve();
  #closed = false;
  #nextPoll = 0;
  #queueMs = 0;
  #subscription: string | undefined;
  #workVersion = 1;
  #drainedVersion = 0;
  #pendingReads: ReadJob[] = [];
  #readVersion = 0;
  #readPageFull = false;
  #readRetryAt = 0;
  #wake: (() => void) | undefined;
  constructor(readonly send: (frame: Record<string, unknown>) => Promise<void>, readonly log: (code: string, count?: number) => void, readonly abort: (error: Error) => void = () => {}, readonly fence = new ExtensionRpcFence()) {}
  listen(handlers: Parameters<TrustedAddCodeChannel["listen"]>[0]): () => void {
    if (this.#closed || this.#handlers) throw Error("work_busy");
    this.#handlers = handlers;
    // The runtime calls synchronize inside its existing serialized mailbox
    // pump. A second timer could steal an uncorrelated App error response.
    return () => { this.#handlers = undefined; };
  }

  /** A separate transport extension leaves every r6 inner frame unchanged. */
  subscribeWork(wake: () => void): Promise<boolean> {
    return this.serial(async () => {
      const request_id = hex(random(16));
      this.#wake = wake;
      try {
        const result = await this.rpc({ type: "add_code_work_subscribe", request_id }, "add_code_work_ready");
        exact(result, ["type", "request_id"]);
        if (result.request_id !== request_id) throw Error("mailbox_receipt_mismatch");
        this.#subscription = request_id;
        this.log("trusted_add_code_work_push_enabled");
        return true;
      } catch (error) {
        if (!(error instanceof Error) || !["unknown_operation", "not_found", "unsupported_operation"].includes(error.message)) throw error;
        this.#wake = undefined;
        this.log("trusted_add_code_work_push_unsupported");
        return false;
      }
    });
  }

  private serial<T>(work: () => Promise<T>): Promise<T> {
    const queued = performance.now();
    const result = this.#tail.then(() => {
      this.#queueMs = Math.round(performance.now() - queued);
      return this.fence.run(work);
    }).catch(error => {
      // A late uncorrelated receipt must never become the next App receipt.
      if (error instanceof Error && ["mailbox_timeout_unknown", "mailbox_receipt_mismatch", "invalid_shape", "limit_exceeded"].includes(error.message)) {
        this.log("trusted_add_code_channel_fenced"); this.close(); this.abort(error);
      }
      throw error;
    });
    this.#tail = result.then(() => {}, () => {});
    return result;
  }
  private async rpc(frame: Record<string, unknown>, type: string): Promise<any> {
    if (this.#closed) throw Error("mailbox_closed");
    let timer: ReturnType<typeof setTimeout> | undefined;
    const started = performance.now();
    this.log("trusted_add_code_queue_ms", this.#queueMs);
    try {
      const reply = new Promise<any>((resolve, reject) => {
        this.#reply = { type, ...(this.#subscription ? { id: hex(random(16)) } : {}), resolve, reject };
        timer = setTimeout(() => reject(Error("mailbox_timeout_unknown")), 15000);
      });
      const outer = this.#reply!.id ? { type: "add_code_rpc", request_id: this.#reply!.id, frame } : frame;
      const [, result] = await Promise.all([this.send(outer), reply]);
      return result;
    } catch (error) {
      // Matched quota and read refusals were reported by receive.
      if (!(error instanceof ExtensionQuotaRefusal) && !(error instanceof ExtensionReadRefusal)) this.log("trusted_add_code_channel_delivery_unknown");
      throw error;
    }
    finally {
      clearTimeout(timer); this.#reply = undefined;
      this.log(phaseCodes[type] ?? "trusted_add_code_rpc_ms", Math.round(performance.now() - started));
    }
  }
  register(route: Route): Promise<void> {
    if (this.#grouped(route.pair_id)) return Promise.resolve();
    return this.serial(async () => {
      if (!route.header) throw Error("invalid_shape");
      const result = await this.rpc({ type: "add_code_ticket_register", ticket_id: route.ticket_id, header: route.header }, "add_code_ticket_registered");
      exact(result, ["type", "ticket_id"]);
      if (result.ticket_id !== route.ticket_id) throw Error("mailbox_receipt_mismatch");
      this.#routes.set(route.ticket_id, route);
      this.log("trusted_add_code_route_ok");
    });
  }
  async registerOffer(route: Route, envelope: Envelope): Promise<void> {
    if (!this.#subscription) { await this.register(route); await this.offer(route.pair_id, envelope); return; }
    await this.serial(async () => {
      const result = await this.rpc({ type: "add_code_offer_publish", ticket_id: route.ticket_id, header: route.header, pair_id: route.pair_id, envelope }, "add_code_offer_published");
      exact(result, ["type", "ticket_id", "pair_id", "id"]);
      if (result.ticket_id !== route.ticket_id || result.pair_id !== route.pair_id || result.id !== envelope.header.id) throw Error("mailbox_receipt_mismatch");
      this.#routes.set(route.ticket_id, route);
      this.log("trusted_add_code_offer_batch_ok");
    });
  }
  retire(route: Parameters<TrustedAddCodeChannel["retire"]>[0]): Promise<void> {
    return this.serial(async () => {
      const result = await this.rpc({ type: "add_code_ticket_close", ticket_id: route.ticket_id, ...(route.completed === true ? { completed: true } : {}) }, "add_code_ticket_closed");
      exact(result, ["type", "ticket_id"]);
      if (result.ticket_id !== route.ticket_id) throw Error("mailbox_receipt_mismatch");
      this.#routes.delete(route.ticket_id);
    });
  }
  offer(pair_id: string, envelope: Envelope): Promise<void> { return this.send({ type: "pair", pair_id, envelope }); }
  storeGroupedResult(packet_hash: string, packet: import('./trusted-add-code').TicketPacket): Promise<void> {
    return this.serial(async () => {
      const result = await this.rpc({ type: 'add_code_ticket_result', packet_hash, packet }, 'add_code_ticket_result_stored');
      exact(result, ['type', 'ticket_id']);
      if (result.ticket_id !== packet.header.ticket_id) throw Error('mailbox_receipt_mismatch');
    });
  }
  pair(pair_id: string, envelope: Envelope): Promise<void> {
    return this.serial(async () => {
      const result = await this.rpc({ type: "add_code_notice", pair_id, envelope }, "add_code_notice_stored");
      exact(result, ["type", "pair_id", "id"]);
      if (result.pair_id !== pair_id || result.id !== envelope.header.id) throw Error("mailbox_receipt_mismatch");
    });
  }
  receive(frame: any): boolean {
    if (frame.type === "add_code_work_available") {
      exact(frame, ["type", "request_id"]);
      if (frame.request_id !== this.#subscription) throw Error("mailbox_receipt_mismatch");
      this.#workVersion++;
      this.log("trusted_add_code_work_wake_received");
      this.#wake?.(); return true;
    }
    let correlated = false;
    if (frame.type === "add_code_rpc_result") {
      exact(frame, ["type", "request_id", "response", ...("quota_scope" in frame ? ["quota_scope"] : [])]);
      if (!this.#reply?.id || frame.request_id !== this.#reply.id) throw Error("mailbox_receipt_mismatch");
      if ("quota_scope" in frame) {
        if (frame.response?.type !== "error" || frame.response.code !== "quota_exceeded" || typeof frame.quota_scope !== "string" || !Object.hasOwn(quotaCodes, frame.quota_scope)) throw Error("invalid_shape");
        this.log(quotaCodes[frame.quota_scope]!);
      }
      frame = frame.response; correlated = true;
    }
    if (correlated && frame?.type !== "error" && frame?.type !== this.#reply?.type) {
      this.#reply!.reject(Error("mailbox_receipt_mismatch")); return true;
    }
    if (this.#reply?.id && !correlated) return false;
    if (frame.type === "error" && this.#reply) {
      exact(frame, ["type", "code"]);
      const reasons = ["unavailable", "invalid_shape", "invalid_encoding", "unsupported_version", "unsupported_operation", "clock_skew", "pair_expired", "forbidden", "unauthenticated", "idempotency_conflict", "pair_used", "quota_exceeded", "limit_exceeded", "not_found", "unknown_operation", "temporarily_unavailable"];
      const reason = reasons.includes(frame.code) ? frame.code : "refused";
      this.log(`trusted_add_code_relay_${reason}`);
      this.#reply.reject(correlated && reason === "quota_exceeded" ? new ExtensionQuotaRefusal()
        : correlated && reason === "temporarily_unavailable" && this.#reply.type === "add_code_read_requests" ? new ExtensionReadRefusal() : Error(reason)); return true;
    }
    if (!this.#reply || frame.type !== this.#reply.type) return false;
    this.#reply.resolve(frame); return true;
  }
  private async metadata(): Promise<void> {
    const snapshot = this.#handlers?.snapshot?.();
    if (!snapshot) return;
    for (const [kind, routes] of [["status", snapshot.statuses], ["plan", snapshot.plans]] as const) {
      for (const route of routes) {
        if (this.#grouped(route.pair_id)) continue;
        const id = kind === "status" ? route.pair_id : route.plan_id, key = `${kind}:${id}`, value = canonical(route);
        if (this.#saved.get(key) === value) continue;
        const result = await this.rpc({ type: `add_code_${kind}_register`, route }, `add_code_${kind}_registered`);
        exact(result, ["type", kind === "status" ? "pair_id" : "plan_id"]);
        if ((kind === "status" ? result.pair_id : result.plan_id) !== id) throw Error("mailbox_receipt_mismatch");
        this.#saved.set(key, value);
      }
    }
  }
  synchronizeMetadata(): Promise<void> {
    return this.serial(async () => {
      if (this.#handlers && !this.#closed) await this.metadata();
    });
  }
  synchronize(force = false): Promise<void> {
    return this.serial(async () => {
      if (!this.#handlers || this.#closed) return;
      await this.metadata();
      if (this.#subscription && this.#drainedVersion === this.#workVersion) return;
      const version = this.#workVersion;
      if (!this.#subscription && !force && performance.now() < this.#nextPoll) return;
      // Drain already queued work on each serialized runtime tick. This does
      // not create or charge status reads; a five-second queue hold defeats
      // the client's bounded peer-transition refresh window.
      this.#nextPoll = performance.now() + 1000;
      for (const route of this.#routes.values()) {
        if (route.expires <= Date.now()) { this.#routes.delete(route.ticket_id); continue; }
        const inbox = await this.rpc({ type: "add_code_ticket_poll", ticket_id: route.ticket_id }, "add_code_ticket_packets");
        exact(inbox, ["type", "ticket_id", "packets"]);
        if (inbox.ticket_id !== route.ticket_id || !Array.isArray(inbox.packets) || inbox.packets.length > 30) throw Error("mailbox_receipt_mismatch");
        for (const item of inbox.packets) {
          exact(item, ["packet_hash", "packet"]);
          let packet;
          try { packet = this.#handlers.ticket(item.packet); }
          catch (error) { this.log("trusted_add_code_channel_unavailable"); continue; }
          // Reservation is durable before relay admission of B status.
          await this.metadata();
          const stored = await this.rpc({ type: "add_code_ticket_result", packet_hash: item.packet_hash, packet }, "add_code_ticket_result_stored");
          if (stored.ticket_id !== route.ticket_id) throw Error("mailbox_receipt_mismatch");
          this.#routes.delete(route.ticket_id);
        }
      }
      if (!this.#pendingReads.length) {
        // A refused poll admitted nothing. Keep this work version pending and
        // retry on a runtime tick after the hold, on the same socket.
        if (performance.now() < this.#readRetryAt) return;
        let reads;
        try { reads = await this.rpc({ type: "add_code_read_poll", limit: 8 }, "add_code_read_requests"); }
        catch (error) {
          if (!(error instanceof ExtensionReadRefusal)) throw error;
          this.#readRetryAt = performance.now() + 1000;
          this.log("trusted_add_code_read_deferred"); return;
        }
        exact(reads, ["type", "requests"]);
        if (!Array.isArray(reads.requests) || reads.requests.length > 8) throw Error("limit_exceeded");
        for (const job of reads.requests) exact(job, ["kind", "endpoint", "request"]);
        this.#pendingReads = reads.requests;
        this.#readVersion = version;
        this.#readPageFull = reads.requests.length === 8;
      }
      // Bound this turn's request chain while retaining the same eight-job
      // page. The mailbox pump can serve App work between slices; fetching a
      // smaller page instead would increase relay polling and quota pressure.
      const limit = this.#subscription ? 2 : 8;
      for (let handled = 0; this.#pendingReads.length && handled < limit; handled++) {
        const job = this.#pendingReads[0]!;
        if (this.#grouped(job.request?.request?.body?.pair_id ?? job.request?.pair_id)) { this.#pendingReads.shift(); continue; }
        let response;
        try {
          if (!this.#handlers.read) throw Error("unsupported_operation");
          response = this.#handlers.read(job.kind, job.endpoint, job.request);
        } catch (error) { this.log("trusted_add_code_channel_unavailable"); this.#pendingReads.shift(); continue; }
        const stored = await this.rpc({ type: "add_code_read_result", request_id: response.request_id, response }, "add_code_read_result_stored");
        if (stored.request_id !== response.request_id) throw Error("mailbox_receipt_mismatch");
        this.#pendingReads.shift();
      }
      // A concurrent wake remains dirty. A full page may have more work.
      if (this.#pendingReads.length) this.log("trusted_add_code_read_yielded", this.#pendingReads.length);
      else this.#drainedVersion = this.#readPageFull ? this.#readVersion - 1 : this.#readVersion;
    });
  }
  close(): void {
    this.#closed = true; this.#handlers = undefined;
    this.#pendingReads = [];
    this.#wake = undefined;
    this.#reply?.reject(Error("mailbox_closed")); this.#routes.clear(); this.#saved.clear();
  }
}
