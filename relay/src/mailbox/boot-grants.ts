// SPDX-License-Identifier: MIT
import { constantTimeEqual } from "../crypto";
import { PEER_CLOCK_SKEW_TOLERANCE_MS } from "./clock";
import { digest, hexField, MailboxError, randomHex, requireThat, unhex } from "./wire";

export const BOOT_PAIRING_WINDOW_MS = 30 * 60_000;
export const MAX_BOOT_ALLOCATIONS = 8;
const MAX_RETAINED_CONSUMED = 64;
interface GrantStore {
  get<T>(key: string): T | undefined;
  put(key: string, value: unknown): void;
  transaction<T>(work: () => T): T;
}
export interface DevicePrincipal { kind: "device"; key: string }
export interface BootAllocationOwner { account?: string; principal?: DevicePrincipal; binding: string }
export interface BootGrantScope extends BootAllocationOwner { setup_hash: string; expires: number; check_only?: boolean }
interface Allocation extends BootGrantScope { grant: string; candidate_token: string; consumed: boolean }
interface Consumed extends BootAllocationOwner { retired: boolean }

/** Principal-scoped live slots, independent of permanent route/mode pins.
 * Unattributed debt from legacy live-entry eviction remains charged. */
export class BootAllocationGrants {
  constructor(private readonly store: GrantStore, private readonly now = Date.now) {}
  /** The principal DO owns at most eight attributable live slots. */
  liveAllocations(): BootAllocationOwner[] {
    return [...this.rows().filter(r => r.consumed), ...(this.store.get<Consumed[]>("boot:consumed") ?? []).filter(r => !r.retired)]
      .slice(0, MAX_BOOT_ALLOCATIONS).map(r => this.retained(r, false));
  }
  async withIdleReap<T>(scope: BootGrantScope, work: () => T, reap: (owner: BootAllocationOwner) => Promise<boolean>): Promise<T> {
    try { return work(); }
    catch (error) {
      if (!(error instanceof MailboxError) || !["quota_exceeded", "guest_quota_device"].includes(error.code)) throw error;
      const results = await Promise.allSettled(this.liveAllocations().filter(owner => samePrincipal(owner, scope)).map(reap));
      for (const result of results) if (result.status === "rejected") console.log(JSON.stringify({ code: "mailbox_idle_check_failed", errorType: "Error", errorCode: "temporarily_unavailable" }));
      if (!results.some(result => result.status === "fulfilled" && result.value)) throw error;
      return work();
    }
  }
  mint(scope: BootGrantScope): { grant: string; candidate_token: string } {
    return this.store.transaction(() => {
      const now = this.now();
      // The signed setup is validated at ingress; retain its exact expiry.
      requireThat(scope.expires > now && scope.expires <= now + BOOT_PAIRING_WINDOW_MS + PEER_CLOCK_SKEW_TOLERANCE_MS, "pair_expired");
      const rows = this.rows();
      const old = rows.find(r => r.binding === scope.binding);
      if (old) {
        requireThat(samePrincipal(old, scope) && old.setup_hash === scope.setup_hash && old.expires === scope.expires, "pair_used");
        return { grant: old.grant, candidate_token: old.candidate_token };
      }
      this.checkNew(scope, rows);
      const { check_only: _checkOnly, ...storedScope } = scope;
      const row = { ...storedScope, grant: randomHex(32), candidate_token: randomHex(32), consumed: false };
      rows.push(row); this.store.put("boot:allocations", rows);
      return { grant: row.grant, candidate_token: row.candidate_token };
    });
  }
  /** Admission may reserve budgets without creating credentials. Mint rechecks
   * the slot fence afterwards because other operations can complete meanwhile. */
  check(scope: BootGrantScope, grant?: string): void {
    this.store.transaction(() => {
      const now = this.now();
      requireThat(scope.expires > now && scope.expires <= now + BOOT_PAIRING_WINDOW_MS + PEER_CLOCK_SKEW_TOLERANCE_MS, "pair_expired");
      const rows = this.rows(), old = rows.find(row => row.binding === scope.binding);
      if (grant !== undefined) {
        hexField(grant, 32);
        requireThat(old && samePrincipal(old, scope) && old.setup_hash === scope.setup_hash && old.expires === scope.expires && constantTimeEqual(old.grant, grant), "unauthenticated", 401);
      } else if (old) {
        requireThat(samePrincipal(old, scope) && old.setup_hash === scope.setup_hash && old.expires === scope.expires, "pair_used");
      } else {
        this.checkNew(scope, rows);
      }
    });
  }
  async consume(scope: BootGrantScope, grant: string): Promise<string> {
    hexField(grant, 32);
    const candidate = this.store.transaction(() => {
      requireThat(scope.expires > this.now(), "pair_expired");
      const rows = this.rows();
      const row = rows.find(r => r.binding === scope.binding);
      requireThat(row && samePrincipal(row, scope) && row.setup_hash === scope.setup_hash && row.expires === scope.expires && constantTimeEqual(row.grant, grant), "unauthenticated", 401);
      // Only this exact setup may retry a consumed grant, including after an
      // interrupted pin. It cannot allocate another binding or setup.
      if (!scope.check_only) { row.consumed = true; this.store.put("boot:allocations", rows); }
      return row.candidate_token;
    });
    return digest(unhex(candidate));
  }
  compact(): number | undefined {
    const rows = this.store.get<Allocation[]>("boot:allocations") ?? [];
    const expired = rows.filter(r => r.expires <= this.now());
    if (expired.length) {
      const consumed = this.store.get<Consumed[]>("boot:consumed") ?? [];
      for (const row of expired.filter(r => r.consumed)) consumed.push(this.retained(row, false));
      this.saveConsumed(consumed);
      this.store.put("boot:allocations", rows.filter(r => r.expires > this.now()));
    }
    return rows.filter(r => r.expires > this.now()).reduce<number | undefined>((at, r) => Math.min(at ?? r.expires, r.expires), undefined);
  }
  /** Only a trusted binding deletion may call this, with its stored principal.
   * Unknown/evicted bindings cannot subtract unattributable debt. */
  retire(owner: BootAllocationOwner): "retired" | "already_retired" | "unknown" {
    const result = this.store.transaction(() => {
      const rows = this.rows(), consumed = this.store.get<Consumed[]>("boot:consumed") ?? [];
      const old = consumed.find(r => r.binding === owner.binding && samePrincipal(r, owner));
      if (old) {
        if (old.retired) return "already_retired";
        old.retired = true; this.saveConsumed(consumed); return "retired";
      }
      const row = rows.find(r => r.binding === owner.binding && r.consumed && samePrincipal(r, owner));
      if (!row) return "unknown";
      this.store.put("boot:allocations", rows.filter(r => r !== row));
      consumed.push(this.retained(row, true)); this.saveConsumed(consumed);
      return "retired";
    });
    console.log(JSON.stringify({ code: result === "retired" ? "boot_allocation_retired" : result === "already_retired" ? "boot_allocation_retire_duplicate" : "boot_allocation_retire_unknown", count: result === "retired" ? 1 : 0 }));
    return result;
  }
  private checkNew(scope: BootGrantScope, rows: Allocation[]): void {
    const consumed = this.store.get<Consumed[]>("boot:consumed") ?? [];
    requireThat(!consumed.some(r => r.binding === scope.binding), "pair_used");
    requireThat(rows.length + consumed.filter(r => !r.retired).length + (this.store.get<number>("boot:debt") ?? 0) < MAX_BOOT_ALLOCATIONS, scope.principal ? "guest_quota_device" : "quota_exceeded", 429);
  }
  private retained(row: BootAllocationOwner, retired: boolean): Consumed {
    return { binding: row.binding, ...row.principal ? { principal: row.principal } : { account: row.account }, retired };
  }
  private saveConsumed(rows: Consumed[]): void {
    const liveCount = rows.filter(r => !r.retired).length;
    // Admission fences new slots at eight, but legacy/corrupt state may exceed
    // that limit. Preserve attribution and let retirement recover capacity.
    if (liveCount > MAX_BOOT_ALLOCATIONS) {
      console.log(JSON.stringify({ code: "boot_allocation_tracking_failed", errorType: "Error", errorCode: "boot_allocation_tracking_invariant", count: rows.length, liveCount }));
    }
    let remaining = Math.max(0, rows.length - MAX_RETAINED_CONSUMED);
    const retained = rows.filter(row => {
      if (row.retired && remaining > 0) { remaining--; return false; }
      return true;
    });
    this.store.put("boot:consumed", retained);
    const evicted = rows.length - retained.length;
    if (evicted) console.log(JSON.stringify({ code: "boot_allocation_tracking_evicted", count: evicted, debtAdded: 0, liveCount, retiredCount: retained.length - liveCount }));
  }
  private rows(): Allocation[] {
    this.compact();
    return this.store.get<Allocation[]>("boot:allocations") ?? [];
  }
}

function samePrincipal(a: BootAllocationOwner, b: BootAllocationOwner): boolean {
  return a.principal || b.principal ? a.principal?.kind === b.principal?.kind && a.principal?.key === b.principal?.key && a.account === undefined && b.account === undefined : a.account === b.account;
}
