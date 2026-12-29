// SPDX-License-Identifier: MIT
import { downgradeRetainedHistoryFixture } from "./retained-history-legacy-fixture";
import {
  env,
  evictDurableObject,
  runInDurableObject,
} from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { FcmClient, type FcmWakeSender } from "../src/fcm";
import { connectHermes, enrollGateway } from "./helpers";
import { serviceAccountJson, testFid } from "./fcm-test-helpers";

type Gateway = Awaited<ReturnType<typeof enrollGateway>>;
const fid = "c123456789012345678901";

async function register(gateway: Gateway, deviceId: string, token = fid) {
  const device = await gateway.stub.registerDevice({
    ...gateway.access,
    deviceId,
  });
  await gateway.stub.registerPushToken({
    ...gateway.access,
    deviceId,
    provider: "fcm",
    token,
  });
  return device;
}

async function setSender(gateway: Gateway, sender: FcmWakeSender) {
  await runInDurableObject(gateway.stub, (instance) => {
    instance.testSetFcmSender(sender);
  });
}

// Keep separate incoming channels when testing multi-row provider failures.
// A burst of replies in one channel now deliberately leaves only one wake.
async function enqueue(gateway: Gateway, channelId: string, count: number) {
  const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
  try {
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    await hermes.next();
    for (let index = 0; index < count; index++) {
      const target = index === 0 ? channelId : (await gateway.stub.createChannel({
        ...gateway.access, displayName: `Failure channel ${index}`,
      })).channelId;
      hermes.send({ type: "outbound", requestId: crypto.randomUUID(), action: {
        op: "send", chat_id: target, content: "synthetic",
      } });
      expect(await hermes.next()).toMatchObject({ result: { success: true } });
    }
  } finally { hermes.close(); }
}

// enqueue arms a real FINAL_WAKE_DEBOUNCE_MS alarm. On a loaded host that
// platform wake can fire before, or be in flight during, the explicit wake a
// test drives. Clearing its lease would hand the same row to a second provider
// send (chatapp-yoxm.19), so only rows no wake holds are made due here; a row
// a platform wake already holds is left to that wake.
async function wakeUnleasedDeliveries(gateway: Gateway) {
  await runInDurableObject(gateway.stub, async (instance, state) => {
    state.storage.sql.exec(
      "UPDATE push_deliveries SET next_attempt_at=0 WHERE lease_id IS NULL",
    );
    state.storage.sql.exec("UPDATE push_provider_admission SET not_before=0");
    await instance.alarm();
  });
}

// A platform wake that held a row settles on its own; wait for that instead of
// assuming the explicit wake did the sending.
async function waitForLeasesToSettle(gateway: Gateway) {
  for (let attempt = 0; attempt < 500; attempt++) {
    const leased = await runInDurableObject(gateway.stub, (_instance, state) =>
      state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM push_deliveries WHERE lease_id IS NOT NULL",
      ).one().count);
    if (leased === 0) return;
    await scheduler.wait(10);
  }
  throw new Error("a leased push delivery never settled");
}

async function deliverPendingWakes(gateway: Gateway) {
  await wakeUnleasedDeliveries(gateway);
  await waitForLeasesToSettle(gateway);
}

describe("durable terminal push failure evidence", () => {
  it("marks only a new schema-15 gateway as historically complete", async () => {
    const gateway = await enrollGateway();
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec(
        "SELECT MAX(version) AS version FROM _sql_schema_migrations",
      ).one()).toEqual({ version: 19 });
      const coverage = state.storage.sql.exec<{
        coverage_started_at: number;
        history_complete: number;
        qualified_at: number | null;
        qualification_ref_sha256: string | null;
      }>("SELECT * FROM push_failure_coverage").one();
      expect(coverage.history_complete).toBe(1);
      expect(coverage.qualified_at).toBe(coverage.coverage_started_at);
      expect(coverage.qualification_ref_sha256).toMatch(/^[0-9a-f]{64}$/);

      downgradeRetainedHistoryFixture(state.storage.sql);
      state.storage.sql.exec("DROP TABLE push_terminal_failure_state");
      state.storage.sql.exec("DROP TABLE push_failure_coverage");
      state.storage.sql.exec(
        "DELETE FROM _sql_schema_migrations WHERE version>=15",
      );
    });
    await evictDurableObject(gateway.stub, { webSockets: "close" });
    const restarted = env.GATEWAY_RELAY.getByName(gateway.gatewayId);
    await runInDurableObject(restarted, (_instance, state) => {
      expect(state.storage.sql.exec(
        "SELECT MAX(version) AS version FROM _sql_schema_migrations",
      ).one()).toEqual({ version: 19 });
      expect(state.storage.sql.exec(
        "SELECT history_complete,qualified_at,qualification_ref_sha256 FROM push_failure_coverage",
      ).one()).toEqual({
        history_complete: 0,
        qualified_at: null,
        qualification_ref_sha256: null,
      });
      expect(state.storage.sql.exec(
        "SELECT COUNT(*) AS count FROM push_terminal_failure_state",
      ).one()).toEqual({ count: 0 });
    });
  });

  it("replays schema 15 idempotently and rolls back a conflicting migration", async () => {
    const idempotent = await enrollGateway();
    await runInDurableObject(idempotent.stub, (instance, state) => {
      const before = state.storage.sql.exec(
        `SELECT name,sql FROM sqlite_master WHERE type='table'
         ORDER BY name`,
      ).toArray();
      instance.testRunMigrations();
      expect(state.storage.sql.exec(
        `SELECT name,sql FROM sqlite_master WHERE type='table'
         ORDER BY name`,
      ).toArray()).toEqual(before);
      expect(state.storage.sql.exec(
        "SELECT COUNT(*) AS count FROM _sql_schema_migrations WHERE version=15",
      ).one()).toEqual({ count: 1 });
    });

    const conflicting = await enrollGateway();
    await runInDurableObject(conflicting.stub, (instance, state) => {
      downgradeRetainedHistoryFixture(state.storage.sql);
      state.storage.sql.exec("DROP TABLE push_terminal_failure_state");
      state.storage.sql.exec("DROP TABLE push_failure_coverage");
      state.storage.sql.exec(
        "DELETE FROM _sql_schema_migrations WHERE version>=15",
      );
      state.storage.sql.exec("CREATE TABLE push_failure_coverage (bad TEXT)");
      expect(() => instance.testRunMigrations()).toThrow();
      expect(state.storage.sql.exec(
        `SELECT COUNT(*) AS count FROM sqlite_master
         WHERE type='table' AND name='push_terminal_failure_state'`,
      ).one()).toEqual({ count: 0 });
      expect(state.storage.sql.exec(
        "SELECT MAX(version) AS version FROM _sql_schema_migrations",
      ).one()).toEqual({ version: 14 });
    });
  });

  it("atomically retains exact terminal cardinality and later success clears it", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Push evidence",
    });
    const deviceId = crypto.randomUUID();
    const device = await register(gateway, deviceId);
    const before = Date.now();
    let sends = 0;
    await setSender(gateway, {
      send: async () => {
        sends += 1;
        return { outcome: "permanent_invalid_target", ioSettlement: "settled", messageDispatched: true };
      },
    });
    await enqueue(gateway, channel.channelId, 3);
    await deliverPendingWakes(gateway);
    expect(sends).toBe(1);
    const after = Date.now();
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec(
        "SELECT COUNT(*) AS count FROM push_deliveries WHERE device_id=?",
        deviceId,
      ).one()).toEqual({ count: 0 });
      expect(state.storage.sql.exec(
        "SELECT COUNT(*) AS count FROM device_push_registrations WHERE device_id=?",
        deviceId,
      ).one()).toEqual({ count: 0 });
      const failure = state.storage.sql.exec<{
        device_generation: string;
        failed_target_revision: number;
        failed_rows: number;
        last_failure_at: number;
        cleared_at: number | null;
        clear_target_revision: number | null;
      }>(`SELECT device_generation,failed_target_revision,failed_rows,
                 last_failure_at,cleared_at,clear_target_revision
            FROM push_terminal_failure_state WHERE device_id=?`, deviceId).one();
      expect(failure).toMatchObject({
        device_generation: device.deviceGeneration,
        failed_target_revision: 1,
        failed_rows: 3,
        cleared_at: null,
        clear_target_revision: null,
      });
      expect(failure.last_failure_at).toBeGreaterThanOrEqual(before);
      expect(failure.last_failure_at).toBeLessThanOrEqual(after);
    });

    await evictDurableObject(gateway.stub, { webSockets: "close" });
    const restarted = {
      ...gateway,
      stub: env.GATEWAY_RELAY.getByName(gateway.gatewayId),
    };
    await runInDurableObject(restarted.stub, (_instance, state) => {
      expect(state.storage.sql.exec(
        `SELECT failed_target_revision,failed_rows,cleared_at
           FROM push_terminal_failure_state WHERE device_id=?`,
        deviceId,
      ).one()).toEqual({
        failed_target_revision: 1,
        failed_rows: 3,
        cleared_at: null,
      });
    });

    const otherDeviceId = crypto.randomUUID();
    await register(restarted, otherDeviceId, "e123456789012345678901");
    await enqueue(restarted, channel.channelId, 1);
    await setSender(restarted, { send: async () => ({ outcome: "success", ioSettlement: "settled", messageDispatched: true }) });
    await runInDurableObject(restarted.stub, async (instance, state) => {
      state.storage.sql.exec("UPDATE push_deliveries SET next_attempt_at=0");
      await instance.alarm();
    });
    await runInDurableObject(restarted.stub, (_instance, state) => {
      expect(state.storage.sql.exec(
        "SELECT cleared_at FROM push_terminal_failure_state WHERE device_id=?",
        deviceId,
      ).one()).toEqual({ cleared_at: null });
    });

    let sendStarted!: () => void;
    let releaseSend!: () => void;
    const sending = new Promise<void>((resolve) => { sendStarted = resolve; });
    const released = new Promise<void>((resolve) => { releaseSend = resolve; });
    await setSender(restarted, {
      send: async () => {
        sendStarted();
        await released;
        return { outcome: "success", ioSettlement: "settled", messageDispatched: true };
      },
    });
    await restarted.stub.registerPushToken({
      ...restarted.access,
      deviceId,
      provider: "fcm",
      token: "d123456789012345678901",
    });
    await runInDurableObject(restarted.stub, async (instance, state) => {
      state.storage.sql.exec(
        "UPDATE push_deliveries SET next_attempt_at=0 WHERE lease_id IS NULL",
      );
      state.storage.sql.exec("UPDATE push_provider_admission SET not_before=0");
      const wake = instance.alarm();
      void wake.catch(() => undefined);
      try {
        await sending;
        expect(state.storage.sql.exec(
          "SELECT cleared_at FROM push_terminal_failure_state WHERE device_id=?",
          deviceId,
        ).one()).toEqual({ cleared_at: null });
      } finally {
        releaseSend();
        await wake;
      }
    });
    await waitForLeasesToSettle(restarted);
    let persistedCleared: {
      cleared_at: number;
      clear_target_revision: number;
    } | null = null;
    await runInDurableObject(restarted.stub, (_instance, state) => {
      const cleared = state.storage.sql.exec<{
        cleared_at: number;
        clear_target_revision: number;
      }>(`SELECT cleared_at,clear_target_revision
            FROM push_terminal_failure_state WHERE device_id=?`, deviceId).one();
      expect(cleared.cleared_at).toBeGreaterThanOrEqual(before);
      expect(cleared.clear_target_revision).toBe(3);
      persistedCleared = cleared;
    });
    await evictDurableObject(restarted.stub, { webSockets: "close" });
    await runInDurableObject(
      env.GATEWAY_RELAY.getByName(gateway.gatewayId),
      (_instance, state) => {
        expect(state.storage.sql.exec<{
          cleared_at: number;
          clear_target_revision: number;
        }>(`SELECT cleared_at,clear_target_revision
              FROM push_terminal_failure_state WHERE device_id=?`, deviceId)
          .one()).toEqual(persistedCleared);
      },
    );
  });

  it.each([1, 2] as const)(
    "does not overwrite an equal or newer retained terminal revision %s",
    async (retainedRevision) => {
      const gateway = await enrollGateway();
      const channel = await gateway.stub.createChannel({
        ...gateway.access,
        displayName: "Terminal idempotence",
      });
      const deviceId = crypto.randomUUID();
      const device = await register(gateway, deviceId);
      await enqueue(gateway, channel.channelId, 2);
      const retainedAt = Date.now();
      await runInDurableObject(gateway.stub, (_instance, state) => {
        state.storage.sql.exec(
          `INSERT INTO push_terminal_failure_state
           VALUES (?,?,?,?,?,NULL,NULL)`,
          deviceId,
          device.deviceGeneration,
          retainedRevision,
          1,
          retainedAt,
        );
        state.storage.sql.exec(
          "UPDATE push_deliveries SET next_attempt_at=0,lease_id=NULL,lease_until=0",
        );
        state.storage.sql.exec(
          "UPDATE push_provider_admission SET not_before=0",
        );
      });
      await setSender(gateway, {
        send: async () => ({ outcome: "permanent_invalid_target", ioSettlement: "settled", messageDispatched: true }),
      });
      await runInDurableObject(gateway.stub, (instance) => instance.alarm());
      await runInDurableObject(gateway.stub, (_instance, state) => {
        expect(state.storage.sql.exec(
          `SELECT failed_target_revision,failed_rows,last_failure_at,
                  cleared_at,clear_target_revision
             FROM push_terminal_failure_state WHERE device_id=?`,
          deviceId,
        ).one()).toEqual({
          failed_target_revision: retainedRevision,
          failed_rows: 1,
          last_failure_at: retainedAt,
          cleared_at: null,
          clear_target_revision: null,
        });
      });
    },
  );

  it.each(["malformed_fid", "provider_unregistered"] as const)(
    "records the real FCM client's %s terminal classification",
    async (kind) => {
      const gateway = await enrollGateway();
      const channel = await gateway.stub.createChannel({
        ...gateway.access,
        displayName: "FCM classification",
      });
      const deviceId = crypto.randomUUID();
      const token = kind === "malformed_fid"
        ? "printable-but-not-a-real-fid"
        : testFid;
      await register(gateway, deviceId, token);
      let calls = 0;
      const client = new FcmClient({
        credentialRevision: "1",
        serviceAccountJson: kind === "malformed_fid"
          ? "{}"
          : await serviceAccountJson(),
        androidPackageName: "com.marko.unboundchat.staging",
        fetcher: async (input) => {
          calls++;
          if (String(input) === "https://oauth2.googleapis.com/token") {
            return Response.json({
              access_token: "synthetic",
              expires_in: 3600,
            });
          }
          return Response.json({
            error: {
              status: "NOT_FOUND",
              details: [{
                "@type": "type.googleapis.com/google.firebase.fcm.v1.FcmError",
                errorCode: "UNREGISTERED",
              }],
            },
          }, { status: 404 });
        },
      });
      // Install the counting sender before anything can wake, so the
      // scheduled platform wake and the explicit one share one observer.
      await setSender(gateway, client);
      await enqueue(gateway, channel.channelId, 1);
      await deliverPendingWakes(gateway);
      expect(calls).toBe(kind === "malformed_fid" ? 0 : 2);
      await runInDurableObject(gateway.stub, (_instance, state) => {
        expect(state.storage.sql.exec(
          `SELECT failed_rows,cleared_at
             FROM push_terminal_failure_state WHERE device_id=?`,
          deviceId,
        ).one()).toEqual({ failed_rows: 1, cleared_at: null });
      });
    },
  );

  it("does not repeat a provider send that an in-flight platform wake holds", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "In-flight wake",
    });
    const deviceId = crypto.randomUUID();
    await register(gateway, deviceId);
    let sends = 0;
    let firstSendEntered!: () => void;
    const firstSend = new Promise<void>((resolve) => { firstSendEntered = resolve; });
    let releaseFirstSend!: () => void;
    const firstSendReleased = new Promise<void>((resolve) => { releaseFirstSend = resolve; });
    await setSender(gateway, {
      send: async () => {
        sends += 1;
        if (sends === 1) {
          firstSendEntered();
          await firstSendReleased;
        }
        return { outcome: "permanent_invalid_target", ioSettlement: "settled", messageDispatched: true };
      },
    });
    await enqueue(gateway, channel.channelId, 1);
    // Stand in for the scheduled wake firing on a loaded host: it leases the
    // row and is still inside the provider call when the test's wake runs.
    let platformWakeError: unknown = null;
    await runInDurableObject(gateway.stub, (instance, state) => {
      state.storage.sql.exec("UPDATE push_deliveries SET next_attempt_at=0");
      state.storage.sql.exec("UPDATE push_provider_admission SET not_before=0");
      instance.alarm().catch((error: unknown) => { platformWakeError = error; });
    });
    await firstSend;
    await wakeUnleasedDeliveries(gateway);
    expect(sends).toBe(1);
    releaseFirstSend();
    await waitForLeasesToSettle(gateway);
    expect(platformWakeError).toBeNull();
    expect(sends).toBe(1);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec(
        `SELECT failed_rows,cleared_at
           FROM push_terminal_failure_state WHERE device_id=?`,
        deviceId,
      ).one()).toEqual({ failed_rows: 1, cleared_at: null });
    });
  });

  it("never records retry, configuration, or token-registration outcomes", async () => {
    for (const outcome of ["transient", "configuration"] as const) {
      const gateway = await enrollGateway();
      const channel = await gateway.stub.createChannel({
        ...gateway.access,
        displayName: "Nonterminal",
      });
      const deviceId = crypto.randomUUID();
      await register(gateway, deviceId);
      await enqueue(gateway, channel.channelId, 1);
      await setSender(gateway, { send: async () => ({ outcome, ioSettlement: "settled", messageDispatched: true }) });
      await runInDurableObject(gateway.stub, (instance) => instance.alarm());
      await runInDurableObject(gateway.stub, (_instance, state) => {
        expect(state.storage.sql.exec(
          "SELECT COUNT(*) AS count FROM push_terminal_failure_state",
        ).one()).toEqual({ count: 0 });
      });
    }
  });

  it("removes retained state on device deletion, expiry, and generation replacement", async () => {
    for (const cleanup of ["delete", "expire", "replace"] as const) {
      const gateway = await enrollGateway();
      const deviceId = crypto.randomUUID();
      const device = await register(gateway, deviceId);
      await runInDurableObject(gateway.stub, (_instance, state) => {
        state.storage.sql.exec(
          `INSERT INTO push_terminal_failure_state
           VALUES (?,?,1,1,1,NULL,NULL)`,
          deviceId,
          device.deviceGeneration,
        );
      });
      if (cleanup === "delete") {
        expect(await gateway.stub.deleteDevice({
          ...gateway.access,
          deviceId,
        })).toBe(true);
      } else if (cleanup === "expire") {
        await runInDurableObject(gateway.stub, (_instance, state) => {
          state.storage.sql.exec(
            "UPDATE devices SET expires_at=0 WHERE device_id=?",
            deviceId,
          );
        });
        const replacement = await gateway.stub.registerDevice({
          ...gateway.access,
          deviceId,
        });
        expect(replacement.deviceGeneration).not.toBe(device.deviceGeneration);
      } else {
        await gateway.stub.deleteDevice({ ...gateway.access, deviceId });
        await gateway.stub.registerDevice({ ...gateway.access, deviceId });
      }
      await runInDurableObject(gateway.stub, (_instance, state) => {
        expect(state.storage.sql.exec(
          "SELECT COUNT(*) AS count FROM push_terminal_failure_state",
        ).one()).toEqual({ count: 0 });
      });
    }
  });

  it("enforces the fixed row and table bounds without retaining private data", async () => {
    const gateway = await enrollGateway();
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const now = Date.now();
      state.storage.sql.exec(
        `WITH RECURSIVE n(value) AS (
           SELECT 1 UNION ALL SELECT value+1 FROM n WHERE value<100
         ) INSERT INTO devices
           (device_id,created_at,expires_at,revoked_at,last_ack_cursor,revision,
            device_generation)
         SELECT printf('device-%03d',value),?,?,NULL,0,1,
                printf('generation-%03d',value) FROM n`,
        now,
        now + 60_000,
      );
      state.storage.sql.exec(
        `INSERT INTO push_terminal_failure_state
         SELECT device_id,device_generation,1,100000,?,NULL,NULL FROM devices`,
        now,
      );
      expect(state.storage.sql.exec(
        "SELECT COUNT(*) AS count,SUM(failed_rows) AS rows FROM push_terminal_failure_state",
      ).one()).toEqual({ count: 100, rows: 10_000_000 });
      expect(() => state.storage.sql.exec(
        "UPDATE push_terminal_failure_state SET failed_rows=100001",
      )).toThrow();
      const serialized = JSON.stringify(state.storage.sql.exec(
        `SELECT failed_target_revision,failed_rows,last_failure_at,cleared_at,
                clear_target_revision FROM push_terminal_failure_state LIMIT 1`,
      ).one());
      expect(serialized).not.toContain("token");
      expect(serialized).not.toContain("payload");
      expect(serialized).not.toContain("device-");
    });
  });
});
