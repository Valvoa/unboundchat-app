// SPDX-License-Identifier: MIT
/** Real-workerd operation measurements. An external owner measures native CPU;
 * elapsedMs here is wall time. Seeding, assertions and SQL readback are outside
 * the instrumented operation. Never change an operation's alarm semantics to
 * make a before/after comparison pass.
 */
import { env, evictDurableObject, runInDurableObject } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { observeSqlCursor } from "../src/sql-budget";
import { connectHermes, enrollGateway, withControlledGatewayAlarms, type EnrolledGateway } from "./helpers";

const retained = 1500;

async function seed(gateway: EnrolledGateway, channelId: string,
  deviceId: string, deviceGeneration: string, expired = 0) {
  return runInDurableObject(gateway.stub, (_instance, state) => {
    const sql = state.storage.sql, now = Date.now();
    const rows = `WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<1500)`;
    const due = `CASE WHEN x<=? THEN ? ELSE ? END`;
    state.storage.transactionSync(() => {
      sql.exec(`${rows} INSERT INTO messages
        (channel_id,message_id,direction,content_hash,aad_version,key_version,nonce,ciphertext,expires_at,created_at,revision)
        SELECT ?,'seed-'||x,'user','seed',2,1,zeroblob(12),zeroblob(16),${due},?,1 FROM n`,
        channelId, expired, now - 1, now + 86400000, now);
      sql.exec(`${rows} INSERT INTO app_events
        (event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
        SELECT 'seed-'||x,?,'message',?,'seed-'||x,'app_to_hermes',2,1,zeroblob(12),zeroblob(16),${due},1,1 FROM n`,
        now, channelId, expired, now - 1, now + 86400000);
      sql.exec(`${rows} INSERT INTO event_recipients(event_sequence,device_id,acknowledged,device_generation)
        SELECT x,?,0,? FROM n`, deviceId, deviceGeneration);
      sql.exec(`${rows} INSERT INTO user_submissions
        (channel_id,client_message_id,content_hash,buffer_id,event_id,event_sequence,expires_at)
        SELECT ?,'seed-'||x,'seed','seed-'||x,'seed-'||x,x,${due} FROM n`,
        channelId, expired, now - 1, now + 86400000);
      sql.exec(`${rows} INSERT INTO outbound_requests(request_id,fingerprint_hash,result_json,expires_at)
        SELECT 'seed-'||x,'seed','{}',${due} FROM n`, expired, now - 1, now + 86400000);
    });
    return now;
  });
}

async function measured(gateway: EnrolledGateway,
  work: (instance: import("../src").GatewayRelay, state: DurableObjectState) => Promise<unknown>) {
  return runInDurableObject(gateway.stub, async (instance, state) => {
    const exec = state.storage.sql.exec, project = instance["projectAlarmPlan"];
    let rowsRead = 0, projections = 0;
    state.storage.sql.exec = function<T extends Record<string, SqlStorageValue>>(query: string, ...values: SqlStorageValue[]) {
      const cursor = exec.call(state.storage.sql, query, ...values) as SqlStorageCursor<T>;
      return observeSqlCursor(cursor, delta => { rowsRead += delta; }, () => {
        throw new Error("alarm_measurement_incomplete");
      });
    };
    instance["projectAlarmPlan"] = now => { projections++; return project.call(instance, now); };
    const start = performance.now();
    try {
      const result = await work(instance, state);
      return { result, projections, rowsRead, elapsedMs: performance.now() - start };
    } finally {
      instance["projectAlarmPlan"] = project;
      state.storage.sql.exec = exec;
    }
  });
}

async function fixture(expired = 0) {
  const gateway = await enrollGateway();
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Alarm measurement" });
  const deviceId = crypto.randomUUID(), device = await gateway.stub.registerDevice({ ...gateway.access, deviceId });
  const now = await seed(gateway, channel.channelId, deviceId, device.deviceGeneration, expired);
  return { gateway, channel, deviceId, device, now };
}

describe("bounded native alarm measurement", () => {
  it("ACK: twenty original inbound acknowledgements with 1500 retained events", async () => {
    const f = await fixture();
    const socket = await connectHermes(f.gateway.gatewayId, f.gateway.secret);
    try {
      socket.send({ type: "hello", platform: "relay", botId: "" });
      await socket.next();
      const samples = [];
      for (let i = 0; i < 20; i++) {
        const accepted = await f.gateway.stub.submitUserMessage({ ...f.gateway.access,
          channelId: f.channel.channelId, clientMessageId: `measured-${i}`, text: "Synthetic bounded ACK" });
        expect(await socket.next()).toMatchObject({ type: "inbound", bufferId: accepted.bufferId });
        const result = await measured(f.gateway, (instance, state) => instance.webSocketMessage(
          state.getWebSockets("hermes")[0]!, JSON.stringify({ type: "inbound_ack", bufferId: accepted.bufferId })));
        samples.push(result);
        const remaining = await runInDurableObject(f.gateway.stub, (_instance, state) =>
          state.storage.sql.exec<{ count: number }>("SELECT COUNT(*) AS count FROM inbound_queue WHERE buffer_id=?", accepted.bufferId).one().count);
        expect(remaining).toBe(0);
      }
      expect(samples.every(s => s.projections > 0 && s.rowsRead > 0)).toBe(true);
      expect(samples.reduce((rows, sample) => rows + sample.rowsRead, 0)).toBeLessThan(6000);
      console.log("hermes010-native-measurement", JSON.stringify({ workload: "ack", retained, operations: 20, samples }));
    } finally { socket.close(); }
  });

  it("EXPIRY: expire 500 of 1500 retained events through the real sweep", async () => {
    const f = await fixture(500);
    // Each pass sweeps one bounded page and schedules its continuation alarm.
    // Hold that alarm so a loaded host cannot sweep the next page between the
    // measured pass and the counts below.
    await withControlledGatewayAlarms(f.gateway, async () => {
      const result = await measured(f.gateway, async instance => instance["purgeExpiredRows"](f.now));
      const actual = await runInDurableObject(f.gateway.stub, (instance, state) => ({
        events: state.storage.sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM app_events").one().n,
        recipients: state.storage.sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM event_recipients").one().n,
        plan: instance["projectAlarmPlan"](f.now),
      }));
      expect(actual.events).toBe(1300); expect(actual.recipients).toBe(1300);
      expect(actual.plan.app_events.due).toBe(f.now - 1);
      await runInDurableObject(f.gateway.stub, instance => {
        instance["purgeExpiredRows"](f.now);
        instance["purgeExpiredRows"](f.now);
      });
      await runInDurableObject(f.gateway.stub, (instance, state) => {
        expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM app_events").one().n).toBe(1000);
        expect(instance["projectAlarmPlan"](f.now).app_events.due).toBe(f.now + 86400000);
      });
      expect(result.projections).toBeGreaterThan(0);
      expect(result.rowsRead).toBeLessThan(35000);
      console.log("hermes010-native-measurement", JSON.stringify({ workload: "expiry", retained, expired: 500, ...result,
        remainingEvents: actual.events, remainingRecipients: actual.recipients, nextEventDueOffset: actual.plan.app_events.due! - f.now }));
    });
  });

  it("MEDIA: retire 100 never-owned media attempts alongside 1500 retained events", async () => {
    const f = await fixture();
    await runInDurableObject(f.gateway.stub, (_instance, state) => {
      state.storage.transactionSync(() => {
        for (let i = 0; i < 100; i++) {
          state.storage.sql.exec(`INSERT INTO media_actions
            (media_action_id,media_id,state,device_id,device_generation,created_at,expires_at,revision)
            VALUES (?,?,'cancel_pending',?,?,?, ?,1)`, `action-${i}`, `media-${i}`, f.deviceId, f.device.deviceGeneration, f.now, f.now + 86400000);
          state.storage.sql.exec(`INSERT INTO media_objects
            (media_id,media_action_id,r2_key,state,direction,plaintext_size,encoded_size,physical_attempt_id,envelope_key_version,created_at,expires_at,revision)
            VALUES (?,?,?,'DELETE_PENDING','app_to_hermes',1,1,?,1,?,?,1)`,
            `media-${i}`, `action-${i}`, `key-${i}`, `attempt-${i}`, f.now, f.now - 1);
        }
      });
    });
    const result = await measured(f.gateway, async instance => {
      const meta = instance["meta"]()!;
      let completed = 0;
      for (let i = 0; i < 100; i++) {
        if (await instance["fenceMediaObject"](meta, `media-${i}`, `action-${i}`, "cancelled")) completed++;
      }
      return completed;
    });
    expect(result.result).toBe(100);
    const actual = await runInDurableObject(f.gateway.stub, (_instance, state) => ({
      cancelled: state.storage.sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM media_actions WHERE state='cancelled'").one().n,
      fenced: state.storage.sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM media_objects WHERE state='FENCED'").one().n,
      unresolved: state.storage.sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM media_object_writes WHERE writer_may_exist=1").one().n,
      events: state.storage.sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM app_events").one().n,
    }));
    expect(actual).toEqual({ cancelled: 100, fenced: 100, unresolved: 0, events: retained });
    console.log("hermes010-native-measurement", JSON.stringify({ workload: "media", retained, operations: 100, providerWrites: 0, ...result, ...actual }));
  });
});

describe("retained message lookup serving upgrade", () => {
  it("cold upgrades genuine pre-index rows without changing data or the schema floor", async () => {
    const f = await fixture();
    const before = await runInDurableObject(f.gateway.stub, (_instance, state) => {
      state.storage.sql.exec("DROP INDEX app_events_channel_message");
      return {
        migrations: state.storage.sql.exec("SELECT * FROM _sql_schema_migrations ORDER BY version").toArray(),
        events: state.storage.sql.exec("SELECT * FROM app_events ORDER BY sequence").toArray(),
      };
    });
    await evictDurableObject(f.gateway.stub);
    const actual = await runInDurableObject(f.gateway.stub, (_instance, state) => ({
      migrations: state.storage.sql.exec("SELECT * FROM _sql_schema_migrations ORDER BY version").toArray(),
      events: state.storage.sql.exec("SELECT * FROM app_events ORDER BY sequence").toArray(),
      plan: state.storage.sql.exec<{ detail: string }>(
        "EXPLAIN QUERY PLAN SELECT 1 FROM app_events WHERE channel_id=? AND message_id=? LIMIT 1",
        f.channel.channelId, "seed-1").toArray(),
    }));
    expect(actual.migrations).toEqual(before.migrations);
    expect(actual.events).toEqual(before.events);
    expect(actual.plan.some(row => row.detail.includes("COVERING INDEX app_events_channel_message"))).toBe(true);
  });

  it("quarantine inspection leaves an absent index absent and preserves the alarm", async () => {
    const f = await fixture();
    await runInDurableObject(f.gateway.stub, (_instance, state) => state.storage.sql.exec("DROP INDEX app_events_channel_message"));
    const prior = env.RELAY_OPERATIONS_MODE;
    Reflect.set(env, "RELAY_OPERATIONS_MODE", "quarantine");
    try {
      await evictDurableObject(f.gateway.stub);
      await runInDurableObject(f.gateway.stub, async (instance, state) => {
        const schema = state.storage.sql.exec("SELECT name,sql FROM sqlite_master ORDER BY name").toArray();
        const alarm = await state.storage.getAlarm();
        instance.inspectOperation({ kind: "gateway", ...f.gateway.access });
        expect(state.storage.sql.exec("SELECT name,sql FROM sqlite_master ORDER BY name").toArray()).toEqual(schema);
        expect(state.storage.sql.exec("SELECT name FROM sqlite_master WHERE name='app_events_channel_message'").toArray()).toEqual([]);
        expect(await state.storage.getAlarm()).toBe(alarm);
      });
    } finally { Reflect.set(env, "RELAY_OPERATIONS_MODE", prior); }
  });

  it("keeps duplicate message events and confines scrubbing to the original channel", async () => {
    const f = await fixture();
    const other = await f.gateway.stub.createChannel({ ...f.gateway.access, displayName: "Other channel" });
    await runInDurableObject(f.gateway.stub, (instance, state) => {
      const sql = state.storage.sql;
      for (const [id, channel] of [["duplicate", f.channel.channelId], ["other", other.channelId]]) {
        sql.exec(`INSERT INTO app_events
          (event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
          SELECT ?,created_at,event_type,?,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision
          FROM app_events WHERE event_id='seed-1'`, id!, channel!);
      }
      sql.exec(`INSERT INTO messages
        (channel_id,message_id,direction,content_hash,aad_version,key_version,nonce,ciphertext,expires_at,created_at,revision)
        SELECT ?,message_id,direction,content_hash,aad_version,key_version,nonce,ciphertext,expires_at,created_at,revision
        FROM messages WHERE channel_id=? AND message_id='seed-1'`, other.channelId, f.channel.channelId);
      sql.exec("DELETE FROM app_events WHERE event_id='seed-1'");
      instance["scrubMessageIfUnneeded"](f.channel.channelId, "seed-1");
      expect(sql.exec("SELECT channel_id FROM messages WHERE message_id='seed-1'").toArray()).toHaveLength(2);
      sql.exec("DELETE FROM app_events WHERE event_id='duplicate'");
      instance["scrubMessageIfUnneeded"](f.channel.channelId, "seed-1");
      expect(sql.exec("SELECT channel_id FROM messages WHERE message_id='seed-1'").toArray()).toEqual([{ channel_id: other.channelId }]);
    });
  });

  it("rolls back a partially scrubbed expiry sweep with the original alarm and ledger", async () => {
    const f = await fixture(500);
    await runInDurableObject(f.gateway.stub, async (instance, state) => {
      const sql = state.storage.sql;
      const snapshot = () => ["app_events", "event_recipients", "messages", "retained_totals", "retained_usage"]
        .map(table => sql.exec(`SELECT * FROM ${table} ORDER BY rowid`).toArray());
      const before = snapshot(), alarm = await state.storage.getAlarm();
      sql.exec(`CREATE TRIGGER reject_synthetic_scrub BEFORE DELETE ON messages
        WHEN OLD.message_id='seed-150' BEGIN SELECT RAISE(ABORT,'synthetic_scrub_failure'); END`);
      try {
        expect(() => instance["purgeExpiredRows"](f.now)).toThrow("synthetic_scrub_failure");
        expect(snapshot()).toEqual(before);
        expect(await state.storage.getAlarm()).toBe(alarm);
      } finally { sql.exec("DROP TRIGGER reject_synthetic_scrub"); }
    });
  });
});
