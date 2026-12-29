// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import { expect, it, vi } from "vitest";
import {
  ALARM_EVIDENCE_KEY, assertAlarmEvidenceBytes, emptyAlarmPlan, readAlarmEvidence,
  type AlarmEvidence,
} from "../src/gateway-alarm-evidence";
import { GatewayRelay } from "../src/gateway-relay";
import { enrollGateway, withControlledGatewayAlarms } from "./helpers";

const PROBE_INSERT = "INSERT OR REPLACE INTO outbound_requests(request_id,channel_id,fingerprint_hash,result_json,expires_at) " +
  "VALUES ('alarm-probe',NULL,'synthetic','{}',?)";
const PROBE_DELETE = "DELETE FROM outbound_requests WHERE request_id='alarm-probe'";
const PROBE_COUNT = "SELECT COUNT(*) AS n FROM outbound_requests WHERE request_id='alarm-probe'";

/** Awaited reconciliation with the background-dispatch guard lifted only around it. */
async function reconcileNow(instance: GatewayRelay): Promise<boolean> {
  instance["alarmCallbackActive"] = false;
  try { return await instance["reconcileAlarm"](); } finally { instance["alarmCallbackActive"] = true; }
}

it("retains newer alarm evidence when a callback has an older clock", async () => {
  const gateway = await enrollGateway();
  await withControlledGatewayAlarms(gateway, async () => {
    await runInDurableObject(gateway.stub, (instance) => {
      const record = instance["currentAlarmEvidence"]()!;
      const now = Date.now();
      // A reconciler can acknowledge a newer write before an older callback's
      // event clock advances. This is a valid APPLIED record, not bad storage.
      const acknowledgedAt = Math.max(now, record.updatedAt) + 1000;
      record.updatedAt = acknowledgedAt;
      record.appliedAt = acknowledgedAt;
      record.appliedRevision = record.revision;
      record.application = "APPLIED";
      record.physicalDueAt = record.logicalDueAt;
      instance["putAlarmEvidence"](record);

      expect(instance["claimAlarm"](now)).toBeNull();
      const after = instance["currentAlarmEvidence"]()!;
      expect(after).toMatchObject({
        updatedAt: acknowledgedAt,
        appliedAt: acknowledgedAt,
        application: "UNKNOWN",
        uncertainty: "UNATTRIBUTED",
        running: null,
      });
      // The stale clock must not authorize an early claim or move its due.
      expect(after.logicalDueAt).toBe(record.logicalDueAt);
      expect(after.physicalDueAt).toBe(record.physicalDueAt);
    });
  });
});

it.each([false, true])("settles and reconciles newer evidence with callback failure %s", async (failed) => {
  const gateway = await enrollGateway();
  await withControlledGatewayAlarms(gateway, async () => {
    await runInDurableObject(gateway.stub, async (instance) => {
      const record = instance["currentAlarmEvidence"]()!;
      const startedAt = Math.max(Date.now(), record.updatedAt);
      const floor = startedAt + 1000;
      const claim = { revision: record.revision, source: "mediaFence" as const,
        generation: record.revision, due: startedAt - 1, count: 1, startedAt };
      record.plan = emptyAlarmPlan();
      record.plan.mediaFence = { due: claim.due, count: 1, generation: claim.generation };
      Object.assign(record, { logicalDueAt: claim.due, pendingRows: 1,
        physicalDueAt: claim.due, running: claim, updatedAt: floor,
        application: "APPLIED", appliedAt: floor, appliedRevision: record.revision });
      instance["putAlarmEvidence"](record);

      instance["settleAlarmClaim"](claim, failed);
      const settled = instance["currentAlarmEvidence"]()!;
      expect(settled.updatedAt).toBe(floor);
      expect(settled.running).toBeNull();
      expect(settled.failure?.kind ?? null).toBe(failed ? "CALLBACK" : null);
      if (failed) expect(settled.failure!.at).toBe(floor);
      const logicalDue = settled.logicalDueAt;

      expect(await instance["reconcileAlarm"]()).toBe(true);
      const reconciled = instance["currentAlarmEvidence"]()!;
      expect(reconciled.application).toBe("APPLIED");
      expect(reconciled.updatedAt).toBeGreaterThanOrEqual(floor);
      expect(reconciled.appliedAt).toBeGreaterThanOrEqual(floor);
      expect(reconciled.logicalDueAt).toBe(logicalDue);
      expect(reconciled.failure?.kind ?? null).toBe(failed ? "CALLBACK" : null);
    });
  });
});

it("stops after eight stale reconcile attempts and records the exhaustion", async () => {
  const gateway = await enrollGateway();
  await withControlledGatewayAlarms(gateway, async () => {
    await runInDurableObject(gateway.stub, async (instance, state) => {
      await reconcileNow(instance);
      const base = Date.now() + 3_600_000;
      instance["mutateSql"](PROBE_INSERT, base);
      expect(instance["currentAlarmEvidence"]()!.application).toBe("PENDING");
      const setAlarm = state.storage.setAlarm.bind(state.storage);
      let calls = 0;
      const spy = vi.spyOn(state.storage, "setAlarm").mockImplementation(async (time, options) => {
        calls++;
        // A strictly later obligation makes every acknowledged set stale. The
        // cap keeps a larger or missing limit bounded: it converges instead.
        if (calls <= 16) instance["mutateSql"](PROBE_INSERT, base + calls);
        return setAlarm(time, options);
      });
      try {
        await expect(reconcileNow(instance)).resolves.toBe(false);
        expect(spy).toHaveBeenCalledTimes(8);
        // No failure: the false came from exhaustion, not a set or readback.
        expect(instance["currentAlarmEvidence"]()).toMatchObject({
          uncertainty: "EXHAUSTED", application: "UNKNOWN", failure: null,
        });
      } finally { spy.mockRestore(); }
    });
  });
});

it("retains an orphaned claim across a restart until a newer due is serviced on time", async () => {
  const gateway = await enrollGateway();
  await withControlledGatewayAlarms(gateway, async () => {
    await runInDurableObject(gateway.stub, async (instance, state) => {
      await reconcileNow(instance);
      // Claims pass their clock explicitly. A future due keeps every physical
      // alarm in this test pending, so the platform cannot consume one before
      // a reconciler's readback and turn it into a READBACK failure.
      const d0 = Date.now() + 60_000;
      instance["mutateSql"](PROBE_INSERT, d0);
      expect(await reconcileNow(instance)).toBe(true);
      const applied = instance["currentAlarmEvidence"]()!;
      const orphan = instance["claimAlarm"](Math.max(Date.now(), applied.physicalDueAt!, applied.updatedAt));
      expect(orphan).not.toBeNull();
      expect(orphan).toMatchObject({ source: "outbound_requests", due: d0 });

      // The start reconciliation writes PENDING without touching uncertainty
      // before its first set, so that set observes what the restart left.
      const setAlarm = state.storage.setAlarm.bind(state.storage);
      let snapshot: AlarmEvidence | null | undefined;
      const spy = vi.spyOn(state.storage, "setAlarm").mockImplementation(async (time, options) => {
        if (snapshot === undefined) snapshot = readAlarmEvidence(state.storage.kv.get(ALARM_EVIDENCE_KEY));
        return setAlarm(time, options);
      });
      let recovered: GatewayRelay;
      try {
        recovered = new GatewayRelay(state, Reflect.get(instance, "env"));
        await state.blockConcurrencyWhile(async () => {});
      } finally { spy.mockRestore(); }
      expect(snapshot, "the restart made no setAlarm call").toBeDefined();
      expect(snapshot).toMatchObject({
        uncertainty: "ORPHAN", running: null,
        failure: { kind: "CALLBACK", due: d0, clearedAt: null },
      });
      const restarted = recovered["currentAlarmEvidence"]()!;
      // Rescheduling alone does not heal the retained failure.
      expect(restarted).toMatchObject({
        application: "APPLIED", uncertainty: "NONE",
        failure: { kind: "CALLBACK", clearedAt: null },
      });
      recovered["alarmCallbackActive"] = true;

      const same = recovered["claimAlarm"](Math.max(Date.now(), restarted.physicalDueAt!, restarted.updatedAt));
      expect(same).not.toBeNull();
      expect(same).toMatchObject({ due: d0 });
      recovered["settleAlarmClaim"](same, false);
      expect(recovered["currentAlarmEvidence"]()!.failure!.clearedAt).toBeNull();

      recovered["mutateSql"](PROBE_DELETE);
      expect(recovered["currentAlarmEvidence"]()!.failure!.absentAt).not.toBeNull();
      const d1 = Math.max(Date.now(), d0 + 1);
      recovered["mutateSql"](PROBE_INSERT, d1);
      expect(await reconcileNow(recovered)).toBe(true);
      const renewed = recovered["currentAlarmEvidence"]()!;
      const newer = recovered["claimAlarm"](Math.max(Date.now(), renewed.physicalDueAt!, renewed.updatedAt));
      expect(newer).not.toBeNull();
      expect(newer).toMatchObject({ due: d1 });
      recovered["settleAlarmClaim"](newer, false);
      const cleared = recovered["currentAlarmEvidence"]()!;
      const clearedAt = cleared.failure!.clearedAt;
      expect(typeof clearedAt).toBe("number");
      expect(clearedAt).toBeGreaterThanOrEqual(newer!.startedAt);
      expect(clearedAt).toBeLessThanOrEqual(cleared.updatedAt);
      expect(cleared.failure).toMatchObject({ kind: "CALLBACK", due: d0 });
    });
  });
});

it("guards alarm evidence at 4096 UTF-8 bytes and rolls back a refused evidence write", async () => {
  const atLimit = "é".repeat(2048);
  expect(atLimit.length).toBe(2048);
  expect(new TextEncoder().encode(atLimit).byteLength).toBe(4096);
  expect(() => assertAlarmEvidenceBytes(atLimit)).not.toThrow();
  // 4097 bytes but only 2049 UTF-16 units: a character count would accept it.
  const overLimit = atLimit + "a";
  expect(() => assertAlarmEvidenceBytes(overLimit)).toThrow("alarm_evidence_invalid");

  const gateway = await enrollGateway();
  await withControlledGatewayAlarms(gateway, async () => {
    await runInDurableObject(gateway.stub, async (instance, state) => {
      await reconcileNow(instance);
      const probes = () => state.storage.sql.exec<{ n: number }>(PROBE_COUNT).one().n;
      const before = state.storage.kv.get(ALARM_EVIDENCE_KEY);
      expect(typeof before).toBe("string");
      expect(probes()).toBe(0);
      let insideProbes: number | null = null;
      let insideRaw: unknown;
      // A shape refusal, not the byte limit: no well-shaped record reaches 4096
      // bytes. It proves that a refused evidence write rolls back SQL and KV.
      expect(() => instance["commitAlarmMutation"](() => {
        instance["mutateSql"](PROBE_INSERT, Date.now() + 3_600_000);
        insideProbes = probes();
        const record = instance["currentAlarmEvidence"]()!;
        instance["putAlarmEvidence"]({ ...record, updatedAt: record.updatedAt + 1 });
        insideRaw = state.storage.kv.get(ALARM_EVIDENCE_KEY);
        instance["putAlarmEvidence"]({ ...record, updatedAt: record.updatedAt + 1,
          identity: { ...record.identity, gatewayId: `gw-${"a".repeat(200)}` } });
      })).toThrow("alarm_evidence_invalid");
      expect(insideProbes).toBe(1);
      expect(insideRaw).not.toBe(before);
      expect(state.storage.kv.get(ALARM_EVIDENCE_KEY)).toBe(before);
      expect(probes()).toBe(0);
    });
  });
});

it("records a refused alarm set as SET without storing the refusal text", async () => {
  const gateway = await enrollGateway();
  await withControlledGatewayAlarms(gateway, async () => {
    await runInDurableObject(gateway.stub, async (instance, state) => {
      await reconcileNow(instance);
      instance["mutateSql"](PROBE_INSERT, Date.now() + 3_600_000);
      expect(instance["currentAlarmEvidence"]()!.application).toBe("PENDING");
      const spy = vi.spyOn(state.storage, "setAlarm").mockRejectedValue(new Error("set-failure-private-canary"));
      try {
        expect(await reconcileNow(instance)).toBe(false);
        expect(spy).toHaveBeenCalledTimes(1);
      } finally { spy.mockRestore(); }
      expect(instance["currentAlarmEvidence"]()).toMatchObject({
        application: "UNKNOWN", uncertainty: "PHYSICAL", failure: { kind: "SET" },
      });
      const raw = state.storage.kv.get(ALARM_EVIDENCE_KEY);
      expect(typeof raw).toBe("string");
      expect(readAlarmEvidence(raw)).not.toBeNull();
      expect(raw).not.toContain("set-failure-private-canary");
      expect(raw).not.toContain("private-canary");
      expect(JSON.stringify([...state.storage.kv.list()])).not.toContain("private-canary");
    });
  });
});
