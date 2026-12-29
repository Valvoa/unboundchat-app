// SPDX-License-Identifier: MIT
import { env, runInDurableObject, SELF } from "cloudflare:test";
import { afterEach, expect, it, vi } from "vitest";
import { CloudBudget } from "../src/grants/cloud-budget";
import { CloudBindingPlan } from "../src/grants/cloud-plan";
import type { ServiceGrant } from "../src/grants/service-grant";
import { ALARM_EVIDENCE_KEY, readAlarmEvidence } from "../src/gateway-alarm-evidence";
import grantFixture from "../../test/fixtures/cloud_grant_v1.json";
import { enrollGateway, hermesAuthToken, qualifyMediaGateway, withControlledGatewayAlarms } from "./helpers";
import { conversationFixture, conversationRequest, textAction } from "./conversation-fixture";
import { connectStockFixtureHermes, fixtureClientIp, fixtureRpcOutcome } from "./stock-fixture";
import { setCloudMode } from "./cloud-mode-fixture";

afterEach(() => vi.restoreAllMocks());

it("purge stays terminal when fresh enrollment resumes after its Cloud reservation", async () => {
  const gatewayId = `gw-reservation-${crypto.randomUUID()}`;
  const stub = env.GATEWAY_RELAY.getByName(gatewayId);
  await runInDurableObject(stub, async (instance, state) => {
    const input = {
      accountId: crypto.randomUUID(), accountGeneration: crypto.randomUUID(),
      gatewayId, gatewayGeneration: crypto.randomUUID(), activationId: crypto.randomUUID(),
      secret: "synthetic-secret-000000000000", deliveryKey: "synthetic-delivery-0000000000",
      tenant: "synthetic-tenant", ownerId: "synthetic-owner",
    };
    let entered!: () => void, resume!: () => void;
    const ready = new Promise<void>(resolve => { entered = resolve; });
    const barrier = new Promise<void>(resolve => { resume = resolve; });
    const originalEnv = Reflect.get(instance, "env");
    const removals: string[] = [];
    Reflect.set(instance, "env", { ...originalEnv, CLOUD_PLAN_ENFORCEMENT: "on",
      RELAY_ACCOUNT: { getByName: () => ({ fenceOrdinaryGateway: async () => true }) },
      ABUSE_GUARD: { getByName: (name: string) => {
        const owner = env.ABUSE_GUARD.getByName(name);
        return {
          cloudAllocate: async (...args: Parameters<typeof owner.cloudAllocate>) => {
            const result = await owner.cloudAllocate(...args);
            if (!name.includes("resources:")) { entered(); await barrier; }
            return result;
          },
          cloudRemove: async (...args: Parameters<typeof owner.cloudRemove>) => {
            removals.push(args[0]); return owner.cloudRemove(...args);
          },
        };
      } },
    });
    const logs = vi.spyOn(console, "log").mockImplementation(() => {});
    const pending = fixtureRpcOutcome(instance.initializeEnrollment(input));
    try {
      await ready;
      expect(await instance.purge(input)).toBe(true);
    } finally { resume(); }
    const result = await pending;
    try {
      expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM gateway_meta").one().n).toBe(0);
      expect(readAlarmEvidence(state.storage.kv.get(ALARM_EVIDENCE_KEY))?.terminal).toBe(true);
      expect(result).toEqual({ value: false });
      expect(state.storage.kv.get("cloud:budget:v1")).toBeUndefined();
      expect(removals.sort()).toEqual([`member:${input.accountId}`, `resources:${input.accountId}`].sort());
      expect(logs.mock.calls.map(([line]) => JSON.parse(String(line)))).toContainEqual(
        expect.objectContaining({ code: "cloud.enrollment.blocked", errorCode: "account_access_denied" }));
    } finally { Reflect.set(instance, "env", originalEnv); logs.mockRestore(); }
  });
});

it.each((["purge", "terminal", "alarm", "restart"] as const).flatMap(retry =>
  (["volume", "resource"] as const).map(ledger => ({ retry, ledger }))))(
  "$retry retries only the unacknowledged quota cleanup after the $ledger removal fails", async ({ retry, ledger }) => {
    const gateway = await enrollGateway();
    if (retry === "terminal") await qualifyMediaGateway(gateway);
    await setCloudMode(gateway.stub, "on");
    await withControlledGatewayAlarms(gateway, async alarm => {
      await runInDurableObject(gateway.stub, async (instance, state) => {
        const budget = new CloudBudget(state.storage.kv, Reflect.get(instance, "env"), gateway.gatewayId, gateway.accountId, () => 0);
        await budget.reserve(65536);
        Reflect.set(instance, "cloudBudgetValue", budget);
        const snapshot = budget.snapshot()!;
        const resourcePool = `resources:${snapshot.member}`;
        const failedPool = ledger === "resource" ? resourcePool : snapshot.pool;
        const healthyPool = ledger === "resource" ? snapshot.pool : resourcePool;
        const originalEnv = Reflect.get(instance, "env");
        let fail = true;
        const removed: string[] = [];
        Reflect.set(instance, "env", { ...originalEnv, ABUSE_GUARD: { getByName: (name: string) => {
          const owner = env.ABUSE_GUARD.getByName(name);
          return { cloudRemove: async (...args: Parameters<typeof owner.cloudRemove>) => {
            if (fail && args[0].startsWith("resources:") === (ledger === "resource")) throw new Error("private-ledger-canary");
            await owner.cloudRemove(...args); removed.push(args[0]);
          } };
        } } });
        // Existing CloudBudget captures its environment at construction.
        Reflect.set(instance, "cloudBudgetValue", new CloudBudget(state.storage.kv, Reflect.get(instance, "env"), gateway.gatewayId, gateway.accountId, () => 0));
        await state.storage.setAlarm(Date.now() + 86_400_000);
        const logs = vi.spyOn(console, "log").mockImplementation(() => {});
        const failedWake = retry === "purge" && ledger === "volume"
          ? vi.spyOn(state.storage, "setAlarm").mockRejectedValueOnce(new Error("private-alarm-canary")) : null;
        const operationId = crypto.randomUUID();
        const terminalInput = { ...gateway.access, operationId, deadlineAt: Date.now() + 30_000 };
        try {
          // The deletion result can be returned even though quota cleanup is pending.
          await fixtureRpcOutcome<unknown>(retry === "terminal" ? instance.purgeTerminal(terminalInput) : instance.purge(gateway.access));
          expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM gateway_meta").one().n).toBe(0);
          expect(state.storage.kv.get("cloud:budget:v1")).toMatchObject({ releasing: true, removals: [failedPool] });
          expect(removed).toEqual([healthyPool]);
          if (failedWake !== null) {
            await instance.purge(gateway.access);
            expect(logs.mock.calls.map(([line]) => JSON.parse(String(line)))).toContainEqual(
              expect.objectContaining({ code: "cloud.purgeCleanup.failed", errorCode: "cloud_cleanup_alarm_unavailable" }));
            expect(JSON.stringify(logs.mock.calls)).not.toContain("private-alarm-canary");
          }
          const pendingAlarm = await state.storage.getAlarm();
          expect(JSON.stringify(logs.mock.calls)).toContain("cloud.quota.failed");
          expect(JSON.stringify(logs.mock.calls)).not.toContain("private-ledger-canary");
          const beforeMismatch = removed.length;
          expect(await instance.purge({ ...gateway.access, gatewayGeneration: crypto.randomUUID() })).toBe(false);
          expect(removed).toHaveLength(beforeMismatch);
          // The platform consumes a physical alarm before entering its handler.
          await state.storage.deleteAlarm();
          await alarm();
          expect(state.storage.kv.get("cloud:budget:v1")).toMatchObject({ releasing: true, removals: [failedPool] });
          expect(await state.storage.getAlarm()).not.toBeNull();
          fail = false;
          if (retry === "terminal") {
            expect(await instance.purgeTerminal(terminalInput)).toMatchObject({ outcome: "VERIFIED", payloadAbsent: true });
          } else if (retry === "alarm") await alarm();
          else if (retry === "restart") {
            // Reconstruct from real SQL/KV, dropping the in-memory budget cache.
            const { GatewayRelay } = await import("../src/gateway-relay");
            const recovered = new GatewayRelay(Reflect.get(instance, "ctx"), Reflect.get(instance, "env"));
            await state.blockConcurrencyWhile(async () => {});
            await recovered.alarm();
          } else expect(await instance.purge(gateway.access)).toBe(true);
          expect(state.storage.kv.get("cloud:budget:v1")).toBeUndefined();
          expect(pendingAlarm).not.toBeNull();
          expect(pendingAlarm).toBeLessThanOrEqual(Date.now() + 60_000);
          expect(removed).toEqual([healthyPool, failedPool]);
          for (const pool of [snapshot.pool, resourcePool]) {
            await runInDurableObject(env.ABUSE_GUARD.getByName(`cloud-pool:${pool}`), (_owner, ledgerState) => {
              expect(ledgerState.storage.kv.get("cloud:allocations:v1")).not.toHaveProperty(gateway.gatewayId);
            });
          }
          expect(await state.storage.getAlarm()).toBeNull();
          expect(readAlarmEvidence(state.storage.kv.get(ALARM_EVIDENCE_KEY))?.terminal).toBe(true);
        } finally { Reflect.set(instance, "env", originalEnv); logs.mockRestore(); failedWake?.mockRestore(); }
      });
    });
  });

it.each(["on", "shadow"] as const)(
  "ordinary purge retries deferred family quota cleanup in %s mode", async mode => {
    const gateway = await enrollGateway();
    await withControlledGatewayAlarms(gateway, async () => {
      await runInDurableObject(gateway.stub, async (instance, state) => {
        const grant = structuredClone(grantFixture.vectors.find(
          vector => vector.claims.plan === "family" && vector.claims.phase === "active",
        )!.claims) as ServiceGrant;
        grant.exp = Math.floor(Date.now() / 1000) + 600;
        const family = `family:${grant.family_id}`;
        const member = `member:${grant.member_id}`;
        const resources = `resources:${grant.member_id}`;
        const receiptKey = mode === "on" ? "cloud:budget:v1" : "cloud:shadow-budget:v1";
        const allocationKey = mode === "on" ? "cloud:allocations:v1" : "cloud:shadow-allocations:v1";
        const originalEnv = Reflect.get(instance, "env");
        const originalBudget = Reflect.get(instance, "cloudBudgetValue");
        let stage: "migration" | "purge" | "retry" = "migration";
        const removals: string[] = [];
        const budgetEnv = { ...originalEnv, CLOUD_PLAN_ENFORCEMENT: mode,
          ABUSE_GUARD: { getByName: (name: string) => {
            const owner = env.ABUSE_GUARD.getByName(name);
            return {
              cloudAllocate: (...args: Parameters<typeof owner.cloudAllocate>) => owner.cloudAllocate(...args),
              cloudRemove: async (...args: Parameters<typeof owner.cloudRemove>) => {
                expect(args.slice(1)).toEqual([gateway.gatewayId, mode]);
                removals.push(args[0]);
                if (args[0] === family && stage === "migration") throw new Error("private-family-canary");
                await owner.cloudRemove(...args);
                if (args[0] === resources && stage === "purge") throw new Error("private-family-canary");
              },
            };
          } },
        } as Env;
        const plan = new CloudBindingPlan(state.storage.kv, Date.now, mode);
        const budget = new CloudBudget(state.storage.kv, budgetEnv, gateway.gatewayId, gateway.accountId, () => 0);
        const expectAllocation = (pool: string, present: boolean) =>
          runInDurableObject(env.ABUSE_GUARD.getByName(`cloud-pool:${pool}`), (_owner, ledgerState) => {
            const allocations = ledgerState.storage.kv.get<Record<string, unknown>>(allocationKey) ?? {};
            expect(Object.hasOwn(allocations, gateway.gatewayId)).toBe(present);
          });
        const logs = vi.spyOn(console, "log").mockImplementation(() => {});
        try {
          plan.record(grant);
          await budget.reserve(65536);
          plan.record(null);
          if (mode === "on") await expect(budget.reserve(65536)).rejects.toThrow("private-family-canary");
          else await budget.reserve(65536);
          const receipt = budget.snapshot()!;
          expect(receipt).toMatchObject({ pool: member, removals: [family] });
          for (const pool of [family, member, resources]) await expectAllocation(pool, true);
          // A receipt can predate the binding field and outlive its deployment mode.
          const { binding: _, ...legacyReceipt } = receipt;
          state.storage.kv.put(receiptKey, legacyReceipt);
          Reflect.set(instance, "env", { ...budgetEnv, CLOUD_PLAN_ENFORCEMENT: "off" });
          Reflect.set(instance, "cloudBudgetValue", budget);

          stage = "purge";
          removals.length = 0;
          logs.mockClear();
          expect(await instance.purge(gateway.access)).toBe(true);
          expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM gateway_meta").one().n).toBe(0);
          expect(state.storage.kv.get(receiptKey)).toMatchObject({ releasing: true, removals: [resources] });
          expect(removals).toEqual([family, member, resources]);
          for (const pool of [family, member, resources]) await expectAllocation(pool, false);
          expect(await state.storage.getAlarm()).not.toBeNull();
          expect(logs.mock.calls.map(([line]) => JSON.parse(String(line)))).toContainEqual(
            expect.objectContaining({ code: "cloud.quota.failed", errorCode: "cloud_authority_unavailable" }));
          expect(JSON.stringify(logs.mock.calls)).not.toContain("private-family-canary");

          stage = "retry";
          removals.length = 0;
          expect(await Promise.all([instance.purge(gateway.access), instance.purge(gateway.access)])).toEqual([true, true]);
          expect(removals).toEqual([resources]);
          expect(state.storage.kv.get(receiptKey)).toBeUndefined();
          expect(await state.storage.getAlarm()).toBeNull();
        } finally {
          Reflect.set(instance, "env", originalEnv);
          Reflect.set(instance, "cloudBudgetValue", originalBudget);
          logs.mockRestore();
        }
      });
    });
  });

it("ordinary purge releases healthy ledgers in both modes while stale family cleanup is refused", async () => {
  const gateway = await enrollGateway();
  await withControlledGatewayAlarms(gateway, async alarm => {
    await runInDurableObject(gateway.stub, async (instance, state) => {
      const store = state.storage.kv;
      const originalEnv = Reflect.get(instance, "env");
      const family = `family:${crypto.randomUUID()}`;
      const member = gateway.accountId;
      const current = `member:${member}`;
      const resources = `resources:${member}`;
      const otherBinding = `gw-other-${crypto.randomUUID()}`;
      const ledgers = [
        [family, "on"], [current, "on"], [resources, "on"],
        [current, "shadow"], [resources, "shadow"],
      ] as const;
      const allocationKey = { on: "cloud:allocations:v1", shadow: "cloud:shadow-allocations:v1" };
      const expectLedgers = async (targetRetained: (pool: string) => boolean) => {
        for (const [pool, mode] of ledgers) {
          await runInDurableObject(env.ABUSE_GUARD.getByName(`cloud-pool:${pool}`), (_owner, ledgerState) => {
            const allocations = ledgerState.storage.kv.get<Record<string, unknown>>(allocationKey[mode]) ?? {};
            expect(Object.hasOwn(allocations, gateway.gatewayId), `${mode} ${pool}`).toBe(targetRetained(pool));
            expect(Object.hasOwn(allocations, otherBinding)).toBe(true);
          });
        }
      };
      for (const [pool, mode] of ledgers) {
        const owner = env.ABUSE_GUARD.getByName(`cloud-pool:${pool}`);
        for (const binding of [gateway.gatewayId, otherBinding]) {
          expect(await owner.cloudAllocate(pool, { binding, member, bytes: 1, paid: true }, mode)).toMatchObject({ ok: true });
        }
      }
      await expectLedgers(() => true);
      store.put("cloud:budget:v1", { pool: current, member, bytes: 1, removals: [family] });
      store.put("cloud:shadow-budget:v1", { binding: gateway.gatewayId, pool: current, member, bytes: 1 });
      const grant = grantFixture.vectors.find(
        vector => vector.claims.plan === "family" && vector.claims.phase === "active",
      )!.claims as ServiceGrant;
      new CloudBindingPlan(store).record(grant);
      store.put("cloud:alert-subject:v1", grant);
      const removals: [string, string | undefined][] = [];
      let refuse = true;
      Reflect.set(instance, "env", { ...originalEnv, CLOUD_PLAN_ENFORCEMENT: "off",
        ABUSE_GUARD: { getByName: (name: string) => {
          const owner = env.ABUSE_GUARD.getByName(name);
          return { cloudRemove: async (...args: Parameters<typeof owner.cloudRemove>) => {
            removals.push([args[0], args[2]]);
            if (refuse && args[0] === family) throw new Error("private-stale-family-canary");
            await owner.cloudRemove(...args);
          } };
        } },
      });
      const logs = vi.spyOn(console, "log").mockImplementation(() => {});
      try {
        expect(await instance.purge(gateway.access)).toBe(true);
        await expectLedgers(pool => pool === family);
        expect(removals).toEqual(ledgers);
        expect(store.get("cloud:budget:v1")).toMatchObject({ releasing: true, removals: [family] });
        expect(store.get("cloud:shadow-budget:v1")).toBeUndefined();
        expect(store.get("cloud:plan:v1")).toBeUndefined();
        expect(store.get("cloud:alert-subject:v1")).toBeUndefined();
        expect(await state.storage.getAlarm()).not.toBeNull();
        expect(logs.mock.calls.map(([line]) => JSON.parse(String(line)))).toContainEqual(
          expect.objectContaining({ code: "cloud.quota.failed", errorCode: "cloud_authority_unavailable" }));
        expect(JSON.stringify(logs.mock.calls)).not.toContain("private-stale-family-canary");

        refuse = false;
        removals.length = 0;
        await state.storage.deleteAlarm();
        await alarm();
        expect(removals).toEqual([[family, "on"]]);
        await expectLedgers(() => false);
        expect(store.get("cloud:budget:v1")).toBeUndefined();
        expect(await state.storage.getAlarm()).toBeNull();
      } finally {
        Reflect.set(instance, "env", originalEnv);
        logs.mockRestore();
      }
    });
  });
});

it.each(["preparation", "commit", "eligible"] as const)(
  "conversation media %s requires an eligible media recipient and preserves fallback delivery", async phase => {
    const setup = await conversationFixture();
    await qualifyMediaGateway(setup.gateway);
    const action = textAction(setup.root.channelId);
    expect((await conversationRequest(setup, "actions", "POST", action)).status).toBe(201);
    const mediaOnlyId = crypto.randomUUID();
    const mediaOnly = await setup.gateway.stub.registerDevice({ ...setup.gateway.access, deviceId: mediaOnlyId });
    await setup.gateway.stub.putCapabilityProfile({ ...setup.gateway.access, deviceId: mediaOnlyId,
      deviceGeneration: mediaOnly.deviceGeneration, expectedRevision: 0, capabilities: ["private_media"] });
    const fallbackId = crypto.randomUUID();
    const fallback = await setup.gateway.stub.registerDevice({ ...setup.gateway.access, deviceId: fallbackId });
    await setup.gateway.stub.putCapabilityProfile({ ...setup.gateway.access, deviceId: fallbackId,
      deviceGeneration: fallback.deviceGeneration, expectedRevision: 0, capabilities: ["conversation_threads"] });
    const hermes = await connectStockFixtureHermes(setup.gateway);
    try {
      hermes.send({ type: "hello", platform: "relay", botId: "" });
      expect(await hermes.next()).toMatchObject({ type: "descriptor" });
      const inbound = await hermes.next() as { bufferId: string };
      hermes.send({ type: "inbound_ack", bufferId: inbound.bufferId });
      const bytes = new TextEncoder().encode("synthetic media");
      const upload = await SELF.fetch("https://relay.test/relay/media", { method: "POST", headers: {
        authorization: `Bearer ${await hermesAuthToken(setup.gateway.gatewayId, setup.gateway.secret)}`,
        "cf-connecting-ip": fixtureClientIp(setup.gateway.accountId), "content-type": "image/png",
        "content-length": String(bytes.length), "x-media-filename": "test.png",
      }, body: bytes });
      expect(upload.status).toBe(201);
      const stored = await upload.json() as { id: string };
      const requestId = crypto.randomUUID();
      await runInDurableObject(setup.gateway.stub, instance => {
        const original = Reflect.get(instance, "prepareOutbound");
        Reflect.set(instance, "prepareOutbound", async (...args: unknown[]) => {
          if (phase === "preparation") await instance.putCapabilityProfile({ ...setup.gateway.access, ...setup.profile,
            expectedRevision: setup.profile.capabilityRevision, capabilities: ["conversation_threads"] });
          const prepared = await original.apply(instance, args);
          if (phase === "commit") {
            expect(prepared.kind).toBe("create_media");
            await instance.putCapabilityProfile({ ...setup.gateway.access, ...setup.profile,
              expectedRevision: setup.profile.capabilityRevision, capabilities: ["conversation_threads"] });
          }
          return prepared;
        });
      });
      const logs = vi.spyOn(console, "log").mockImplementation(() => {});
      try {
      hermes.send({ type: "outbound", requestId, action: { op: "send_media", chat_id: setup.root.channelId,
        content: "synthetic caption", media_kind: "image", filename: "test.png",
        source_url: `https://relay.test/relay/media/${stored.id}`, metadata: { thread_id: action.conversationId } } });
      expect(await hermes.next()).toMatchObject({ result: { success: phase === "eligible" } });
      if (phase !== "eligible") expect(logs.mock.calls.map(([line]) => JSON.parse(String(line)))).toContainEqual(
        expect.objectContaining({ code: "cloud.mediaAdmission.blocked", errorCode: "unsupported_media_source", phase, requestId }));
      } finally { logs.mockRestore(); }
      await runInDurableObject(setup.gateway.stub, (_instance, state) => {
        const rows = state.storage.sql.exec<{ device_id: string; responsibility: string }>(
          `SELECT r.device_id,r.responsibility FROM event_recipients r JOIN app_events e ON e.sequence=r.event_sequence WHERE e.message_id=?`, requestId).toArray();
        if (phase === "eligible") expect(rows).toEqual(expect.arrayContaining([
          { device_id: setup.profile.deviceId, responsibility: "media_required" },
          { device_id: fallbackId, responsibility: "fallback_only" },
        ]));
        else expect(rows).toEqual([]);
        expect(rows.some(row => row.device_id === mediaOnlyId)).toBe(false);
      });
      if (phase === "eligible") {
        const eventId = await runInDurableObject(setup.gateway.stub, (_instance, state) =>
          state.storage.sql.exec<{ event_id: string }>("SELECT event_id FROM app_events WHERE message_id=?", requestId).one().event_id);
        const download = await conversationRequest(setup, `media/${stored.id}`, "GET", undefined,
          { eventId, channelId: setup.root.channelId, conversationId: action.conversationId });
        expect(download.status).toBe(200);
        expect(new Uint8Array(await download.arrayBuffer())).toEqual(bytes);
      }
    } finally { hermes.close(); }
  });
