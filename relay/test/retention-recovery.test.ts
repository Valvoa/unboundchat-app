// SPDX-License-Identifier: MIT
import { seedLegacyDevice } from "./legacy-cloud-fixture";
import { PUSH_COUNT_COLUMNS } from "../src/retention-push-counts";
import { evictDurableObject, runInDurableObject } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { testFid } from "./fcm-test-helpers";
import { enrollGateway, withControlledGatewayAlarms } from "./helpers";
import { downgradeRetentionCleanupFixture } from "./retained-history-legacy-fixture";
import { GATEWAY_HEALTH_SCHEMA_COLUMNS } from "../src/operation-health-protocol";
import { MAX_CHANNEL_RETAINED_BYTES } from "../src/retained-limits";
import { withCleanupBudget, type RetentionCleanup } from "../src/retention-cleanup";
import { DEVICE_RETENTION_MS } from "../src/limits";

async function send(gateway: Awaited<ReturnType<typeof enrollGateway>>, id: string, channelId: string) {
  return runInDurableObject(gateway.stub, instance => Reflect.apply(
    Reflect.get(instance, "handleOutbound"), instance,
    [id, { op: "send", chat_id: channelId, content: "synthetic message" }],
  ));
}

function assertLedger(sql: SqlStorage): void {
  const unmetered = new Set(["_sql_schema_migrations", "gateway_tombstones", "media_admission_epochs",
    "active_event_refs", "dispatch_fairness", "retained_usage", "retained_totals"]);
  const receiptTables = new Set(["user_submissions", "outbound_requests", "app_prompts", "app_prompt_answers", "app_control_actions", "media_actions"]);
  const channelBytes = new Map<string, number>();
  const events = sql.exec<{ sequence: number; channel_id: string }>("SELECT sequence,channel_id FROM app_events").toArray();
  const eventChannels = new Map(events.map(row => [row.sequence, row.channel_id]));
  const size = (value: SqlStorageValue) => value === null ? 0 : typeof value === "number" ? 8
    : typeof value === "string" ? new TextEncoder().encode(value).byteLength : value.byteLength;
  let receipts = 0;
  for (const [table, columns] of Object.entries({ ...GATEWAY_HEALTH_SCHEMA_COLUMNS, retention_push_counts: PUSH_COUNT_COLUMNS })) {
    if (unmetered.has(table)) continue;
    const rows = sql.exec(`SELECT * FROM ${table}`).toArray();
    if (receiptTables.has(table)) receipts += rows.length;
    for (const row of rows) {
      const channel = columns.some(column => column === "channel_id") ? String(row.channel_id ?? "")
        : table === "event_recipients" ? eventChannels.get(Number(row.event_sequence)) ?? "" : "";
      channelBytes.set(channel, (channelBytes.get(channel) ?? 0) + 128 + columns.reduce((total, column) => total+size(row[column]!), 0));
    }
  }
  for (const row of sql.exec<{ channel_id: string }>("SELECT channel_id FROM active_event_refs")) {
    channelBytes.set(row.channel_id, (channelBytes.get(row.channel_id) ?? 0)+192+size(row.channel_id));
  }
  const usage = sql.exec<{ channel_id: string; bytes: number }>("SELECT channel_id,bytes FROM retained_usage").toArray();
  for (const row of usage) expect(row.bytes).toBe(channelBytes.get(row.channel_id) ?? 0);
  const expectedBytes = 512 + [...channelBytes.values()].reduce((sum, value) => sum+value, 0)
    + usage.reduce((sum, row) => sum+176+size(row.channel_id), 0);
  expect(sql.exec("SELECT bytes,events,receipts FROM retained_totals").one()).toEqual({ bytes: expectedBytes, events: events.length, receipts });
}

describe("retention recovery", () => {
  it.each(["inactive", "expired", "revoked", "deleted"])("releases %s history in 200-event alarm batches while another channel works", async mode => {
    const gateway = await enrollGateway();
    const active = crypto.randomUUID(), stale = [crypto.randomUUID(), crypto.randomUUID()];
    for (const deviceId of [active, ...stale]) await seedLegacyDevice(gateway, deviceId);
    const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Incident" });
    const other = await gateway.stub.createChannel({ ...gateway.access, displayName: "Other" });
    await withControlledGatewayAlarms(gateway, async alarm => {
      await send(gateway, "template", channel.channelId);
      await runInDurableObject(gateway.stub, (_instance, state) => {
        const sql = state.storage.sql;
        sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<5699)
          INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
          SELECT 'seed-'||x,created_at,event_type,channel_id,'seed-'||x,direction,aad_version,key_version,nonce,ciphertext,expires_at,3,revision FROM n,app_events WHERE event_id=(SELECT event_id FROM app_events LIMIT 1)`);
        sql.exec(`INSERT INTO event_recipients(event_sequence,device_id,acknowledged,device_generation,capability_revision_at_event,responsibility)
          SELECT e.sequence,d.device_id,CASE WHEN d.device_id=? THEN 1 ELSE 0 END,d.device_generation,0,'fallback_only'
          FROM app_events e CROSS JOIN devices d WHERE e.event_id LIKE 'seed-%'`, active);
        sql.exec("UPDATE event_recipients SET acknowledged=1 WHERE device_id=?", active);
        sql.exec("DELETE FROM active_event_refs");
        sql.exec("UPDATE retention_cleanup SET due=0");
        for (const id of stale) if (mode !== "revoked") sql.exec("UPDATE devices SET expires_at=? WHERE device_id=?",
          mode === "expired" ? Date.now()-1 : Date.now() + DEVICE_RETENTION_MS - 15 * 86400000, id);
      });
      if (mode === "deleted") {
        const before = (await gateway.stub.getStatus(gateway.access)).retainedEventCount;
        await gateway.stub.deleteChannel({ ...gateway.access, channelId: channel.channelId });
        const after = (await gateway.stub.getStatus(gateway.access)).retainedEventCount;
        expect(before-after).toBeLessThanOrEqual(200);
        expect(await gateway.stub.getChannel(gateway.access, channel.channelId)).toBeNull();
      }
      if (mode === "revoked") for (const deviceId of stale) {
        const before = (await gateway.stub.getStatus(gateway.access)).retainedEventCount;
        await gateway.stub.deleteDevice({ ...gateway.access, deviceId });
        const after = (await gateway.stub.getStatus(gateway.access)).retainedEventCount;
        expect(before-after).toBeLessThanOrEqual(200);
      }
      const before = await gateway.stub.getStatus(gateway.access);
      await runInDurableObject(gateway.stub, async (_instance, state) => {
        state.storage.sql.exec("UPDATE retention_cleanup SET due=0");
        await alarm();
        expect(await state.storage.getAlarm()).not.toBeNull();
      });
      const after = await gateway.stub.getStatus(gateway.access);
      expect(before.retainedEventCount - after.retainedEventCount).toBe(200);
      await runInDurableObject(gateway.stub, async (_instance, state) => {
        assertLedger(state.storage.sql);
      });
      await expect(send(gateway, "other-send", other.channelId)).resolves.toMatchObject({ success: true });
      if (mode === "deleted") {
        const page = await gateway.stub.readEvents({ ...gateway.access, deviceId: stale[0]!, afterCursor: 0, limit: 1 });
        expect(page.events).toHaveLength(1);
        expect(page.events[0]!.channelId).toBe(other.channelId);
      }
      for (let i = 0; i < 30; i++) await runInDurableObject(gateway.stub, async (_instance, state) => {
        state.storage.sql.exec("UPDATE retention_cleanup SET due=0");
        await alarm();
      });
      expect((await gateway.stub.getStatus(gateway.access)).retainedEventCount).toBe(1);
    });
  }, 60000);
  it("reports two-channel missed counts only to a device that accepted them, then clears on gap ACK", async () => {
    const gateway = await enrollGateway(), deviceId = crypto.randomUUID();
    const registered = await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const channels = [await gateway.stub.createChannel({ ...gateway.access, displayName: "One" }),
      await gateway.stub.createChannel({ ...gateway.access, displayName: "Two" })];
    await withControlledGatewayAlarms(gateway, async alarm => {
      await send(gateway, "one", channels[0]!.channelId);
      await send(gateway, "two", channels[1]!.channelId);
      await send(gateway, "three", channels[1]!.channelId);
      await runInDurableObject(gateway.stub, (_instance, state) => {
        state.storage.sql.exec("UPDATE retention_cleanup SET due=0");
        state.storage.sql.exec("UPDATE devices SET expires_at=? WHERE device_id=?", Date.now() + DEVICE_RETENTION_MS - 15 * 86400000, deviceId);
      });
      await runInDurableObject(gateway.stub, () => alarm());
      await evictDurableObject(gateway.stub, { webSockets: "close" });
      const base = { ...gateway.access, deviceId, deviceGeneration: registered.deviceGeneration, afterCursor: 0 };
      const legacy = await gateway.stub.readEventsV2(base);
      expect(legacy).toMatchObject({ kind: "gap", gap: { fromExclusive: 0, throughCursor: 3, reason: "history_unavailable" } });
      if (legacy.kind !== "gap") throw new Error("expected_gap");
      expect(Object.keys(legacy.gap).sort()).toEqual(["fromExclusive", "reason", "throughCursor"]);
      const profile = await gateway.stub.putCapabilityProfile({ ...gateway.access, deviceId,
        deviceGeneration: registered.deviceGeneration, expectedRevision: 0, capabilities: ["history_gap_counts"] });
      const counted = await gateway.stub.readEventsV2({ ...base, capabilityRevision: profile.capabilityRevision,
        acceptedCapabilities: ["typed_text_actions", "typed_text_events", "history_gaps", "history_gap_counts"] });
      expect(counted).toMatchObject({ kind: "gap", gap: { missed: [
        { channelId: channels[1]!.channelId, messageCount: 2 },
        { channelId: channels[0]!.channelId, messageCount: 1 },
      ] } });
      await runInDurableObject(gateway.stub, (_instance, state) => {
        state.storage.sql.exec("UPDATE history_gap_counts SET message_count=999999 WHERE channel_id=?", channels[1]!.channelId);
        state.storage.sql.exec("UPDATE devices SET expires_at=? WHERE device_id=?", Date.now() + DEVICE_RETENTION_MS - 15 * 86400000, deviceId);
      });
      await send(gateway, "four", channels[1]!.channelId);
      await send(gateway, "five", channels[1]!.channelId);
      await runInDurableObject(gateway.stub, async (instance, state) => {
        state.storage.sql.exec("UPDATE retention_cleanup SET due=0");
        await instance.alarm();
      });
      await runInDurableObject(gateway.stub, (_instance, state) => {
        expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM history_gap_counts").one().n).toBe(2);
        expect(state.storage.sql.exec("SELECT message_count FROM history_gap_counts WHERE channel_id=?", channels[1]!.channelId).one().message_count).toBe(1000000);
      });
      await gateway.stub.acknowledge({ ...gateway.access, deviceId, deviceGeneration: registered.deviceGeneration, throughCursor: 5 });
      await runInDurableObject(gateway.stub, (_instance, state) => {
        expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM history_gap_counts").one().n).toBe(0);
      });
    });
  });

  it("reports scattered losses once and preserves losses added before the gap ACK", async () => {
    const gateway = await enrollGateway(), deviceId = crypto.randomUUID();
    const device = await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const lost = await gateway.stub.createChannel({ ...gateway.access, displayName: "Lost" });
    const kept = await gateway.stub.createChannel({ ...gateway.access, displayName: "Kept" });
    const profile = await gateway.stub.putCapabilityProfile({ ...gateway.access, deviceId,
      deviceGeneration: device.deviceGeneration, expectedRevision: 0, capabilities: ["history_gap_counts"] });
    const page = (afterCursor: number) => gateway.stub.readEventsV2({ ...gateway.access, deviceId,
      deviceGeneration: device.deviceGeneration, capabilityRevision: profile.capabilityRevision,
      acceptedCapabilities: ["typed_text_actions", "typed_text_events", "history_gaps", "history_gap_counts"], afterCursor });
    const ack = (throughCursor: number) => gateway.stub.acknowledge({ ...gateway.access, deviceId,
      deviceGeneration: device.deviceGeneration, throughCursor });
    const remove = (sequences: number[]) => runInDurableObject(gateway.stub, (instance, state) => {
      Reflect.apply(Reflect.get(instance, "commitAlarmMutation"), instance, [() => {
        for (const sequence of sequences) {
          const event = state.storage.sql.exec("SELECT sequence,event_id,channel_id,message_id FROM app_events WHERE sequence=?", sequence).one();
          Reflect.apply(Reflect.get(instance, "removeRetainedEvent"), instance, [event, Date.now()]);
        }
      }]);
    });
    await withControlledGatewayAlarms(gateway, async () => {
      await send(gateway, "scattered-one", lost.channelId);
      await send(gateway, "scattered-kept", kept.channelId);
      await send(gateway, "scattered-three", lost.channelId);
      await remove([1, 3]);
      expect(await page(0)).toMatchObject({ kind: "gap", gap: { throughCursor: 1,
        missed: [{ channelId: lost.channelId, messageCount: 2 }] } });
      await send(gateway, "scattered-four", lost.channelId);
      await remove([4]);
      // This reply is lost. ACK still names the first reply, so its count
      // must stay fixed and the third loss must remain pending.
      expect(await page(0)).toMatchObject({ kind: "gap", gap: { throughCursor: 1,
        missed: [{ channelId: lost.channelId, messageCount: 2 }] } });
      await ack(1);
      await runInDurableObject(gateway.stub, (_instance, state) => {
        expect(state.storage.sql.exec("SELECT message_count FROM history_gap_counts").one().message_count).toBe(1);
        assertLedger(state.storage.sql);
      });
      expect(await page(1)).toMatchObject({ kind: "events", nextCursor: 2 });
      await ack(2);
      expect(await page(2)).toMatchObject({ kind: "gap", gap: { throughCursor: 4,
        missed: [{ channelId: lost.channelId, messageCount: 1 }] } });
      await ack(4);
      await runInDurableObject(gateway.stub, (_instance, state) => {
        expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM history_gap_counts").one().n).toBe(0);
        assertLedger(state.storage.sql);
      });
    });
  });

  it("keeps a repeated gap's end fixed as well as its count until ACK", async () => {
    const gateway = await enrollGateway(), deviceId = crypto.randomUUID();
    const device = await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Growing gap" });
    const profile = await gateway.stub.putCapabilityProfile({ ...gateway.access, deviceId,
      deviceGeneration: device.deviceGeneration, expectedRevision: 0, capabilities: ["history_gap_counts"] });
    const page = (afterCursor: number) => gateway.stub.readEventsV2({ ...gateway.access, deviceId,
      deviceGeneration: device.deviceGeneration, capabilityRevision: profile.capabilityRevision,
      acceptedCapabilities: ["typed_text_actions", "typed_text_events", "history_gaps", "history_gap_counts"], afterCursor });
    const remove = (sequence: number) => runInDurableObject(gateway.stub, (instance, state) => {
      Reflect.apply(Reflect.get(instance, "commitAlarmMutation"), instance, [() => {
        const event = state.storage.sql.exec("SELECT sequence,event_id,channel_id,message_id FROM app_events WHERE sequence=?", sequence).one();
        Reflect.apply(Reflect.get(instance, "removeRetainedEvent"), instance, [event, Date.now()]);
      }]);
    });
    await withControlledGatewayAlarms(gateway, async () => {
      for (let i=1;i<=2;i++) { await send(gateway, "gap-"+i, channel.channelId); await remove(i); }
      expect(await page(0)).toMatchObject({ kind: "gap", nextCursor: 2,
        gap: { throughCursor: 2, missed: [{ channelId: channel.channelId, messageCount: 2 }] } });
      await send(gateway, "gap-3", channel.channelId);
      await remove(3);
      // Even ACKing the newer reply must leave the third, unreported loss.
      const repeated = await page(0);
      expect(repeated).toMatchObject({ kind: "gap", nextCursor: 2,
        gap: { throughCursor: 2, missed: [{ channelId: channel.channelId, messageCount: 2 }] } });
      await gateway.stub.acknowledge({ ...gateway.access, deviceId, deviceGeneration: device.deviceGeneration,
        throughCursor: repeated.nextCursor });
      expect(await page(2)).toMatchObject({ kind: "gap", nextCursor: 3,
        gap: { throughCursor: 3, missed: [{ channelId: channel.channelId, messageCount: 1 }] } });
      await gateway.stub.acknowledge({ ...gateway.access, deviceId, deviceGeneration: device.deviceGeneration, throughCursor: 3 });
      await runInDurableObject(gateway.stub, (_instance, state) => {
        expect(state.storage.sql.exec("SELECT 1 FROM history_gap_counts").toArray()).toHaveLength(0);
        assertLedger(state.storage.sql);
      });
    });
  });

  it.each(["events", "bytes", "events-with-expiry", "events-with-expired-queue"])("accepts user and Hermes writes at the channel %s cap", async cap => {
    const gateway = await enrollGateway(), deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Full" });
    const expired = cap === "events-with-expiry"
      ? await gateway.stub.createChannel({ ...gateway.access, displayName: "Expired elsewhere" }) : null;
    await withControlledGatewayAlarms(gateway, async () => {
      await send(gateway, "cap-template", channel.channelId);
      await runInDurableObject(gateway.stub, (_instance, state) => {
        const sql = state.storage.sql;
        sql.exec("DELETE FROM active_event_refs");
        if (cap !== "bytes") {
          sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<9999)
            INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
            SELECT 'old-'||x,created_at,event_type,channel_id,'old-'||x,direction,aad_version,key_version,nonce,ciphertext,expires_at,1,revision FROM n,app_events WHERE event_id=(SELECT event_id FROM app_events LIMIT 1)`);
        } else {
          for (let i=0;i<15;i++) sql.exec(`INSERT INTO outbound_requests
            SELECT ?,channel_id,fingerprint_hash,?,expires_at,fingerprint_key_version FROM outbound_requests WHERE request_id='cap-template'`,
            'padding-'+i, 'x'.repeat(1024*1024));
          const before = sql.exec<{ bytes: number }>("SELECT bytes FROM retained_usage WHERE channel_id=?", channel.channelId).one().bytes;
          const old = sql.exec<{ result_json: string }>("SELECT result_json FROM outbound_requests WHERE request_id='padding-0'").one().result_json;
          sql.exec("UPDATE outbound_requests SET result_json=? WHERE request_id='padding-0'",
            'x'.repeat(old.length+MAX_CHANNEL_RETAINED_BYTES-before));
        }
        if (cap === "events-with-expired-queue") {
          sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<64)
            INSERT INTO inbound_queue(buffer_id,channel_id,client_message_id,aad_version,direction,key_version,nonce,ciphertext,expires_at,created_at,revision)
            SELECT 'expired-queue-'||x,?,'expired-queue-'||x,2,'app_to_hermes',1,zeroblob(12),zeroblob(16),?,?,1 FROM n`,
            channel.channelId, Date.now()-1, Date.now()-1000);
        }
        if (expired !== null) sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<500)
          INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
          SELECT 'expired-'||x,created_at,event_type,?,'expired-'||x,direction,aad_version,key_version,nonce,ciphertext,?,0,revision FROM n,app_events WHERE event_id=(SELECT event_id FROM app_events LIMIT 1)`,
          expired.channelId, Date.now()-1);
      });
      await expect(gateway.stub.submitUserMessage({ ...gateway.access, channelId: channel.channelId,
        clientMessageId: "new-user", text: "new user message" })).resolves.toMatchObject({ channelId: channel.channelId });
      await expect(send(gateway, "new-hermes", channel.channelId)).resolves.toMatchObject({ success: true });
      await runInDurableObject(gateway.stub, (_instance, state) => {
        const sql = state.storage.sql;
        expect(sql.exec("SELECT COUNT(*) AS n FROM app_events WHERE channel_id=?", channel.channelId).one().n).toBeLessThanOrEqual(10000);
        expect(sql.exec("SELECT bytes FROM retained_usage WHERE channel_id=?", channel.channelId).one().bytes).toBeLessThanOrEqual(MAX_CHANNEL_RETAINED_BYTES);
        const events = sql.exec("SELECT COUNT(*) AS n FROM app_events").one().n;
        expect(sql.exec("SELECT events FROM retained_totals").one().events).toBe(events);
        assertLedger(sql);
      });
    });
  }, 30000);

  it("evicts delivered history, then inactive-only history, then oldest remaining; preserves dispatch refs", async () => {
    const gateway = await enrollGateway(), active = crypto.randomUUID(), inactive = crypto.randomUUID();
    for (const deviceId of [active, inactive]) await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Priority" });
    await withControlledGatewayAlarms(gateway, async () => {
      await send(gateway, "protected-dispatch", channel.channelId);
      await runInDurableObject(gateway.stub, (_instance, state) => {
        const sql = state.storage.sql;
        sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<9999)
          INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
          SELECT 'old-'||x,created_at,event_type,channel_id,'old-'||x,direction,aad_version,key_version,nonce,ciphertext,expires_at,2,revision FROM n,app_events WHERE event_id=(SELECT event_id FROM app_events LIMIT 1)`);
        sql.exec(`INSERT INTO event_recipients(event_sequence,device_id,acknowledged,device_generation,capability_revision_at_event,responsibility)
          SELECT e.sequence,d.device_id,CASE WHEN e.sequence=4000 OR (e.sequence=3000 AND d.device_id=?) THEN 1 ELSE 0 END,
            d.device_generation,0,'fallback_only' FROM app_events e CROSS JOIN devices d WHERE e.sequence>1`, active);
        sql.exec("UPDATE devices SET expires_at=? WHERE device_id=?", Date.now() + DEVICE_RETENTION_MS - 15*86400000, inactive);
      });
      // This case pins the exact order after discovery. Cold writes using
      // reserve and bounded discovery are covered by the socket pressure tests.
      await runInDurableObject(gateway.stub,(instance,_state)=> {
        const cleanup=Reflect.apply(Reflect.get(instance,"cleanup"),instance,[]) as RetentionCleanup;
        for (let page=0;page<60;page++) withCleanupBudget(()=>Reflect.apply(Reflect.get(cleanup,"prepareEvents"),cleanup,[channel.channelId,Date.now()]));
      });
      for (const [id, removed] of [["new-one", 4000], ["new-two", 3000], ["new-three", 2]] as const) {
        await expect(send(gateway, id, channel.channelId)).resolves.toMatchObject({ success: true });
        await runInDurableObject(gateway.stub, (_instance, state) => {
          expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM app_events WHERE sequence=?", removed).one().n).toBe(0);
          expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM app_events WHERE sequence=1").one().n).toBe(1);
          assertLedger(state.storage.sql);
        });
      }
    });
  }, 60000);

  it("keeps a device active when it refreshes its push token", async () => {
    const gateway = await enrollGateway(), deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Seen" });
    await withControlledGatewayAlarms(gateway, async alarm => {
      await send(gateway, "still-owed", channel.channelId);
      await runInDurableObject(gateway.stub, (_instance, state) => {
        state.storage.sql.exec("UPDATE devices SET expires_at=? WHERE device_id=?", Date.now()+DEVICE_RETENTION_MS-15*86400000, deviceId);
        state.storage.sql.exec("UPDATE retention_cleanup SET due=0");
      });
      await gateway.stub.registerPushToken({ ...gateway.access, deviceId, provider: "fcm", token: testFid });
      await runInDurableObject(gateway.stub, () => alarm());
      expect((await gateway.stub.getStatus(gateway.access)).retainedEventCount).toBe(1);
    });
  });

  it.each(["invalid", "superseded"])("backfills 5700 push jobs and drains %s jobs in bounded batches", async mode => {
    const gateway = await enrollGateway(), deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Push backlog" });
    const other = await gateway.stub.createChannel({ ...gateway.access, displayName: "Other push" });
    await withControlledGatewayAlarms(gateway, async alarm => {
      await send(gateway, "push-template", channel.channelId);
      await runInDurableObject(gateway.stub, (_instance, state) => {
        const sql = state.storage.sql;
        sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<5699)
          INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
          SELECT 'push-'||x,created_at,event_type,channel_id,'push-'||x,direction,aad_version,key_version,nonce,ciphertext,expires_at,1,revision FROM n,app_events WHERE event_id=(SELECT event_id FROM app_events LIMIT 1)`);
        sql.exec(`INSERT INTO event_recipients(event_sequence,device_id,acknowledged,device_generation,capability_revision_at_event,responsibility)
          SELECT e.sequence,d.device_id,0,d.device_generation,0,'fallback_only' FROM app_events e CROSS JOIN devices d WHERE e.sequence>1`);
      });
      await runInDurableObject(gateway.stub, instance => {
        instance.testSetFcmSender({ send: async () => ({ outcome: "configuration", ioSettlement: "settled" }) });
      });
      await gateway.stub.registerPushToken({ ...gateway.access, deviceId, provider: "fcm", token: testFid });
      await runInDurableObject(gateway.stub, (_instance, state) => {
        expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM push_deliveries").one().n).toBe(200);
        assertLedger(state.storage.sql);
      });
      await expect(send(gateway, "during-backfill", other.channelId)).resolves.toMatchObject({ success: true });
      for (let i=0;i<30;i++) await runInDurableObject(gateway.stub, () => alarm());
      await runInDurableObject(gateway.stub, (_instance, state) => {
        expect(state.storage.sql.exec(`SELECT COUNT(*) AS n FROM push_deliveries p JOIN app_events e ON e.sequence=p.event_sequence WHERE e.channel_id=?`, channel.channelId).one().n).toBe(5700);
        expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM retention_push_backfills").one().n).toBe(0);
        assertLedger(state.storage.sql);
      });
      if (mode === "superseded") {
        await runInDurableObject(gateway.stub, (_instance, state) => {
          state.storage.sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<9999)
            INSERT INTO outbound_requests
            SELECT 'receipt-'||x,channel_id,fingerprint_hash,result_json,expires_at,fingerprint_key_version
            FROM n,outbound_requests WHERE request_id='push-template'`);
        });
        await expect(send(gateway, "newest-push", channel.channelId)).resolves.toMatchObject({ success: true });
        await runInDurableObject(gateway.stub, (_instance, state) => {
          const remaining = state.storage.sql.exec(`SELECT COUNT(*) AS n FROM push_deliveries p JOIN app_events e ON e.sequence=p.event_sequence WHERE e.channel_id=?`, channel.channelId).one().n;
          expect(remaining).toBeGreaterThanOrEqual(5501);
          expect(remaining).toBeLessThanOrEqual(5701);
          assertLedger(state.storage.sql);
        });
        await expect(send(gateway, "other-during-push-cleanup", other.channelId)).resolves.toMatchObject({ success: true });
        for (let i=0;i<30;i++) await runInDurableObject(gateway.stub, () => alarm());
        await runInDurableObject(gateway.stub, (_instance, state) => {
          expect(state.storage.sql.exec(`SELECT COUNT(*) AS n FROM push_deliveries p JOIN app_events e ON e.sequence=p.event_sequence WHERE e.channel_id=?`, channel.channelId).one().n).toBe(1);
          assertLedger(state.storage.sql);
        });
        return;
      }
      await runInDurableObject(gateway.stub, (instance, state) => {
        instance.testSetFcmSender({ send: async () => ({ outcome: "permanent_invalid_target", ioSettlement: "settled" }) });
        state.storage.sql.exec("UPDATE push_provider_admission SET not_before=0");
        state.storage.sql.exec("UPDATE push_deliveries SET next_attempt_at=0,lease_id=NULL,lease_until=0");
      });
      await runInDurableObject(gateway.stub, () => alarm());
      await runInDurableObject(gateway.stub, (_instance, state) => {
        expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM device_push_registrations").one().n).toBe(0);
        expect(state.storage.sql.exec("SELECT failed_rows FROM push_terminal_failure_state").one().failed_rows).toBe(5701);
      });
      for (let i=0;i<30;i++) await runInDurableObject(gateway.stub, () => alarm());
      await runInDurableObject(gateway.stub, (_instance, state) => {
        expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM push_deliveries").one().n).toBe(0);
        assertLedger(state.storage.sql);
      });

    });
  }, 60000);

  it("upgrades the old 2000-wake evidence bound without losing rows or ledger charges", async () => {
    const gateway = await enrollGateway(), deviceId = crypto.randomUUID();
    const device = await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    await runInDurableObject(gateway.stub, (instance, state) => {
      const sql = state.storage.sql;
      sql.exec("INSERT INTO push_terminal_failure_state VALUES(?,?,1,3,?,NULL,NULL)", deviceId, device.deviceGeneration, Date.now());
      const rows = sql.exec("SELECT * FROM push_terminal_failure_state").toArray();
      const definition = sql.exec<{ sql: string }>("SELECT sql FROM sqlite_master WHERE name='push_terminal_failure_state'").one().sql;
      const triggers = sql.exec<{ name: string; sql: string }>("SELECT name,sql FROM sqlite_master WHERE type='trigger' AND tbl_name='push_terminal_failure_state'").toArray();
      for (const trigger of triggers) sql.exec(`DROP TRIGGER "${trigger.name}"`);
      sql.exec("ALTER TABLE push_terminal_failure_state RENAME TO fixture_current_failure_bound");
      sql.exec(definition.replace("failed_rows <= 100000", "failed_rows <= 2000"));
      sql.exec("INSERT INTO push_terminal_failure_state SELECT * FROM fixture_current_failure_bound");
      sql.exec("DROP TABLE fixture_current_failure_bound");
      for (const trigger of triggers) sql.exec(trigger.sql);
      downgradeRetentionCleanupFixture(sql);
      instance.testRunMigrations();
      expect(sql.exec("SELECT * FROM push_terminal_failure_state").toArray()).toEqual(rows);
      assertLedger(sql);
      sql.exec("UPDATE push_terminal_failure_state SET failed_rows=5700");
      expect(() => sql.exec("UPDATE push_terminal_failure_state SET failed_rows=100001")).toThrow();
      assertLedger(sql);
    });
  });

});
