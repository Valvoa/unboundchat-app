// SPDX-License-Identifier: MIT
import { env, runInDurableObject } from "cloudflare:test";
import { describe, expect, it, vi } from "vitest";
import { GatewayDirectory } from "../src/gateway-directory";
import { createRelayWorker } from "../src/index";
import type { OperationChangeInput } from "../src/operation-control";
function access() {
  return {
    accountId: crypto.randomUUID(),
    accountGeneration: crypto.randomUUID(),
    gatewayId: `gw-operation-dir-${crypto.randomUUID()}`,
    gatewayGeneration: crypto.randomUUID(),
  };
}
function modeEnv(mode: string): Env {
  return new Proxy(env, {
    get(target, key, receiver) {
      return key === "RELAY_OPERATIONS_MODE"
        ? mode
        : Reflect.get(target, key, receiver);
    },
  });
}
describe("directory operation lifecycle", () => {
  it("pause is temporary/unavailable; exact retirement is sticky and cleanup still works", async () => {
    const saved = access(),
      stub = env.GATEWAY_DIRECTORY.getByName(saved.gatewayId);
    expect(await stub.register(saved)).toBe(true);
    const input: OperationChangeInput = {
      identity: { kind: "directory", ...saved },
      operationId: crypto.randomUUID(),
      targetBindingHash: "a".repeat(64),
      planHash: "b".repeat(64),
      expectedRevision: 0,
      action: "pause",
    };
    expect(await stub.changeOperation(input)).toMatchObject({
      ok: true,
      applied: true,
    });
    await runInDurableObject(stub, async (instance) => {
      await expect(instance.lookup(saved.gatewayId)).rejects.toThrow(
        "operation_paused",
      );
      await expect(instance.register(saved)).rejects.toThrow(
        "operation_paused",
      );
    });
    expect(
      await stub.changeOperation({
        ...input,
        expectedRevision: 1,
        action: "resume",
      }),
    ).toMatchObject({ ok: true });
    expect(await stub.lookup(saved.gatewayId)).toEqual(saved);
    expect(
      await stub.changeOperation({
        ...input,
        expectedRevision: 2,
        action: "retire",
      }),
    ).toMatchObject({ ok: true, control: { mode: "retired" } });
    expect(await stub.lookup(saved.gatewayId)).toBeNull();
    expect(await stub.register(saved)).toBe(false);
    expect(
      await stub.changeOperation({
        ...input,
        expectedRevision: 3,
        action: "resume",
      }),
    ).toMatchObject({ ok: false, code: "retired" });
    expect(
      await stub.purgeTerminal({
        ...saved,
        operationId: crypto.randomUUID(),
        deadlineAt: Date.now() + 5000,
      }),
    ).toMatchObject({ outcome: "VERIFIED", directoryTombstoned: true });
    const fresh = access();
    expect(
      await env.GATEWAY_DIRECTORY.getByName(fresh.gatewayId).register(fresh),
    ).toBe(true);
  });
  it("quarantine inspection does not initialize, migrate, schedule or change storage", async () => {
    const saved = access(),
      stub = env.GATEWAY_DIRECTORY.getByName(saved.gatewayId);
    await runInDurableObject(stub, async (_instance, state) => {
      const initial = [...state.storage.kv.list()],
        schema = [
          ...state.storage.sql.exec("SELECT name,sql FROM sqlite_master"),
        ],
        alarm = await state.storage.getAlarm();
      const object = new GatewayDirectory(state, modeEnv("quarantine"));
      expect(object.inspectOperation()).toMatchObject({
        state: "ABSENT",
        directoryState: "ABSENT",
        inventoryQualified: false,
        cleanupVerified: false,
      });
      await expect(object.register(saved)).rejects.toThrow("operation_paused");
      await expect(object.tombstone(saved)).rejects.toThrow("operation_paused");
      expect([...state.storage.kv.list()]).toEqual(initial);
      expect([...state.storage.sql.exec("SELECT name,sql FROM sqlite_master")])
        .toEqual(schema);
      expect(await state.storage.getAlarm()).toBe(alarm);
    });
  });
  it("does not turn a weak tombstone into exact retirement authority", async () => {
    const saved = access(),
      stub = env.GATEWAY_DIRECTORY.getByName(saved.gatewayId);
    await runInDurableObject(stub, async (_instance, state) => {
      await state.storage.put("directory", {
        state: "TOMBSTONED",
        gatewayId: saved.gatewayId,
        gatewayGeneration: saved.gatewayGeneration,
      });
    });
    expect(
      await stub.changeOperation({
        identity: { kind: "directory", ...saved },
        operationId: crypto.randomUUID(),
        targetBindingHash: "a".repeat(64),
        planHash: "b".repeat(64),
        expectedRevision: 0,
        action: "retire",
      }),
    ).toMatchObject({ ok: false, code: "identity_unknown" });
    expect(await stub.inspectOperation()).toMatchObject({
      directoryState: "UNKNOWN",
      cleanupVerified: false,
    });
  });
});
describe("deployment admission pause", () => {
  it("blocks unseen HTTP admission/content routes before auth or object lookup", async () => {
    const verifier = vi.fn().mockRejectedValue(new Error("must-not-run"));
    const worker = createRelayWorker(verifier);
    for (
      const [method, path] of [
        ["POST", "/relay/enroll"],
        ["GET", "/relay"],
        ["GET", "/relay/media/object"],
        ["POST", "/v1/relay/enrollment-tokens"],
        ["GET", "/v1/relay/gateways"],
        ["POST", "/v1/relay/gateways/gw-test/actions"],
        ["GET", "/v1/relay/gateways/gw-test/events"],
        ["PUT", "/v1/relay/gateways/gw-test/media/object"],
      ]
    ) {
      const response = await worker.fetch(
        new Request(`https://relay.test${path}`, { method }),
        modeEnv("paused"),
      );
      expect(response.status).toBe(503);
    }
    expect(verifier).not.toHaveBeenCalled();
  });
  it("keeps authentication on cleanup and blocks every public mutation in quarantine", async () => {
    const verifier = vi.fn().mockResolvedValue({
      ok: false,
      reason: "missing_credentials",
    });
    const worker = createRelayWorker(verifier);
    for (
      const path of [
        "/v1/relay/account",
        "/v1/relay/gateways/gw-test",
        "/v1/relay/gateways/gw-test/devices/device",
        "/v1/relay/gateways/gw-test/devices/device/push-token",
      ]
    ) {
      await worker.fetch(
        new Request(`https://relay.test${path}`, { method: "DELETE" }),
        modeEnv("paused"),
      );
    }
    expect(verifier).toHaveBeenCalledTimes(4);
    const result = await worker.fetch(
      new Request("https://relay.test/v1/relay/account", { method: "DELETE" }),
      modeEnv("quarantine"),
    );
    expect(result.status).toBe(503);
    expect(verifier).toHaveBeenCalledTimes(4);
  });
});
