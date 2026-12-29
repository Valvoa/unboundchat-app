// SPDX-License-Identifier: MIT
import { addressRecord, chargeAddCodeQuota, handOffAddressQuota, requireAddCodeQuota, sameAddress, type AddCodeQuotaScope, type AddressHandoff, type AddressIds, type AddressQuota } from "./add-code-quota";
import { prepareDeviceAddress, requireCurrentAddress, routeDeviceAddress, type AddressBucket, type DeviceAddress, type DeviceAddressKeys } from "./add-code-address";
import { PEER_CLOCK_SKEW_TOLERANCE_MS } from "./clock";
import type { MailboxStorage } from "./storage";
import { C, canonical, digest, exact, hexField, MailboxError, randomHex, requireThat, uint } from "./wire";

export interface RecordHeader {
  extension: "trusted_add_code_v1"; revision: 6; origin: string; locator: string;
  record_id: string; record_salt: string; issued: number; expires: number;
}
export interface RendezvousRecord { header: RecordHeader; nonce: string; ciphertext: string }
export interface TicketPacket {
  header: { extension: "trusted_add_code_v1"; revision: 6; origin: string; ticket_id: string; request_id: string };
  enc: string; ciphertext: string;
}
/** Created exclusively by the authenticated binding's MailboxTransport.
 * `ipRefused`: the saved address could not be resolved for an
 * `addressFreeCleanup` frame; `ip` is then never charged (#3239). */
export interface AddCodePrincipal { binding: string; endpoint: string; principal?: string; account?: string; connector: boolean; admin: boolean; ip: AddressIds; ipRefused?: true; push?: boolean; auto?: import("./add-auto-control").AutoLease }
/** Cleanup whose first owned completion spends the slot reserved at route
 * admission and charges no address: only a repeat, unowned, expired or
 * malformed one does (`cleanupCharge`). An unusable address refuses only that
 * charge, never the operation that needs none (#3239). */
export function addressFreeCleanup(frame: unknown): boolean {
  const type = frame && typeof frame === "object" ? Reflect.get(frame, "type") : undefined;
  return type === "add_code_ticket_close" || type === "add_code_delete" || type === "add_auto_group_close";
}
export interface Route {
  group?: import("./add-auto").OriginGroup; sibling7?: boolean;
  header: RecordHeader; ticket: string; binding: string; account?: string; connector: string;
  creationIp?: AddressIds;
  publisher?: string; recordHash?: string; recordDeleted?: boolean; terminal?: boolean; accepted?: string;
  attempts: number; pending: { hash: string; request: string; queued_at?: number }[];
}
const MINUTE = 60_000, HOUR = 60 * MINUTE, DAY = 24 * HOUR, GRACE = 10 * MINUTE;
const ROUTES = "adc:route:", QUOTAS = "adc:quota:", CLEANUP_QUOTAS = "adc:cleanup-quota:";
// Reserve admission space for cleanup/retry metadata; never scan ciphertext for quotas.
const MAX_LIVE = 3840, MAX_ROUTES = 8192, MAX_QUOTAS = 8192, MAX_REVOCATIONS = 8192;
// Every per-address counter of this store (MAX_QUOTAS rows per prefix).
const ADDRESS_BUCKETS: readonly AddressBucket[] = [[QUOTAS, "member-ip", HOUR], [QUOTAS, "verify-ip", MINUTE], [QUOTAS, "create-ip", HOUR],
  [QUOTAS, "ticket-ip", HOUR], [QUOTAS, "fetch-ip", HOUR], [CLEANUP_QUOTAS, "ip", HOUR]];
const REVOCATION_WINDOW = 600_000 + PEER_CLOCK_SKEW_TOLERANCE_MS;
export const addCodeEnabled = (env: Env): boolean => env.TRUSTED_ADD_CODE_ENABLED === "true";
export const addCodeObjectName = (origin: string): string => `add-code-v6:${origin}`;
export function checkLocator(value: unknown): asserts value is string {
  requireThat(typeof value === "string" && /^[ABCDEFGHJKLMNPQRSTUVWXYZ23456789]{2}$/.test(value));
}
function checkOrigin(value: unknown, expected: string): void {
  requireThat(typeof value === "string" && value === expected && /^https:\/\//.test(value));
  const u = new URL(value);
  requireThat(u.origin === value && !u.username && !u.password);
}
export function checkRecordHeader(value: unknown, origin: string): asserts value is RecordHeader {
  exact(value, ["extension", "revision", "origin", "locator", "record_id", "record_salt", "issued", "expires"]);
  requireThat(value.extension === "trusted_add_code_v1" && value.revision === 6, "unsupported_version");
  checkOrigin(value.origin, origin); checkLocator(value.locator);
  hexField(value.record_id, 16); hexField(value.record_salt, 16); uint(value.issued); uint(value.expires);
  requireThat(value.expires > value.issued && value.expires - value.issued <= 600_000, "pair_expired");
}
export function checkRendezvousRecord(value: unknown, origin: string): asserts value is RendezvousRecord {
  exact(value, ["header", "nonce", "ciphertext"]); checkRecordHeader(value.header, origin);
  hexField(value.nonce, 12); hexField(value.ciphertext, 16_384 + 16);
  requireThat(C(value).length <= 40 * 1024, "limit_exceeded", 413);
}
export function checkTicketPacket(value: unknown, origin: string, response = false): asserts value is TicketPacket {
  exact(value, ["header", "enc", "ciphertext"]);
  exact(value.header, ["extension", "revision", "origin", "ticket_id", "request_id"]);
  const h = value.header;
  requireThat(h.extension === "trusted_add_code_v1" && h.revision === 6, "unsupported_version");
  checkOrigin(h.origin, origin); hexField(h.ticket_id, 16); hexField(h.request_id, 16);
  hexField(value.enc, 32); hexField(value.ciphertext, (response ? 32768 : 4096) + 16);
  requireThat(C(value).length <= (response ? 80 : 10) * 1024, "limit_exceeded", 413);
}
/** One bounded coordination atom per configured origin: collisions and cross-binding
 * account quotas commit together. Ciphertext lives in separate, expiring rows. */
export class AddCodeRendezvous {
  constructor(readonly store: MailboxStorage, readonly now = Date.now, readonly wake?: (binding: string) => Promise<void>) {
    // Backfill the bounded public lookup once for already admitted routes.
    // Cleanup must not need a compatibility scan or spare quota capacity.
    if (!store.get("add-code:record-index:v1")) store.transaction(() => {
      for (const r of this.routes()) if (r.recordHash) store.put(this.recordRouteKey(r.binding, r.header.locator, r.recordHash), r.ticket, r.header.expires + GRACE);
      store.put("add-code:record-index:v1", true);
    });
  }
  async observed<T>(operation: "register" | "put" | "delete" | "poll" | "result" | "fetch" | "ticket" | "cleanup" | "ingress" | "verification", work: () => Promise<T> | T): Promise<T> {
    const started = this.now(), operationId = randomHex(16);
    console.log(JSON.stringify({ code: "add_code.started", operation, operationId }));
    try {
      const result = await work();
      console.log(JSON.stringify({ code: "add_code.ok", operation, operationId, elapsedMs: Math.max(0, this.now() - started) }));
      return result;
    } catch (error) {
      // Error text, caller data and even unknown exception names are excluded.
      console.log(JSON.stringify({ code: "add_code.failed", operation, operationId, errorType: error instanceof MailboxError ? "MailboxError" : "Error", errorCode: error instanceof MailboxError ? error.code : "temporarily_unavailable", elapsedMs: Math.max(0, this.now() - started) }));
      throw error;
    }
  }
  protected live(h: RecordHeader): void {
    const now = this.now();
    requireThat(h.issued <= now + PEER_CLOCK_SKEW_TOLERANCE_MS, "clock_skew");
    requireThat(now < h.expires, "pair_expired");
  }
  /** Sliding windows persist across restarts. A backward clock never refills them. */
  protected charge(key: string | AddressQuota, limits: [number, number][], until?: number, prefix = QUOTAS, reserve = false): void {
    const scopes: Record<string, AddCodeQuotaScope> = {
      "member-binding": "member_binding", "member-ip": "member_ip", poll: "poll_binding", binding: "cleanup_binding", ip: "cleanup_ip",
      "verify-ip": "verification_ip", create: "creation", "create-ip": "creation_ip", "fetch-ip": "fetch_ip", "fetch-account": "fetch_account", "fetch-locator": "fetch_locator", "ticket-ip": "ticket_ip", ticket: "ticket",
    };
    const scope = scopes[typeof key === "string" ? key.split(":", 1)[0]! : key.kind]!;
    if (typeof key !== "string") requireCurrentAddress(key.ip);
    chargeAddCodeQuota(this.store, this.now(), typeof key === "string" ? prefix + key : key, prefix, limits, scope, reserve, MAX_QUOTAS);
    if (until !== undefined) requireThat(this.now() < until, "pair_expired");
  }
  /** Moves this origin store's address history from a retired identifier to
   * the active one. The member store owns its own; neither updates the other. */
  handOffAddress(retired: AddressHandoff): void {
    handOffAddressQuota(this.store, this.now(), ADDRESS_BUCKETS, retired);
  }
  /** Readies this origin store before a keyed charge of `address`. */
  prepareAddress(keys: DeviceAddressKeys, address: DeviceAddress): Promise<void> {
    return prepareDeviceAddress(this.store, ADDRESS_BUCKETS, 2 * MAX_QUOTAS, keys, address, retired => this.handOffAddress(retired));
  }
  /** Shared across every binding and both dedicated-read transports. */
  async verification(ip: AddressIds): Promise<void> {
    return this.observed("verification", () => this.charge({ kind: "verify-ip", ip }, [[30, MINUTE]]));
  }
  protected cleanupCharge(p: AddCodePrincipal): void {
    requireThat(!p.ipRefused, "temporarily_unavailable", 503);
    requireCurrentAddress(p.ip);
    this.charge(`binding:${p.binding}`, [[120, MINUTE], [600, HOUR]], undefined, CLEANUP_QUOTAS);
    this.charge({ kind: "ip", ip: p.ip }, [[240, MINUTE], [1200, HOUR]], undefined, CLEANUP_QUOTAS);
  }
  protected recordRouteKey(binding: string, locator: string, hash: string): string { return `adc:record-route:${binding}:${locator}:${hash}`; }
  protected routes(): Route[] { return [...this.store.scan<Route>(ROUTES, MAX_ROUTES), ...this.store.scan<Route>("adc7:route:", MAX_ROUTES)].map(row => row.value); }
  protected save(r: Route): void { this.store.put((r.sibling7 ? "adc7:route:" : ROUTES) + r.ticket, r, r.header.expires + GRACE); }
  protected route(ticket: unknown, acceptedHash?: string): Route {
    hexField(ticket, 16);
    const r = this.store.get<Route>(ROUTES + ticket);
    requireThat(r && r.header.expires > this.now() && (!r.accepted || this.store.get(`adc:result:${r.ticket}`)) && (!r.terminal ||
      acceptedHash !== undefined && r.accepted === acceptedHash), "unavailable", 404);
    return r;
  }
  protected own(r: Route, p: AddCodePrincipal): void { requireThat(r.binding === p.binding && (!p.connector || r.connector === p.endpoint), "forbidden", 403); }
  protected clear(r: Route, retainAccepted = false): void {
    this.store.delete(`adc:record:${r.ticket}`);
    // A lost response must remain recoverable after close until enrollment
    // commits or the original expiry passes. Keep the accepted fingerprint
    // after erasure so no delayed result can resurrect the sealed offer.
    if (!retainAccepted || r.header.expires <= this.now() || !this.store.get(`adc:result:${r.ticket}`)) {
      this.store.delete(`adc:result:${r.ticket}`);
    }
    for (const pending of r.pending) this.store.delete(`adc:packet:${r.ticket}:${pending.hash}`);
    r.pending = []; r.terminal = true; this.save(r);
  }
  private cleanup(frame: Record<string, unknown>, p: AddCodePrincipal): unknown {
    const close = frame.type === "add_code_ticket_close";
    try {
      if (close) {
        exact(frame, ["type", "ticket_id", ...("completed" in frame ? ["completed"] : [])]); hexField(frame.ticket_id, 16);
        requireThat(!("completed" in frame) || typeof frame.completed === "boolean");
      }
      else { exact(frame, ["type", "locator", "record_hash"]); checkLocator(frame.locator); hexField(frame.record_hash, 32); }
    } catch (error) { this.cleanupCharge(p); throw error; }
    let r: Route | undefined;
    if (close) r = this.store.get<Route>(ROUTES + frame.ticket_id);
    else {
      const ticket = this.store.get<string>(this.recordRouteKey(p.binding, frame.locator as string, frame.record_hash as string));
      if (ticket) r = this.store.get<Route>(ROUTES + ticket);
    }
    const owned = r && r.binding === p.binding && (close ? p.connector && r.connector === p.endpoint : p.connector && r.connector === p.endpoint || r.publisher === p.endpoint);
    const complete = r && (close ? r.terminal && (frame.completed !== true || !this.store.get(`adc:result:${r.ticket}`)) : r.recordDeleted);
    const retained = r && this.now() < r.header.expires + GRACE;
    // Route admission reserves one deletion and one closure. Retry/abuse
    // traffic cannot spend those slots, even when either quota table is full.
    if (!owned || complete || !retained) this.cleanupCharge(p);
    requireThat(!close || p.connector, "forbidden", 403);
    requireThat(r, close ? "unavailable" : "forbidden", close ? 404 : 403);
    requireThat(owned, "forbidden", 403);
    requireThat(retained, "unavailable", 404);
    const ack = close ? { type: "add_code_ticket_closed", ticket_id: r.ticket } : { type: "add_code_deleted", locator: frame.locator, record_hash: frame.record_hash };
    if (complete) return ack;
    const route = r;
    return this.store.transaction(() => {
      if (close) this.clear(route, frame.completed !== true);
      else {
        // Advertisement removal cannot establish connector noncommit.
        this.store.delete(`adc:record:${route.ticket}`); route.recordDeleted = true; this.save(route);
        this.store.put(this.recordRouteKey(route.binding, route.header.locator, route.recordHash!), route.ticket, route.header.expires + GRACE);
      }
      return ack;
    });
  }
  /** Cleanup remains possible when deployment is disabled; disabling cannot renew retention. */
  sweep(): void {
    const now = this.now();
    let count = 0, remaining = 256;
    for (const r of this.routes()) if (r.header.expires <= now) {
      const used = this.expireRoute(r, remaining);
      if (used) { remaining -= used; count++; }
      if (!remaining) break;
    }
    if (count) console.log(JSON.stringify({ code: "add_code.expiry.observed", count }));
    if (remaining) for (const key of this.store.expired(now, remaining)) this.store.delete(key);
  }
  protected expireRoute(r: Route, remaining: number): number {
    if (r.terminal && !this.store.get(`adc:result:${r.ticket}`)) return 0;
    const cost = 3 + r.pending.length;
    if (cost > remaining) return 0;
    this.clear(r); return cost;
  }
  nextAlarm(): number | null {
    // Minute cadence bounds physical deletion even for cold, never-fetched buckets.
    if (!this.store.scan("adc:", 1).length) return null;
    return Math.min(this.now() + MINUTE, ...this.routes().map(r => r.terminal && !this.store.get(`adc:result:${r.ticket}`) ? Math.max(this.now() + 1, r.header.expires + GRACE) : r.header.expires));
  }
  async member(input: unknown, p: AddCodePrincipal, origin: string): Promise<unknown> {
    requireThat(input && typeof input === "object");
    exact(input, Object.keys(input));
    const frame = input, type = frame.type;
    const operation = type === "add_code_ticket_register" ? "register" : type === "add_code_put" ? "put" : (type === "add_code_delete" || type === "add_code_ticket_close") ? "delete" : type === "add_code_ticket_poll" ? "poll" : "result";
    return this.observed(operation, async () => {
      // Cleanup does bounded direct lookups; alarms own the shared expiry sweep.
      if (type === "add_code_delete" || type === "add_code_ticket_close") return this.cleanup(frame, p);
      requireThat(!this.store.get(`adc:revoked:${p.binding}`), "pair_used", 409);
      requireCurrentAddress(p.ip);
      this.charge(`member-binding:${p.binding}`, [[120, MINUTE], [600, HOUR]], undefined, QUOTAS, type === "add_code_ticket_poll" && p.push === true);
      this.charge({ kind: "member-ip", ip: p.ip }, [[240, MINUTE], [1200, HOUR]], undefined, QUOTAS, type === "add_code_ticket_poll" && p.push === true);
      this.sweep();
      if (type === "add_code_ticket_register") {
        exact(frame, ["type", "ticket_id", "header"]); requireThat(p.connector, "forbidden", 403);
        hexField(frame.ticket_id, 16); checkRecordHeader(frame.header, origin); this.live(frame.header);
        const h = frame.header, ticket = frame.ticket_id;
        return this.store.transaction(() => {
          const old = this.store.get<Route>(ROUTES + ticket);
          if (old) {
            requireThat(!old.group, "idempotency_conflict", 409);
            this.own(old, p);
            requireThat(old.connector === p.endpoint && canonical(old.header) === canonical(h), "idempotency_conflict", 409);
            requireThat(!old.terminal, "pair_used", 409);
            return { type: "add_code_ticket_registered", ticket_id: ticket };
          }
          requireAddCodeQuota((this.store.get<number>("adc:admission-fence") ?? 0) <= this.now(), "admission_fence");
          const rows = this.routes(), live = rows.filter(r => !r.terminal && r.header.expires > this.now());
          requireThat(!rows.some(r => r.binding === p.binding && r.header.record_id === h.record_id), "idempotency_conflict", 409);
          requireThat(!live.some(r => r.header.locator === h.locator && r.header.record_id === h.record_id), "idempotency_conflict", 409);
          requireAddCodeQuota(rows.length < MAX_ROUTES, "route_capacity");
          requireAddCodeQuota(live.length < MAX_LIVE, "live_capacity");
          requireAddCodeQuota(live.filter(r => r.binding === p.binding).length < 2, "live_binding");
          requireAddCodeQuota(!p.account || live.filter(r => r.account === p.account).length < 8, "live_account");
          this.charge(`create:${p.account ? `account:${p.account}` : `endpoint:${p.principal ?? p.endpoint}`}`, [[20, DAY]]);
          this.charge({ kind: "create-ip", ip: p.ip }, [[60, HOUR]]);
          this.save({ header: h, ticket, binding: p.binding, account: p.account, connector: p.endpoint, creationIp: addressRecord(p.ip), attempts: 0, pending: [] });
          return { type: "add_code_ticket_registered", ticket_id: ticket };
        });
      }
      if (type === "add_code_put") {
        exact(frame, ["type", "record"]); requireThat(p.admin, "forbidden", 403);
        checkRendezvousRecord(frame.record, origin); this.live(frame.record.header);
        const record = frame.record, hash = await digest(C(record));
        const route = () => this.routes().find(r => r.binding === p.binding && r.header.record_id === record.header.record_id);
        const saved = route()?.creationIp, creator = await routeDeviceAddress(saved, p.ip);
        return this.store.transaction(() => {
          this.live(record.header); requireCurrentAddress(p.ip);
          const r = route();
          requireThat(r && !r.terminal && !r.recordDeleted, "unavailable", 404);
          if (canonical(r.creationIp ?? null) === canonical(saved ?? null)) r.creationIp = creator;
          requireThat(canonical(r.header) === canonical(record.header), "idempotency_conflict", 409);
          if (r.recordHash) requireThat(r.publisher === p.endpoint && r.recordHash === hash && canonical(this.store.get(`adc:record:${r.ticket}`)) === canonical(record), "idempotency_conflict", 409);
          else {
            const bucket = this.routes().filter(row => !row.terminal && row.header.expires > this.now() && (row.group || row.sibling7 || row.recordHash && !row.recordDeleted) && row.header.locator === record.header.locator);
            requireThat(bucket.length < 4, "locator_capacity", 409);
            if (!sameAddress(r.creationIp, p.ip)) this.charge({ kind: "create-ip", ip: p.ip }, [[60, HOUR]]);
            r.publisher = p.endpoint; r.recordHash = hash;
            this.store.put(`adc:record:${r.ticket}`, record, r.header.expires); this.save(r);
            this.store.put(this.recordRouteKey(r.binding, r.header.locator, hash), r.ticket, r.header.expires + GRACE);
          }
          return { type: "add_code_stored", locator: record.header.locator, record_hash: hash };
        });
      }
      requireThat(p.connector, "forbidden", 403);
      if (type === "add_code_ticket_poll") {
        exact(frame, ["type", "ticket_id"]);
        const r = this.route(frame.ticket_id); this.own(r, p);
        this.charge(`poll:${p.binding}`, [[60, MINUTE]]);
        if (r.pending.length) console.log(JSON.stringify({ code: "add_code.queue.observed", channel: "ticket", count: r.pending.length,
          measuredCount: r.pending.filter(item => item.queued_at !== undefined).length,
          queueMs: Math.max(0, ...r.pending.map(item => item.queued_at === undefined ? 0 : this.now() - item.queued_at)) }));
        return { type: "add_code_ticket_packets", ticket_id: r.ticket, packets: r.pending.map(item => ({ packet_hash: item.hash, packet: this.store.get(`adc:packet:${r.ticket}:${item.hash}`) })) };
      }
      requireThat(type === "add_code_ticket_result", "unknown_operation");
      exact(frame, ["type", "packet_hash", "packet"]); hexField(frame.packet_hash, 32); checkTicketPacket(frame.packet, origin, true);
      const packet = frame.packet;
      return this.store.transaction(() => {
        const r = this.route(packet.header.ticket_id); this.own(r, p);
        const pending = r.pending.find(item => item.hash === frame.packet_hash);
        requireThat(pending && pending.request === packet.header.request_id, "unavailable", 404);
        if (r.accepted) requireThat(r.accepted === frame.packet_hash && canonical(this.store.get(`adc:result:${r.ticket}`)) === canonical(packet), "idempotency_conflict", 409);
        else {
          r.accepted = frame.packet_hash as string;
          for (const item of r.pending) if (item.hash !== r.accepted) this.store.delete(`adc:packet:${r.ticket}:${item.hash}`);
          r.pending = [pending]; this.save(r);
          this.store.put(`adc:result:${r.ticket}`, packet, r.header.expires);
        }
        return { type: "add_code_ticket_result_stored", ticket_id: r.ticket };
      });
    });
  }
  protected discoveryAllowed(_row: Route): boolean { return true; }
  async fetch(value: unknown, ip: AddressIds, account?: string): Promise<unknown> {
    return this.observed("fetch", () => {
      this.sweep();
      // IP/account misses and malformed submissions consume bounded abuse work too.
      this.charge({ kind: "fetch-ip", ip }, [[30, MINUTE], [300, HOUR]]);
      if (account) this.charge(`fetch-account:${account}`, [[30, MINUTE], [300, HOUR]]);
      exact(value, ["locator"]); checkLocator(value.locator);
      this.charge(`fetch-locator:${value.locator}`, [[120, MINUTE], [600, 10 * MINUTE]]);
      const rows = this.routes().filter(r => !r.sibling7 && !r.terminal && r.header.expires > this.now() && r.header.locator === value.locator && r.recordHash && !r.recordDeleted && this.discoveryAllowed(r));
      const records = rows.map(r => this.store.get<RendezvousRecord>(`adc:record:${r.ticket}`));
      requireThat(records.length > 0 && records.every(Boolean), "unavailable", 404);
      requireThat(records.length <= 4 && records.reduce((n, r) => n + C(r).length, 0) <= 160 * 1024, "limit_exceeded");
      return { records };
    });
  }
  async ticket(value: unknown, origin: string, ip: AddressIds): Promise<unknown> {
    return this.observed("ticket", async () => {
      this.sweep(); this.charge({ kind: "ticket-ip", ip }, [[30, MINUTE], [300, HOUR]]);
      checkTicketPacket(value, origin); const hash = await digest(C(value));
      // Attempts are charged even when the packet is an exact transport retry.
      const r = this.route(value.header.ticket_id, hash);
      this.charge(`ticket:${r.ticket}`, [[6, MINUTE]], r.header.expires);
      requireAddCodeQuota(r.attempts < 30, "ticket_attempts"); r.attempts++; this.save(r);
      const result = this.store.transaction(() => {
        const current = this.route(value.header.ticket_id, hash);
        if (current.accepted) {
          requireThat(current.accepted === hash, "pair_used", 409);
          const packet = this.store.get<TicketPacket>(`adc:result:${current.ticket}`);
          requireThat(packet, "unavailable", 404);
          return { packet };
        }
        if (!current.pending.some(item => item.hash === hash)) {
          requireAddCodeQuota(current.pending.length < 30, "ticket_queue");
          current.pending.push({ hash, request: value.header.request_id, queued_at: this.now() }); this.save(current);
          this.store.put(`adc:packet:${current.ticket}:${hash}`, value, current.header.expires);
        }
        return { pending: true };
      });
      if ('pending' in result && this.wake) {
        try { await this.wake(r.binding); }
        catch (error) {
          // Admission is already durable. Retrying the exact packet or the
          // connector's reconnect drain recovers without inventing a refusal.
          console.log(JSON.stringify({ code: "add_code.work.degraded", errorType: "Error", errorCode: "work_wake_unknown" }));
        }
      }
      return result;
    });
  }
  deleteBinding(binding: string): void {
    this.store.transaction(() => {
      const key = `adc:revoked:${binding}`, expires = this.now() + REVOCATION_WINDOW;
      if (this.store.get(key) || this.store.scan("adc:revoked:", MAX_REVOCATIONS).length < MAX_REVOCATIONS) this.store.put(key, true, expires);
      else {
        // Cleanup must not allocate an unbounded tombstone or lose its fence.
        // Saturation conservatively pauses new admission for every possible
        // in-flight peer-issued lifetime; existing routes retain their budgets.
        this.store.put("adc:admission-fence", expires, expires);
      }
      for (const r of this.routes()) if (r.binding === binding) this.clear(r);
    });
  }
}
