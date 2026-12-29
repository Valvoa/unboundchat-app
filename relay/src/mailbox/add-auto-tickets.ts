// SPDX-License-Identifier: MIT
import { AddAutoRendezvous } from "./add-auto";
import { autoObserved } from "./add-auto-binding";
import { autoPacket, type AutoPacket } from "./add-auto-wire";
import { requireCurrentAddress } from "./add-code-address";
import { addressRecord, currentAddress, sameAddress, type AddressHandoff, type AddressIds } from "./add-code-quota";
import { canonical, C, decode, digest, exact, MailboxError, hexField, requireThat, uint, utf8 } from "./wire";

const settled = (value: object) => 'packet' in value || 'notice' in value || 'type' in value && value.type === 'add_auto_packet_terminal';

interface Attachment {
  role: "auto-ticket"; ip: AddressIds; phase: "first" | "waiting" | "idle" | "closing";
  deadline: number; seen: number; released?: boolean; busy?: boolean; group?: string; hash?: string; binding?: string; terminalHeader?: AutoPacket["header"];
}
interface HttpWait { terminalHeader?: AutoPacket["header"]; group: string; hash: string; binding: string; deadline: number; finish: (value: unknown) => void }
export interface TicketHost {
  sockets(): WebSocket[]; accept(socket: WebSocket): void; alarm(at: number): Promise<void>;
  /** Resolves and prepares a socket's saved identity before its operation
   * charges; throws (nothing charged) when it cannot be charged. */
  address?(saved: AddressIds): Promise<AddressIds>;
}
/** Socket ownership is the origin DO, including idle sockets. Attachments are
 * sufficient to reconstruct accounting and deadlines after forced eviction. */
export class AutoTicketTransport {
  private readonly http = new Set<HttpWait>();
  constructor(private readonly box: () => AddAutoRendezvous, private readonly host: TicketHost, private readonly now = Date.now) {}
  private attachment(s: WebSocket): Attachment | undefined { const a = s.deserializeAttachment() as Attachment | undefined; return a?.role === "auto-ticket" ? a : undefined; }
  owns(s: WebSocket): boolean { return !!this.attachment(s); }
  /** `retired` lets a future caller count sockets saved under a handed-off
   * identifier as the active address; the new socket saves only `ip`. */
  async upgrade(ip: AddressIds, retired?: AddressHandoff): Promise<Response> {
    return autoObserved("ticket", this.now, async () => {
      // No await between admission and accept. A closing socket still owns its
      // slot until the runtime's actual close callback removes it.
      const sockets = this.host.sockets().map(s => this.attachment(s)).filter((a): a is Attachment => a !== undefined && !a.released);
      requireThat(sockets.length < 64 && sockets.filter(a => sameAddress(a.ip, ip, retired)).length < 16, "quota_exceeded", 429);
      requireCurrentAddress(ip);
      const accepted = this.now(), pair = new WebSocketPair(), client = pair[0], server = pair[1];
      let acceptedSocket = false;
      try {
        server.serializeAttachment({ role: "auto-ticket", ip: addressRecord(ip), phase: "first", deadline: accepted + 5000, seen: accepted } satisfies Attachment);
        this.host.accept(server); acceptedSocket = true; requireThat(this.now() < accepted + 5000, "temporarily_unavailable", 503);
        let timeout: ReturnType<typeof setTimeout> | undefined;
        try { await Promise.race([this.schedule(), new Promise<never>((_, reject) => { timeout = setTimeout(() => reject(new MailboxError("temporarily_unavailable", 503)), Math.max(1, accepted + 5000 - this.now())); })]); }
        finally { clearTimeout(timeout); }
        requireThat(this.now() < accepted + 5000, "temporarily_unavailable", 503);
        return new Response(null, { status: 101, headers: { "cache-control": "no-store" }, webSocket: client });
      } catch (error) {
        if (acceptedSocket || this.host.sockets().includes(server)) {
          const a = this.attachment(server)!; a.phase = "closing"; a.released = true; server.serializeAttachment(a);
          server.close(1011, "delivery_unknown");
        }
        throw error;
      }
    });
  }
  private close(s: WebSocket, a: Attachment, reason: string, status = 4400): void {
    if (a.phase === "closing") return;
    a.phase = "closing"; a.busy = false; s.serializeAttachment(a);
    console.log(JSON.stringify({ code: `add_auto.ticket.${reason === "idle_timeout" ? "timedOut" : "blocked"}`, errorType: "MailboxError", errorCode: reason }));
    s.close(status, reason);
  }
  private enforce(s: WebSocket, a: Attachment): boolean {
    if (a.phase === "closing") return false;
    const now = this.now();
    if (now < a.seen) { this.close(s, a, "idle_timeout", 4408); return false; }
    a.seen = now;
    if (a.phase === "waiting" && now >= a.deadline) {
      const expired = a.deadline; a.phase = "idle"; a.deadline = expired + 5000; a.hash = undefined; a.group = undefined; a.binding = undefined; a.terminalHeader = undefined;
      s.serializeAttachment(a);
      if (now < a.deadline) s.send(canonical({ pending: true }));
    }
    if (a.phase !== "waiting" && now >= a.deadline) { this.close(s, a, "idle_timeout", 4408); return false; }
    s.serializeAttachment(a); return true;
  }
  private reserve(group: string, hash: string, binding: string): void {
    const waits = this.host.sockets().map(s => this.attachment(s)).filter((a): a is Attachment => a?.phase === "waiting");
    requireThat(!waits.some(a => a.group === group && a.hash === hash) && ![...this.http].some(w => w.group === group && w.hash === hash), "request_in_flight", 409);
    requireThat(waits.length + this.http.size < 64 && waits.filter(a => a.binding === binding).length + [...this.http].filter(w => w.binding === binding).length < 16, "quota_exceeded", 429);
  }
  /** `retired` lets a future caller charge a socket saved under a handed-off
   * identifier as the active address; the saved attachment is not rewritten. */
  async message(s: WebSocket, input: string | ArrayBuffer, origin: string, enabled: boolean, retired?: AddressHandoff): Promise<void> {
    const a = this.attachment(s); if (!a) return;
    let ip = retired ? currentAddress(a.ip, retired) : a.ip;
    try {
      if (!this.enforce(s, a)) return;
      requireThat(!a.busy && a.phase !== "waiting", "request_in_flight", 409);
      const value = (() => {
        try {
          requireThat(typeof input === "string", "invalid_shape");
          const frame = decode(utf8(input), 11264);
          const type = frame !== null && typeof frame === 'object' && 'type' in frame ? frame.type : null;
          exact(frame, ["type", "packet", "wait_ms", ...(type === "add_auto_packet_withdraw" ? ["signature"] : [])]); requireThat(frame.type === "add_auto_ticket_wait" || frame.type === "add_auto_ticket_terminal_wait" || frame.type === "add_auto_packet_withdraw"); if(frame.type === "add_auto_packet_withdraw") { requireThat(frame.wait_ms === 0); hexField(frame.signature,64); } uint(frame.wait_ms); requireThat(frame.wait_ms <= 25000);
          autoPacket(frame.packet, origin); return { packet: frame.packet, wait_ms: frame.wait_ms, withdrawal: frame.type === "add_auto_packet_withdraw" ? frame.signature as string : undefined, terminal: frame.type !== "add_auto_ticket_wait" };
        } catch (error) { throw new MailboxError("invalid_shape"); }
      })();
      a.busy = true; s.serializeAttachment(a);
      const packet = value.packet, hash = await digest(C(packet));
      // A saved identity without a usable mapping closes this socket below
      // before anything is charged; the client sends the operation again.
      if (this.host.address) ip = await this.host.address(a.ip);
      const admissionCheck = () => { requireThat(this.enforce(s, this.attachment(s)!), "unavailable", 404); };
      // Hashing may yield past the fixed socket deadline. The origin calls this
      // again before its durable attempt/fingerprint admission, without a yield.
      admissionCheck();
      await (value.withdrawal ? await this.box().withdrawAuto(packet,value.withdrawal,origin,ip,enabled,admissionCheck) : value.terminal ? (await this.box().terminalObservation(packet,origin,ip,admissionCheck)).response : await this.box().ticketAuto(packet, origin, ip, enabled, admissionCheck));
      // Crypto/origin admission yields. Recheck the original deadline; failed
      // admission and partial frames cannot renew it.
      const current = this.attachment(s)!; if (!this.enforce(s, current)) return;
      const observation = value.terminal ? this.box().terminalCurrent(packet,hash) : this.box().observation(packet.header.group_id, hash);
      current.busy = false;
      if (settled(observation.response) || value.wait_ms === 0) {
        s.send(canonical(observation.response)); current.phase = "idle"; current.deadline = this.now() + 5000;
      } else {
        this.reserve(packet.header.group_id, hash, observation.binding);
        current.phase = "waiting"; current.deadline = Math.min(this.now() + value.wait_ms, observation.expires); current.group = packet.header.group_id; current.hash = hash; current.binding = observation.binding; current.terminalHeader = value.terminal ? packet.header : undefined;
      }
      s.serializeAttachment(current); await this.schedule(); this.deliver();
    } catch (error) {
      const code = error instanceof MailboxError ? error.code : "temporarily_unavailable", current = this.attachment(s)!;
      if (current.phase !== "closing") { s.send(canonical({ type: "error", code })); this.close(s, current, code, code === "quota_exceeded" ? 4408 : 4400); }
    }
  }
  async wait(packet: AutoPacket, waitMs: number, origin: string, ip: AddressIds, enabled: boolean, signal?: AbortSignal, terminal = false): Promise<unknown> {
    uint(waitMs); requireThat(waitMs <= 25000);
    await (terminal ? (await this.box().terminalObservation(packet,origin,ip)).response : await this.box().ticketAuto(packet, origin, ip, enabled));
    const hash = await digest(C(packet));
    const observation = terminal ? this.box().terminalCurrent(packet,hash) : this.box().observation(packet.header.group_id, hash);
    if (settled(observation.response) || waitMs === 0) return observation.response;
    this.reserve(packet.header.group_id, hash, observation.binding);
    return new Promise<unknown>(resolve => {
      const done = (value: unknown) => { this.http.delete(wait); clearTimeout(timer); signal?.removeEventListener("abort", aborted); resolve(value); };
      const wait: HttpWait = { terminalHeader: terminal ? packet.header : undefined, group: packet.header.group_id, hash, binding: observation.binding, deadline: Math.min(this.now() + waitMs, observation.expires), finish: done };
      const aborted = () => done({ pending: true });
      const timer = setTimeout(() => { console.log(JSON.stringify({ code: "add_auto.ticket.timedOut", errorType: "Timeout", errorCode: "delivery_unknown" })); done({ pending: true }); }, Math.max(0, wait.deadline - this.now()));
      this.http.add(wait); signal?.addEventListener("abort", aborted, { once: true }); if (signal?.aborted) aborted();
      this.deliver();
    });
  }
  deliver(): void {
    for (const s of this.host.sockets()) {
      const a = this.attachment(s); if (!a || !this.enforce(s, a) || a.phase !== "waiting") continue;
      try {
        const observation = a.terminalHeader ? this.box().terminalCurrent({header:a.terminalHeader},a.hash!) : this.box().observation(a.group!, a.hash!); if (!settled(observation.response)) continue;
        s.send(canonical(observation.response)); a.phase = "idle"; a.deadline = this.now() + 5000; a.hash = undefined; a.group = undefined; a.binding = undefined; a.terminalHeader = undefined; s.serializeAttachment(a);
      } catch (error) { this.close(s, a, error instanceof MailboxError ? error.code : "temporarily_unavailable"); }
    }
    for (const w of this.http) {
      if (this.now() >= w.deadline) { w.finish({ pending: true }); continue; }
      try { const o = w.terminalHeader ? this.box().terminalCurrent({header:w.terminalHeader},w.hash) : this.box().observation(w.group, w.hash); if (settled(o.response)) w.finish(o.response); }
      catch (error) { console.log(JSON.stringify({ code: "add_auto.ticket.degraded", errorType: "MailboxError", errorCode: "unavailable" })); w.finish({ pending: true }); }
    }
  }
  async alarm(): Promise<void> { this.deliver(); await this.schedule(); }
  closed(s: WebSocket): void {
    const a = this.attachment(s); if (a) { a.phase = "closing"; a.released = true; a.hash = undefined; a.group = undefined; a.binding = undefined; a.terminalHeader = undefined; s.serializeAttachment(a); }
  }
  nextAlarm(): number | null { const times = this.host.sockets().map(s => this.attachment(s)).filter(a => a && a.phase !== "closing").map(a => a!.deadline); return times.length ? Math.min(...times) : null; }
  private async schedule(): Promise<void> {
    const at = this.nextAlarm(); if (at === null) return;
    // The persisted alarm survives eviction; an in-memory timer would keep the
    // object awake and prevent testing recovery while an idle socket is open.
    await this.host.alarm(at);
  }
}
