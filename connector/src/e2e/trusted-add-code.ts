// SPDX-License-Identifier: MIT
import { readFileSync } from "node:fs";
import { C, canonical, cat, equal, hex, hpkeOpen, hpkeSeal, publicKey, random, sign, unhex } from "./crypto";
import { bootstrapEnvelope, bytes, exact, integer, openBootstrap, padded, unpad, verifyBootstrap, type Device, type DeviceList, type Envelope, type Identity, type QR } from "./wire";
import { checkProtocolTime } from "./protocol-time";
import { trustedChainPage, trustedInvitation } from "./trusted-add";
import { E2EStore } from "./store";
import { monotonicClock, rebaseWait, savedWait, type MonotonicClock, type SavedWait } from "../shared/clock";
import { E, codeHash, codePairValues, codeSignaturePayload, codeTranscript, comparisonContext, createCommitment, signCodeMessage, survivorHpkeContext, ticketHpkeContext, ticketRequestProof, ticketResultMac, verifyApproval, verifyCodeMessage, verifyComparison, type CodeOffer, type CodeTicket, type SignedCodeMessage } from "./trusted-add-code-wire";

const version = { extension: "trusted_add_code_v1", revision: 6 } as const;
const terminalStates = new Set(["committed", "cancelled", "expired", "stale", "failed"]);
// Each chain page spends a request and a result of the frozen 16-packet Pair
// allowance; hello, challenge, proof, readiness and comparison need five more.
const chainPageLimit = 5;
// CLOCK_BOOTTIME includes suspend. A changed/unknown boot conservatively expires
// pending enrollment, unlike a retry backoff which may safely restart its wait.
export const deadlineClock: MonotonicClock = process.platform === "linux"
  ? { id: monotonicClock.id, now: () => Math.floor(Number(readFileSync("/proc/uptime", "utf8").split(" ")[0]) * 1000) }
  : monotonicClock;
export interface TicketPacket { header: Record<string, any>; enc: string; ciphertext: string }
export interface CodePlan {
  plan_id: string; clientActionId: string; next_epoch: number; previous: string;
  remove: string[]; added: Device | null; proposals: any[]; requester: string;
  pair_id: string | null; predecessor: DeviceList; state: string;
  candidate_hash: string | null; result: DeviceList | null;
}
type CodeStateName = "offered" | "joining" | "comparing" | "joiner_confirmed" | "approved" | "staging" | "committed" | "cancelled" | "expired" | "stale" | "failed";
interface CodeState {
  local_id: string;
  state: CodeStateName;
  request: Record<string, any>;
  request_hash: string;
  offer: CodeOffer | null;
  offer_hash: string;
  invitation_hash: string;
  ticket_hash: string;
  ticket_id: string;
  ticket: CodeTicket | null;
  ticket_seed: string | null;
  connector_nonce: string | null;
  pair_id: string;
  expires: number;
  deadline: SavedWait;
  offer_response: Envelope;
  reserved: Device | null;
  accepted_packet: string | null;
  ticket_response: TicketPacket | null;
  chain_through: number;
  hello: unknown | null;
  challenge: Envelope | null;
  transcript: Record<string, any> | null;
  proof: any | null;
  readiness: SignedCodeMessage | null;
  comparison: SignedCodeMessage | null;
  approval: SignedCodeMessage | null;
  approval_hash: string | null;
  plan_id: string | null;
  plan_binding: SignedCodeMessage | null;
  list: DeviceList | null;
  receipt: SignedCodeMessage | null;
  terminal: SignedCodeMessage | null;
  packet_bytes: number;
  packet_count: number;
  packets: { id: string; hash: string; response: Envelope | null }[];
  terminal_replies?: { id: string; hash: string; response: Envelope }[];
  group_id?: string;
  issued?: number;
}
/** Channel installation is an explicit runtime prerequisite, including restart
 * registration and independent status/evidence delivery. No fallback is implied. */
export interface TrustedAddCodeChannel {
  readonly revision: 6;
  excludeGrouped?(predicate: (pair: string) => boolean): void;
  register(route: { ticket_id: string; pair_id: string; expires: number; header: Record<string, any> }): Promise<void>;
  registerOffer?(route: Parameters<TrustedAddCodeChannel["register"]>[0], envelope: Envelope): Promise<void>;
  synchronize(): Promise<void>;
  /** Admission metadata must precede notices; queued reads need not precede mutations. */
  synchronizeMetadata?(): Promise<void>;
  retire(route: { ticket_id: string; pair_id: string; expires: number; completed?: boolean }): Promise<void>;
  offer(pair_id: string, envelope: Envelope): Promise<void>;
  pair(pair_id: string, envelope: Envelope): Promise<void>;
  listen(handlers: {
    ticket(packet: TicketPacket): TicketPacket;
    status(request: SignedCodeMessage): Envelope;
    snapshot(): { statuses: any[]; plans: any[] };
    read(kind: string, endpoint: string, request: any): { type: string; request_id: string; enc: string; ciphertext: string };
    evidence(request: SignedCodeMessage): { type: "add_terminal_result"; request_id: string; enc: string; ciphertext: string };
  }): () => void;
}
/** One SQLite serialization domain covers reservation, authorization, membership
 * and terminal cleanup. Public methods never return before their durable write. */
export class TrustedAddCodeSessions {
  groupHooks?: {
    guard(pair: string): void;
    guardRead(endpoint: string): void;
    guardCancel(pair: string): void;
    verifyTicket?(pair: string, packet: TicketPacket): void;
    reserve(pair: string, device: Device, packet: string): void;
    updated(state: CodeState): void;
    notice?(group: string, kind: string, key: string, envelope: Envelope): void;
  };
  // The generic process clock does not promise suspend accounting on every OS.
  // An explicitly supplied clock is a runtime's trusted recovery contract;
  // otherwise advertise only with the Linux boot-time source above.
  get deadlineSupported(): boolean { return this.clock !== deadlineClock || process.platform === "linux"; }
  constructor(readonly store: E2EStore, readonly binding: string, readonly self: Identity,
    readonly log: (code: string, count?: number) => void = () => {}, readonly now = () => Date.now(), readonly clock = deadlineClock) {
    this.sweep();
  }
  private boundary<T>(stage: string, fn: () => T): T {
    const start = performance.now();
    this.log(`trusted_add_code_${stage}_started`);
    try { const result = fn(); this.log(`trusted_add_code_${stage}_ok`, Math.floor(performance.now() - start)); return result; }
    catch (error) {
      // Exception text can contain a crypto library value. Only this closed
      // classification reaches exported logs.
      const reason = error instanceof Error ? error.message : "";
      this.log("trusted_add_code_error_type_native");
      this.log(`trusted_add_code_${stage}_${reason === "pair_expired" ? "timed_out" : "failed"}`);
      this.log(reason === "forbidden" ? "trusted_add_code_error_forbidden" : reason === "idempotency_conflict" ? "trusted_add_code_error_conflict" : reason === "limit_exceeded" ? "trusted_add_code_error_limit" : "trusted_add_code_error_invalid");
      throw error;
    }
  }
  has(pairId: string): boolean { return this.store.get(this.binding, "code_pair", pairId) !== null; }
  private load(pairId: string): CodeState {
    bytes(pairId, 16);
    const s = this.store.get<CodeState>(this.binding, "code_pair", pairId);
    if (!s) throw Error("pair_used");
    this.log("trusted_add_code_operation", Number.parseInt(s.local_id.slice(0, 12), 16));
    return s;
  }
  private save(s: CodeState): void {
    this.log("trusted_add_code_operation", Number.parseInt(s.local_id.slice(0, 12), 16));
    this.store.put(this.binding, "code_pair", s.pair_id, s);
    if (s.group_id) this.groupHooks?.updated(s);
    this.log(`trusted_add_code_state_${s.state}`);
  }
  private live(s: CodeState, mutation = true): void {
    if (mutation && s.group_id) this.groupHooks?.guard(s.pair_id);
    if (terminalStates.has(s.state)) throw Error(s.state === "expired" ? "pair_expired" : "pair_used");
    const elapsed = Math.floor(this.clock.now()) - s.deadline.sampledAt;
    if (s.deadline.clock !== this.clock.id || elapsed < 0 || elapsed >= s.deadline.remaining || this.now() >= s.expires) throw Error("pair_expired");
    if (codeHash(this.store.list(this.binding)) !== s.request.list_hash) throw Error("stale_epoch");
  }
  private requester(s: CodeState, sender: string): Device {
    const d = this.store.list(this.binding).body.devices.find(d => d.id === sender && d.admin);
    if (!d || sender !== s.request.requester) throw Error("forbidden");
    return d;
  }
  /** Commit terminal cleanup outside a later rejecting transaction. */
  sweep(): void {
    const started = performance.now();
    let changed = false;
    try {
      const pending = this.store.entries<CodeState>(this.binding, "code_pair").map(row => row.value).filter(s => !terminalStates.has(s.state));
      // Background inspection must not crowd the bounded log or start an
      // empty transaction when no session needs a deadline check.
      if (!pending.length) return;
      this.store.transaction(() => {
        for (const s of pending) {
          try { this.live(s, false); }
          catch (error) {
            if (!(error instanceof Error) || !["pair_expired", "stale_epoch"].includes(error.message)) throw error;
            if (!changed) { this.log("trusted_add_code_sweep_started"); changed = true; }
            this.terminate(s, error.message === "pair_expired" ? "expired" : "stale", error.message);
          }
        }
      });
      if (changed) this.log("trusted_add_code_sweep_ok", Math.floor(performance.now() - started));
    } catch (error) {
      const reason = error instanceof Error ? error.message : "";
      this.log("trusted_add_code_error_type_native");
      this.log(reason === "pair_expired" ? "trusted_add_code_sweep_timed_out" : "trusted_add_code_sweep_failed");
      this.log(reason === "forbidden" ? "trusted_add_code_error_forbidden" : reason === "idempotency_conflict" ? "trusted_add_code_error_conflict" : reason === "limit_exceeded" ? "trusted_add_code_error_limit" : "trusted_add_code_error_invalid");
      throw error;
    }
  }
  offer(sender: string, body: any, url: string, group?: { group_id: string; issued: number; expires: number }): { pair_id: string; envelope: Envelope } {
    this.sweep();
    return this.boundary("offer", () => this.store.transaction(() => {
      if (!this.deadlineSupported) throw Error("upgrade_required");
      exact(body, ["request", "owner_signature"]);
      const r = body.request;
      verifyCodeMessage("offer-request", { body: r, signature: body.owner_signature }, this.store.list(this.binding).body.owner_key);
      const current = this.store.list(this.binding), d = current.body.devices.find(d => d.id === sender && d.admin);
      const origin = new URL(url).origin.replace(/^wss:/, "https:");
      if (!d || r.requester !== sender || r.binding !== this.binding || r.owner_key !== current.body.owner_key || r.origin !== origin) throw Error("forbidden");
      const fingerprint = codeHash(body), previous = this.store.get<{ pair_id: string; hash: string }>(this.binding, "code_action", r.clientActionId);
      if (previous) {
        if (previous.hash !== fingerprint) throw Error("idempotency_conflict");
        const saved = this.load(previous.pair_id);
        if (terminalStates.has(saved.state)) throw Error(saved.state === "expired" ? "pair_expired" : "pair_used");
        return { pair_id: saved.pair_id, envelope: saved.offer_response };
      }
      if (this.store.get(this.binding, "code_record_id", r.record_id) || this.store.get(this.binding, "code_record_salt", r.record_salt)) throw Error("idempotency_conflict");
      if (r.epoch !== current.body.epoch || r.list_hash !== codeHash(current)) throw Error("stale_epoch");
      if (current.body.epoch > 1024 || current.body.devices.length >= 32) throw Error("limit_exceeded");
      if (this.store.get(this.binding, "pair_offer", r.clientActionId) || this.store.get(this.binding, "prepare", r.clientActionId)) throw Error("idempotency_conflict");
      // A grouped row represents two inseparable live sibling reservations.
      const slots = this.store.entries<CodeState>(this.binding, "code_pair").filter(x => !terminalStates.has(x.value.state))
        .reduce((count, row) => count + (row.value.group_id ? 2 : 1), 0);
      if (slots + (group ? 2 : 1) > 2) throw Error("limit_exceeded");
      const parsed = new URL(url);
      if (!["https:", "wss:"].includes(parsed.protocol) || parsed.href !== url || parsed.username || parsed.password || parsed.search || parsed.hash) throw Error("invalid_shape");
      const issued = group?.issued ?? this.now(), expires = group?.expires ?? issued + 600000;
      if (group) checkProtocolTime(issued, expires, this.now(), "peer", 120000, "pair_expired");
      const deadline = savedWait(this.clock, expires - this.now()), ticketSeed = random(32), dself = this.self.device;
      let pair_id = hex(random(16)), ticket_id = hex(random(16));
      while (this.has(pair_id) || this.store.get(this.binding, "pair", pair_id)) pair_id = hex(random(16));
      while (this.store.get(this.binding, "code_ticket_route", ticket_id)) ticket_id = hex(random(16));
      try {
        this.store.reserve(this.binding, pair_id, 2097152);
        const qr: QR = { v: 1, url, binding: this.binding, mode: "e2e_v1", pair_id, secret: hex(random(32)), issued, expires, connector_id: dself.id, connector_key_id: dself.key_id, connector_sign: dself.sign_key, connector_enc: dself.enc_key };
        const invitation = trustedInvitation(qr, current, false, this.self);
        const record = { origin: r.origin, locator: r.locator, record_id: r.record_id, record_salt: r.record_salt };
        const ticket: CodeTicket = { ...version, ...record, ticket_id, ticket_key: hex(random(32)), bootstrap_enc: hex(publicKey("X25519", ticketSeed)), issued, expires: qr.expires };
        const base = { ...version, ...record, requester: sender, offer_action_id: r.clientActionId, ticket_hash: codeHash(ticket), invitation };
        const connector_nonce = hex(random(32));
        const offer = signCodeMessage("offer", { ...base, sas_commitment: createCommitment(base, connector_nonce) }, this.self.signing) as CodeOffer;
        const envelope = this.seal(d, "offer", { offer, ticket });
        const s: CodeState = { local_id: hex(random(16)), state: "offered", request: r, request_hash: fingerprint, offer, offer_hash: codeHash(offer), invitation_hash: codeHash(invitation), ticket_hash: codeHash(ticket), ticket_id: ticket.ticket_id, ticket, ticket_seed: hex(ticketSeed), connector_nonce, pair_id, expires: qr.expires, deadline, offer_response: envelope, reserved: null, accepted_packet: null, ticket_response: null, chain_through: 0, hello: null, challenge: null, transcript: null, proof: null, readiness: null, comparison: null, approval: null, approval_hash: null, plan_id: null, plan_binding: null, list: null, receipt: null, terminal: null, packet_bytes: 0, packet_count: 0, packets: [] };
        if (group) { s.group_id = group.group_id; s.issued = issued; }
        this.save(s);
        this.store.put(this.binding, "code_action", r.clientActionId, { pair_id, hash: fingerprint });
        this.store.put(this.binding, "code_ticket_route", ticket.ticket_id, { pair_id });
        this.store.put(this.binding, "code_record_id", r.record_id, { pair_id });
        this.store.put(this.binding, "code_record_salt", r.record_salt, { pair_id });
        if (this.store.get(this.binding, "trusted_add_code_owner_pass_capable", sender) === true) this.progress(s);
        return { pair_id, envelope };
      } finally { ticketSeed.fill(0); }
    }));
  }
  routes(): { ticket_id: string; pair_id: string; expires: number; header: Record<string, any> }[] {
    this.sweep();
    return this.store.entries<CodeState>(this.binding, "code_pair").filter(x => !x.value.group_id && !terminalStates.has(x.value.state)).map(({ value: s }) => ({
      ticket_id: s.ticket_id, pair_id: s.pair_id, expires: s.expires,
      header: { ...version, origin: s.request.origin, locator: s.request.locator, record_id: s.request.record_id, record_salt: s.request.record_salt, issued: (s.issued ?? s.expires - 600000), expires: s.expires },
    }));
  }
  /** Public saved-key admission metadata only; receipts stay encrypted locally. */
  relaySnapshot(): { statuses: any[]; plans: any[] } {
    return this.boundary("relay_snapshot", () => {
      this.sweep();
      const statuses: any[] = [], plans: any[] = [];
      for (const { value: s } of this.store.entries<CodeState>(this.binding, "code_pair")) {
        if (!s.reserved) continue;
        const predecessor = this.store.get<DeviceList>(this.binding, "list_epoch", String(s.request.epoch));
        if (!predecessor) throw Error("list_rollback");
        const requester = predecessor.body.devices.find(d => d.id === s.request.requester);
        if (!requester) throw Error("forbidden");
        if (this.now() < s.expires + 600000) statuses.push({ pair_id: s.pair_id, offer_hash: s.offer_hash, issued: (s.issued ?? s.expires - 600000), expires: s.expires, requester, joiner: s.reserved, transcript_hash: s.transcript ? codeHash(s.transcript) : null });
        if (s.plan_id && s.plan_binding) {
          const p = this.store.get<CodePlan>(this.binding, "membership_plan", s.plan_id)!;
          plans.push({ plan_id: p.plan_id, pair_id: s.pair_id, offer_hash: s.offer_hash, plan_binding_hash: codeHash(s.plan_binding), predecessor_epoch: p.predecessor.body.epoch, predecessor_hash: p.previous,
            survivors: p.predecessor.body.devices.map(device => ({ device, proposal_key: p.proposals.find(q => q.body.endpoint_id === device.id)?.body.enc_key ?? null })) });
        }
      }
      return { statuses, plans };
    });
  }
  readResult(kind: string, endpoint: string, request: any): { type: string; request_id: string; enc: string; ciphertext: string } {
    return this.boundary("read", () => {
      if (!["terminal", "join_status", "a_status", "member_status"].includes(kind)) throw Error("invalid_shape");
      this.groupHooks?.guardRead(endpoint);
      if (kind === "terminal" || kind === "join_status") {
        exact(request, ["type", "request"]);
        if (request.type !== (kind === "terminal" ? "add_terminal_fetch" : "add_code_join_status") || endpoint !== request.request?.body?.device_id) throw Error("forbidden");
      }
      if (kind === "terminal") return this.evidence(request.request);
      this.sweep();
      const b = request.request?.body ?? request, s = this.load(b.pair_id);
      let body: any, target: Device;
      if (kind === "join_status") {
        // Reuse the authoritative saved-key verifier and grace check.
        if (this.now() >= s.expires + 600000) throw Error("forbidden");
        this.joinStatus(request.request);
        if (endpoint !== s.reserved?.id) throw Error("forbidden");
        target = s.reserved; body = this.joinBody(s, b.request_id);
      } else {
        exact(request, ["type", "pair_id", "offer_hash", "request_id"]); bytes(request.request_id, 16);
        if (request.type !== "add_code_status_fetch" || b.offer_hash !== s.offer_hash) throw Error("scope_mismatch");
        target = this.store.list(this.binding).body.devices.find(d => d.id === endpoint)!;
        if (!target || endpoint !== (kind === "a_status" ? s.request.requester : s.reserved?.id)) throw Error("forbidden");
        if (kind === "member_status") this.budget(`status_${s.group_id ?? s.pair_id}`, 64, 600000);
        body = kind === "a_status" ? this.status(endpoint, { clientActionId: b.request_id, pair_id: b.pair_id, offer_hash: b.offer_hash }) : this.joinBody(s, b.request_id);
      }
      const signed = { body, signature: hex(sign(this.self.signing, cat(E("status-result"), C(body)))) };
      const sealed = hpkeSeal(unhex(target.enc_key), cat(E("status-response"), unhex(codeHash(request))), C(request), padded(signed, 65536));
      return { type: "add_code_status_result", request_id: b.request_id, enc: hex(sealed.enc), ciphertext: hex(sealed.ct) };
    });
  }
  /** Budgets are durable and bounded: caller-controlled misses share one slot.
   * Unknown clock origins retain the full window instead of refilling. */
  private budget(slot: string, limit: number, ms: number, lifetimeLimit?: number): void {
    this.store.transaction(() => {
      const old = this.store.get<{ count: number; total: number; wait: SavedWait }>(this.binding, "code_budget", slot);
      const wait = old ? rebaseWait(old.wait, this.clock, ms, ms) : savedWait(this.clock, ms);
      const count = old && wait.remaining > 0 ? old.count : 0, total = old?.total ?? 0;
      if (count >= limit || lifetimeLimit !== undefined && total >= lifetimeLimit) throw Error("limit_exceeded");
      this.store.put(this.binding, "code_budget", slot, { count: count + 1, total: total + 1, wait: wait.remaining > 0 ? wait : savedWait(this.clock, ms) });
    });
  }
  verifyAutoRead(): void { this.budget('evidence_global', 64, 60000); }
  chargeAutoRead(group: string, endpoint: string, plan: string | null): void {
    if (plan === null) this.budget(`status_${group}`, 64, 600000);
    else {
      this.budget(`evidence_${endpoint}`, 6, 60000);
      this.budget(`evidence_plan_${plan}`, 64, 600000);
    }
  }
  verifyGroupedTicket(group: string): void {
    this.budget("ticket_global", 60, 60000);
    this.budget(`ticket_group_${group}`, 6, 60000, 30);
  }
  redeem(packet: TicketPacket): TicketPacket {
    return this.boundary("ticket", () => {
      this.sweep();
      exact(packet, ["header", "enc", "ciphertext"]);
      if (C(packet).length > 10240) throw Error("limit_exceeded");
      const h = packet.header;
      bytes(h?.ticket_id, 16);
      const route = this.store.get<{ pair_id: string }>(this.binding, "code_ticket_route", h.ticket_id);
      if (!route) throw Error("pair_used");
      const fingerprint = codeHash(packet);
      const rejected = this.store.get<string[]>(this.binding, "code_ticket_rejected", h.ticket_id) ?? [];
      if (rejected.includes(fingerprint)) {
        this.log("trusted_add_code_ticket_rejected_cached");
        throw Error("invalid_signature");
      }
      // The relay accounts for POST attempts, including exact POST retries.
      // These independent connector budgets bound new verification work only;
      // a non-consuming poll is never another submission.
      const grouped = this.load(route.pair_id);
      if (grouped.group_id) {
        this.live(grouped);
        if (grouped.accepted_packet) {
          if (grouped.accepted_packet !== fingerprint) throw Error("pair_used");
          return grouped.ticket_response!;
        }
        if (this.groupHooks?.verifyTicket) this.groupHooks.verifyTicket(grouped.pair_id, packet);
        else this.verifyGroupedTicket(grouped.group_id);
      } else {
        this.budget("ticket_global", 60, 60000);
        this.budget(`ticket_verify_${h.ticket_id}`, 6, 60000);
      }
      let invalidPacket = false;
      try { return this.store.transaction(() => {
        const s = this.load(route.pair_id); this.live(s);
        if (s.accepted_packet) {
          if (s.accepted_packet !== fingerprint) throw Error("pair_used");
          return s.ticket_response!;
        }
        if (rejected.length >= 30) throw Error("limit_exceeded");
        invalidPacket = true;
        const ctx = ticketHpkeContext("request", s.ticket_hash, h);
        if (h.origin !== s.request.origin) throw Error("forbidden");
        bytes(packet.enc, 32); bytes(packet.ciphertext, 4112);
        const seed = unhex(s.ticket_seed!);
        let plain: Uint8Array;
        try { plain = hpkeOpen(seed, unhex(packet.enc), ctx.info, ctx.aad, unhex(packet.ciphertext)); }
        finally { seed.fill(0); }
        let request: any;
        try { request = unpad(plain); } finally { plain.fill(0); }
        exact(request, ["body", "proof", "signature"]);
        const b = request.body;
        verifyCodeMessage("ticket-redeem-signature", { body: b, signature: request.signature }, b.device.sign_key, request.proof);
        this.correlate(b, { ...version, origin: s.request.origin, ticket_id: s.ticket_id, ticket_hash: s.ticket_hash, request_id: h.request_id, issued: s.ticket!.issued, expires: s.expires });
        checkProtocolTime(b.issued, b.expires, this.now(), "self");
        bytes(request.proof, 32);
        if (!equal(unhex(request.proof), unhex(ticketRequestProof(s.ticket!.ticket_key, b)))) throw Error("invalid_signature");
        invalidPacket = false;
        try { this.store.assertNotRetired(this.binding, b.device.id); }
        catch (error) {
          invalidPacket = error instanceof Error && error.message === "untrusted_signer";
          throw error;
        }
        const all = [this.self.device, ...this.store.list(this.binding).body.devices];
        if (all.some(d => ["id", "key_id", "sign_key", "enc_key"].some(k => (d as any)[k] === b.device[k]))) { invalidPacket = true; throw Error("forbidden"); }
        const resultBody = { request_id: h.request_id, ticket_hash: s.ticket_hash, device: b.device, offer: s.offer! };
        const result = { body: resultBody, mac: ticketResultMac(s.ticket!.ticket_key, resultBody) };
        const rctx = ticketHpkeContext("result", s.ticket_hash, h), responsePlain = padded(result, 32768);
        let sealed: ReturnType<typeof hpkeSeal>;
        try { sealed = hpkeSeal(unhex(b.device.enc_key), rctx.info, rctx.aad, responsePlain); }
        finally { responsePlain.fill(0); }
        s.reserved = b.device; s.accepted_packet = fingerprint;
        if (s.group_id) this.groupHooks?.reserve(s.pair_id, b.device, fingerprint);
        s.ticket_response = { header: h, enc: hex(sealed.enc), ciphertext: hex(sealed.ct) };
        s.ticket = null; s.ticket_seed = null; s.state = "joining";
        this.save(s);
        this.progress(s);
        return s.ticket_response;
      }); } catch (error) {
        // Persist outside the rejected reservation transaction. Transient budget,
        // storage and response-sealing failures must remain retryable.
        if (invalidPacket) this.store.transaction(() => {
          const saved = this.store.get<string[]>(this.binding, "code_ticket_rejected", h.ticket_id) ?? [];
          if (!saved.includes(fingerprint) && saved.length < 30) this.store.put(this.binding, "code_ticket_rejected", h.ticket_id, [...saved, fingerprint]);
        });
        throw error;
      }
    });
  }
  private correlate(actual: any, expected: Record<string, any>): void {
    for (const [key, value] of Object.entries(expected)) if (canonical(actual[key] ?? null) !== canonical(value)) throw Error("scope_mismatch");
  }
  private seal(target: Device, operation: string, body: unknown): Envelope {
    return bootstrapEnvelope(this.binding, { kind: version.extension, revision: 6, operation, body }, this.self, target);
  }
  private putNotice(s: CodeState, kind: string, key: string, value: any): void {
    if (s.group_id) this.groupHooks?.notice?.(s.group_id, kind, key, value.envelope);
    this.store.put(this.binding, kind, key, value);
  }
  private terminalReply(s: CodeState, envelope: Envelope): Envelope {
    const hash = codeHash(envelope), replies = s.terminal_replies ?? [];
    const saved = replies.find(row => row.id === envelope.header.id);
    if (saved) {
      if (saved.hash !== hash) throw Error("idempotency_conflict");
      return saved.response;
    }
    // Retained relay bootstrap requests replay after every epoch reconnect.
    // Reuse the exact ciphertext durably: resealing a winner fills the frozen
    // relay packet quota even though the peer has sent nothing new.
    if (replies.length >= 16) throw Error("limit_exceeded");
    const response = this.seal(s.reserved!, "join_status", this.joinBody(s, envelope.header.id));
    if (replies.reduce((bytes, row) => bytes + C(row.response).length, 0) + C(response).length > 1048576) throw Error("limit_exceeded");
    s.terminal_replies = [...replies, { id: envelope.header.id, hash, response }];
    this.save(s);
    return response;
  }
  receive(pairId: string, envelope: Envelope): Envelope | null {
    this.sweep();
    return this.boundary("pair", () => {
      let proofFailure: unknown;
      const result = this.store.transaction(() => {
          const s = this.load(pairId);
          if (!s.reserved) throw Error("pair_used");
          const predecessor = this.store.get<DeviceList>(this.binding, "list_epoch", String(s.request.epoch))!.body.connector;
          if (terminalStates.has(s.state) && predecessor.key_id !== this.self.device.key_id && envelope.header.recipients[0]?.key_id === predecessor.key_id) {
            // The retired key cannot reveal the operation or inner abort. Only
            // authenticate B's outer envelope and serve its own durable winner;
            // this path grants no mutation or enrollment authority.
            verifyBootstrap(envelope, this.binding, predecessor, s.reserved);
            this.log("trusted_add_code_terminal_retry_ok");
            return this.terminalReply(s, envelope);
          }
          const payload = openBootstrap(envelope, this.binding, this.self, s.reserved);
          // A valid envelope from the reserved key authenticates association;
          // unassociated traffic above cannot kill an honest operation.
          exact(payload, ["kind", "revision", "operation", "body"]);
          if (payload.kind !== version.extension || payload.revision !== 6) throw Error("downgrade_refused");
          if (terminalStates.has(s.state)) {
            if (payload.operation !== "abort") throw Error(s.state === "expired" ? "pair_expired" : "pair_used");
            verifyCodeMessage("abort", payload.body, s.reserved.sign_key);
            this.correlate(payload.body.body, { ...version, pair_id: pairId, offer_hash: s.offer_hash, transcript_hash: s.transcript ? codeHash(s.transcript) : null });
            return this.terminalReply(s, envelope);
          }
          this.live(s);
          const fingerprint = codeHash(envelope), old = s.packets.find(p => p.id === envelope.header.id);
          if (old) { if (old.hash !== fingerprint) throw Error("idempotency_conflict"); return old.response; }
          if (s.packet_count >= 16 || s.packet_bytes + C(envelope).length > 1048576) throw Error("limit_exceeded");
          let response: Envelope | null = null;
          const b = payload.body;
          switch (payload.operation) {
            case "chain_request": {
              exact(b, ["device", "invitation_hash", "after_epoch"]);
              this.correlate(b, { device: s.reserved, invitation_hash: s.invitation_hash });
              integer(b.after_epoch);
              if (s.hello || b.after_epoch > s.chain_through || b.after_epoch >= s.request.epoch) throw Error("list_rollback");
              const chain = Array.from({ length: s.request.epoch }, (_, i) => this.store.get<DeviceList>(this.binding, "list_epoch", String(i + 1))!);
              if (chain.some(x => !x)) throw Error("list_rollback");
              const page = trustedChainPage(s.offer!.body.invitation, chain, b.after_epoch);
              s.chain_through = Math.max(s.chain_through, b.after_epoch + page.lists.length);
              // Before hello only chain pages occupy the route. A last page
              // that still has more leaves no room to confirm (local only).
              if (page.more && s.packets.length + 1 === chainPageLimit) this.log("trusted_add_code_history_too_long", chainPageLimit);
              response = this.seal(s.reserved, "chain_result", page);
              break;
            }
            case "hello": {
              exact(b, ["pair_id", "offer_hash", "invitation_hash", "sas_commitment", "device", "device_nonce"]);
              this.correlate(b, { pair_id: pairId, offer_hash: s.offer_hash, invitation_hash: s.invitation_hash, sas_commitment: s.offer!.body.sas_commitment, device: s.reserved });
              bytes(b.device_nonce, 32);
              if (s.chain_through !== s.request.epoch) throw Error("list_rollback");
              if (s.hello && canonical(s.hello) !== canonical(b)) throw Error("idempotency_conflict");
              s.hello = b;
              s.transcript ??= codeTranscript(s.offer!, s.reserved, b.device_nonce, s.connector_nonce!);
              const values = codePairValues(s.transcript, s.offer!.body.invitation.body.qr.secret);
              response = s.challenge ?? this.seal(s.reserved, "challenge", { transcript: s.transcript, connector_proof: values.connector_proof, connector_signature: signCodeMessage("pair-transcript", s.transcript, this.self.signing).signature });
              s.challenge = response;
              break;
            }
            case "proof": {
              try {
                exact(b, ["transcript", "device_proof", "connector_proof", "device_signature", "connector_signature"]);
                if (!s.transcript || canonical(b.transcript) !== canonical(s.transcript)) throw Error("scope_mismatch");
                const values = codePairValues(s.transcript, s.offer!.body.invitation.body.qr.secret);
                bytes(b.device_proof, 32); bytes(b.connector_proof, 32);
                if (!equal(unhex(b.device_proof), unhex(values.device_proof)) || !equal(unhex(b.connector_proof), unhex(values.connector_proof))) throw Error("invalid_signature");
                verifyCodeMessage("pair-transcript", { body: s.transcript, signature: b.device_signature }, s.reserved.sign_key);
                verifyCodeMessage("pair-transcript", { body: s.transcript, signature: b.connector_signature }, this.self.device.sign_key);
                if (s.proof && canonical(s.proof) !== canonical(b)) throw Error("idempotency_conflict");
                s.proof = b;
              } catch (error) {
                // Commit authenticated rejection in the same serialization
                // boundary; a crash cannot resurrect a failed proof.
                this.terminate(s, "failed", "invalid_proof");
                proofFailure = error;
                return null;
              }
              break;
            }
            case "ready": {
              if (!s.proof) throw Error("invalid_proof");
              verifyCodeMessage("ready", b, s.reserved.sign_key);
              this.correlate(b.body, { ...version, pair_id: pairId, offer_hash: s.offer_hash, transcript_hash: codeHash(s.transcript), device_id: s.reserved.id, displayed: true });
              if (s.readiness && canonical(s.readiness) !== canonical(b)) throw Error("idempotency_conflict");
              s.readiness = b;
              if (s.state === "joining") s.state = "comparing";
              break;
            }
            case "comparison": {
              if (!s.proof || !s.readiness) throw Error("invalid_proof");
              verifyComparison(b, s.offer!, s.transcript!, this.now());
              if (s.comparison && canonical(s.comparison) !== canonical(b)) throw Error("idempotency_conflict");
              s.comparison = b;
              if (s.state === "comparing") s.state = "joiner_confirmed";
              break;
            }
            case "abort": {
              verifyCodeMessage("abort", b, s.reserved.sign_key);
              this.correlate(b.body, { ...version, pair_id: pairId, offer_hash: s.offer_hash, transcript_hash: s.transcript ? codeHash(s.transcript) : null });
              this.terminate(s, "cancelled", b.body.reason);
              return this.seal(s.reserved, "join_status", this.joinBody(s, envelope.header.id));
            }
            default: throw Error("downgrade_refused");
          }
          const responseBytes = response ? C(response).length : 0;
          if (s.packet_count + 1 + (response ? 1 : 0) > 16 || s.packet_bytes + C(envelope).length + responseBytes > 1048576) throw Error("limit_exceeded");
          s.packet_count += 1 + (response ? 1 : 0);
          s.packet_bytes += C(envelope).length + responseBytes;
          s.packets.push({ id: envelope.header.id, hash: fingerprint, response });
          this.save(s);
          if (["proof", "ready", "comparison"].includes(payload.operation)) this.progress(s);
          return response;
        });
      if (proofFailure) throw proofFailure;
      return result;
    });
  }
  approve(sender: string, request: any): ReturnType<TrustedAddCodeSessions["status"]> {
    this.sweep();
    return this.boundary("approval", () => this.store.transaction(() => {
      exact(request, ["clientActionId", "approval"]);
      const a = request.approval, s = this.load(a.body.pair_id);
      this.requester(s, sender);
      if (request.clientActionId !== a.body.approval_action_id) throw Error("scope_mismatch");
      if (s.approval) {
        if (canonical(s.approval) !== canonical(a)) throw Error("idempotency_conflict");
        return this.view(s);
      }
      this.live(s);
      if (!s.comparison || !s.readiness || !s.proof) throw Error("comparison_required");
      verifyApproval(a, s.comparison, s.offer!, s.transcript!, this.now());
      checkProtocolTime(a.body.issued, a.body.expires, this.now(), "peer");
      this.correlate(a.body, comparisonContext(s.offer!, s.transcript!));
      if (a.body.issued > this.now() + 60000 || a.body.expires !== s.expires) throw Error("scope_mismatch");
      const action = this.store.get<string>(this.binding, "code_approval_action", request.clientActionId);
      if (action && action !== codeHash(a)) throw Error("idempotency_conflict");
      s.approval = a; s.approval_hash = codeHash(a); s.state = "approved";
      this.store.put(this.binding, "code_approval_action", request.clientActionId, s.approval_hash);
      this.save(s);
      this.progress(s);
      return this.view(s);
    }));
  }
  /** Called inside prepare/stage/propose/commit's membership transaction. */
  authorized(pairId: string, sender?: string): Device {
    const s = this.load(pairId); this.live(s);
    this.requester(s, sender ?? s.request.requester);
    if (!s.approval || !s.comparison || !s.proof || !s.readiness || !s.reserved) throw Error("comparison_required");
    verifyApproval(s.approval, s.comparison, s.offer!, s.transcript!, this.now());
    return s.reserved;
  }
  link(plan: CodePlan): SignedCodeMessage {
    const s = this.load(plan.pair_id!);
    this.authorized(s.pair_id, plan.requester);
    if (plan.remove.length || plan.previous !== s.request.list_hash || canonical(plan.added) !== canonical(s.reserved)) throw Error("forbidden");
    if (s.plan_id) {
      if (s.plan_id !== plan.plan_id) throw Error("idempotency_conflict");
      return s.plan_binding!;
    }
    s.plan_id = plan.plan_id;
    s.plan_binding = signCodeMessage("plan-binding", { ...version, binding: this.binding, plan_id: plan.plan_id, pair_id: s.pair_id, offer_hash: s.offer_hash, invitation_hash: s.invitation_hash, transcript_hash: codeHash(s.transcript), approval_hash: s.approval_hash, b_confirmation_hash: codeHash(s.comparison), predecessor_epoch: s.request.epoch, predecessor_hash: s.request.list_hash, next_epoch: plan.next_epoch, device: s.reserved, expires: s.expires }, this.self.signing);
    s.state = "staging";
    this.save(s);
    // Each survivor needs the sealed extension as well as the ordinary App
    // plan. Dedicated notices preserve the frozen Pair packet budget.
    for (const d of plan.predecessor.body.devices) {
      const ownerEvidence = d.id === s.request.requester &&
        this.store.get(this.binding, "trusted_add_code_owner_pass_capable", d.id) === true;
      this.putNotice(s, "code_plan_notifications", `${s.pair_id}_${d.id}`, {
        pair_id: s.pair_id, plan_id: plan.plan_id, expires: s.expires,
        envelope: this.seal(d, ownerEvidence ? "owner_plan" : "plan_binding",
          ownerEvidence ? { status: this.view(s), plan: {
            plan_id: plan.plan_id, clientActionId: plan.clientActionId,
            next_epoch: plan.next_epoch, previous: plan.previous,
            remove: plan.remove, added: plan.added, proposals: plan.proposals,
            candidate_hash: plan.candidate_hash, plan_binding: s.plan_binding,
          } } : s.plan_binding),
      });
    }
    return s.plan_binding;
  }
  linked(pairId: string): string | null { return this.load(pairId).plan_id; }
  proposalsReady(plan: CodePlan): void {
    const s = this.load(plan.pair_id!);
    if (s.plan_id !== plan.plan_id || s.state !== "staging") return;
    // One transition wake, rather than a notice per survivor, stays inside
    // existing per-pair capacity even at the membership ceiling.
    if (this.missing(s).length !== 0) return;
    this.progress(s);
    if (this.store.get(this.binding, "trusted_add_code_owner_pass_capable", s.request.requester) !== true) return;
    const owner = plan.predecessor.body.devices.find(d => d.id === s.request.requester)!;
    const body = { status: this.view(s), plan: {
      plan_id: plan.plan_id, clientActionId: plan.clientActionId,
      next_epoch: plan.next_epoch, previous: plan.previous,
      remove: plan.remove, added: plan.added, proposals: plan.proposals,
      candidate_hash: plan.candidate_hash, plan_binding: s.plan_binding,
    } };
    const id = `${s.pair_id}_${owner.id}`, evidenceHash = codeHash(body);
    if (this.store.get<any>(this.binding, "code_plan_notifications", id)?.evidenceHash !== evidenceHash) {
      this.putNotice(s, "code_plan_notifications", id, {
        pair_id: s.pair_id, plan_id: plan.plan_id, expires: s.expires, evidenceHash,
        envelope: this.seal(owner, "owner_plan", body),
      });
    }
    // The richer cumulative notice replaces this owner's progress notice;
    // it does not add another relay notice or change any read allowance.
    for (const row of this.store.entries<any>(this.binding, "code_progress_notifications")) {
      if (row.value.pair_id === s.pair_id && row.value.envelope.header.recipients[0].id === owner.id)
        this.store.remove(this.binding, "code_progress_notifications", row.id);
    }
  }
  committed(plan: CodePlan, list: DeviceList): Envelope {
    const s = this.load(plan.pair_id!);
    if (plan.plan_id !== s.plan_id || !s.plan_binding) throw Error("revision_conflict");
    s.receipt = signCodeMessage("commit-receipt", { ...version, binding: this.binding, pair_id: s.pair_id, offer_hash: s.offer_hash, invitation_hash: s.invitation_hash, transcript_hash: codeHash(s.transcript), b_confirmation_hash: codeHash(s.comparison), approval_hash: s.approval_hash, plan_id: plan.plan_id, plan_binding_hash: codeHash(s.plan_binding), predecessor_epoch: s.request.epoch, predecessor_hash: s.request.list_hash, device_id: s.reserved!.id, epoch: list.body.epoch, list_hash: codeHash(list), state: "committed" }, this.self.signing);
    s.state = "committed"; s.list = list;
    this.store.releaseReserve(this.binding, s.pair_id);
    this.retirePlanNotifications(s);
    this.eraseBearer(s); this.save(s);
    this.notify(s);
    this.log("trusted_add_code_commit_ok");
    return this.seal(s.reserved!, "join_status", this.joinBody(s, hex(random(16))));
  }
  /** The caller holds the same DB transaction as membership. A winner is never
   * overwritten, and only the exact owning plan's lock can be released. */
  private terminate(s: CodeState, state: "cancelled" | "expired" | "stale" | "failed", reason: string): void {
    if (terminalStates.has(s.state)) return;
    const plans = s.plan_id ? [{ plan_id: s.plan_id, plan_binding_hash: codeHash(s.plan_binding) }] : [];
    this.store.releaseReserve(this.binding, s.pair_id);
    if (s.plan_id) {
      const p = this.store.get<CodePlan>(this.binding, "membership_plan", s.plan_id);
      if (!p || p.state === "committed") throw Error("revision_conflict");
      this.store.put(this.binding, "membership_plan", p.plan_id, { ...p, state: "cancelled" });
      const lock = this.store.get<{ plan_id: string }>(this.binding, "membership_active", p.previous);
      if (lock?.plan_id === p.plan_id) this.store.remove(this.binding, "membership_active", p.previous);
      this.store.remove(this.binding, "staged_key", p.plan_id);
      const prepare = this.store.get<any>(this.binding, "prepare", p.clientActionId);
      if (prepare?.plan_id === p.plan_id) this.store.put(this.binding, "prepare", p.clientActionId, { ...prepare, state: "cancelled" });
    }
    s.terminal = signCodeMessage("terminal-receipt", { ...version, binding: this.binding, pair_id: s.pair_id, offer_hash: s.offer_hash, invitation_hash: s.invitation_hash, transcript_hash: s.transcript ? codeHash(s.transcript) : null, predecessor_epoch: s.request.epoch, predecessor_hash: s.request.list_hash, plans, state, reason }, this.self.signing);
    s.state = state;
    this.retirePlanNotifications(s);
    this.eraseBearer(s); this.save(s); this.notify(s);
    this.log(`trusted_add_code_terminal_${state}`);
  }
  terminateGrouped(pair: string, state: "cancelled" | "expired" | "stale" | "failed", reason: string): void {
    const s = this.load(pair);
    if (!s.group_id) throw Error("forbidden");
    this.terminate(s, state, reason);
  }
  private eraseBearer(s: CodeState): void {
    s.offer = null; s.ticket = null; s.ticket_seed = null; s.connector_nonce = null; s.ticket_response = null;
    s.packets = []; s.packet_bytes = 0; s.packet_count = 0;
  }
  private retirePlanNotifications(s: CodeState): void {
    for (const row of this.store.entries<{ pair_id: string; plan_id: string }>(this.binding, "code_plan_notifications")) {
      if (row.value.pair_id === s.pair_id && row.value.plan_id === s.plan_id) this.store.remove(this.binding, "code_plan_notifications", row.id);
    }
  }
  private progress(s: CodeState): void {
    // A durable, sealed hint is independent of status-read and frozen Pair
    // quotas. Replayed requests reuse their exact seal rather than minting
    // notices. Never include bearer material or grant consent in the hint.
    const targets = [this.store.list(this.binding).body.devices.find(d => d.id === s.request.requester), s.reserved].filter((d): d is Device => !!d);
    for (const d of targets) {
      const id = `${s.pair_id}_${s.state}_${d.id}`;
      const ownerEvidence = d.id === s.request.requester &&
        this.store.get(this.binding, "trusted_add_code_owner_pass_capable", d.id) === true;
      const joinerEvidence = d.id === s.reserved?.id &&
        this.store.get(this.binding, "trusted_add_code_owner_pass_capable", s.request.requester) === true;
      const body = ownerEvidence ? this.view(s) : joinerEvidence ? this.joinBody(s, hex(random(16))) : { pair_id: s.pair_id, offer_hash: s.offer_hash };
      // Request correlation is fresh for a new notice, but must not defeat
      // deduplication of the same cumulative joiner observation.
      const evidenceHash = ownerEvidence ? codeHash(body) : joinerEvidence ? codeHash({ ...body, request_id: null }) : null;
      const previous = this.store.get<any>(this.binding, "code_progress_notifications", id);
      // Redemption and proof share the joining state. State-only
      // deduplication can withhold verified proof until a later transition.
      if (previous && (!(ownerEvidence || joinerEvidence) || previous.evidenceHash === evidenceHash)) continue;
      if (ownerEvidence || joinerEvidence) {
        // Each view contains all verified progress so far. Replaying
        // earlier views wastes the same bounded channel and can arrive after
        // a newer comparison; retain only the current cumulative view.
        for (const row of this.store.entries<any>(this.binding, "code_progress_notifications")) {
          if (row.value.pair_id === s.pair_id &&
              row.value.envelope.header.recipients[0].id === d.id) {
            this.store.remove(this.binding, "code_progress_notifications", row.id);
          }
        }
      }
      this.putNotice(s, "code_progress_notifications", id, {
        pair_id: s.pair_id, state: s.state, expires: s.expires, evidenceHash,
        envelope: this.seal(d, ownerEvidence ? "owner_status" : joinerEvidence ? "join_status" : "status_changed",
          body),
      });
    }
    this.log("trusted_add_code_progress_queued");
  }
  private notify(s: CodeState): void {
    for (const row of this.store.entries<{ pair_id: string }>(this.binding, "code_progress_notifications")) {
      if (row.value.pair_id === s.pair_id) this.store.remove(this.binding, "code_progress_notifications", row.id);
    }
    // Durable outbox stores only encrypted envelopes and public cleanup scope.
    const targets = [this.store.list(this.binding).body.devices.find(d => d.id === s.request.requester), s.reserved].filter((d): d is Device => !!d);
    if (s.plan_id) {
      const p = this.store.get<CodePlan>(this.binding, "membership_plan", s.plan_id)!;
      for (const d of p.predecessor.body.devices) if (!targets.some(t => t.id === d.id)) targets.push(d);
    }
    this.store.put(this.binding, "code_cleanup", s.pair_id, { ticket_id: s.ticket_id, pair_id: s.pair_id, expires: s.expires, completed: s.state === "committed" });
    for (const d of targets) this.putNotice(s, "code_notifications", `${s.pair_id}_${d.id}`, {
      pair_id: s.pair_id, expires: s.expires + 600000,
      record: { locator: s.request.locator, record_id: s.request.record_id },
      envelope: this.seal(d, "terminal_result", { pair_id: s.pair_id, offer_hash: s.offer_hash, plan_binding: s.plan_binding, list: d.id === s.reserved?.id || d.id === s.request.requester ? s.list : null, receipt: s.receipt, terminal: s.terminal }),
    });
    if (s.receipt && s.plan_id &&
        this.store.get(this.binding, "trusted_add_code_owner_pass_capable", s.request.requester) === true) {
      const plan = this.store.get<CodePlan>(this.binding, "membership_plan", s.plan_id)!;
      const owner = plan.predecessor.body.devices.find(d => d.id === s.request.requester)!;
      // Deliver the same signed winner on the still-admitted owner socket.
      // Keep the proposal-key copy above for restart/new-epoch catch-up.
      this.putNotice(s, "code_notifications", `${s.pair_id}_${owner.id}_predecessor`, {
        pair_id: s.pair_id, expires: s.expires + 600000, predecessorReceipt: true,
        envelope: this.seal(owner, "terminal_result", { pair_id: s.pair_id, offer_hash: s.offer_hash,
          plan_binding: s.plan_binding, list: s.list, receipt: s.receipt, terminal: null }),
      });
    }
  }
  cancel(sender: string, request: any): ReturnType<TrustedAddCodeSessions["status"]> {
    this.sweep();
    return this.boundary("cancel", () => this.store.transaction(() => {
      exact(request, ["pair_id", "clientActionId", "reason"]);
      const s = this.load(request.pair_id); this.requester(s, sender);
      if (request.clientActionId !== s.request.clientActionId || !["user_cancelled", "sas_mismatch"].includes(request.reason)) throw Error("forbidden");
      if (s.group_id) this.groupHooks?.guardCancel(s.pair_id);
      this.terminate(s, "cancelled", request.reason);
      return this.view(this.load(s.pair_id));
    }));
  }
  status(sender: string, request: any): any {
    this.sweep();
    return this.boundary("status", () => {
      exact(request, ["clientActionId", "pair_id", "offer_hash"]); bytes(request.clientActionId, 16);
      const s = this.load(request.pair_id); this.requester(s, sender);
      if (s.offer_hash !== request.offer_hash) throw Error("scope_mismatch");
      this.budget(`status_${s.group_id ?? s.pair_id}`, 64, 600000);
      return this.view(s);
    });
  }
  private missing(s: CodeState): string[] {
    if (!s.plan_id || terminalStates.has(s.state)) return [];
    const p = this.store.get<CodePlan>(this.binding, "membership_plan", s.plan_id)!;
    return [p.predecessor.body.connector, ...p.predecessor.body.devices].filter(d => !p.proposals.some(q => q.body.endpoint_id === d.id)).map(d => d.id);
  }
  private view(s: CodeState): any {
    return { pair_id: s.pair_id, offer_hash: s.offer_hash, state: s.state, proof: s.proof, readiness: s.readiness, comparison: s.comparison, approval: s.approval, approval_hash: s.approval_hash, plan_id: s.plan_id, plan_binding: s.plan_binding, missing_survivors: this.missing(s), list: s.list, receipt: s.receipt, terminal: s.terminal };
  }
  private joinBody(s: CodeState, request_id: string): any {
    return { request_id, offer_hash: s.offer_hash, transcript_hash: s.transcript ? codeHash(s.transcript) : null, state: s.state, missing_survivors: this.missing(s).length, approval: s.approval, plan_binding: s.plan_binding, list: s.list, receipt: s.receipt, terminal: s.terminal };
  }
  joinStatus(request: SignedCodeMessage): Envelope {
    return this.boundary("join_status", () => {
      this.sweep(); this.budget("status_global", 128, 600000);
      if (C(request).length > 1024) throw Error("limit_exceeded");
      const b = request.body, s = this.load(b.pair_id);
      if (!s.reserved) throw Error("forbidden");
      verifyCodeMessage("join-status", request, s.reserved.sign_key);
      this.correlate(b, { binding: this.binding, offer_hash: s.offer_hash, device_id: s.reserved.id });
      if (b.transcript_hash !== null && b.transcript_hash !== codeHash(s.transcript)) throw Error("scope_mismatch");
      this.budget(`status_${s.group_id ?? s.pair_id}`, 64, 600000);
      return this.seal(s.reserved, "join_status", this.joinBody(s, b.request_id));
    });
  }
  evidence(request: SignedCodeMessage): { type: "add_terminal_result"; request_id: string; enc: string; ciphertext: string } {
    return this.boundary("evidence", () => {
      this.groupHooks?.guardRead(request?.body?.device_id);
      this.sweep(); this.budget("evidence_global", 64, 60000);
      if (C(request).length > 2048) throw Error("limit_exceeded");
      const b = request.body;
      const p = this.store.get<CodePlan>(this.binding, "membership_plan", b.plan_id);
      // No caller-supplied encryption keys: unknown/unauthorized gets a generic
      // error at the channel boundary, rather than an oracle for other plans.
      if (!p?.pair_id || !this.has(p.pair_id)) throw Error("unavailable");
      const s = this.load(p.pair_id), d = [p.predecessor.body.connector, ...p.predecessor.body.devices].find(d => d.id === b.device_id && !p.remove.includes(d.id));
      if (!d || !s.plan_binding) throw Error("unavailable");
      this.budget(`evidence_${d.id}`, 6, 60000);
      this.budget(`evidence_plan_${p.plan_id}`, 64, 600000);
      verifyCodeMessage("survivor-evidence-request", request, d.sign_key);
      this.correlate(b, { binding: this.binding, pair_id: s.pair_id, offer_hash: s.offer_hash, plan_id: s.plan_id, plan_binding_hash: codeHash(s.plan_binding), predecessor_epoch: p.predecessor.body.epoch, predecessor_hash: p.previous });
      const proposal = p.proposals.find(q => q.body.endpoint_id === d.id);
      const encKey = b.recipient === "predecessor" ? d.enc_key : proposal?.body.enc_key;
      if (!encKey) throw Error("unavailable");
      const result = s.state === "committed" ? "committed" : terminalStates.has(s.state) ? "noncommitted" : "pending";
      const signed = signCodeMessage("survivor-evidence-result", { ...version, request: b, result, plan_binding: result === "pending" ? null : s.plan_binding, list: s.list, receipt: s.receipt, terminal: s.terminal }, this.self.signing);
      const ctx = survivorHpkeContext(request), sealed = hpkeSeal(unhex(encKey), ctx.info, ctx.aad, padded(signed, 65536));
      return { type: "add_terminal_result", request_id: b.request_id, enc: hex(sealed.enc), ciphertext: hex(sealed.ct) };
    });
  }
}
