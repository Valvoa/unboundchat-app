// SPDX-License-Identifier: MIT
import { BootCreationBudget, type NetworkWindow } from "./mailbox/boot-creation-budget";
import { deliverGuestAlerts } from "./mailbox/guest-alerts";
import { SqlMailboxStorage } from "./mailbox/storage";
import { GUEST_REPLAY_RETENTION_MS } from "./limits";
import { cloudLog } from "./grants/cloud-plan";
import { DurableObject } from "cloudflare:workers";
import { BootAllocationGrants, type BootAllocationOwner, type BootGrantScope, type DevicePrincipal } from "./mailbox/boot-grants";
import { isUuid } from "./auth";
import {
  gateway,
  hexField,
  MailboxError,
  requireThat,
} from "./mailbox/wire";
import { operationDeploymentMode } from "./operation-control";
import { CloudPool, CloudPlanError, cloudPlanEnforcement } from "./grants/cloud-plan";
import type { CloudPlanEnforcement } from "./types";

interface AbuseWindow {
  windowStart: number;
  requestCount: number;
  expiresAt: number;
}

export class AbuseGuard extends DurableObject<Env> {
  cloudAllocate(pool: string, input: { binding: string; member: string; bytes: number; paid: boolean; minimum?: number }, mode: CloudPlanEnforcement = cloudPlanEnforcement(this.env)) {
    this.assertCloudPool(pool);
    try { const pool = this.cloudPool(mode), created = !pool.hasBinding(input.binding); return { ok: true as const, bytes: pool.allocate(input), created }; }
    catch (error) { if (error instanceof CloudPlanError) return { ok: false as const, code: error.code }; throw error; }
  }
  cloudDevices(pool: string, binding: string, member: string, devices: string[], paid: boolean, existing: string[] = [], mode: CloudPlanEnforcement = cloudPlanEnforcement(this.env)) {
    this.assertCloudPool(pool);
    try { this.cloudPool(mode).devices(binding, member, devices, paid, existing); return { ok: true as const }; }
    catch (error) { if (error instanceof CloudPlanError) return { ok: false as const, code: error.code }; throw error; }
  }
  cloudRemove(pool: string, binding: string, mode: CloudPlanEnforcement = cloudPlanEnforcement(this.env)): void { this.assertCloudPool(pool); this.cloudPool(mode).remove(binding); }
  private assertCloudPool(pool: string): void {
    if (!this.env.ABUSE_GUARD.idFromName(`cloud-pool:${pool}`).equals(this.ctx.id)) throw new Error("cloud_pool_scope");
  }
  private cloudPool(mode: CloudPlanEnforcement): CloudPool {
    return new CloudPool({ get: key => this.ctx.storage.kv.get(key), put: (key, value) => this.ctx.storage.kv.put(key, value), transaction: work => this.ctx.storage.transactionSync(work) }, mode);
  }
  async cloudProof(expires: number): Promise<boolean> {
    if (!Number.isSafeInteger(expires) || expires <= Date.now() || expires > Date.now() + 60000) return false;
    if (this.ctx.storage.kv.get("cloud:proof:v1")) return false;
    this.ctx.storage.kv.put("cloud:proof:v1", true);
    await this.ctx.storage.setAlarm(expires);
    return true;
  }
  private bootGrants(scope: BootAllocationOwner | BootGrantScope): BootAllocationGrants {
    requireThat(
      operationDeploymentMode(this.env) === "serving",
      "temporarily_unavailable",
      503,
    );
    if (scope.principal) {
      hexField(scope.principal.key, 32);
      requireThat(scope.principal.kind === "device" && scope.account === undefined && this.env.ABUSE_GUARD.idFromName(`boot-device:${scope.principal.key}`).equals(this.ctx.id), "unauthenticated", 401);
    } else {
      requireThat(isUuid(scope.account) && this.env.ABUSE_GUARD.idFromName(`boot-account:${scope.account}`).equals(this.ctx.id), "unauthenticated", 401);
    }
    gateway(scope.binding);
    if ("setup_hash" in scope) hexField(scope.setup_hash, 32);
    return new BootAllocationGrants({
      get: key => this.ctx.storage.kv.get(key),
      put: (key, value) => this.ctx.storage.kv.put(key, value),
      transaction: work => this.ctx.storage.transactionSync(work),
    });
  }

  /** Internal RPC only: the binding supplies its durable admission principal. */
  retireBootAllocation(owner: BootAllocationOwner) {
    try { return { ok: true as const, outcome: this.bootGrants(owner).retire(owner) }; }
    catch (error) {
      console.log(JSON.stringify({ code: "boot_allocation_retire_failed", errorType: error instanceof MailboxError ? "MailboxError" : "Error", errorCode: error instanceof MailboxError ? error.code : "temporarily_unavailable" }));
      if (error instanceof MailboxError) return { ok: false as const, code: error.code, status: error.status };
      throw error;
    }
  }

  async mintBootGrant(scope: BootGrantScope) {
    try {
      const grants = this.bootGrants(scope);
      const issued = await grants.withIdleReap(scope, () => grants.mint(scope), owner => this.env.GATEWAY_RELAY.getByName(owner.binding).reapIdleMailbox());
      await this.armGuestAlarm(scope.expires);
      return { ok: true as const, ...issued };
    } catch (error) {
      // RPC does not preserve custom Error prototypes. Return fixed refusal
      // data so the HTTP boundary can log and retain the proper status/code.
      if (error instanceof MailboxError) {
        return { ok: false as const, code: error.code, status: error.status };
      }
      throw error;
    }
  }

  async consumeBootGrant(scope: BootGrantScope, grant: string) {
    try {
      return {
        ok: true as const,
        candidateHash: await this.bootGrants(scope).consume(scope, grant),
      };
    } catch (error) {
      if (error instanceof MailboxError) {
        return { ok: false as const, code: error.code, status: error.status };
      }
      throw error;
    }
  }

  async consume(input: {
    limit: number;
    windowMs: number;
    now?: number;
  }): Promise<{ allowed: boolean; retryAfter: number }> {
    if (
      !Number.isInteger(input.limit) ||
      input.limit < 1 ||
      !Number.isInteger(input.windowMs) ||
      input.windowMs < 1
    ) {
      throw new Error("invalid_abuse_limit");
    }
    const now = input.now ?? Date.now();
    const windowStart = Math.floor(now / input.windowMs) * input.windowMs;
    const expiresAt = windowStart + input.windowMs;
    const result = await this.ctx.storage.transaction(async (transaction) => {
      const row = await transaction.get<AbuseWindow>("window");
      if (
        row === undefined ||
        row.windowStart !== windowStart ||
        row.expiresAt !== expiresAt ||
        !Number.isInteger(row.requestCount) ||
        row.requestCount < 1
      ) {
        await transaction.put("window", {
          windowStart,
          requestCount: 1,
          expiresAt,
        } satisfies AbuseWindow);
        await transaction.setAlarm(expiresAt);
        return { allowed: true, retryAfter: 0 };
      }
      if (row.requestCount >= input.limit) {
        await transaction.setAlarm(row.expiresAt);
        return {
          allowed: false,
          retryAfter: Math.max(
            1,
            Math.ceil((row.expiresAt - now) / 1_000),
          ),
        };
      }
      await transaction.put("window", {
        windowStart,
        requestCount: row.requestCount + 1,
        expiresAt: row.expiresAt,
      } satisfies AbuseWindow);
      await transaction.setAlarm(row.expiresAt);
      return { allowed: true, retryAfter: 0 };
    });
    return result;
  }

  private guestStore() {
    const store = new SqlMailboxStorage(this.ctx.storage.sql, work => this.ctx.storage.transactionSync(work));
    return {
      get: <T>(key: string) => store.get<T>(key),
      put: (key: string, value: unknown, expires?: number) => store.put(key, value, expires),
      transaction: <T>(work: () => T) => store.transaction(work),
      expired: (now: number, limit: number) => store.expired(now, limit),
      delete: (key: string) => store.delete(key),
      // Delayed cleanup cannot hide live charges behind stale rows.
      scan: <T>(prefix: string, limit: number) => this.ctx.storage.sql.exec<{ key: string; value: string }>("SELECT key,value FROM e2e_mailbox WHERE key>=? AND key<? AND (expires IS NULL OR expires>?) ORDER BY key LIMIT ?", prefix, prefix + "\uffff", Date.now(), limit).toArray().map(row => ({ key: row.key, value: JSON.parse(row.value) as T })),
    };
  }
  private async armGuestAlarm(at: number): Promise<void> {
    const old = await this.ctx.storage.getAlarm();
    if (old === null || at < old) await this.ctx.storage.setAlarm(at);
  }
  private guestFailure(error: unknown) {
    if (!(error instanceof MailboxError)) throw error;
    cloudLog("guest_admission", "failed", { errorType: "MailboxError", errorCode: error.code });
    return { ok: false as const, code: error.code, status: error.status };
  }
  async guestNonce(principal: DevicePrincipal, nonce: string) {
    try {
      this.bootGrants({ principal, binding: "gw-proof", setup_hash: "00".repeat(32), expires: Date.now() + 60000 });
      hexField(nonce, 16);
      const store = this.guestStore(), now = Date.now();
      const accepted = store.transaction(() => {
        const key = `guest:nonce:${nonce}`;
        if ((store.get<number>(key) ?? 0) > now) return false;
        requireThat(store.scan<number>("guest:nonce:", 129).filter(r => r.value > now).length < 128, "boot_proof_invalid", 401);
        store.put(key, now + GUEST_REPLAY_RETENTION_MS, now + GUEST_REPLAY_RETENTION_MS);
        return true;
      });
      await this.armGuestAlarm(now + GUEST_REPLAY_RETENTION_MS);
      return { ok: true as const, accepted };
    } catch (error) { return this.guestFailure(error); }
  }
  async prepareGuestPermit(scope: BootGrantScope, operation: string, networks: NetworkWindow[], grant?: string) {
    try {
      const grants = this.bootGrants(scope); requireThat(scope.principal, "unauthenticated", 401); hexField(operation, 32);
      requireThat(networks.length >= 1 && networks.length <= 4 && networks.every(n => /^(guest-network|guest-prefix):[a-f0-9]{64}$/.test(n.name) && n.prefix === n.name.startsWith("guest-prefix:")), "invalid_shape");
      const store = this.guestStore();
      await grants.withIdleReap(scope, () => grants.check(scope, grant), owner => this.env.GATEWAY_RELAY.getByName(owner.binding).reapIdleMailbox());
      const result = store.transaction(() => {
        grants.check(scope, grant);
        const permit = new BootCreationBudget(store).device(operation, scope, networks);
        return { ok: true as const, permit };
      });
      await this.armGuestAlarm(Math.min(scope.expires, Date.now() + 86400000));
      return result;
    } catch (error) { return this.guestFailure(error); }
  }
  async consumeGuestPermit(scope: BootGrantScope, operation: string): Promise<void> {
    this.bootGrants(scope); requireThat(scope.principal, "unauthenticated", 401); hexField(operation, 32);
    new BootCreationBudget(this.guestStore()).consumed(operation);
  }
  async guestNetworkPermit(name: string, operation: string, prefix: boolean) {
    try {
      requireThat(/^(guest-network|guest-prefix):[a-f0-9]{64}$/.test(name) && prefix === name.startsWith("guest-prefix:") && this.env.ABUSE_GUARD.idFromName(name).equals(this.ctx.id), "unauthenticated", 401);
      hexField(operation, 32);
      new BootCreationBudget(this.guestStore()).network(operation, prefix);
      await this.armGuestAlarm(Date.now() + 86400000);
      return { ok: true as const };
    } catch (error) { return this.guestFailure(error); }
  }
  async guestGlobalPermit(operation: string) {
    try {
      requireThat(this.env.ABUSE_GUARD.idFromName("guest-global:v1").equals(this.ctx.id), "unauthenticated", 401);
      hexField(operation, 32);
      const alerts = new BootCreationBudget(this.guestStore()).global(operation);
      // The synchronous transaction has committed. Delivery belongs to this
      // object's background lifetime, never to the admission RPC response.
      if (alerts.length) this.ctx.waitUntil(deliverGuestAlerts(this.env, alerts));
      await this.armGuestAlarm(Date.now() + 86400000);
      return { ok: true as const };
    } catch (error) { return this.guestFailure(error); }
  }
  /** Namespace RPC only; the HTTP operator route authenticates the caller. */
  opsAlertTest() {
    requireThat(this.env.ABUSE_GUARD.idFromName("guest-global:v1").equals(this.ctx.id), "unauthenticated", 401);
    this.ctx.waitUntil(deliverGuestAlerts(this.env, [{ threshold: 80, count: 800, date: new Date().toISOString().slice(0, 10) }], true));
    return { ok: true as const };
  }
  async alarm(): Promise<void> {
    const now = Date.now();
    this.ctx.storage.kv.delete("cloud:proof:v1");
    const hasGuestRows = this.ctx.storage.sql.exec("SELECT name FROM sqlite_master WHERE type='table' AND name='e2e_mailbox'").toArray().length > 0;
    const store = hasGuestRows ? this.guestStore() : undefined;
    const hadAllocations = this.ctx.storage.kv.get("boot:allocations") !== undefined;
    // Each pass touches at most 128 records, including the eight allocation
    // rows and the legacy traffic window. Continue immediately if expiry remains.
    const expired = store?.expired(now, 118) ?? [];
    for (const key of expired) store!.delete(key);
    const grants = new BootAllocationGrants({ get: key => this.ctx.storage.kv.get(key), put: (key, value) => this.ctx.storage.kv.put(key, value), transaction: work => this.ctx.storage.transactionSync(work) });
    const allocationAt = this.ctx.storage.transactionSync(() => grants.compact());
    const window = this.ctx.storage.kv.get<AbuseWindow>("window");
    if (window && window.expiresAt <= now) this.ctx.storage.kv.delete("window");
    const next = hasGuestRows ? this.ctx.storage.sql.exec<{ at: number | null }>("SELECT MIN(expires) AS at FROM e2e_mailbox").one().at : null;
    const times = [next, allocationAt, window && window.expiresAt > now ? window.expiresAt : undefined].filter((t): t is number => t !== null && t !== undefined);
    if (times.length) await this.ctx.storage.setAlarm(Math.max(now + 1, Math.min(...times)));
    else await this.ctx.storage.deleteAlarm();
    if (hasGuestRows || hadAllocations) cloudLog("guest_cleanup", "ok", { count: expired.length });
  }
}
