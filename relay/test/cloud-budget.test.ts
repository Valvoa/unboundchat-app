// SPDX-License-Identifier: MIT
import { env } from "cloudflare:test";
import { expect, it, vi } from "vitest";
import { CloudBindingPlan, CloudPool } from "../src/grants/cloud-plan";
import grantFixture from "../../test/fixtures/cloud_grant_v1.json";
import type { ServiceGrant } from "../src/grants/service-grant";
import { CloudBudget } from "../src/grants/cloud-budget";
import { MemoryMailboxStorage } from "../src/mailbox/storage";

it("reserves room for both overlapping writes before either one commits", async () => {
  let used = 0, admittedA!: () => void, admittedB!: () => void, writeA!: () => void, writeB!: () => void;
  const readyA = new Promise<void>(resolve => { admittedA = resolve; }), readyB = new Promise<void>(resolve => { admittedB = resolve; });
  const gateA = new Promise<void>(resolve => { writeA = resolve; }), gateB = new Promise<void>(resolve => { writeB = resolve; });
  const budget = new CloudBudget(new MemoryMailboxStorage(),{ ...env, CLOUD_PLAN_ENFORCEMENT: "on" },`gw-${crypto.randomUUID()}`,crypto.randomUUID(),()=>used);
  const a = budget.run(100,async()=>{admittedA();await gateA;const before=used;used+=100;budget.assertGrowth(before);});
  await readyA;
  const b = budget.run(100,async()=>{admittedB();await gateB;const before=used;used+=100;budget.assertGrowth(before);});
  const settled = Promise.allSettled([a,b]);
  await readyB; writeA(); await a; writeB();
  expect((await settled).map(result=>result.status)).toEqual(["fulfilled","fulfilled"]);
  expect(used).toBe(200);
});


it.each([
  { action: "reconcile" as const, lostReply: false }, { action: "release" as const, lostReply: false },
  { action: "reconcile" as const, lostReply: true }, { action: "release" as const, lostReply: true },
])("journals failed migration removals across restart and $action (lost reply: $lostReply)", async ({ action, lostReply }) => {
  const store = new MemoryMailboxStorage(), pools = new Map<string, CloudPool>();
  const pool = (name: string) => { if (!pools.has(name)) pools.set(name, new CloudPool(new MemoryMailboxStorage(), "on")); return pools.get(name)!; };
  let fail = false;
  const environment = { CLOUD_PLAN_ENFORCEMENT: "on", ABUSE_GUARD: { getByName: (name: string) => ({
    cloudAllocate: async (_pool: string, input: Parameters<CloudPool["allocate"]>[0]) => ({ ok: true, bytes: pool(name).allocate(input), created: false }),
    cloudRemove: async (_pool: string, binding: string) => { if (fail && name.includes("family:")) { if (lostReply) pool(name).remove(binding); throw Error("private-pool-error"); } pool(name).remove(binding); },
  }) } } as unknown as Env;
  const grant = structuredClone(grantFixture.vectors.find(v => v.claims.plan === "family" && v.claims.phase === "active")!.claims) as ServiceGrant;
  grant.exp = Math.floor(Date.now() / 1000) + 600;
  const plan = new CloudBindingPlan(store, Date.now, "on"); plan.record(grant);
  const binding = `gw-${crypto.randomUUID()}`, used = 100 * 1024 * 1024;
  let budget = new CloudBudget(store, environment, binding, grant.member_id, () => used);
  await budget.reserve(0);
  const family = pool(`cloud-pool:family:${grant.family_id}`);
  expect(family.hasBinding(binding)).toBe(true);
  plan.record(null); fail = true;
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  try {
    await expect(budget.reserve(0)).rejects.toThrow();
    expect(JSON.stringify(logs.mock.calls)).toContain("cloud.quota.failed");
    expect(JSON.stringify(logs.mock.calls)).not.toContain("private-pool-error");
    fail = false; budget = new CloudBudget(store, environment, binding, grant.member_id, () => used);
    await budget[action]();
    expect(family.hasBinding(binding)).toBe(false);
    await budget.release(); await budget.release();
    for (const ledger of pools.values()) expect(ledger.hasBinding(binding)).toBe(false);
  } finally { logs.mockRestore(); }
});
