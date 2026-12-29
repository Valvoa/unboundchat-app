// SPDX-License-Identifier: MIT
import { env, runInDurableObject } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import {
  isOperationQuarantine,
  type OperationChangeInput,
  OperationControl,
  operationDeploymentMode,
  type OperationHold,
  type OperationIdentity,
} from "../src/operation-control";
function identity(): OperationIdentity {
  return {
    kind: "gateway",
    accountId: crypto.randomUUID(),
    accountGeneration: crypto.randomUUID(),
    gatewayId: `gw-operation-${crypto.randomUUID()}`,
    gatewayGeneration: crypto.randomUUID(),
  };
}
function change(identity: OperationIdentity): OperationChangeInput {
  return {
    identity,
    operationId: crypto.randomUUID(),
    targetBindingHash: "a".repeat(64),
    planHash: "b".repeat(64),
    expectedRevision: 0,
    action: "pause",
  };
}
function tokenIdentity(): Extract<OperationIdentity, { kind: "token" }> {
  return {
    kind: "token",
    accountId: crypto.randomUUID(),
    accountGeneration: crypto.randomUUID(),
    reservationId: crypto.randomUUID(),
    tokenDoId: "a".repeat(64),
    tokenGeneration: crypto.randomUUID(),
  };
}
const holdPrefix = "operation-control:v1:object:hold:";
async function withStorage(
  run: (storage: DurableObjectStorage) => void | Promise<void>,
) {
  const stub = env.GATEWAY_DIRECTORY.getByName(
    `gw-control-test-${crypto.randomUUID()}`,
  );
  await runInDurableObject(stub, async (_object, state) => run(state.storage));
}
describe("durable operation control", () => {
  it("binds a deployment provider without user identity and retains original process crypto debt", async () => withStorage(storage => {
    const saved: OperationIdentity = { kind: "provider", provider: "apns", providerDoId: "a".repeat(64) };
    const original = new OperationControl(storage, {}, () => saved, undefined, () => true);
    const hold = original.beginIo("crypto");
    const pause = change(saved);
    expect(original.change(pause)).toMatchObject({ ok: true, applied: true, control: { identity: saved, mode: "paused" } });
    expect(original.change(pause)).toMatchObject({ ok: true, applied: false });
    expect(() => original.admission()).toThrow("operation_paused");
    const restored = new OperationControl(storage, {}, () => saved, undefined, () => true);
    expect(restored.drainStatus()).toMatchObject({ state: "UNKNOWN", active: 0, unknown: 1 });
    expect(() => restored.settleIo(hold)).toThrow("operation_paused");
    expect(restored.change({ ...pause, action: "resume", expectedRevision: 1 })).toMatchObject({ ok: false, code: "drain_pending" });
    original.settleIo(hold);
    expect(restored.drainStatus()).toEqual({ state: "DRAINED", active: 0, unknown: 0, bounded: true });
    expect(restored.change({ ...pause, action: "resume", expectedRevision: 1 })).toMatchObject({ ok: true, applied: true, control: { revision: 2 } });
    expect(restored.change({ ...pause, identity: { ...saved, providerDoId: "b".repeat(64) }, expectedRevision: 2 })).toMatchObject({ ok: false, code: "identity_mismatch" });
  }));

  it("correlates unknown debt across reconstruction and retains exact late owner settlement", async () => withStorage(storage=>{
    const saved=identity();
    const control=new OperationControl(storage,{},()=>saved,undefined,()=>true);
    const hold=control.beginCorrelatedIo("fcm","wake:1:device:generation:1");
    control.markIoUncertain(hold);
    expect(control.drainStatus()).toMatchObject({state:"UNKNOWN",unknown:1,active:0});
    expect(()=>control.beginCorrelatedIo("fcm","wake:1:device:generation:1")).toThrow("operation_paused");
    const reconstructed=new OperationControl(storage,{},()=>saved,undefined,()=>true);
    expect(reconstructed.hasUnsettledIo("fcm","wake:1:device:generation:1")).toBe(true);
    expect(()=>reconstructed.settleIo(hold)).toThrow("operation_paused");
    expect(()=>control.settleIo({...hold,attemptKey:"wake:2:device:generation:1"})).toThrow("operation_paused");
    control.settleIo(hold);
    expect(reconstructed.hasUnsettledIo("fcm","wake:1:device:generation:1")).toBe(false);
    expect(control.drainStatus()).toMatchObject({state:"DRAINED",unknown:0,active:0});
  }));

  it("settles only the exact persisted enrollment recovery hold after reconstruction", async () => withStorage(storage => {
    const saved = tokenIdentity();
    const activationId = crypto.randomUUID();
    const original = new OperationControl(storage, {}, () => saved);
    const hold = original.beginCorrelatedIo("enrollment", `recovery:${activationId}`);
    const unrelated = original.beginIo("enrollment");
    original.markIoUncertain(hold);
    expect(() => original.orphanedEnrollmentRecovery(original.admission(), activationId)).toThrow();

    const restored = new OperationControl(storage, {}, () => saved);
    const permit = restored.admission();
    expect(restored.orphanedEnrollmentRecovery(permit, activationId)).toEqual(hold);
    expect(() => restored.settleIo(hold)).toThrow("operation_paused");
    restored.settleOrphanedEnrollmentRecovery(permit, activationId, hold);
    expect([...storage.kv.list({ prefix: holdPrefix })]).toEqual([
      [`${holdPrefix}${unrelated.holdId}`, unrelated],
    ]);
    expect(restored.drainStatus()).toMatchObject({ state: "UNKNOWN", active: 0, unknown: 1 });
  }));

  it.each(["wrong purpose", "foreign token", "foreign generation", "foreign reservation", "foreign account",
    "foreign account generation", "foreign activation", "stale revision", "maintenance", "provisional",
    "malformed", "wrong key", "duplicate", "replaced"])(
    "rejects %s in the persisted recovery inventory", async (defect) => withStorage(storage => {
      const saved = tokenIdentity();
      const activationId = crypto.randomUUID();
      const original = new OperationControl(storage, {}, () => saved);
      const hold = original.beginCorrelatedIo("enrollment", `recovery:${activationId}`);
      const key = `${holdPrefix}${hold.holdId}`;
      const restored = new OperationControl(storage, {}, () => saved);
      const permit = restored.admission();
      const expected = restored.orphanedEnrollmentRecovery(permit, activationId)!;
      const altered: OperationHold = { ...hold, identity: { ...saved } };
      switch (defect) {
        case "wrong purpose": storage.kv.put(key, { ...altered, purpose: "fcm" }); break;
        case "foreign token": storage.kv.put(key, { ...altered, identity: { ...saved, tokenDoId: "b".repeat(64) } }); break;
        case "foreign generation": storage.kv.put(key, { ...altered, identity: { ...saved, tokenGeneration: crypto.randomUUID() } }); break;
        case "foreign reservation": storage.kv.put(key, { ...altered, identity: { ...saved, reservationId: crypto.randomUUID() } }); break;
        case "foreign account": storage.kv.put(key, { ...altered, identity: { ...saved, accountId: crypto.randomUUID() } }); break;
        case "foreign account generation": storage.kv.put(key, { ...altered, identity: { ...saved, accountGeneration: crypto.randomUUID() } }); break;
        case "foreign activation": storage.kv.put(key, { ...altered, attemptKey: `recovery:${crypto.randomUUID()}` }); break;
        case "stale revision": storage.kv.put(key, { ...altered, revision: 1 }); break;
        case "maintenance": storage.kv.put(key, { ...altered, maintenance: true }); break;
        case "provisional": storage.kv.put(key, { ...altered, provisional: true }); break;
        case "malformed": storage.kv.put(key, { ...altered, ownerId: "invalid" }); break;
        case "wrong key": storage.kv.put(`${holdPrefix}${crypto.randomUUID()}`, altered); break;
        case "duplicate": {
          const holdId = crypto.randomUUID();
          storage.kv.put(`${holdPrefix}${holdId}`, { ...altered, holdId });
          break;
        }
        case "replaced": storage.kv.put(key, { ...altered, ownerId: crypto.randomUUID() }); break;
      }
      const before = [...storage.kv.list({ prefix: holdPrefix })];
      expect(() => restored.settleOrphanedEnrollmentRecovery(permit, activationId, expected))
        .toThrow("enrollment_recovery_unsettled");
      expect([...storage.kv.list({ prefix: holdPrefix })]).toEqual(before);
    }),
  );
  it("binds identity, plan, operation and separate revision with exact retry", async () =>
    withStorage((storage) => {
      let coverageComplete = false;
      const saved = identity(),
        input = change(saved),
        control = new OperationControl(
          storage,
          {},
          () => saved,
          undefined,
          () => coverageComplete,
        );
      const permit = control.admission();
      const applied = control.change(input);
      expect(applied).toMatchObject({
        ok: true,
        applied: true,
        control: { revision: 1, mode: "paused" },
      });
      const before = [...storage.kv.list()];
      expect(control.change(input)).toMatchObject({ ok: true, applied: false });
      expect(control.change({ ...input, identity: identity() })).toMatchObject({
        ok: false,
        code: "identity_mismatch",
      });
      expect(
        control.change({
          ...input,
          action: "resume",
          expectedRevision: 1,
          planHash: "c".repeat(64),
        }),
      ).toMatchObject({ ok: false, code: "binding_conflict" });
      expect(
        control.change({ ...input, action: "resume", expectedRevision: 0 }),
      ).toMatchObject({ ok: false, code: "revision_conflict" });
      expect([...storage.kv.list()]).toEqual(before);
      expect(() => control.recheck(permit)).toThrow("operation_paused");
      expect(control.drainStatus()).toMatchObject({
        state: "UNAVAILABLE",
        active: 0,
        unknown: 0,
      });
      expect(
        control.change({ ...input, action: "resume", expectedRevision: 1 }),
      ).toMatchObject({ ok: false, code: "drain_pending" });
      expect([...storage.kv.list()]).toEqual(before);
      // Only the trusted integrating owner can attest its all-path coverage.
      coverageComplete = true;
      expect(
        control.change({ ...input, action: "resume", expectedRevision: 1 }),
      ).toMatchObject({ ok: true, control: { revision: 2, mode: "running" } });
      expect(() => control.recheck(permit)).toThrow("operation_paused");
      expect(control.admission().revision).toBe(2);
    }));
  it("keeps known I/O until actual settlement, and unknown debt after eviction/timeout", async () =>
    withStorage((storage) => {
      let coverageComplete = false;
      const saved = identity(),
        input = change(saved),
        control = new OperationControl(
          storage,
          {},
          () => saved,
          undefined,
          () => coverageComplete,
        );
      const hold = control.beginIo("media_put");
      expect(control.drainStatus()).toMatchObject({
        state: "UNAVAILABLE",
        active: 1,
        unknown: 0,
      });
      expect(control.drainStatus(true)).toMatchObject({
        state: "DRAINING",
        active: 1,
      });
      control.change(input);
      expect(
        control.change({ ...input, action: "resume", expectedRevision: 1 }),
      ).toMatchObject({ ok: false, code: "drain_pending" });
      const reconstructed = new OperationControl(storage, {}, () => saved);
      expect(reconstructed.drainStatus(true)).toMatchObject({
        state: "UNKNOWN",
        active: 0,
        unknown: 1,
      });
      expect(() => reconstructed.settleIo(hold)).toThrow("operation_paused");
      expect(
        reconstructed.change({
          ...input,
          action: "resume",
          expectedRevision: 1,
        }),
      ).toMatchObject({ ok: false, code: "drain_pending" });
      control.settleIo(hold);
      expect(
        control.change({ ...input, action: "resume", expectedRevision: 1 }),
      ).toMatchObject({ ok: false, code: "drain_pending" });
      coverageComplete = true;
      expect(
        control.change({ ...input, action: "resume", expectedRevision: 1 }),
      ).toMatchObject({ ok: true });
    }));
  it("accounts for maintenance while paused/retired without authorizing serving", async () =>
    withStorage((storage) => {
      const saved = identity(),
        input = change(saved),
        configuration = { RELAY_OPERATIONS_MODE: "paused" };
      const control = new OperationControl(
        storage,
        configuration,
        () => saved,
        undefined,
        () => true,
      );
      control.change(input);
      const hold = control.beginMaintenanceIo("mutation");
      expect(control.drainStatus()).toMatchObject({
        state: "DRAINING",
        active: 1,
      });
      expect(() => control.recheck(hold)).toThrow("operation_paused");
      expect(() => control.beginIo("mutation")).toThrow("operation_paused");
      expect(
        control.change({ ...input, expectedRevision: 1, action: "resume" }),
      ).toMatchObject({ ok: false, code: "drain_pending" });
      const reboot = new OperationControl(
        storage,
        configuration,
        () => saved,
        undefined,
        () => true,
      );
      expect(reboot.drainStatus()).toMatchObject({
        state: "UNKNOWN",
        unknown: 1,
      });
      expect(() => reboot.settleIo(hold)).toThrow("operation_paused");
      control.settleIo(hold);
      expect(
        control.change({ ...input, expectedRevision: 1, action: "retire" }),
      ).toMatchObject({ ok: true });
      const cleanup = control.beginMaintenanceIo("mutation");
      control.settleIo(cleanup);
      expect(control.inspect()).toMatchObject({ control: { mode: "retired" } });
      configuration.RELAY_OPERATIONS_MODE = "quarantine";
      const before = [...storage.kv.list()];
      expect(() => control.beginMaintenanceIo("mutation")).toThrow(
        "operation_paused",
      );
      expect([...storage.kv.list()]).toEqual(before);
    }));
  it("retains ambiguous remote outcomes when local execution ends", async () =>
    withStorage((storage) => {
      const saved = identity(),
        input = change(saved),
        control = new OperationControl(storage, {}, () => saved);
      const hold = control.beginIo("fcm");
      control.abandonIo(hold);
      expect(control.drainStatus(true)).toMatchObject({
        state: "UNKNOWN",
        active: 0,
        unknown: 1,
      });
      expect(() => control.settleIo(hold)).toThrow("operation_paused");
      control.change(input);
      expect(
        control.change({ ...input, action: "resume", expectedRevision: 1 }),
      ).toMatchObject({ ok: false, code: "drain_pending" });
    }));
  it("keeps retirement sticky after saved payload identity is gone, beside fresh gateways", async () =>
    withStorage((storage) => {
      let saved: OperationIdentity | null = identity();
      const original = saved, input = change(saved);
      const scoped = new OperationControl(
        storage,
        {},
        () => saved,
        `gateway:${
          original.kind === "gateway" ? original.gatewayId : "invalid"
        }`,
      );
      expect(scoped.change({ ...input, action: "retire" })).toMatchObject({
        ok: true,
        control: { mode: "retired" },
      });
      saved = null;
      const fresh = new OperationControl(storage, {}, () => identity());
      expect(scoped.inspect()).toMatchObject({
        state: "KNOWN",
        identity: original,
        control: { mode: "retired" },
      });
      expect(scoped.change({ ...input, action: "retire" })).toMatchObject({
        ok: true,
        applied: false,
      });
      expect(scoped.change({ ...input, expectedRevision: 1, action: "resume" }))
        .toMatchObject({ ok: false, code: "retired" });
      expect(() => scoped.admission()).toThrow("operation_paused");
      expect(fresh.admission().revision).toBe(0);
    }));
  it("inspection/construction never writes or qualifies unknown empty state", async () =>
    withStorage(async (storage) => {
      const before = [...storage.kv.list()], alarm = await storage.getAlarm();
      const control = new OperationControl(storage, {
        RELAY_OPERATIONS_MODE: "quarantine",
      }, () => null);
      expect(control.inspect()).toMatchObject({
        state: "ABSENT",
        deploymentMode: "quarantine",
        inventoryQualified: false,
        drain: { state: "UNAVAILABLE" },
      });
      expect(control.change(change(identity()))).toMatchObject({
        ok: false,
        code: "identity_unknown",
      });
      expect([...storage.kv.list()]).toEqual(before);
      expect(await storage.getAlarm()).toBe(alarm);
    }));
  it("fails closed on malformed control and never returns unknown fields", async () =>
    withStorage((storage) => {
      const saved = identity();
      storage.kv.put("operation-control:v1:object:control", {
        version: 99,
        credential: "sensitive",
      });
      const control = new OperationControl(storage, {}, () => saved),
        before = [...storage.kv.list()];
      expect(control.inspect()).toMatchObject({
        state: "UNKNOWN",
        control: null,
        inventoryQualified: false,
      });
      expect(JSON.stringify(control.inspect())).not.toContain("sensitive");
      expect(control.change(change(saved))).toMatchObject({
        ok: false,
        code: "control_unknown",
      });
      expect(() => control.admission()).toThrow("operation_paused");
      expect([...storage.kv.list()]).toEqual(before);
    }));
  it("supports an exact provisional identity while blocking unseen-object admission on deployment pause", async () =>
    withStorage((storage) => {
      let saved: OperationIdentity | null = null;
      const proposed = identity();
      const control = new OperationControl(storage, {}, () => saved);
      expect(() => control.admission()).toThrow("operation_paused");
      const permit = control.admission(proposed);
      control.recheck(permit);
      saved = proposed;
      control.recheck(permit);
      saved = identity();
      expect(() => control.recheck(permit)).toThrow("operation_paused");
      for (const mode of ["paused", "quarantine", "unknown"]) {
        expect(() =>
          new OperationControl(
            storage,
            { RELAY_OPERATIONS_MODE: mode },
            () => null,
          ).admission(proposed)
        ).toThrow("operation_paused");
      }
      expect(operationDeploymentMode({})).toBe("serving");
      expect(isOperationQuarantine({ RELAY_OPERATIONS_MODE: "unexpected" }))
        .toBe(true);
    }));
});
