// SPDX-License-Identifier: MIT
import { expect, test, vi } from "vitest";
import { env, evictDurableObject, runInDurableObject } from "cloudflare:test";
import { BootAllocationGrants, type BootGrantScope } from "../src/mailbox/boot-grants";
import { MemoryMailboxStorage } from "../src/mailbox/storage";
import { randomHex } from "../src/mailbox/wire";

function fixture(guest = false) {
  let now = Date.now();
  const store = new MemoryMailboxStorage(), grants = new BootAllocationGrants(store, () => now);
  const owner = guest ? { principal: { kind: "device" as const, key: randomHex(32) } } : { account: crypto.randomUUID() };
  const scope = (): BootGrantScope => ({ ...owner, binding: `gw-byoc-${randomHex(16)}`, setup_hash: randomHex(32), expires: now + 600000 });
  async function pair(s = scope()) { await grants.consume(s, grants.mint(s).grant); return s; }
  return { store, grants, owner, scope, pair, now: () => now, advance: () => now += 600001 };
}

test.each([false, true])("eight pair/delete cycles return slots, including after credential expiry (guest=%s)", async guest => {
  const f = fixture(guest);
  for (let i = 0; i < 8; i++) {
    const scope = await f.pair();
    if (i % 2) f.advance();
    expect(f.grants.retire(scope)).toBe("retired");
  }
  await expect(f.pair()).resolves.toMatchObject(f.owner);
});

test.each([false, true])("eight live slots remain charged across expiry and restart (guest=%s)", async guest => {
  const f = fixture(guest);
  for (let i = 0; i < 8; i++) await f.pair();
  f.advance(); f.grants.compact();
  const reopened = new BootAllocationGrants(f.store, f.now);
  expect(() => reopened.mint(f.scope())).toThrow(guest ? "guest_quota_device" : "quota_exceeded");
});

test.each([false, true].flatMap(guest => [9, 10].flatMap(liveCount => [false, true].map(expiredCredentials => ({ guest, liveCount, expiredCredentials })))))
("legacy over-quota state retires every allocation and recovers capacity ($guest, $liveCount, $expiredCredentials)", async ({ guest, liveCount, expiredCredentials }) => {
  const f = fixture(guest), scopes = Array.from({ length: liveCount }, f.scope);
  // Seed pre-fence state in either history or expiring consumed credentials.
  if (expiredCredentials) {
    await f.pair(scopes[0]!);
    const template = f.store.get<object[]>("boot:allocations")![0]!;
    f.store.put("boot:allocations", scopes.map(scope => ({ ...template, ...scope })));
  } else {
    f.grants.mint(f.scope());
    f.store.put("boot:consumed", scopes.map(scope => ({ ...f.owner, binding: scope.binding, retired: false })));
  }
  f.advance();
  const quota = guest ? "guest_quota_device" : "quota_exceeded";
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  try {
    expect(f.grants.compact()).toBeUndefined();
    const failures = log.mock.calls.map(call => JSON.parse(String(call[0]))).filter(event => event.code === "boot_allocation_tracking_failed");
    expect(failures).toEqual([{ code: "boot_allocation_tracking_failed", errorType: "Error", errorCode: "boot_allocation_tracking_invariant", count: liveCount, liveCount }]);
    const replacements: BootGrantScope[] = [];
    for (let i = 0; i < scopes.length; i++) {
      const grants = new BootAllocationGrants(f.store, f.now);
      const next = f.scope(), before = scopes.length - i + replacements.length;
      if (before >= 8) {
        expect(() => grants.check(next)).toThrow(quota);
        expect(() => grants.mint(next)).toThrow(quota);
      } else expect(() => grants.check(next)).not.toThrow();
      expect(grants.retire(scopes[i]!)).toBe("retired");
      expect(grants.retire(scopes[i]!)).toBe("already_retired");
      if (scopes.length - i - 1 === 7) {
        grants.check(next);
        await grants.consume(next, grants.mint(next).grant);
        replacements.push(next);
        expect(() => grants.mint(f.scope())).toThrow(quota);
      }
      const expected = [...scopes.slice(i + 1), ...replacements].map(scope => scope.binding).sort();
      const history = f.store.get<{ binding: string; retired: boolean }[]>("boot:consumed")!;
      const credentials = f.store.get<{ binding: string; consumed: boolean }[]>("boot:allocations") ?? [];
      expect([...history.filter(row => !row.retired), ...credentials.filter(row => row.consumed)].map(row => row.binding).sort()).toEqual(expected);
      expect(f.store.get<number>("boot:debt") ?? 0).toBe(0);
    }
    expect(f.grants.retire(replacements[0]!)).toBe("retired");
    expect(f.grants.liveAllocations()).toEqual([]);
    expect(f.grants.mint(f.scope()).grant).toMatch(/^[0-9a-f]{64}$/);
    for (const scope of scopes) for (const identifier of [scope.binding, scope.account ?? scope.principal!.key, scope.setup_hash]) expect(JSON.stringify(log.mock.calls)).not.toContain(identifier);
  } finally { log.mockRestore(); }
});

test.each([false, true])("retirement is idempotent, owner scoped, consumed only and logs no identifiers (guest=%s)", async guest => {
  const f = fixture(guest), scope = await f.pair();
  for (let i = 0; i < 7; i++) await f.pair();
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  try {
    expect(f.grants.retire({ ...scope, binding: "gw-foreign" })).toBe("unknown");
    expect(f.grants.retire({ ...scope, ...guest ? { principal: { kind: "device", key: randomHex(32) } } : { account: crypto.randomUUID() } })).toBe("unknown");
    expect(() => f.grants.mint(f.scope())).toThrow(guest ? "guest_quota_device" : "quota_exceeded");
    expect(f.grants.retire(scope)).toBe("retired");
    expect(f.grants.retire(scope)).toBe("already_retired");
    const pending = f.scope(); f.grants.mint(pending);
    expect(f.grants.retire(pending)).toBe("unknown");
    expect(f.grants.retire(scope)).toBe("already_retired");
    expect(() => f.grants.mint(f.scope())).toThrow(guest ? "guest_quota_device" : "quota_exceeded");
    expect(() => f.grants.mint(scope)).toThrow("pair_used");
    const logs = JSON.stringify(log.mock.calls);
    for (const code of ["boot_allocation_retired", "boot_allocation_retire_unknown", "boot_allocation_retire_duplicate"]) expect(logs).toContain(code);
    for (const identifier of [scope.binding, scope.account ?? scope.principal!.key, scope.setup_hash]) expect(logs).not.toContain(identifier);
  } finally { log.mockRestore(); }
});

test.each([false, true])("history evicts oldest retired entries while preserving old live attribution and capacity (guest=%s)", async guest => {
  const f = fixture(guest), oldest = await f.pair(), retired: BootGrantScope[] = [];
  f.advance(); f.grants.compact();
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  try {
    for (let i = 0; i < 80; i++) {
      const scope = await f.pair();
      // Exercise retirement both before and after credentials compact.
      if (i % 2) { f.advance(); f.grants.compact(); }
      expect(f.grants.retire(scope)).toBe("retired");
      retired.push(scope);
      const rows = f.store.get<{ binding: string }[]>("boot:consumed")!;
      expect(rows.map(row => row.binding)).toEqual([oldest.binding, ...retired.slice(-63).map(row => row.binding)]);
      expect(rows.length).toBeLessThanOrEqual(64);
    }
    for (let i = 0; i < 7; i++) await f.pair();
    f.advance(); f.grants.compact();
    expect(f.store.get<unknown[]>("boot:consumed")).toHaveLength(64);
    expect(f.store.get<number>("boot:debt") ?? 0).toBe(0);
    const reopened = new BootAllocationGrants(f.store, f.now);
    expect(reopened.liveAllocations().map(row => row.binding)).toContain(oldest.binding);
    const quota = guest ? "guest_quota_device" : "quota_exceeded";
    const foreign = guest ? { principal: { kind: "device" as const, key: randomHex(32) }, binding: oldest.binding } : { account: crypto.randomUUID(), binding: oldest.binding };
    expect(reopened.retire(foreign)).toBe("unknown");
    expect(reopened.retire(f.scope())).toBe("unknown");
    expect(reopened.retire(retired[0]!)).toBe("unknown");
    expect(() => reopened.mint(f.scope())).toThrow(quota);
    expect(reopened.retire(oldest)).toBe("retired");
    expect(reopened.retire(oldest)).toBe("already_retired");
    expect(reopened.mint(f.scope()).grant).toMatch(/^[0-9a-f]{64}$/);
    expect(reopened.retire(oldest)).toBe("already_retired");
    expect(() => reopened.mint(f.scope())).toThrow(quota);
    const events = log.mock.calls.map(call => JSON.parse(String(call[0]))).filter(event => event.code === "boot_allocation_tracking_evicted");
    expect(events.length).toBeGreaterThan(0);
    expect(events.some(event => event.count === 7)).toBe(true);
    for (const event of events) {
      expect(event.debtAdded).toBe(0);
      expect(event.liveCount + event.retiredCount).toBe(64);
      for (const [key, value] of Object.entries(event)) if (key !== "code") expect(typeof value).toBe("number");
    }
    for (const identifier of [oldest.binding, oldest.account ?? oldest.principal!.key, oldest.setup_hash]) expect(JSON.stringify(log.mock.calls)).not.toContain(identifier);
  } finally { log.mockRestore(); }
});

test.each([false, true])("retired history stays bounded without adding debt; legacy unattributed debt is never forgiven (guest=%s)", async guest => {
  const f = fixture(guest);
  for (let i = 0; i < 80; i++) f.grants.retire(await f.pair());
  expect(f.store.get<unknown[]>("boot:consumed")).toHaveLength(64);
  expect(f.store.get<number>("boot:debt") ?? 0).toBe(0);
  f.store.put("boot:debt", 8);
  expect(f.grants.retire(f.scope())).toBe("unknown");
  expect(f.store.get("boot:debt")).toBe(8);
  const reopened = new BootAllocationGrants(f.store, f.now);
  expect(() => reopened.mint(f.scope())).toThrow(guest ? "guest_quota_device" : "quota_exceeded");
});

test.each([false, true])("old live allocation survives history churn and Durable Object eviction, then retires once (guest=%s)", async guest => {
  const f = fixture(guest), oldest = f.scope();
  const issuer = env.ABUSE_GUARD.getByName(guest ? `boot-device:${oldest.principal!.key}` : `boot-account:${oldest.account}`);
  const issued = await issuer.mintBootGrant(oldest);
  if (!issued.ok) throw Error("fixture_grant_refused");
  expect((await issuer.consumeBootGrant(oldest, issued.grant)).ok).toBe(true);
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  try {
    await runInDurableObject(issuer, async (_instance, state) => {
      const grants = new BootAllocationGrants({ get: key => state.storage.kv.get(key), put: (key, value) => state.storage.kv.put(key, value), transaction: work => state.storage.transactionSync(work) }, f.now);
      f.advance(); grants.compact();
      for (let i = 0; i < 80; i++) {
        const scope = f.scope();
        await grants.consume(scope, grants.mint(scope).grant);
        expect(grants.retire(scope)).toBe("retired");
      }
      for (let i = 0; i < 7; i++) {
        const scope = f.scope();
        await grants.consume(scope, grants.mint(scope).grant);
      }
      f.advance(); grants.compact();
      expect(state.storage.kv.get<unknown[]>("boot:consumed")).toHaveLength(64);
    });
    await evictDurableObject(issuer);
    await runInDurableObject(issuer, (_instance, state) => {
      const grants = new BootAllocationGrants({ get: key => state.storage.kv.get(key), put: (key, value) => state.storage.kv.put(key, value), transaction: work => state.storage.transactionSync(work) });
      expect(grants.liveAllocations().map(row => row.binding)).toContain(oldest.binding);
      expect(state.storage.kv.get<number>("boot:debt") ?? 0).toBe(0);
    });
    const next = { ...f.scope(), expires: Date.now() + 600000 };
    expect(await issuer.mintBootGrant(next)).toMatchObject({ ok: false, code: guest ? "guest_quota_device" : "quota_exceeded" });
    expect(await issuer.retireBootAllocation(oldest)).toEqual({ ok: true, outcome: "retired" });
    expect(await issuer.retireBootAllocation(oldest)).toEqual({ ok: true, outcome: "already_retired" });
    expect(await issuer.mintBootGrant(next)).toMatchObject({ ok: true });
    expect(await issuer.retireBootAllocation(oldest)).toEqual({ ok: true, outcome: "already_retired" });
    expect(await issuer.mintBootGrant({ ...f.scope(), expires: next.expires })).toMatchObject({ ok: false, code: guest ? "guest_quota_device" : "quota_exceeded" });
  } finally { log.mockRestore(); }
});

test.each([false, true])("the allocation DO refuses a foreign principal and logs its stable code (guest=%s)", async guest => {
  const f = fixture(guest), scope = f.scope();
  const issuer = env.ABUSE_GUARD.getByName(guest ? `boot-device:${scope.principal!.key}` : `boot-account:${scope.account}`);
  const issued = await issuer.mintBootGrant(scope);
  expect(issued.ok).toBe(true);
  if (!issued.ok) throw Error("fixture_grant_refused");
  expect((await issuer.consumeBootGrant(scope, issued.grant)).ok).toBe(true);
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  try {
    const foreign = guest ? { principal: { kind: "device" as const, key: randomHex(32) }, binding: scope.binding } : { account: crypto.randomUUID(), binding: scope.binding };
    expect(await issuer.retireBootAllocation(foreign)).toMatchObject({ ok: false, code: "unauthenticated", status: 401 });
    expect(JSON.stringify(log.mock.calls)).toContain("boot_allocation_retire_failed");
    expect(JSON.stringify(log.mock.calls)).toContain("unauthenticated");
    expect(await issuer.retireBootAllocation(scope)).toEqual({ ok: true, outcome: "retired" });
    expect(await issuer.retireBootAllocation(scope)).toEqual({ ok: true, outcome: "already_retired" });
  } finally { log.mockRestore(); }
});
