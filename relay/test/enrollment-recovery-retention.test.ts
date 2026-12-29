// SPDX-License-Identifier: MIT
import { env, evictDurableObject, runInDurableObject } from "cloudflare:test";
import { afterEach, describe, expect, it, vi } from "vitest";
import { EnrollmentToken } from "../src/enrollment-token";
import type { OperationHold, OperationIdentity } from "../src/operation-control";
import { paidCloudGrant } from "./cloud-grant-fixture";
import { syntheticEnrollmentSelection } from "./helpers";

afterEach(() => vi.restoreAllMocks());

const holdPrefix = "operation-control:v1:object:hold:";

function savedHolds(storage: DurableObjectStorage) {
  return [...storage.kv.list<OperationHold>({ prefix: holdPrefix })];
}

function recoveryEvents(calls: unknown[][], operationId: string) {
  return calls.map(([entry]) => JSON.parse(String(entry))).filter((entry) => entry.operationId === operationId);
}

function barrier() {
  let release!: () => void;
  const pending = new Promise<void>((resolve) => { release = resolve; });
  return { pending, release };
}

async function fixture() {
  const accountId = crypto.randomUUID();
  const account = env.RELAY_ACCOUNT.getByName(accountId);
  const id = env.ENROLLMENT_TOKEN.newUniqueId();
  const fence = await account.reserveEnrollment({
    accountId, tokenDoId: id.toString(), tokenGeneration: crypto.randomUUID(),
    expiresInSeconds: 300, observedLifecycle: { state: "ABSENT" },
  });
  if (!fence.ok) throw new Error("fixture_reservation_failed");
  const token = env.ENROLLMENT_TOKEN.get(id);
  const serviceGrant = paidCloudGrant();
  const issued = await token.issue({ ...fence, expiresInSeconds: 300, serviceGrant });
  const identity: OperationIdentity = { kind: "token", accountId,
    accountGeneration: fence.accountGeneration, reservationId: fence.reservationId,
    tokenDoId: fence.tokenDoId, tokenGeneration: fence.tokenGeneration };
  return { account, token, fence, identity, serviceGrant, secret: issued.enrollmentToken.split(".")[1]! };
}

async function preparedFixture() {
  const f = await fixture();
  const activation = { ...f.fence, activationId: crypto.randomUUID(),
    gatewayId: `gw-recovery-${crypto.randomUUID()}`, gatewayGeneration: crypto.randomUUID() };
  await runInDurableObject(f.token, (_instance, state) => {
    state.storage.sql.exec(
      `UPDATE enrollment_token SET state='PREPARED', expires_at=?,
         activation_id=?, gateway_id=?, gateway_generation=?, assigned_gateway_id=? WHERE singleton=1`,
      Date.now() - 1_000,
      activation.activationId, activation.gatewayId, activation.gatewayGeneration, activation.gatewayId,
    );
  });
  const access = { accountId: f.fence.accountId, accountGeneration: f.fence.accountGeneration,
    gatewayId: activation.gatewayId, gatewayGeneration: activation.gatewayGeneration };
  const getActiveGateway = vi.fn(async (): Promise<typeof access | null> => access);
  const enrollmentState = vi.fn(async (): Promise<"ACTIVE" | "ABSENT"> => "ACTIVE");
  const register = vi.fn(async () => true);
  const lookup = vi.fn(async (): Promise<typeof access | null> => null);
  const directory = () => env.GATEWAY_DIRECTORY.getByName(access.gatewayId);
  const account = () => env.RELAY_ACCOUNT.getByName(access.accountId);
  const inspectOperation = vi.fn(async () => await directory().inspectOperation());
  const tombstone = vi.fn(() => directory().tombstoneForEnrollmentCleanup(access));
  const purge = vi.fn(async () => true);
  const markTokenTerminal = vi.fn(async () => true);
  const recordOrdinaryTokenCleanup = vi.fn(async (proof: Parameters<typeof f.account.recordOrdinaryTokenCleanup>[0]) =>
    account().recordOrdinaryTokenCleanup(proof));
  // Only the remote boundaries are injected; local holds, SQL, alarms and
  // compaction use the real Worker storage and EnrollmentToken implementation.
  const environment = { ...env,
    RELAY_ACCOUNT: { getByName: () => ({ getActiveGateway, recordOrdinaryTokenCleanup,
      markTokenTerminal }) } as unknown as Env["RELAY_ACCOUNT"],
    GATEWAY_RELAY: { getByName: () => ({ enrollmentState, purge }) } as unknown as Env["GATEWAY_RELAY"],
    GATEWAY_DIRECTORY: { getByName: () => ({
      register, lookup, inspectOperation, tombstoneForEnrollmentCleanup: tombstone,
    }) } as unknown as Env["GATEWAY_DIRECTORY"],
  };
  return { ...f, activation, access, environment, getActiveGateway, enrollmentState, register, lookup,
    directory, account, inspectOperation, tombstone, purge, markTokenTerminal, recordOrdinaryTokenCleanup };
}

describe("enrollment recovery hold accounting", () => {
  it.each(["account", "gateway"])("survives more than 256 settled %s read failures", async (step) => {
    const f = await preparedFixture();
    const log = vi.spyOn(console, "log").mockImplementation(() => undefined);
    const warn = vi.spyOn(console, "warn").mockImplementation(() => undefined);
    const read = step === "account" ? f.getActiveGateway : f.enrollmentState;
    read.mockRejectedValue(new Error("private-recovery-error-canary"));
    await runInDurableObject(f.token, async (_instance, state) => {
      const replica = new EnrollmentToken(state, f.environment);
      for (let attempt = 0; attempt < 270; attempt++) await replica.alarm();
      expect(replica.inspect()).toMatchObject({ state: "PREPARED" });
      expect(replica.inspectOperation(f.identity).operation.drain).toMatchObject({ active: 0, unknown: 0 });
      expect(await state.storage.getAlarm()).not.toBeNull();
      if (step === "account") f.getActiveGateway.mockResolvedValue(f.access);
      else f.enrollmentState.mockResolvedValue("ACTIVE");
      await replica.alarm();
      expect(replica.inspect()).toMatchObject({ state: "EXPIRED" });
      expect(replica.inspectOperation(f.identity).operation.drain).toMatchObject({ active: 0, unknown: 0 });
    });
    expect(f.register).toHaveBeenCalledTimes(1);
    const warnings = recoveryEvents(warn.mock.calls, f.fence.reservationId);
    expect(warnings).toHaveLength(270);
    expect(warnings[0]).toMatchObject({
      code: "enrollment.recovery.degraded", errorCode: "enrollment_recovery_unknown", errorType: "Error",
    });
    expect(log.mock.calls.some(([entry]) => JSON.parse(String(entry)).code === "enrollment.recovery.ok")).toBe(true);
    expect(JSON.stringify([...log.mock.calls, ...warn.mock.calls])).not.toContain("private-recovery-error-canary");
  });

  it("correlates uncertain directory mutations and reconciles the live owner's hold", async () => {
    const f = await preparedFixture();
    vi.spyOn(console, "log").mockImplementation(() => undefined);
    const warn = vi.spyOn(console, "warn").mockImplementation(() => undefined);
    f.register.mockRejectedValue(new Error("synthetic_registration_unknown"));
    await runInDurableObject(f.token, async (_instance, state) => {
      const replica = new EnrollmentToken(state, f.environment);
      for (let attempt = 0; attempt < 270; attempt++) {
        await replica.alarm();
        expect(replica.inspectOperation(f.identity).operation.drain).toMatchObject({ active: 0, unknown: 1 });
      }
      f.register.mockResolvedValue(true);
      await replica.alarm();
      expect(replica.inspect()).toMatchObject({ state: "EXPIRED" });
      expect(replica.inspectOperation(f.identity).operation.drain).toMatchObject({ active: 0, unknown: 0 });
    });
    expect(f.register).toHaveBeenCalledTimes(271);
    expect(recoveryEvents(warn.mock.calls, f.fence.reservationId)).toHaveLength(270);
  });

  it("preserves orphan uncertainty across reconstruction but recovers a confirmed registration", async () => {
    const f = await preparedFixture();
    vi.spyOn(console, "log").mockImplementation(() => undefined);
    const warn = vi.spyOn(console, "warn").mockImplementation(() => undefined);
    f.register.mockRejectedValue(new Error("synthetic_registration_unknown"));
    await runInDurableObject(f.token, async (_instance, state) => {
      await new EnrollmentToken(state, f.environment).alarm();
      const restarted = new EnrollmentToken(state, f.environment);
      for (let attempt = 0; attempt < 3; attempt++) await restarted.alarm();
      expect(restarted.inspect()).toMatchObject({ state: "PREPARED" });
      expect(restarted.inspectOperation(f.identity).operation.drain).toMatchObject({ active: 0, unknown: 1 });
      expect(await f.directory().register(f.access)).toBe(true);
      f.lookup.mockImplementation(() => f.directory().lookup(f.access.gatewayId));
      const request = { envelope: syntheticEnrollmentSelection, secret: f.secret, gatewayId: f.access.gatewayId };
      expect(await restarted.redeem(request)).toBeNull();
      expect(restarted.inspect()).toMatchObject({ state: "EXPIRED" });
      expect(restarted.inspectOperation(f.identity).operation.drain).toMatchObject({ active: 0, unknown: 0 });
      expect(await new EnrollmentToken(state, f.environment).redeem(request)).toBeNull();
    });
    expect(f.register).toHaveBeenCalledTimes(1);
    expect(f.markTokenTerminal).toHaveBeenCalledTimes(1);
    expect(f.tombstone).not.toHaveBeenCalled();
    expect(recoveryEvents(warn.mock.calls, f.fence.reservationId)).toHaveLength(4);
  });

  it("settles a strong ordinary tombstone before negative account reads and retries ordinary cleanup", async () => {
    const f = await preparedFixture();
    expect(await f.account().beginActivation(f.activation)).toBe(true);
    expect(await f.account().commitActivation(f.activation)).toBe(true);
    f.register.mockRejectedValue(new Error("synthetic_registration_unknown"));
    await runInDurableObject(f.token, async (_instance, state) => {
      await new EnrollmentToken(state, f.environment).alarm();
      expect(await f.directory().tombstone(f.access)).toBe(true);
      f.getActiveGateway.mockResolvedValue(null);
      f.purge.mockResolvedValueOnce(false)
        .mockImplementationOnce(() => f.account().fenceOrdinaryGateway(f.access));
      const restarted = new EnrollmentToken(state, f.environment);
      await restarted.alarm();
      expect(restarted.inspectOperation(f.identity).operation.drain).toMatchObject({ active: 0, unknown: 0 });
      expect(state.storage.sql.exec("SELECT state FROM enrollment_token").one()).toEqual({ state: "EXPIRED" });
      expect(await state.storage.getAlarm()).not.toBeNull();
      expect(f.recordOrdinaryTokenCleanup).not.toHaveBeenCalled();
      expect(await f.account().inspect(f.access.accountId)).toMatchObject({ gateways: 1 });

      await new EnrollmentToken(state, f.environment).alarm();
      expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM enrollment_token").one()).toEqual({ n: 0 });
      expect(f.recordOrdinaryTokenCleanup).toHaveBeenCalledTimes(1);
      expect(await f.account().inspect(f.access.accountId)).toMatchObject({ gateways: 0, pending: 0 });
    });
    await runInDurableObject(f.account(), (_instance, state) => {
      expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM reservations WHERE reservation_id = ?",
        f.fence.reservationId).one()).toEqual({ n: 0 });
    });
    expect(f.register).toHaveBeenCalledTimes(1);
    expect(f.markTokenTerminal).not.toHaveBeenCalled();
  });

  it.each(["lookup failure", "mismatched ACTIVE", "malformed ACTIVE", "negative account", "negative gateway",
    "weak tombstone", "foreign tombstone", "malformed inspection"])(
    "leaves the orphan unknown after %s", async (evidence) => {
      const f = await preparedFixture();
      vi.spyOn(console, "log").mockImplementation(() => undefined);
      const warn = vi.spyOn(console, "warn").mockImplementation(() => undefined);
      f.register.mockRejectedValue(new Error("synthetic_registration_unknown"));
      await runInDurableObject(f.token, async (_instance, state) => {
        await new EnrollmentToken(state, f.environment).alarm();
        f.lookup.mockResolvedValue(f.access);
        switch (evidence) {
          case "lookup failure":
            f.lookup.mockRejectedValue(new Error("private-recovery-proof-canary"));
            break;
          case "mismatched ACTIVE":
            f.lookup.mockResolvedValue({ ...f.access, gatewayGeneration: crypto.randomUUID() });
            break;
          case "malformed ACTIVE":
            f.lookup.mockResolvedValue({ ...f.access, privateField: true } as typeof f.access);
            break;
          case "negative account":
            f.getActiveGateway.mockResolvedValue(null);
            break;
          case "negative gateway":
            f.enrollmentState.mockResolvedValue("ABSENT");
            break;
          case "weak tombstone": {
            const inspection = await f.directory().inspectOperation();
            f.inspectOperation.mockResolvedValue({ ...inspection, directoryState: "UNKNOWN" });
            break;
          }
          case "foreign tombstone":
            expect(await f.directory().tombstone({ ...f.access, accountGeneration: crypto.randomUUID() })).toBe(true);
            break;
          case "malformed inspection":
            f.inspectOperation.mockResolvedValue(null as never);
            break;
        }
        const restarted = new EnrollmentToken(state, f.environment);
        await restarted.alarm();
        expect(restarted.inspect()).toMatchObject({ state: "PREPARED" });
        expect(restarted.inspectOperation(f.identity).operation.drain).toMatchObject({ active: 0, unknown: 1 });
        expect(await state.storage.getAlarm()).not.toBeNull();
        await state.storage.deleteAlarm();
      });
      expect(f.register).toHaveBeenCalledTimes(1);
      expect(f.tombstone).not.toHaveBeenCalled();
      expect(recoveryEvents(warn.mock.calls, f.fence.reservationId)[1]).toMatchObject({
        code: "enrollment.recovery.degraded", errorCode: "enrollment_recovery_unknown",
      });
      expect(JSON.stringify(warn.mock.calls)).not.toContain("private-recovery-proof-canary");
    },
  );

  it.each(["pause", "invalidate", "invalidate with an outstanding wrapper"])("fences the stale proof read when %s wins", async (action) => {
    const f = await preparedFixture();
    expect(await f.account().beginActivation(f.activation)).toBe(true);
    expect(await f.account().commitActivation(f.activation)).toBe(true);
    vi.spyOn(console, "log").mockImplementation(() => undefined);
    const warn = vi.spyOn(console, "warn").mockImplementation(() => undefined);
    await runInDurableObject(f.token, async (_instance, state) => {
      let outstandingWrapper: [string, OperationHold] | undefined;
      f.register.mockImplementationOnce(async () => {
        outstandingWrapper = savedHolds(state.storage).find(([, hold]) =>
          hold.purpose === "enrollment" && hold.attemptKey === undefined);
        throw new Error("synthetic_registration_unknown");
      });
      await new EnrollmentToken(state, f.environment).alarm();
      const [correlated] = savedHolds(state.storage);
      expect(correlated?.[1].attemptKey).toBe(`recovery:${f.activation.activationId}`);
      const unrelated: [string, OperationHold][] = [];
      if (action === "invalidate with an outstanding wrapper") {
        // Restore the actual wrapper entry from the point at which the registration was in flight.
        expect(outstandingWrapper).toBeDefined();
        const [key, hold] = outstandingWrapper!;
        state.storage.kv.put(key, hold);
        unrelated.push([key, hold]);
      }
      const restarted = new EnrollmentToken(state, f.environment);
      f.lookup.mockImplementationOnce(async () => {
        if (action === "pause") {
          expect(restarted.changeOperation({ identity: f.identity, operationId: crypto.randomUUID(),
            targetBindingHash: "a".repeat(64), planHash: "b".repeat(64), expectedRevision: 0, action: "pause" }).ok).toBe(true);
        } else {
          // Keep the invalidated row to check that recovery cannot claim it.
          f.purge.mockResolvedValue(false);
          expect(await restarted.invalidate(f.fence)).toBe(false);
        }
        return f.access;
      });
      await restarted.alarm();
      expect(restarted.inspect()).toMatchObject({ state: action === "pause" ? "PREPARED" : "INVALIDATED" });
      expect(savedHolds(state.storage)).toEqual(expect.arrayContaining([correlated, ...unrelated]));
      expect(savedHolds(state.storage)).toHaveLength(1 + unrelated.length);
      if (action !== "pause") {
        expect(f.recordOrdinaryTokenCleanup).not.toHaveBeenCalled();
        expect(await state.storage.getAlarm()).not.toBeNull();
        f.purge.mockImplementation(() => f.account().fenceOrdinaryGateway(f.access));
        const retry = new EnrollmentToken(state, f.environment);
        await retry.alarm();
        expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM enrollment_token").one()).toEqual({ n: 0 });
        expect(f.recordOrdinaryTokenCleanup).toHaveBeenCalledTimes(1);
        expect(await f.account().inspect(f.access.accountId)).toMatchObject({ pending: 0, gateways: 0 });
        expect(savedHolds(state.storage)).toEqual(unrelated);
        expect(f.inspectOperation).toHaveBeenCalledTimes(1);
        expect(retry.inspectOperation(f.identity).operation.drain).toMatchObject({
          active: 0, unknown: unrelated.length,
        });
      }
      await state.storage.deleteAlarm();
    });
    expect(f.register).toHaveBeenCalledTimes(1);
    expect(f.markTokenTerminal).not.toHaveBeenCalled();
    expect(recoveryEvents(warn.mock.calls, f.fence.reservationId)[1]).toMatchObject({ errorCode: "operation_paused" });
  });

  it.each(["paused", "quarantine"])("cannot consult the proof while deployment is %s", async (mode) => {
    const f = await preparedFixture();
    f.register.mockRejectedValue(new Error("synthetic_registration_unknown"));
    await runInDurableObject(f.token, async (_instance, state) => {
      await new EnrollmentToken(state, f.environment).alarm();
      const restarted = new EnrollmentToken(state, { ...f.environment, RELAY_OPERATIONS_MODE: mode });
      if (mode === "quarantine") await expect(restarted.alarm()).rejects.toThrow("operation_paused");
      else await restarted.alarm();
      expect(restarted.inspectOperation(f.identity).operation.drain).toMatchObject({ active: 0, unknown: 1 });
      await state.storage.deleteAlarm();
    });
    expect(f.inspectOperation).not.toHaveBeenCalled();
    expect(f.lookup).not.toHaveBeenCalled();
    expect(f.register).toHaveBeenCalledTimes(1);
  });

  it.each(["cleanup completion", "overlapping cleanup"])(
    "settles the exact tombstone before %s even if directory inspection stalls", async (scenario) => {
      const f = await preparedFixture();
      expect(await f.account().beginActivation(f.activation)).toBe(true);
      expect(await f.account().commitActivation(f.activation)).toBe(true);
      f.register.mockRejectedValue(new Error("synthetic_registration_unknown"));
      await runInDurableObject(f.token, async (_instance, state) => {
        await new EnrollmentToken(state, f.environment).alarm();
        expect(savedHolds(state.storage)).toHaveLength(1);
        const restarted = new EnrollmentToken(state, f.environment);
        f.purge.mockImplementation(() => f.account().fenceOrdinaryGateway(f.access));
        const inspectionStarted = barrier();
        const releaseInspection = barrier();
        f.inspectOperation.mockImplementationOnce(async () => {
          inspectionStarted.release();
          await releaseInspection.pending;
          return f.directory().inspectOperation();
        }).mockRejectedValueOnce(new Error("synthetic_inspection_failure"));

        const accountStarted = barrier();
        const releaseAccount = barrier();
        if (scenario === "overlapping cleanup") {
          f.recordOrdinaryTokenCleanup.mockImplementationOnce(async (proof) => {
            accountStarted.release();
            await releaseAccount.pending;
            return f.account().recordOrdinaryTokenCleanup(proof);
          });
        }
        const cleanup = restarted.invalidate(f.fence);
        try {
          if (scenario === "overlapping cleanup") {
            const firstBoundary = await Promise.race([
              cleanup,
              inspectionStarted.pending.then(() => "inspection"),
              accountStarted.pending.then(() => "account"),
            ]);
            // On the old path the first caller is blocked at inspection,
            // so the second caller must be free to complete its account call.
            if (firstBoundary === "inspection") releaseAccount.release();
            expect(await restarted.invalidate(f.fence)).toBe(true);
            expect(savedHolds(state.storage).filter(([, hold]) => hold.attemptKey !== undefined)).toEqual([]);
            expect(firstBoundary).toBe("account");
          } else {
            const completed = await Promise.race([cleanup, inspectionStarted.pending]);
            expect(completed).toBe(true);
            expect(savedHolds(state.storage)).toEqual([]);
          }
          expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM enrollment_token").one()).toEqual({ n: 0 });
          expect(await f.account().inspect(f.access.accountId)).toMatchObject({ pending: 0, gateways: 0 });
          expect(f.inspectOperation).not.toHaveBeenCalled();
        } finally {
          releaseInspection.release();
          releaseAccount.release();
          await cleanup;
          await state.storage.deleteAlarm();
        }
      });
    },
  );

  it("retries a lost tombstone response without purging or compacting early", async () => {
    const f = await preparedFixture();
    expect(await f.account().beginActivation(f.activation)).toBe(true);
    expect(await f.account().commitActivation(f.activation)).toBe(true);
    f.register.mockRejectedValue(new Error("synthetic_registration_unknown"));
    await runInDurableObject(f.token, async (_instance, state) => {
      await new EnrollmentToken(state, f.environment).alarm();
      const restarted = new EnrollmentToken(state, f.environment);
      const holds = savedHolds(state.storage);
      f.tombstone.mockImplementationOnce(async () => {
        expect(await f.directory().tombstoneForEnrollmentCleanup(f.access)).toBe("EXACT");
        throw new Error("synthetic_tombstone_response_lost");
      });
      f.purge.mockImplementation(() => f.account().fenceOrdinaryGateway(f.access));
      expect(await restarted.invalidate(f.fence)).toBe(false);
      expect(await state.storage.getAlarm()).not.toBeNull();
      expect(savedHolds(state.storage)).toEqual(holds);
      expect(state.storage.sql.exec("SELECT state FROM enrollment_token").one()).toEqual({ state: "INVALIDATED" });
      expect(f.purge).not.toHaveBeenCalled();
      expect(f.recordOrdinaryTokenCleanup).not.toHaveBeenCalled();

      await restarted.alarm();
      expect(savedHolds(state.storage)).toEqual([]);
      expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM enrollment_token").one()).toEqual({ n: 0 });
      expect(f.recordOrdinaryTokenCleanup).toHaveBeenCalledTimes(1);
      expect(await f.account().inspect(f.access.accountId)).toMatchObject({ pending: 0, gateways: 0 });
      expect(f.inspectOperation).not.toHaveBeenCalled();
      await state.storage.deleteAlarm();
    });
  });

  it.each(["legacy tombstone", "pause during purge", "paused deployment"])(
    "finishes ordinary cleanup and retains correlated debt with %s", async (condition) => {
      const f = await preparedFixture();
      expect(await f.account().beginActivation(f.activation)).toBe(true);
      expect(await f.account().commitActivation(f.activation)).toBe(true);
      f.register.mockRejectedValue(new Error("synthetic_registration_unknown"));
      const warn = vi.spyOn(console, "warn").mockImplementation(() => undefined);
      await runInDurableObject(f.token, async (_instance, state) => {
        const original = new EnrollmentToken(state, f.environment);
        await original.alarm();
        const holds = savedHolds(state.storage);
        expect(holds).toHaveLength(1);
        f.tombstone.mockResolvedValueOnce("MISMATCH");
        expect(await original.invalidate(f.fence)).toBe(false);
        f.purge.mockImplementation(() => f.account().fenceOrdinaryGateway(f.access));

        const restarted = new EnrollmentToken(state, condition === "paused deployment"
          ? { ...f.environment, RELAY_OPERATIONS_MODE: "paused" } : f.environment);
        if (condition === "legacy tombstone") {
          await runInDurableObject(f.directory(), (_directory, directoryState) => {
            directoryState.storage.kv.put("directory", { state: "TOMBSTONED",
              gatewayId: f.access.gatewayId, gatewayGeneration: f.access.gatewayGeneration });
          });
        } else if (condition === "pause during purge") {
          f.purge.mockImplementationOnce(async () => {
            expect(restarted.changeOperation({ identity: f.identity, operationId: crypto.randomUUID(),
              targetBindingHash: "a".repeat(64), planHash: "b".repeat(64), expectedRevision: 0, action: "pause" }).ok).toBe(true);
            return f.account().fenceOrdinaryGateway(f.access);
          });
        }

        await restarted.alarm();
        expect(await f.tombstone.mock.results.at(-1)?.value).toBe(condition === "legacy tombstone" ? "UNQUALIFIED" : "EXACT");
        expect(f.inspectOperation).not.toHaveBeenCalled();
        expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM enrollment_token").one()).toEqual({ n: 0 });
        expect(f.recordOrdinaryTokenCleanup).toHaveBeenCalledTimes(1);
        expect(await f.account().inspect(f.access.accountId)).toMatchObject({ pending: 0, gateways: 0 });
        expect(savedHolds(state.storage)).toEqual(holds);
        if (condition === "pause during purge") {
          expect(restarted.inspectOperation(f.identity).operation.control).toMatchObject({ mode: "paused", revision: 1 });
        }
      });
      expect(f.register).toHaveBeenCalledTimes(1);
      if (condition === "legacy tombstone") {
        expect(recoveryEvents(warn.mock.calls, f.fence.reservationId)[1]).toMatchObject({
          code: "enrollment.recovery.degraded", errorCode: "enrollment_recovery_unknown",
        });
      }
    },
  );

  it("does not register after an operation pause wins a recovery read", async () => {
    const f = await preparedFixture();
    vi.spyOn(console, "log").mockImplementation(() => undefined);
    const warn = vi.spyOn(console, "warn").mockImplementation(() => undefined);
    await runInDurableObject(f.token, async (_instance, state) => {
      const replica = new EnrollmentToken(state, f.environment);
      f.enrollmentState.mockImplementationOnce(async () => {
        expect(replica.changeOperation({ identity: f.identity, operationId: crypto.randomUUID(),
          targetBindingHash: "a".repeat(64), planHash: "b".repeat(64), expectedRevision: 0, action: "pause" }).ok).toBe(true);
        return "ACTIVE";
      });
      await replica.alarm();
      expect(replica.inspect()).toMatchObject({ state: "PREPARED" });
      expect(replica.inspectOperation(f.identity).operation.drain).toMatchObject({ active: 0, unknown: 0 });
      await state.storage.deleteAlarm();
    });
    expect(f.register).not.toHaveBeenCalled();
    expect(recoveryEvents(warn.mock.calls, f.fence.reservationId)[0]).toMatchObject({ errorCode: "operation_paused" });
  });

  it("settles a known registration response even when pause fences its completion", async () => {
    const f = await preparedFixture();
    vi.spyOn(console, "log").mockImplementation(() => undefined);
    const warn = vi.spyOn(console, "warn").mockImplementation(() => undefined);
    await runInDurableObject(f.token, async (_instance, state) => {
      const replica = new EnrollmentToken(state, f.environment);
      f.register.mockImplementationOnce(async () => {
        expect(replica.changeOperation({ identity: f.identity, operationId: crypto.randomUUID(),
          targetBindingHash: "a".repeat(64), planHash: "b".repeat(64), expectedRevision: 0, action: "pause" }).ok).toBe(true);
        return true;
      });
      await replica.alarm();
      expect(replica.inspect()).toMatchObject({ state: "PREPARED" });
      expect(replica.inspectOperation(f.identity).operation.drain).toMatchObject({ active: 0, unknown: 0 });
      await state.storage.deleteAlarm();
    });
    expect(recoveryEvents(warn.mock.calls, f.fence.reservationId)[0]).toMatchObject({ errorCode: "operation_paused" });
  });

  it("retains mutation uncertainty when its reconciliation read fails", async () => {
    const f = await preparedFixture();
    vi.spyOn(console, "log").mockImplementation(() => undefined);
    const warn = vi.spyOn(console, "warn").mockImplementation(() => undefined);
    f.register.mockRejectedValueOnce(new Error("synthetic_registration_unknown"));
    f.lookup.mockRejectedValueOnce(new Error("synthetic_lookup_unknown"));
    await runInDurableObject(f.token, async (_instance, state) => {
      const replica = new EnrollmentToken(state, f.environment);
      await replica.alarm();
      await replica.alarm();
      expect(replica.inspectOperation(f.identity).operation.drain).toMatchObject({ active: 0, unknown: 1 });
      f.lookup.mockResolvedValue(f.access);
      await replica.alarm();
      expect(replica.inspect()).toMatchObject({ state: "EXPIRED" });
      expect(replica.inspectOperation(f.identity).operation.drain).toMatchObject({ active: 0, unknown: 0 });
    });
    expect(f.register).toHaveBeenCalledTimes(1);
    const warnings = recoveryEvents(warn.mock.calls, f.fence.reservationId);
    expect(warnings).toHaveLength(2);
    expect(warnings[1]).toMatchObject({
      code: "enrollment.recovery.degraded", errorCode: "enrollment_recovery_unknown",
    });
  });
});

describe("enrollment grant erasure", () => {
  it("atomically removes the grant with terminal token payload and keeps proof on restart", async () => {
    const f = await fixture();
    const input = { ...f.fence, operationId: crypto.randomUUID(), deadlineAt: Date.now() + 5_000 };
    await runInDurableObject(f.token, async (instance, state) => {
      const log = vi.spyOn(console, "log").mockImplementation(() => undefined);
      expect(state.storage.kv.get("cloud:enrollment-grant:v1")).toEqual(f.serviceGrant);
      expect(await instance.purgeTerminal(input)).toMatchObject({ outcome: "VERIFIED", payloadAbsent: true });
      expect(state.storage.kv.get("cloud:enrollment-grant:v1")).toBeUndefined();
      expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM enrollment_token").one()).toEqual({ n: 0 });
      expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM token_tombstones").one()).toEqual({ n: 1 });
      expect(log.mock.calls.some(([entry]) => JSON.parse(String(entry)).code === "enrollment.grant_cleanup.ok")).toBe(true);
    });
    await evictDurableObject(f.token);
    expect(await f.token.purgeTerminal(input)).toMatchObject({ outcome: "VERIFIED", payloadAbsent: true });
  });

  it("includes retained grants in absence checks and repairs already-tombstoned objects", async () => {
    const f = await fixture();
    const input = { ...f.fence, operationId: crypto.randomUUID(), deadlineAt: Date.now() + 5_000 };
    await f.token.purgeTerminal(input);
    await runInDurableObject(f.token, (instance, state) => {
      state.storage.kv.put("cloud:enrollment-grant:v1", f.serviceGrant);
      expect((Reflect.get(instance, "tokenPayloadAbsent") as () => boolean).call(instance)).toBe(false);
    });
    await evictDurableObject(f.token);
    const tombstone = await runInDurableObject(f.token, (_instance, state) =>
      state.storage.sql.exec("SELECT * FROM token_tombstones").one());
    expect(await f.token.purgeTerminal(input)).toMatchObject({ outcome: "VERIFIED", payloadAbsent: true });
    await runInDurableObject(f.token, (_instance, state) => {
      expect(state.storage.kv.get("cloud:enrollment-grant:v1")).toBeUndefined();
      expect(state.storage.sql.exec("SELECT * FROM token_tombstones").one()).toEqual(tombstone);
    });
  });

  it("rolls back grant removal when SQL compaction fails", async () => {
    const f = await fixture();
    await runInDurableObject(f.token, async (instance, state) => {
      state.storage.sql.exec(`CREATE TRIGGER test_reject_compaction BEFORE DELETE ON enrollment_token
        BEGIN SELECT RAISE(ABORT, 'synthetic_compaction_failure'); END`);
      await expect(instance.purgeTerminal({ ...f.fence, operationId: crypto.randomUUID(),
        deadlineAt: Date.now() + 5_000 })).rejects.toThrow("synthetic_compaction_failure");
      expect(state.storage.kv.get("cloud:enrollment-grant:v1")).toEqual(f.serviceGrant);
      expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM enrollment_token").one()).toEqual({ n: 1 });
      expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM token_tombstones").one()).toEqual({ n: 0 });
    });
  });

  it("repairs saved grants on ordinary tombstone maintenance without changing its evidence", async () => {
    const f = await fixture();
    expect(await f.token.invalidate(f.fence)).toBe(true);
    await runInDurableObject(f.token, async (instance, state) => {
      const before = state.storage.sql.exec("SELECT * FROM token_tombstones").one();
      expect(state.storage.kv.get("cloud:enrollment-grant:v1")).toBeUndefined();
      state.storage.kv.put("cloud:enrollment-grant:v1", f.serviceGrant);
      await instance.alarm();
      expect(state.storage.kv.get("cloud:enrollment-grant:v1")).toBeUndefined();
      expect(state.storage.sql.exec("SELECT * FROM token_tombstones").one()).toEqual(before);
    });
  });

  it("does not erase a foreign lifecycle's saved grant", async () => {
    const f = await fixture();
    await f.token.purgeTerminal({ ...f.fence, operationId: crypto.randomUUID(), deadlineAt: Date.now() + 5_000 });
    await runInDurableObject(f.token, (_instance, state) => state.storage.kv.put("cloud:enrollment-grant:v1", f.serviceGrant));
    expect(await f.token.purgeTerminal({ ...f.fence, tokenGeneration: crypto.randomUUID(),
      operationId: crypto.randomUUID(), deadlineAt: Date.now() + 5_000 })).toMatchObject({ outcome: "MISMATCH", payloadAbsent: false });
    await runInDurableObject(f.token, (_instance, state) => {
      expect(state.storage.kv.get("cloud:enrollment-grant:v1")).toEqual(f.serviceGrant);
    });
  });
});
