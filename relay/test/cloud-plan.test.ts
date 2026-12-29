// SPDX-License-Identifier: MIT
import { afterEach, describe, expect, it, vi } from "vitest";
import { CloudBindingPlan, CloudPool, CLOUD_DAY, CLOUD_PAID_BYTES, CloudPlanError } from "../src/grants/cloud-plan";
import { MemoryMailboxStorage } from "../src/mailbox/storage";
import fixture from "../../test/fixtures/cloud_grant_v1.json";
import type { ServiceGrant } from "../src/grants/service-grant";

afterEach(() => vi.restoreAllMocks());
const paid = () => structuredClone(fixture.vectors.find(v => v.claims.plan === "family" && v.claims.phase === "active")!.claims) as ServiceGrant;
describe("Cloud plan enforcement", () => {
  it("uses seven days without a grant and 365 with a paid grant", () => {
    const store = new MemoryMailboxStorage(), now = fixture.now * 1000;
    const plan = new CloudBindingPlan(store, () => now, "on");
    expect(plan.historyExpiry(now)).toBe(now + 7 * CLOUD_DAY);
    plan.record(paid());
    expect(plan.historyExpiry(now)).toBe(now + 365 * CLOUD_DAY);
    expect(plan.limits()).toMatchObject({ devices: 10, bindings: 5, bytes: 50000000000, paid: true });
  });
  it("uses the signed thirty-day lapse window independently of short grant expiry", () => {
    const logs = vi.spyOn(console, "log").mockImplementation(() => {});
    let now = fixture.now * 1000;
    const plan = new CloudBindingPlan(new MemoryMailboxStorage(), () => now, "on"), grant = paid();
    plan.record(grant);
    const created = now - 90 * CLOUD_DAY, expiry = created + 365 * CLOUD_DAY;
    now = grant.exp * 1000;
    expect(plan.limits().paid).toBe(false);
    expect(plan.retainedExpiry(created, expiry)).toBe(grant.download_until * 1000);
    expect(plan.historyExpiry(now)).toBe(now + 7 * CLOUD_DAY);
    const lapse = structuredClone(grant);
    lapse.phase = "download"; lapse.limits.paid_writes = false;
    lapse.limits.offline_alerts = false; lapse.limits.devices = 2; lapse.limits.servers = 1;
    lapse.download_until = now / 1000 + 30 * 86400;
    plan.record(lapse);
    expect(plan.retainedExpiry(created, expiry)).toBe(now + 30 * CLOUD_DAY);
    plan.record(null);
    now += 30 * CLOUD_DAY;
    expect(plan.retainedExpiry(created, expiry)).toBe(created + 7 * CLOUD_DAY);
    expect(JSON.stringify(logs.mock.calls)).toContain("cloud.tier.ok");
    expect(logs.mock.calls.map(([line]) => JSON.parse(String(line)))).toContainEqual({ code: "cloud.tier.ok", paid: false });
  });
  it("shares one atomic family pool across members, bindings and both modes", () => {
    const logs = vi.spyOn(console, "log").mockImplementation(() => {});
    const pool = new CloudPool(new MemoryMailboxStorage(), "on");
    pool.allocate({ binding: "gw-a", member: "a", bytes: CLOUD_PAID_BYTES - 10, paid: true });
    pool.allocate({ binding: "gw-b", member: "b", bytes: 10, paid: true });
    expect(() => pool.allocate({ binding: "gw-c", member: "c", bytes: 1, paid: true })).toThrow("cloud_storage_quota_exceeded");
    pool.allocate({ binding: "gw-a", member: "a", bytes: 0, paid: true });
    expect(pool.allocate({ binding: "gw-c", member: "c", bytes: 1, paid: true })).toBe(1);
    expect(JSON.stringify(logs.mock.calls)).toContain("cloud_storage_quota_exceeded");
  });
  it("counts devices and bindings per person, with idempotent retries and deletion", () => {
    const pool = new CloudPool(new MemoryMailboxStorage(), "on");
    pool.devices("gw-a", "a", ["d1", "d2"], false);
    pool.devices("gw-a", "a", ["d1", "d2"], false);
    expect(() => pool.devices("gw-b", "a", ["d3"], false)).toThrow("cloud_device_quota_exceeded");
    pool.allocate({ binding: "gw-a", member: "a", bytes: 0, paid: false });
    expect(() => pool.allocate({ binding: "gw-b", member: "a", bytes: 0, paid: false })).toThrow("cloud_binding_quota_exceeded");
    pool.remove("gw-a");
    pool.allocate({ binding: "gw-b", member: "a", bytes: 0, paid: false });
    pool.devices("gw-b", "a", Array.from({ length: 10 }, (_, i) => `d${i}`), true);
    expect(() => pool.devices("gw-c", "a", ["d11"], true)).toThrow(CloudPlanError);
  });
});

it("does not leave a paid tier behind when concurrent admissions both fail", async () => {
  const plan = new CloudBindingPlan(new MemoryMailboxStorage(), () => fixture.now * 1000, "on");
  const a = paid(), b = paid(); b.family_id = "11111111-2222-4333-8444-555555555555";
  let entered!: () => void, releaseA!: () => void, releaseB!: () => void;
  const firstEntered = new Promise<void>(resolve => { entered = resolve; });
  const gateA = new Promise<void>(resolve => { releaseA = resolve; }), gateB = new Promise<void>(resolve => { releaseB = resolve; });
  const first = plan.admit(a, async () => { entered(); await gateA; throw new CloudPlanError("cloud_binding_quota_exceeded"); });
  await firstEntered;
  const second = plan.admit(b, async () => { await gateB; throw new CloudPlanError("cloud_binding_quota_exceeded"); });
  const settled = Promise.allSettled([first,second]);
  releaseA(); await expect(first).rejects.toThrow("cloud_binding_quota_exceeded");
  releaseB(); expect((await settled).every(result => result.status === "rejected")).toBe(true);
  expect(plan.limits().paid).toBe(false);
  expect(plan.grant()).toBeUndefined();
  const old = fixture.now * 1000 - 90 * CLOUD_DAY;
  expect(plan.retainedExpiry(old, old + 365 * CLOUD_DAY)).toBe(old + 7 * CLOUD_DAY);
});

it("enforces the signed decimal capacity and permits existing oversized allocations to shrink", () => {
  const store = new MemoryMailboxStorage(), pool = new CloudPool(store, "on"), logs = vi.spyOn(console, "log").mockImplementation(() => {});
  expect(() => pool.allocate({ binding: "new", member: "m", bytes: 50_000_000_001, paid: true })).toThrow("cloud_storage_quota_exceeded");
  expect(JSON.stringify(logs.mock.calls)).toContain("cloud_storage_quota_exceeded");
  store.put("cloud:allocations:v1", { old: { member: "m", bytes: 53_000_000_000, devices: [] } });
  expect(pool.allocate({ binding: "old", member: "m", bytes: 52_000_000_000, paid: true })).toBe(52_000_000_000);
  expect(() => pool.allocate({ binding: "old", member: "m", bytes: 52_000_000_001, paid: true })).toThrow("cloud_storage_quota_exceeded");
  expect(pool.allocate({ binding: "old", member: "m", bytes: 50_000_000_000, paid: true })).toBe(50_000_000_000);
});
