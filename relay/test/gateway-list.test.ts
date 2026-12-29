// SPDX-License-Identifier: MIT
import { env, runInDurableObject } from "cloudflare:test";
import { afterEach, describe, expect, it, vi } from "vitest";
import { createRelayWorker } from "../src/index";
import { enrollGateway } from "./helpers";

afterEach(() => vi.restoreAllMocks());

function listGateways(accountId: string): Promise<Response> {
  const worker = createRelayWorker(async () => ({
    ok: true,
    account: { accountId },
  }));
  return worker.fetch(new Request("https://relay.test/v1/relay/gateways"), env);
}

describe("gateway list status isolation", () => {
  for (const fixture of ["missing_metadata", "tombstoned_metadata", "erased"] as const) {
    const reason = fixture === "missing_metadata" ? "not_found" : "tombstoned";
    it(`omits a gateway with ${fixture} without changing the list contract or ETag`, async () => {
      const accountId = crypto.randomUUID();
      const healthy = await enrollGateway(accountId);
      const stale = await enrollGateway(accountId);
      const before = await listGateways(accountId);
      expect(before.status).toBe(200);
      const beforeBody = await before.json<{ gateways: Array<{ gatewayId: string }> }>();
      const healthyStatus = beforeBody.gateways.find(row => row.gatewayId === healthy.gatewayId);
      expect(beforeBody.gateways).toHaveLength(2);
      expect(before.headers.get("etag")).toBe(`"${healthy.access.accountGeneration}"`);

      if (fixture === "erased") {
        expect(await stale.stub.purge(stale.access)).toBe(true);
        // Reproduce an old account registration surviving gateway erasure.
        await runInDurableObject(env.RELAY_ACCOUNT.getByName(accountId), (_instance, state) => {
          state.storage.sql.exec(
            "UPDATE reservations SET state = 'ACTIVE_GATEWAY' WHERE gateway_id = ?",
            stale.gatewayId,
          );
        });
      } else {
        await runInDurableObject(stale.stub, (_instance, state) => {
          state.storage.sql.exec(fixture === "missing_metadata"
            ? "DELETE FROM gateway_meta"
            : "UPDATE gateway_meta SET state = 'TOMBSTONED'");
        });
      }

      const log = vi.spyOn(console, "log").mockImplementation(() => {});
      const response = await listGateways(accountId);
      expect(response.status).toBe(200);
      expect(await response.json()).toEqual({ gateways: [healthyStatus] });
      expect(response.headers.get("etag")).toBe(before.headers.get("etag"));
      const events = log.mock.calls.map(([value]) => JSON.parse(String(value)));
      const started = events.find(event => event.code === "relay.gateway_list.started");
      expect(events).toEqual(expect.arrayContaining([
        { code: "relay.gateway_list.started", operationId: expect.any(String) },
        {
          code: "relay.gateway_list.degraded",
          errorType: "GatewayGone",
          errorCode: reason,
          count: 1,
          operationId: started.operationId,
        },
        {
          code: "relay.gateway_list.ok",
          operationId: started.operationId,
          count: 1,
          omittedCount: 1,
          elapsedMs: expect.any(Number),
        },
      ]));
      for (const privateValue of [accountId, stale.gatewayId, stale.secret, healthy.secret]) {
        expect(JSON.stringify(log.mock.calls)).not.toContain(privateValue);
      }
      // Reading the list cannot substitute for proof-carrying deletion.
      expect(await env.RELAY_ACCOUNT.getByName(accountId).listGateways(accountId))
        .toHaveLength(2);
    });
  }

  it("omits a registration pointing to an empty Durable Object", async () => {
    const accountId = crypto.randomUUID();
    const healthy = await enrollGateway(accountId);
    const stale = await enrollGateway(accountId);
    const missingId = `gw-missing-${crypto.randomUUID()}`;
    await runInDurableObject(env.RELAY_ACCOUNT.getByName(accountId), (_instance, state) => {
      state.storage.sql.exec("UPDATE reservations SET gateway_id = ? WHERE gateway_id = ?", missingId, stale.gatewayId);
    });
    const response = await listGateways(accountId);
    expect(response.status).toBe(200);
    const body = await response.json<{ gateways: Array<{ gatewayId: string }> }>();
    expect(body.gateways.map(row => row.gatewayId)).toEqual([healthy.gatewayId]);
  });

  for (const fault of ["storage", "arbitrary_message", "paused", "prepared", "mismatched", "encrypted"] as const) {
    it(`H2PAIR isolates ${fault} without retiring or disclosing the healthy gateway`, async () => {
      const accountId = crypto.randomUUID();
      const healthy = await enrollGateway(accountId);
      const broken = await enrollGateway(accountId);
      const before = await listGateways(accountId);
      const beforeBody = await before.json<{ gateways: Array<{ gatewayId: string }> }>();
      const healthyStatus = beforeBody.gateways.find(row => row.gatewayId === healthy.gatewayId);
      if (fault === "storage") {
        await runInDurableObject(broken.stub, (_instance, state) => {
          state.storage.sql.exec("DROP TABLE channels");
        });
      } else if (fault === "arbitrary_message") {
        await runInDurableObject(broken.stub, instance => {
          vi.spyOn(instance, "getStatus").mockRejectedValue(new Error("not_found"));
        });
      } else if (fault === "paused") {
        expect(await broken.stub.changeOperation({
          identity: { kind: "gateway", ...broken.access }, operationId: crypto.randomUUID(),
          targetBindingHash: "a".repeat(64), planHash: "b".repeat(64), expectedRevision: 0, action: "pause",
        })).toMatchObject({ ok: true });
        await runInDurableObject(broken.stub, (_instance, state) => {
          state.storage.sql.exec("DELETE FROM gateway_meta");
        });
      } else if (fault === "prepared") {
        await runInDurableObject(broken.stub, (_instance, state) => {
          state.storage.sql.exec("UPDATE gateway_meta SET state = 'PREPARED'");
        });
      } else if (fault === "encrypted") {
        await runInDurableObject(broken.stub, (_instance, state) => {
          state.storage.kv.put("gateway-binding-mode:v1", "e2e_v1");
        });
        await runInDurableObject(env.GATEWAY_DIRECTORY.getByName(broken.gatewayId), (_instance, state) => {
          state.storage.kv.put("binding-mode", { gatewayId: broken.gatewayId, mode: "e2e_v1" });
        });
      } else {
        await runInDurableObject(env.RELAY_ACCOUNT.getByName(accountId), (_instance, state) => {
          state.storage.sql.exec("UPDATE reservations SET gateway_generation = ? WHERE gateway_id = ?", crypto.randomUUID(), broken.gatewayId);
        });
      }
      if (fault === "encrypted") {
        const worker = createRelayWorker(async () => ({ ok: true, account: { accountId } }));
        const channels = await worker.fetch(new Request(`https://relay.test/v1/relay/gateways/${broken.gatewayId}/channels`), env);
        expect(channels.status).toBe(409);
        expect(await channels.json()).toEqual({ error: "downgrade_refused" });
      }
      const log = vi.spyOn(console, "log").mockImplementation(() => {});
      const response = await listGateways(accountId);
      expect(response.status).toBe(200);
      const body = await response.json<{ complete?: boolean }>();
      expect(body).toEqual({ gateways: [healthyStatus], complete: false });
      expect(body.complete).toBe(false);
      expect(response.headers.get("etag")).toBe(before.headers.get("etag"));
      const events = log.mock.calls.map(([value]) => JSON.parse(String(value)));
      const started = events.find(event => event.code === "relay.gateway_list.started");
      expect(events).toContainEqual({ code: "relay.gateway_list.degraded", errorType: "GatewayStatusError",
        errorCode: "gateway_status_unavailable", count: 1, operationId: started.operationId });
      expect(events).toContainEqual({ code: "relay.gateway_list.ok", operationId: started.operationId,
        count: 1, omittedCount: 1, elapsedMs: expect.any(Number) });
      // Unknown reads are not deletion proof and must not change the registry.
      expect(await env.RELAY_ACCOUNT.getByName(accountId).listGateways(accountId)).toHaveLength(2);
      for (const privateValue of [accountId, broken.gatewayId, broken.secret, healthy.secret]) {
        expect(JSON.stringify(log.mock.calls)).not.toContain(privateValue);
      }
    });
  }

  it("still rejects an account-wide storage error", async () => {
    const accountId = crypto.randomUUID();
    await enrollGateway(accountId);
    await runInDurableObject(env.RELAY_ACCOUNT.getByName(accountId), (_instance, state) => {
      state.storage.sql.exec("DROP TABLE reservations");
    });
    const log = vi.spyOn(console, "log").mockImplementation(() => {});
    const response = await listGateways(accountId);
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "temporarily_unavailable" });
    expect(log.mock.calls.map(([value]) => JSON.parse(String(value)))).toContainEqual(expect.objectContaining({
      code: "relay.gateway_list.failed", errorCode: "gateway_list_failed",
    }));
  });

  it("keeps an absent account list empty without an ETag", async () => {
    const response = await listGateways(crypto.randomUUID());
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ gateways: [] });
    expect(response.headers.get("etag")).toBeNull();
  });

  it("marks a list incomplete when its only gateway is unreadable", async () => {
    const accountId = crypto.randomUUID();
    const broken = await enrollGateway(accountId);
    await runInDurableObject(broken.stub, (_instance, state) => {
      state.storage.sql.exec("UPDATE gateway_meta SET state = 'PREPARED'");
    });
    vi.spyOn(console, "log").mockImplementation(() => {});
    const response = await listGateways(accountId);
    expect(response.status).toBe(200);
    const body = await response.json<{ complete?: boolean }>();
    expect(body).toEqual({ gateways: [], complete: false });
    expect(body.complete).toBe(false);
    expect(await env.RELAY_ACCOUNT.getByName(accountId).listGateways(accountId)).toHaveLength(1);
  });

  it("marks only a list with a rejected read incomplete, not one with a deleted gateway", async () => {
    const accountId = crypto.randomUUID();
    const healthy = await enrollGateway(accountId);
    const deleted = await enrollGateway(accountId);
    const flaky = await enrollGateway(accountId);
    const worker = createRelayWorker(async () => ({ ok: true, account: { accountId } }));
    const before = await listGateways(accountId);
    const beforeRows = (await before.json<{ gateways: Array<{ gatewayId: string }> }>()).gateways;
    const healthyRow = beforeRows.find(row => row.gatewayId === healthy.gatewayId);
    expect(beforeRows).toHaveLength(3);

    const deletion = await worker.fetch(
      new Request(`https://relay.test/v1/relay/gateways/${deleted.gatewayId}`, { method: "DELETE" }),
      env,
    );
    expect(deletion.status).toBe(204);
    await runInDurableObject(flaky.stub, instance => {
      vi.spyOn(instance, "getStatus").mockRejectedValueOnce(new Error("not_found"));
    });

    const log = vi.spyOn(console, "log").mockImplementation(() => {});
    const first = await listGateways(accountId);
    expect(first.status).toBe(200);
    const firstBody = await first.json<{ complete?: boolean }>();
    expect(firstBody).toEqual({ gateways: [healthyRow], complete: false });
    expect(firstBody.complete).toBe(false);
    const firstEvents = log.mock.calls.map(([value]) => JSON.parse(String(value)));
    expect(firstEvents.filter(event => event.errorType === "GatewayStatusError")).toEqual([{
      code: "relay.gateway_list.degraded", errorType: "GatewayStatusError",
      errorCode: "gateway_status_unavailable", count: 1, operationId: expect.any(String),
    }]);

    log.mockClear();
    const second = await listGateways(accountId);
    expect(second.status).toBe(200);
    const secondBody = await second.json<{ gateways: Array<{ gatewayId: string }> }>();
    expect(secondBody).toEqual({
      gateways: beforeRows.filter(row => row.gatewayId !== deleted.gatewayId),
    });
    expect(Object.keys(secondBody)).toEqual(["gateways"]);
    expect(secondBody.gateways.map(row => row.gatewayId))
      .toEqual(beforeRows.map(row => row.gatewayId).filter(id => id !== deleted.gatewayId));
    const secondEvents = log.mock.calls.map(([value]) => JSON.parse(String(value)));
    expect(secondEvents.filter(event => event.errorType === "GatewayStatusError")).toEqual([]);

    for (const privateValue of [
      accountId, healthy.gatewayId, deleted.gatewayId, flaky.gatewayId,
      healthy.secret, deleted.secret, flaky.secret,
    ]) {
      expect(JSON.stringify([...firstEvents, ...secondEvents])).not.toContain(privateValue);
    }
  }, 20_000);

});
