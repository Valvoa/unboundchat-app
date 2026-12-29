// SPDX-License-Identifier: MIT
import { cloudLog } from "../grants/cloud-plan";
import { GUEST_GLOBAL_DAILY, GUEST_DEVICE_DAILY, GUEST_DEVICE_PENDING } from "../limits";
import { DAY, requireThat } from "./wire";
import type { BootGrantScope } from "./boot-grants";

interface CreationStore {
  get<T>(key: string): T | undefined;
  put(key: string, value: unknown, expires?: number): void;
  scan<T>(prefix: string, limit: number): { key: string; value: T }[];
  transaction<T>(work: () => T): T;
}
export interface GuestAdmissionAlert { threshold: number; count: number; date: string }
export interface NetworkWindow { name: string; prefix: boolean }
interface CreationPermit { created: number; expires: number; networks: NetworkWindow[]; consumed: boolean }

/** Separate objects serialize each scope. Partial/unknown outcomes retain debt;
 * the operation receipt is written in the same transaction as its charge. */
export class BootCreationBudget {
  constructor(private readonly store: CreationStore, private readonly now = Date.now) {}
  device(operation: string, scope: BootGrantScope, networks: NetworkWindow[]): CreationPermit {
    return this.store.transaction(() => {
      const key = `guest:device:${operation}`, old = this.store.get<CreationPermit>(key);
      if (old) return old;
      const rows = this.store.scan<CreationPermit>("guest:device:", 129).map(r => r.value).filter(r => r.created > this.now() - DAY);
      requireThat(rows.length < GUEST_DEVICE_DAILY && rows.filter(r => !r.consumed && r.expires > this.now()).length < GUEST_DEVICE_PENDING, "guest_quota_device", 429);
      const permit = { created: this.now(), expires: scope.expires, networks, consumed: false };
      this.store.put(key, permit, this.now() + DAY);
      return permit;
    });
  }
  consumed(operation: string): void {
    const key = `guest:device:${operation}`, permit = this.store.get<CreationPermit>(key);
    requireThat(permit, "unauthenticated", 401);
    this.store.put(key, { ...permit, consumed: true }, permit.created + DAY);
  }
  network(operation: string, prefix: boolean): void {
    this.store.transaction(() => {
      const key = `guest:network:${operation}`;
      if (this.store.get<number>(key) !== undefined) return;
      const rows = this.store.scan<number>("guest:network:", 129).map(r => r.value).filter(t => t > this.now() - DAY);
      requireThat(rows.length < (prefix ? 40 : 20) && rows.filter(t => t > this.now() - 3600000).length < (prefix ? 12 : 6), "guest_quota_network", 429);
      this.store.put(key, this.now(), this.now() + DAY);
    });
  }
  global(operation: string): GuestAdmissionAlert[] {
    const alerts = this.store.transaction(() => {
      const key = `guest:global:${operation}`;
      if (this.store.get<number>(key) !== undefined) return [];
      const day = Math.floor(this.now() / DAY), counterKey = `guest:day:${day}`;
      const count = this.store.get<number>(counterKey) ?? 0;
      requireThat(count < GUEST_GLOBAL_DAILY, "guest_quota_global", 429);
      const next = count + 1;
      this.store.put(counterKey, next, (day + 2) * DAY);
      // Retain through the entire live setup and retry window across midnight.
      this.store.put(key, this.now(), this.now() + DAY);
      const alerts: GuestAdmissionAlert[] = [];
      for (const threshold of [80, 95, 100]) {
        const alertKey = `guest:alert:${day}:${threshold}`;
        if (next * 100 >= GUEST_GLOBAL_DAILY * threshold && !this.store.get(alertKey)) {
          this.store.put(alertKey, true, (day + 2) * DAY);
          alerts.push({ threshold, count: next, date: new Date(day * DAY).toISOString().slice(0, 10) });
        }
      }
      return alerts;
    });
    // A rolled-back transaction must never emit an alert that can repeat.
    for (const alert of alerts) cloudLog("guest_admission", "alert", { errorCode: `guest_global_${alert.threshold}`, count: alert.count });
    return alerts;
  }
}
