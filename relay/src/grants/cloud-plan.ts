// SPDX-License-Identifier: MIT
import { SERVICE_PAID_STORAGE_BYTES, type ServiceGrant } from "./service-grant";
import type { CloudPlanEnforcement } from "../types";
import { CONTENT_RETENTION_MS } from "../limits";

let unknownSettingLogged = false;
let observedMode: CloudPlanEnforcement | undefined;
/** Never log the raw setting: a bad deployment value may contain private data. */
export function cloudPlanEnforcement(env: { CLOUD_PLAN_ENFORCEMENT?: string }): CloudPlanEnforcement {
  const raw = env.CLOUD_PLAN_ENFORCEMENT;
  const mode = raw === "on" || raw === "shadow" ? raw : "off";
  if (raw !== undefined && raw !== "off" && raw !== "on" && raw !== "shadow" && !unknownSettingLogged) {
    unknownSettingLogged = true;
    cloudLog("enforcement", "degraded", { errorCode: "cloud_plan_enforcement_unknown", errorType: "ConfigurationError" });
  }
  if (observedMode !== mode) {
    observedMode = mode;
    cloudLog("enforcement", "observed", { mode });
  }
  return mode;
}
export function cloudQuotaCheck(mode: CloudPlanEnforcement, code: CloudErrorCode, count = 0): void {
  if (mode === "on") cloudRefuse(code, count);
  if (mode === "shadow") cloudLog("quota", "shadow_blocked", { errorCode: code, count });
}

export const CLOUD_DAY = 86400000;
export const CLOUD_FREE_BYTES = 268435456;
export const CLOUD_PAID_BYTES = SERVICE_PAID_STORAGE_BYTES;
export const CLOUD_PLAN_KEY = "cloud:plan:v1";
export const cloudErrorStatuses = {
  cloud_storage_quota_exceeded: 429,
  cloud_device_quota_exceeded: 429,
  cloud_binding_quota_exceeded: 429,
  cloud_paid_required: 403,
  cloud_authority_unavailable: 503,
  cloud_identity_conflict: 409,
  cloud_history_capacity_exceeded: 429,
} as const;
type CloudErrorCode = keyof typeof cloudErrorStatuses;
export class CloudPlanError extends Error {
  constructor(readonly code: CloudErrorCode) { super(code); }
}
export function cloudLog(operation: string, outcome: string, fields: Record<string, string | number | boolean> = {}): void {
  console.log(JSON.stringify({ code: `cloud.${operation}.${outcome}`, ...fields }));
}
export function cloudRefuse(code: CloudErrorCode, count = 0): never {
  cloudLog("quota", "blocked", { errorType: "CloudPlanError", errorCode: code, count });
  throw new CloudPlanError(code);
}
export interface PlanStore {
  get<T>(key: string): T | undefined;
  put(key: string, value: unknown): void;
}
interface SavedPlan { grant: ServiceGrant; downloadUntil: number }
/** Expired authority grants no paid writes. It retains download rights only.
 * The signed billing cutoff is distinct from the short write grant's expiry.
 * Repeatedly making Free calls cannot shorten or extend that download window.
 */
export class CloudBindingPlan {
  constructor(private readonly store: PlanStore, private readonly now: () => number = Date.now, readonly enforcement: CloudPlanEnforcement = "off") {}
  check(code: CloudErrorCode, count = 0): void { cloudQuotaCheck(this.enforcement, code, count); }
  grant(): ServiceGrant | undefined { return this.store.get<SavedPlan>(CLOUD_PLAN_KEY)?.grant; }
  retentionState(): string {
    const saved = this.store.get<SavedPlan>(CLOUD_PLAN_KEY);
    return this.limits().paid ? "paid" : (saved?.downloadUntil ?? 0) > this.now() ? `download:${saved!.downloadUntil}` : "free";
  }
  record(grant: ServiceGrant | null): void {
    const old = this.store.get<SavedPlan>(CLOUD_PLAN_KEY);
    if (!grant) {
      if (this.enforcement === "off") return;
      if (old && old.grant.exp * 1000 > this.now()) {
        this.store.put(CLOUD_PLAN_KEY, { ...old, grant: { ...old.grant, exp: Math.floor(this.now() / 1000) } });
      }
      return;
    }
    const downloadUntil = grant.download_until * 1000;
    this.store.put(CLOUD_PLAN_KEY, { grant, downloadUntil });
  }
  private admissionTail: Promise<void> = Promise.resolve();
  async admit(grant: ServiceGrant | null, admission: () => Promise<void>): Promise<void> {
    const previous = this.admissionTail;
    let release!: () => void;
    this.admissionTail = new Promise<void>(resolve => { release = resolve; });
    await previous;
    try { await this.admitOnce(grant, admission); }
    finally { release(); }
  }
  private async admitOnce(grant: ServiceGrant | null, admission: () => Promise<void>): Promise<void> {
    const previous = this.store.get<SavedPlan>(CLOUD_PLAN_KEY);
    this.record(grant);
    try { await admission(); }
    catch (error) {
      // Only successful paid admission may promote a binding or create a
      // download window. Serialized reservations restore the exact prior state.
      if (grant?.limits.paid_writes && JSON.stringify(this.grant()) === JSON.stringify(grant)) {
        this.store.put(CLOUD_PLAN_KEY, previous ?? null);
        this.limits();
      }
      cloudLog("grant", "blocked", { errorType: "CloudPlanError", errorCode: error instanceof CloudPlanError ? error.code : "cloud_authority_unavailable" });
      throw error;
    }
  }
  limits() {
    const g = this.grant(), paid = !!g && g.exp * 1000 > this.now() && g.limits.paid_writes;
    if (this.store.get<boolean>("cloud:tier-paid:v1") !== paid) {
      this.store.put("cloud:tier-paid:v1", paid);
      cloudLog("tier", "ok", { paid });
    }
    return { paid, days: paid ? 365 : 7, bytes: paid ? CLOUD_PAID_BYTES : CLOUD_FREE_BYTES, devices: paid ? 10 : 2, bindings: paid ? 5 : 1 };
  }
  pool(fallback: string): { pool: string; member: string } {
    const g = this.grant();
    // A member keeps a stable identity on a lapse. Free pools are per member.
    return { pool: this.limits().paid && g ? `family:${g.family_id}` : `member:${g?.member_id ?? fallback}`, member: g?.member_id ?? fallback };
  }
  historyExpiry(created: number, legacyAge = CONTENT_RETENTION_MS): number {
    return created + (this.enforcement === "on" ? this.limits().days * CLOUD_DAY : legacyAge);
  }
  retainedExpiry(created: number, original: number): number {
    if (this.enforcement === "off") return original;
    const proposed = this.enforcedExpiry(created, original);
    if (this.enforcement === "on") return proposed;
    if (proposed < original) this.check("cloud_history_capacity_exceeded", 1);
    return original;
  }
  private enforcedExpiry(created: number, original: number): number {
    if (original <= this.now()) return original;
    if (this.limits().paid) return created + 365 * CLOUD_DAY;
    if (original <= created + 7 * CLOUD_DAY) return original;
    const until = this.store.get<SavedPlan>(CLOUD_PLAN_KEY)?.downloadUntil ?? 0;
    return Math.min(original, Math.max(created + 7 * CLOUD_DAY, until > this.now() ? until : 0));
  }
}
interface Allocation { member: string; bytes: number; devices: string[] }
/** One existing AbuseGuard DO per pool. Synchronous transactions reserve
 * capacity before local storage can grow; reservations survive lost replies.
 */
export class CloudPool {
  constructor(private readonly store: PlanStore & { transaction<T>(work: () => T): T }, private readonly enforcement: CloudPlanEnforcement = "off") {}
  private key(): string { return this.enforcement === "shadow" ? "cloud:shadow-allocations:v1" : "cloud:allocations:v1"; }
  private check(code: CloudErrorCode, count = 0): void { cloudQuotaCheck(this.enforcement, code, count); }
  private rows(): Record<string, Allocation> { return this.store.get(this.key()) ?? {}; }
  hasBinding(binding: string): boolean { return Object.hasOwn(this.rows(), binding); }
  allocate(input: { binding: string; member: string; bytes: number; paid: boolean; minimum?: number }): number {
    return this.store.transaction(() => {
      const rows = this.rows(), old = rows[input.binding];
      if (!Number.isSafeInteger(input.bytes) || input.bytes < 0) this.check("cloud_storage_quota_exceeded");
      if (old && old.member !== input.member) this.check("cloud_identity_conflict");
      const bindings = Object.values(rows).filter(r => r.member === input.member).length;
      if (!old && (bindings >= (input.paid ? 5 : 1) || Object.keys(rows).length >= (input.paid ? 30 : 1))) this.check("cloud_binding_quota_exceeded", bindings);
      const others = Object.values(rows).reduce((sum, r) => sum + r.bytes, 0) - (old?.bytes ?? 0);
      if (input.minimum !== undefined) {
        const available = Math.max(old?.bytes ?? 0, (input.paid ? CLOUD_PAID_BYTES : CLOUD_FREE_BYTES) - others);
        if (input.minimum > available) this.check("cloud_storage_quota_exceeded", others + input.minimum);
        input = { ...input, bytes: this.enforcement === "on" ? Math.min(input.bytes, available) : input.bytes };
      }
      const total = others + input.bytes;
      // On a lapse the archive may be larger than Free. Download/delete and
      // no-growth reconciliation must still work; further growth is refused.
      if (total > (input.paid ? CLOUD_PAID_BYTES : CLOUD_FREE_BYTES) && input.bytes > (old?.bytes ?? 0)) this.check("cloud_storage_quota_exceeded", total);
      rows[input.binding] = { member: input.member, bytes: input.bytes, devices: old?.devices ?? [] };
      this.store.put(this.key(), rows); return input.bytes;
    });
  }
  devices(binding: string, member: string, devices: string[], paid: boolean, existing: string[] = []): void {
    this.store.transaction(() => {
      const rows = this.rows(), old = rows[binding];
      if (old && old.member !== member) this.check("cloud_identity_conflict");
      const all = new Set([...Object.entries(rows).filter(([id, r]) => id !== binding && r.member === member).flatMap(([, r]) => r.devices), ...devices]);
      const before = new Set([...Object.values(rows).filter(r => r.member === member).flatMap(r => r.devices), ...existing]).size;
      if (all.size > (paid ? 10 : 2) && all.size > before) this.check("cloud_device_quota_exceeded", all.size);
      rows[binding] = { member, bytes: old?.bytes ?? 0, devices: [...new Set(devices)] };
      this.store.put(this.key(), rows);
    });
  }
  remove(binding: string): void { this.store.transaction(() => { const rows = this.rows(); delete rows[binding]; this.store.put(this.key(), rows); }); }
}
