// SPDX-License-Identifier: MIT
import { expect, test, vi } from "vitest";
import { BootAllocationGrants, MAX_BOOT_ALLOCATIONS } from "../src/mailbox/boot-grants";
import { MemoryMailboxStorage } from "../src/mailbox/storage";
import { digest, randomHex, unhex } from "../src/mailbox/wire";

function fixture() {
  let now = Date.now();
  const store = new MemoryMailboxStorage();
  const grants = new BootAllocationGrants(store, () => now);
  const scope = () => ({ account: crypto.randomUUID(), binding: `gw-byoc-${randomHex(16)}`, setup_hash: randomHex(32), expires: now + 600000 });
  return { store, grants, scope, advance: (ms: number) => now += ms };
}

test("relay grants bind one account, exact binding, signed setup and expiry", async () => {
  const f = fixture(), scope = f.scope(), issued = f.grants.mint(scope);
  expect(f.grants.mint(scope)).toEqual(issued);
  for (const changed of [
    { ...scope, account: crypto.randomUUID() },
    { ...scope, binding: `gw-${randomHex(16)}` },
    { ...scope, setup_hash: randomHex(32) },
    { ...scope, expires: scope.expires - 1 },
  ]) await expect(f.grants.consume(changed, issued.grant)).rejects.toThrow("unauthenticated");
  await expect(f.grants.consume(scope, randomHex(32))).rejects.toThrow("unauthenticated");
  const expected = await digest(unhex(issued.candidate_token));
  expect(await f.grants.consume(scope, issued.grant)).toBe(expected);
  expect(await f.grants.consume(scope, issued.grant)).toBe(expected);
  const reopened = new BootAllocationGrants(f.store);
  expect(await reopened.consume(scope, issued.grant)).toBe(expected);
  expect(() => f.grants.mint({ ...scope, setup_hash: randomHex(32) })).toThrow("pair_used");
});

test("concurrent allocations share an account cap; permanent pins keep their debt after expiry", async () => {
  const f = fixture();
  const scopes = Array.from({ length: MAX_BOOT_ALLOCATIONS + 1 }, () => ({ ...f.scope(), account: "account-1" }));
  const results = await Promise.allSettled(scopes.map(async scope => f.grants.mint(scope)));
  expect(results.filter(r => r.status === "fulfilled")).toHaveLength(MAX_BOOT_ALLOCATIONS);
  expect(results.at(-1)).toMatchObject({ status: "rejected", reason: { code: "quota_exceeded" } });
  for (let i = 0; i < MAX_BOOT_ALLOCATIONS; i++) {
    const scope = scopes[i]!, issued = f.grants.mint(scope);
    await f.grants.consume(scope, issued.grant);
  }
  f.advance(600001);
  expect(() => f.grants.mint(f.scope())).toThrow("quota_exceeded");
});

test("unused grants expire without creating permanent debt or refreshing their lifetime", async () => {
  const f = fixture(), scope = f.scope(), issued = f.grants.mint(scope);
  f.advance(600000);
  await expect(f.grants.consume(scope, issued.grant)).rejects.toThrow("pair_expired");
  expect(() => f.grants.mint(scope)).toThrow("pair_expired");
  expect(f.grants.mint(f.scope()).grant).toMatch(/^[0-9a-f]{64}$/);
});

test.each([1, 59000, 60000])("grant horizon accepts %i ms peer skew and retains exact expiry", async skew => {
  const f = fixture(), scope = f.scope();
  scope.expires += 20 * 60000 + skew;
  f.grants.check(scope);
  const issued = f.grants.mint(scope);
  f.grants.check(scope, issued.grant);
  expect(f.store.get<{ expires: number }[]>("boot:allocations")![0]!.expires).toBe(scope.expires);
  f.advance(30 * 60000 + skew);
  await expect(f.grants.consume(scope, issued.grant)).rejects.toThrow("pair_expired");
});


test("checking a reserve grant never creates live-slot debt; exact commit retries charge once", async () => {
  const f = fixture(), scope = f.scope(), issued = f.grants.mint(scope);
  const expected = await digest(unhex(issued.candidate_token));
  expect(await f.grants.consume({ ...scope, check_only: true }, issued.grant)).toBe(expected);
  expect(f.store.get<{ consumed: boolean }[]>("boot:allocations")![0]!.consumed).toBe(false);
  f.advance(600001); f.grants.compact();
  expect(f.store.get("boot:consumed") ?? []).toEqual([]);
  const next = f.scope(), grant = f.grants.mint(next).grant;
  await f.grants.consume(next, grant); await f.grants.consume(next, grant);
  expect(f.store.get<unknown[]>("boot:allocations")).toHaveLength(1);
  f.advance(600001); f.grants.compact();
  expect(f.store.get<unknown[]>("boot:consumed")).toHaveLength(1);
});

test.each([false, true])("thirty-minute grants retain exact expiry and consumed debt (guest=%s)", async guest => {
  const f = fixture(), expiry = f.scope().expires + 20 * 60_000;
  const owner = guest ? { principal: { kind: "device" as const, key: randomHex(32) } } : { account: "window-account" };
  const scope = () => ({ ...owner, binding: `gw-byoc-${randomHex(16)}`, setup_hash: randomHex(32), expires: expiry });
  const used = scope(), unused = scope();
  f.grants.check(used);
  const issued = f.grants.mint(used), idle = f.grants.mint(unused);
  expect(() => f.grants.mint({ ...scope(), expires: expiry + 60001 })).toThrow("pair_expired");
  expect(() => f.grants.check({ ...scope(), expires: expiry + 60001 })).toThrow("pair_expired");
  f.advance(25 * 60_000);
  expect(f.grants.compact()).toBe(expiry);
  f.grants.check(used, issued.grant);
  expect(f.grants.mint(used)).toEqual(issued);
  await f.grants.consume(used, issued.grant);
  expect(f.grants.liveAllocations()).toHaveLength(1);
  f.advance(5 * 60_000);
  await expect(f.grants.consume(unused, idle.grant)).rejects.toThrow("pair_expired");
  expect(() => f.grants.check(used, issued.grant)).toThrow("pair_expired");
  expect(f.grants.compact()).toBeUndefined();
  expect(f.grants.liveAllocations()).toHaveLength(1);
  expect(f.store.get<unknown[]>("boot:consumed")).toHaveLength(1);
  expect(f.grants.retire(used)).toBe("retired");
  expect(f.grants.retire(used)).toBe("already_retired");
  expect(f.grants.liveAllocations()).toHaveLength(0);
});

test.each([9, 65])("compaction preserves all %i legacy live allocations and logs counts without blocking", async liveCount => {
  const f = fixture(), scope = f.scope();
  await f.grants.consume(scope, f.grants.mint(scope).grant);
  const consumed = Array.from({ length: liveCount - 1 }, () => ({ account: scope.account, binding: f.scope().binding, retired: false }));
  const retired = Array.from({ length: 3 }, () => ({ account: scope.account, binding: f.scope().binding, retired: true }));
  const history = [retired[0]!, ...consumed, ...retired.slice(1)];
  f.store.put("boot:consumed", history);
  f.store.put("boot:debt", 3);
  f.advance(600001);
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  try {
    expect(f.grants.compact()).toBeUndefined();
    const evicted = Math.min(retired.length, Math.max(0, liveCount + retired.length - 64));
    const retained = [...history.filter(row => !row.retired || retired.indexOf(row) >= evicted), { account: scope.account, binding: scope.binding, retired: false }];
    expect(f.store.get("boot:consumed")).toEqual(retained);
    expect(f.store.get("boot:allocations")).toEqual([]);
    expect(f.store.get("boot:debt")).toBe(3);
    const events = [{ code: "boot_allocation_tracking_failed", errorType: "Error", errorCode: "boot_allocation_tracking_invariant", count: liveCount + retired.length, liveCount },
      ...evicted ? [{ code: "boot_allocation_tracking_evicted", count: evicted, debtAdded: 0, liveCount, retiredCount: retired.length - evicted }] : []];
    expect(log.mock.calls.map(call => JSON.parse(String(call[0])))).toEqual(events);
    for (const identifier of [scope.account, scope.binding, scope.setup_hash, ...history.map(row => row.binding)]) expect(JSON.stringify(log.mock.calls)).not.toContain(identifier);
  } finally { log.mockRestore(); }
});
