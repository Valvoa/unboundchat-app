// SPDX-License-Identifier: MIT
import { CloudBindingPlan, CloudPlanError, cloudLog, cloudPlanEnforcement, type PlanStore } from "./cloud-plan";
import { AsyncLocalStorage } from "node:async_hooks";
import type { CloudPlanEnforcement } from "../types";

interface Budget { binding?: string; pool: string; member: string; bytes: number; removals?: string[]; releasing?: boolean }

/** Callers serialize all changes to the receipt until these removals settle. */
async function drainBudgetRemovals(
  store: PlanStore, env: Env, key: string, mode: CloudPlanEnforcement, fallbackBinding: string,
  continueAfterFailure = false,
): Promise<void> {
  const saved = store.get<Budget>(key);
  const removals = saved?.removals;
  if (!saved || !removals) return;
  const binding = saved.binding ?? fallbackBinding;
  const unacknowledged: string[] = [];
  for (const [index, pool] of removals.entries()) {
    try {
      await env.ABUSE_GUARD.getByName(`cloud-pool:${pool}`).cloudRemove(pool, binding, mode);
    } catch (error) {
      if (!continueAfterFailure) throw error;
      unacknowledged.push(pool);
      continue;
    }
    // Keep refused and unknown outcomes (including lost replies), plus work
    // still to be attempted, until each removal is acknowledged.
    store.put(key, { ...saved, removals: [...unacknowledged, ...removals.slice(index + 1)] });
    cloudLog("quota_cleanup", "ok", { count: 1 });
  }
  if (unacknowledged.length > 0) throw new CloudPlanError("cloud_authority_unavailable");
}

function prepareBudgetRelease(store: PlanStore, key: string, old?: Budget): void {
  const saved = store.get<Budget>(key) ?? old;
  if (!saved || saved.releasing) return;
  store.put(key, { ...saved, releasing: true,
    removals: [...new Set([...(saved.removals ?? []), saved.pool, `resources:${saved.member}`])] });
}

/** A purged binding can release independent pools while a ledger is unavailable. */
export async function releaseCloudBudgetReceipt(
  store: PlanStore, env: Env, key: string, mode: CloudPlanEnforcement, fallbackBinding: string, old?: Budget,
): Promise<void> {
  prepareBudgetRelease(store, key, old);
  await drainBudgetRemovals(store, env, key, mode, fallbackBinding, true);
}

/** A binding owns a slice of the shared pool before it writes. The local
 * transaction checks that slice, including media still being uploaded. A lost
 * RPC reply can hold capacity, but can never admit uncharged data.
 */
export class CloudBudget {
  private pending: Promise<unknown> = Promise.resolve();
  private active = 0;
  private activeExtra = 0;
  private retired = false;
  private deviceQueue: Promise<void> = Promise.resolve();
  private readonly writes = new AsyncLocalStorage<boolean>();
  writesActive(): boolean { return this.writes.getStore() === true; }
  constructor(private readonly store: PlanStore, private readonly env: Env, private readonly binding: string, private readonly fallback: string, private readonly usage: () => number) {}
  private plan(): CloudBindingPlan { return new CloudBindingPlan(this.store, Date.now, cloudPlanEnforcement(this.env)); }
  private key(): string { return this.plan().enforcement === "shadow" ? "cloud:shadow-budget:v1" : "cloud:budget:v1"; }
  async reserve(extra: number): Promise<void> {
    if (this.plan().enforcement === "off") return;
    const operation = this.pending.then(async () => {
      if (this.retired) throw new CloudPlanError("cloud_authority_unavailable");
      await this.drainRemovals();
      const plan = this.plan(), { pool, member } = plan.pool(this.fallback), old = this.store.get<Budget>(this.key());
      if (old?.releasing) throw new CloudPlanError("cloud_authority_unavailable");
      const used = this.usage();
      const bytes = Math.max(old?.pool === pool ? old.bytes : 0, Math.min(plan.limits().bytes, used + Math.max(extra, this.activeExtra)));
      const resources = `resources:${member}`, owner = this.env.ABUSE_GUARD.getByName(`cloud-pool:${resources}`);
      const claim = await owner.cloudAllocate(resources, { binding: this.binding, member, bytes: 0, paid: plan.limits().paid }, plan.enforcement);
      if (!claim.ok) throw new CloudPlanError(claim.code);
      try {
        const result = await this.env.ABUSE_GUARD.getByName(`cloud-pool:${pool}`).cloudAllocate(pool, { binding: this.binding, member, bytes, minimum: used, paid: plan.limits().paid }, plan.enforcement);
        if (!result.ok) throw new CloudPlanError(result.code);
        // The replacement and its old-pool cleanup reference publish in one
        // durable write. Never discard the reference before RPC acknowledgement.
        const removals = [
          ...(old && old.pool !== pool ? [old.pool] : []),
          ...(old && old.member !== member ? [`resources:${old.member}`] : []),
        ];
        this.store.put(this.key(), { binding: this.binding, pool, member, bytes: result.bytes, removals } satisfies Budget);
      } catch (error) {
        // A refused volume reservation must not consume a new resource slot.
        if (claim.created) await owner.cloudRemove(resources, this.binding, this.plan().enforcement);
        throw error;
      }
      await this.drainRemovals();
    });
    this.pending = operation.catch(error => { cloudLog("quota", "failed", { errorType: "CloudPlanError", errorCode: error instanceof CloudPlanError ? error.code : "cloud_authority_unavailable" }); });
    try { await operation; }
    catch (error) {
      if (this.plan().enforcement === "on") throw error;
      cloudLog("quota", "degraded", { errorType: "CloudPlanError", errorCode: "cloud_authority_unavailable" });
    }
  }
  async run<T>(extra: number, work: () => Promise<T>): Promise<T> {
    this.active++;
    this.activeExtra += extra;
    try { await this.reserve(extra); return await this.writes.run(true, work); }
    finally {
      this.activeExtra -= extra;
      if (--this.active === 0) await this.reconcile();
    }
  }
  async reconcile(devices?: string[]): Promise<void> {
    if (this.plan().enforcement === "off") return;
    const operation = this.pending.then(async () => {
      if (this.retired || this.active !== 0) return;
      await this.drainRemovals();
      const old = this.store.get<Budget>(this.key());
      if (!old || old.releasing) return;
      const bytes = Math.min(old.bytes, this.usage() + 65536);
      // Lower the local fence before returning any credit to the shared pool.
      this.store.put(this.key(), { ...old, bytes });
      const result = await this.env.ABUSE_GUARD.getByName(`cloud-pool:${old.pool}`).cloudAllocate(old.pool, { binding: this.binding, member: old.member, bytes, paid: this.plan().limits().paid }, this.plan().enforcement);
      if (!result.ok) throw new CloudPlanError(result.code);
      if (devices) {
        // Expired leases must stop charging the original pool even after a
        // lapse. Maintenance never creates an allocation in a different pool.
        const resources = `resources:${old.member}`;
        const current = await this.env.ABUSE_GUARD.getByName(`cloud-pool:${resources}`).cloudDevices(resources, this.binding, old.member, devices, this.plan().limits().paid, devices, this.plan().enforcement);
        if (!current.ok) throw new CloudPlanError(current.code);
      }
    });
    this.pending = operation.catch(error => cloudLog("quota", "failed", { errorType: "CloudPlanError", errorCode: error instanceof CloudPlanError ? error.code : "cloud_authority_unavailable" }));
    await this.pending;
  }
  assertGrowth(before: number): void {
    if (this.plan().enforcement === "off") return;
    const used = this.usage();
    if (used <= before) return;
    const limit = this.plan().limits().bytes;
    if (used > limit || used > (this.store.get<Budget>(this.key())?.bytes ?? limit)) this.plan().check("cloud_storage_quota_exceeded", used);
  }
  async devices(devices: string[], existing: string[] = []): Promise<void> {
    if (this.plan().enforcement === "off") return;
    if (this.retired) throw new CloudPlanError("cloud_authority_unavailable");
    const plan = this.plan(), { member } = plan.pool(this.fallback), resources = `resources:${member}`;
    try {
      const result = await this.env.ABUSE_GUARD.getByName(`cloud-pool:${resources}`).cloudDevices(resources, this.binding, member, devices, plan.limits().paid, existing, plan.enforcement);
      if (!result.ok) plan.check(result.code);
    } catch (error) {
      if (plan.enforcement === "on") throw error;
      cloudLog("quota", "degraded", { errorType: "CloudPlanError", errorCode: "cloud_authority_unavailable" });
    }
  }
  /** Keep the member ledger and this binding's device commit in one order.
   * Socket delivery and post-commit crypto barriers run after this lock.
   */
  async deviceMutation<T>(work: () => Promise<T>): Promise<T> {
    const previous = this.deviceQueue;
    let release!: () => void;
    this.deviceQueue = new Promise<void>(resolve => { release = resolve; });
    await previous;
    try {
      if (this.retired) throw new CloudPlanError("cloud_authority_unavailable");
      return await work();
    } finally { release(); }
  }
  async retireForPurge(): Promise<void> {
    // A ledger RPC sent before the tombstone may still publish its receipt.
    // Settle existing writers before handing the journal to the purge.
    this.retired = true;
    await this.deviceQueue;
    await this.pending;
  }
  snapshot(): Budget | undefined { return this.store.get<Budget>(this.key()); }
  private drainRemovals(): Promise<void> {
    return drainBudgetRemovals(this.store, this.env, this.key(), this.plan().enforcement, this.binding);
  }
  async release(old = this.snapshot()): Promise<void> {
    const mode = this.plan().enforcement;
    if (mode === "off") return;
    const operation = this.pending.then(() => {
      const key = this.key();
      prepareBudgetRelease(this.store, key, old);
      return drainBudgetRemovals(this.store, this.env, key, mode, this.binding);
    });
    this.pending = operation.catch(error => {
      cloudLog("quota", "failed", { errorType: "CloudPlanError", errorCode: "cloud_authority_unavailable" });
    });
    try { await operation; }
    catch (error) {
      if (this.plan().enforcement === "on") throw new CloudPlanError("cloud_authority_unavailable");
    }
  }
}
