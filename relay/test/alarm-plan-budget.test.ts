// SPDX-License-Identifier: MIT
import { seedLegacyDevice } from "./legacy-cloud-fixture";
import { runInDurableObject } from "cloudflare:test";
import { expect, it, vi } from "vitest";
import { withCleanupBudget } from "../src/retention-cleanup";
import { enrollGateway, qualifyMediaGateway, withControlledGatewayAlarms } from "./helpers";
import { captureQueries, seedAlarmHistory } from "./alarm-plan-budget-fixture";

it("bounds every alarm query and idle purge on a large channel", async () => {
  const gateway = await enrollGateway();
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Alarm budget" });
  for (let i = 0; i < 3; i++) await seedLegacyDevice(gateway);
  await qualifyMediaGateway(gateway);
  await withControlledGatewayAlarms(gateway, async () => {
    await runInDurableObject(gateway.stub, (instance, state) => {
      const sql = state.storage.sql, now = Date.now();
      sql.exec(`INSERT INTO device_push_registrations
        (device_id,provider,token_nonce,token_ciphertext,token_revision)
        SELECT device_id,'fcm',zeroblob(12),zeroblob(16),1 FROM devices`);
      seedAlarmHistory(sql, channel.channelId, now);
      const meta = instance["meta"]()!;
      sql.exec("UPDATE media_object_writes SET qualification_id=?,lifecycle_revision=?",
        instance["mediaQualification"](meta)!.qualificationId, meta.revision);
      // Install any lazy guards before measuring the serving queries.
      instance["projectAlarmPlan"](now);
      const projected = captureQueries(sql, () => instance["projectAlarmPlan"](now));
      (Reflect.get(globalThis, "__console") as Console ?? console).warn("ALARM_QUERY_READS " + JSON.stringify({ rows: projected.rows, queries: projected.queries }));
      // Existing push pages have a fixed 80-row limit. This budget includes
      // those pages and the bounded device/media inventories, not history.
      const purge = captureQueries(sql, () => {
        instance["alarmMutationDepth"]++;
        try { withCleanupBudget(() => instance["purgeExpiredRows"](now)); }
        finally { instance["alarmMutationDepth"]--; }
      });
      (Reflect.get(globalThis, "__console") as Console ?? console).warn("PURGE_QUERY_READS " + JSON.stringify({ rows: purge.rows, queries: purge.queries }));
      sql.exec("UPDATE push_deliveries SET lease_id='lease',lease_until=?", now + 60_000);
      sql.exec("UPDATE push_deliveries SET lease_until=? WHERE event_sequence=2000", now - 1);
      const leased = captureQueries(sql, () => instance["projectAlarmPlan"](now));
      (Reflect.get(globalThis, "__console") as Console ?? console).warn("ALARM_LEASED_READS " + JSON.stringify({ rows: leased.rows, queries: leased.queries }));
      sql.exec("DELETE FROM push_deliveries WHERE event_sequence>3");
      const quietPush = captureQueries(sql, () => instance["projectAlarmPlan"](now));
      (Reflect.get(globalThis, "__console") as Console ?? console).warn("ALARM_SMALL_PUSH_READS " + JSON.stringify({ rows: quietPush.rows, queries: quietPush.queries }));
      expect(projected.rows, "alarm projection rows read").toBeLessThanOrEqual(150);
      expect(purge.rows, "idle purge rows read").toBeLessThanOrEqual(50);
      expect(leased.rows, "projection with full lease pages").toBeLessThanOrEqual(250);
      expect(quietPush.rows, "projection with three push jobs").toBeLessThanOrEqual(50);
    });
  });
});

it("keeps the complete alarm plan equal to the old queries on seeded random states", async () => {
  const gateway = await enrollGateway();
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Alarm equivalence" });
  for (let i = 0; i < 3; i++) await seedLegacyDevice(gateway);
  await qualifyMediaGateway(gateway);
  await withControlledGatewayAlarms(gateway, async () => {
    await runInDurableObject(gateway.stub, (instance, state) => {
      const sql = state.storage.sql, now = Date.now();
      const clock = vi.spyOn(Date, "now").mockReturnValue(now);
      const exec = sql.exec;
      let seed = 0x7a31b;
      const random = () => { seed ^= seed << 13; seed ^= seed >>> 17; seed ^= seed << 5; return seed >>> 0; };
      const oldProgression = `SELECT object.* FROM media_objects AS object
        JOIN media_actions AS action ON action.media_action_id=object.media_action_id
        WHERE object.state!='FENCED'
          AND (action.state IN ('cleanup_pending','cancel_pending') OR object.expires_at<=?)`;
      try {
        seedAlarmHistory(sql, channel.channelId, now, 24, 12);
        const meta = instance["meta"]()!;
        const qualification = instance["mediaQualification"](meta)!;
        sql.exec("UPDATE media_object_writes SET qualification_id=?,lifecycle_revision=?", qualification.qualificationId, meta.revision);
        sql.exec(`INSERT INTO media_object_writes
          (write_id,media_id,r2_key,write_kind,state,condition_etag,result_etag,result_size,writer_may_exist,
           qualification_id,lifecycle_revision,object_revision,created_at,settled_at)
          SELECT 'terminal-'||media_id,media_id,r2_key,'TERMINAL_MARKER','SETTLED','payload','terminal',24,0,?,?,1,?,?
          FROM media_objects`, qualification.qualificationId, meta.revision, now, now);
        const families = ["messages", "inbound_queue", "app_events", "user_submissions", "app_prompts",
          "app_prompt_answers", "app_control_actions", "outbound_requests", "push_dispatches", "push_deliveries", "devices"];
        const fences = new Set<number | null>(), deletes = new Set<number | null>();
        for (let trial = 0; trial < 60; trial++) {
          const salt = random() % 10000;
          for (const table of families) sql.exec(`UPDATE ${table} SET expires_at=?+(rowid*? % 10001)-5000`, now, salt);
          sql.exec(`UPDATE devices SET revoked_at=CASE WHEN (rowid+?)%4=0 THEN ? END`, salt, now);
          sql.exec("DELETE FROM device_push_registrations");
          sql.exec(`INSERT INTO device_push_registrations(device_id,provider,token_nonce,token_ciphertext,token_revision)
            SELECT device_id,CASE WHEN (rowid+?)%2=0 THEN 'fcm' ELSE 'apns' END,zeroblob(12),zeroblob(16),1
            FROM devices WHERE (rowid+?)%3!=0`, salt, salt);
          sql.exec(`UPDATE push_deliveries SET lease_id=CASE WHEN (rowid+?)%3!=0 THEN 'lease' END,
            lease_until=?+(rowid*? % 10001)-5000,next_attempt_at=?+(rowid*? % 10001)-5000`, salt, now, salt, now, random() % 10000);
          sql.exec(`UPDATE app_prompts SET snapshot_expires_at=?+(rowid*? % 10001)-5000,
            key_version=CASE WHEN (rowid+?)%2=0 THEN 1 END,
            nonce=CASE WHEN (rowid+?)%2=0 THEN zeroblob(12) END,
            ciphertext=CASE WHEN (rowid+?)%2=0 THEN zeroblob(16) END`, now, salt, salt, salt, salt);
          sql.exec(`UPDATE media_actions SET created_at=?-(rowid*? % 60001),state=CASE (rowid+?)%4
            WHEN 0 THEN 'cancel_pending' WHEN 1 THEN 'cleanup_pending' WHEN 2 THEN 'committed' ELSE 'outcome_unknown' END`, now, salt, salt);
          sql.exec(`UPDATE media_objects SET state=CASE (rowid+?)%5 WHEN 0 THEN 'FENCED'
            WHEN 1 THEN 'PREPARING' WHEN 2 THEN 'READY_UNREFERENCED' WHEN 3 THEN 'READY_REFERENCED' ELSE 'DELETE_PENDING' END,
            expires_at=?+(rowid*? % 10001)-5000,revision=2,r2_etag='terminal'`, salt, now, salt);
          if (trial === 0) sql.exec("UPDATE media_objects SET state='FENCED'");
          if (trial === 1) {
            sql.exec("UPDATE media_objects SET state='READY_REFERENCED',expires_at=?", now + 60_000);
            sql.exec("UPDATE media_actions SET state='committed'");
          }
          // Invalid and unknown chains must still block deletion. Every fourth
          // state is fully settled so the deletion family is exercised too.
          sql.exec(`UPDATE media_object_writes SET state=CASE WHEN (rowid+?)%13=0 THEN 'WRITE_UNKNOWN' ELSE 'SETTLED' END`, trial % 4 === 0 ? 1000000 : salt);
          if (trial % 4 === 0) sql.exec("UPDATE media_object_writes SET state='SETTLED'");
          sql.exec("DELETE FROM media_object_writes WHERE write_id='orphan'");
          if (trial % 5 === 0) sql.exec(`INSERT INTO media_object_writes
            (write_id,media_id,r2_key,write_kind,state,writer_may_exist,qualification_id,lifecycle_revision,object_revision,created_at)
            VALUES ('orphan','missing','orphan','HEAD','PREPARED',0,?,?,1,?)`, qualification.qualificationId, meta.revision, now);
          instance["mediaRetries"].clear();
          // Give different eligible objects different waits. Reordering the
          // index probes must still choose the same earliest retry.
          for (const row of sql.exec<{ media_id: string; r2_key: string }>("SELECT media_id,r2_key FROM media_objects").toArray()) {
            for (const family of ["mediaFence", "mediaDelete"] as const) {
              if (random() % 2 === 0) instance["mediaRetries"].set(instance["mediaRetryKey"](family, row.media_id, row.r2_key), {
                signature: instance["mediaProgressSignature"](row.media_id, row.r2_key), delay: 2000, nextAt: now + 2000 + random() % 5000,
              });
            }
          }
          sql.exec = function<R extends Record<string, SqlStorageValue>>(query: string, ...values: SqlStorageValue[]) {
            if (query.includes("SELECT object.* FROM media_objects AS object") && query.includes("UNION")) {
              return exec.call(sql, oldProgression, values[0]!) as SqlStorageCursor<R>;
            }
            return exec.call(sql, query.replace(" INDEXED BY media_actions_unbound_created", ""), ...values) as SqlStorageCursor<R>;
          };
          const candidates = instance["settledMediaCandidates"];
          // The old projection checked the whole inventory before looking for
          // candidates. Keep that independent guard in the reference path.
          instance["settledMediaCandidates"] = () => instance["hasOrphanMediaWrite"]() ? [] : candidates.call(instance);
          let old;
          try { old = instance["projectAlarmPlan"](now); }
          finally { sql.exec = exec; instance["settledMediaCandidates"] = candidates; }
          const current = instance["projectAlarmPlan"](now);
          expect(current, `random alarm fixture ${trial}`).toEqual(old);
          fences.add(current.mediaFence.due); deletes.add(current.mediaDelete.due);
        }
        expect(fences.has(null)).toBe(true);
        expect(fences.has(now + 1000)).toBe(true);
        expect(deletes.has(null)).toBe(true);
        expect(deletes.has(now + 1000)).toBe(true);
      } finally { sql.exec = exec; clock.mockRestore(); }
    });
  });
});

it("adds the alarm indexes to existing schema 18 atomically and idempotently", async () => {
  const gateway = await enrollGateway();
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Index upgrade" });
  for (let i = 0; i < 3; i++) await seedLegacyDevice(gateway);
  await withControlledGatewayAlarms(gateway, async () => {
    await runInDurableObject(gateway.stub, async (instance, state) => {
      const sql = state.storage.sql, exec = sql.exec, now = Date.now();
      seedAlarmHistory(sql, channel.channelId, now, 24, 3);
      instance["commitAlarmMutation"](() => {});
      await instance["settleAlarmReconciliation"]();
      const alarm = await state.storage.getAlarm();
      const plan = instance["projectAlarmPlan"](now);
      const indexes = ["media_actions_pending_cleanup", "media_objects_fenced", "media_writes_settled_terminal"];
      const head = () => sql.exec("SELECT MAX(version) AS version FROM _sql_schema_migrations").one().version;
      expect(head()).toBe(19);
      for (const index of indexes) sql.exec(`DROP INDEX IF EXISTS ${index}`);
      const before = sql.exec("SELECT * FROM retained_totals").toArray();
      sql.exec = function<R extends Record<string, SqlStorageValue>>(query: string, ...values: SqlStorageValue[]) {
        if (query.startsWith("CREATE INDEX IF NOT EXISTS media_objects_fenced")) throw new Error("test_alarm_index_rollback");
        return exec.call(sql, query, ...values) as SqlStorageCursor<R>;
      };
      try { expect(() => instance.testRunMigrations()).toThrow("test_alarm_index_rollback"); }
      finally { sql.exec = exec; }
      expect(sql.exec("SELECT name FROM sqlite_master WHERE name='media_actions_pending_cleanup'").toArray()).toEqual([]);
      for (let pass = 0; pass < 2; pass++) {
        instance.testRunMigrations();
        expect(head()).toBe(19);
        expect(sql.exec("SELECT version FROM retention_cleanup").one().version).toBe(2);
        expect(sql.exec("SELECT * FROM retained_totals").toArray()).toEqual(before);
        expect(instance["projectAlarmPlan"](now)).toEqual(plan);
        expect(await state.storage.getAlarm()).toBe(alarm);
        for (const index of indexes) expect(sql.exec("SELECT name FROM sqlite_master WHERE type='index' AND name=?", index).toArray()).toHaveLength(1);
      }
    });
  });
});
