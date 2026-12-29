// SPDX-License-Identifier: MIT
import { env, runInDurableObject } from "cloudflare:test";
import { describe, expect, it } from "vitest";

describe("gateway directory fencing", () => {
  it("makes a concurrent tombstone permanent", async () => {
    const gatewayId = `gw-directory-${crypto.randomUUID()}`;
    const access = {
      accountId: crypto.randomUUID(),
      accountGeneration: crypto.randomUUID(),
      gatewayId,
      gatewayGeneration: crypto.randomUUID(),
    };
    const directory = env.GATEWAY_DIRECTORY.getByName(gatewayId);

    const [, tombstoned] = await Promise.all([
      directory.register(access),
      directory.tombstone(access),
    ]);

    expect(tombstoned).toBe(true);
    expect(await directory.lookup(gatewayId)).toBeNull();
    expect(await directory.register(access)).toBe(false);
    expect(
      await directory.tombstone({
        ...access,
        gatewayGeneration: crypto.randomUUID(),
      }),
    ).toBe(false);
  });

  it("returns only exact strong terminal proof and preserves weak evidence", async () => {
    const gatewayId = `gw-directory-terminal-${crypto.randomUUID()}`;
    const access = {
      accountId: crypto.randomUUID(),
      accountGeneration: crypto.randomUUID(),
      gatewayId,
      gatewayGeneration: crypto.randomUUID(),
    };
    const directory = env.GATEWAY_DIRECTORY.getByName(gatewayId);
    const operationId = crypto.randomUUID();
    expect(
      await directory.purgeTerminal({
        ...access,
        operationId,
        deadlineAt: Date.now() + 5_000,
      }),
    ).toEqual({
      ...access,
      operationId,
      outcome: "VERIFIED",
      childProofVersion: 1,
      proofKind: "directory_tombstone",
      currentOperationId: operationId,
      originalCleanupOperationId: operationId,
      directoryTombstoned: true,
    });
    const replayOperationId = crypto.randomUUID();
    expect(
      await directory.purgeTerminal({
        ...access,
        operationId: replayOperationId,
        deadlineAt: Date.now() + 5_000,
      }),
    ).toMatchObject({
      operationId: replayOperationId,
      outcome: "VERIFIED",
      childProofVersion: 1,
      proofKind: "directory_tombstone",
      currentOperationId: replayOperationId,
      originalCleanupOperationId: operationId,
      directoryTombstoned: true,
    });
    expect(
      await directory.purgeTerminal({
        ...access,
        accountId: crypto.randomUUID(),
        operationId: crypto.randomUUID(),
        deadlineAt: Date.now() + 5_000,
      }),
    ).toMatchObject({ outcome: "MISMATCH", directoryTombstoned: false });

    await runInDurableObject(directory, async (_instance, state) => {
      await state.storage.put("directory", {
        state: "TOMBSTONED",
        gatewayId,
        gatewayGeneration: access.gatewayGeneration,
      });
    });
    expect(
      await directory.purgeTerminal({
        ...access,
        operationId: crypto.randomUUID(),
        deadlineAt: Date.now() + 5_000,
      }),
    ).toMatchObject({ outcome: "UNQUALIFIED", directoryTombstoned: false });
  });

  it.each(["malformed", "foreign generation"])("keeps ordinary cleanup available with %s control", async kind => {
    const gatewayId = `gw-directory-control-${crypto.randomUUID()}`;
    const access = { accountId: crypto.randomUUID(), accountGeneration: crypto.randomUUID(),
      gatewayId, gatewayGeneration: crypto.randomUUID() };
    const directory = env.GATEWAY_DIRECTORY.getByName(gatewayId);
    expect(await directory.register(access)).toBe(true);
    const change = await directory.changeOperation({ identity: { kind: "directory", ...access },
      operationId: crypto.randomUUID(), targetBindingHash: "a".repeat(64), planHash: "b".repeat(64),
      expectedRevision: 0, action: "pause" });
    if (!change.ok) throw Error("expected valid directory control");
    await runInDurableObject(directory, (_instance, state) => {
      state.storage.kv.put("operation-control:v1:object:control", kind === "malformed" ? {} :
        { ...change.control, identity: { ...change.control.identity, gatewayGeneration: crypto.randomUUID() } });
    });
    expect(await directory.tombstoneForEnrollmentCleanup(access)).toBe("UNQUALIFIED");
    expect(await directory.tombstone(access)).toBe(true);
    expect(await directory.tombstoneForEnrollmentCleanup(access)).toBe("UNQUALIFIED");
    expect(await directory.inspectOperation()).toMatchObject({ state: "UNKNOWN", directoryState: "TOMBSTONED" });
  });

  it("returns persisted ordinary tombstone strength to concurrent cleanup callers", async () => {
    const gatewayId = `gw-directory-ordinary-${crypto.randomUUID()}`;
    const access = {
      accountId: crypto.randomUUID(),
      accountGeneration: crypto.randomUUID(),
      gatewayId,
      gatewayGeneration: crypto.randomUUID(),
    };
    const directory = env.GATEWAY_DIRECTORY.getByName(gatewayId);
    expect(await directory.register(access)).toBe(true);
    const foreign = { ...access, accountGeneration: crypto.randomUUID() };
    expect(await directory.tombstoneForEnrollmentCleanup(foreign)).toBe("MISMATCH");
    expect(await directory.lookup(gatewayId)).toEqual(access);
    expect(await Promise.all([
      directory.tombstoneForEnrollmentCleanup(access),
      directory.tombstoneForEnrollmentCleanup(access),
    ])).toEqual(["EXACT", "EXACT"]);
    expect(await directory.lookup(gatewayId)).toBeNull();
    expect(await directory.register(access)).toBe(false);
    expect(await directory.tombstoneForEnrollmentCleanup(foreign)).toBe("MISMATCH");

    await runInDurableObject(directory, (_instance, state) => {
      state.storage.kv.put("directory", {
        state: "TOMBSTONED",
        gatewayId,
        gatewayGeneration: access.gatewayGeneration,
      });
    });
    expect(await directory.tombstoneForEnrollmentCleanup(access)).toBe("UNQUALIFIED");
    expect(await directory.tombstone(access)).toBe(true);
    expect(await directory.tombstoneForEnrollmentCleanup(access)).toBe("UNQUALIFIED");
    expect(await directory.tombstoneForEnrollmentCleanup({
      ...access, gatewayGeneration: crypto.randomUUID(),
    })).toBe("MISMATCH");
    expect(await directory.register(access)).toBe(false);
  });
});
