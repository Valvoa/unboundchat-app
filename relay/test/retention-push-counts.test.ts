// SPDX-License-Identifier: MIT
import { capturedRetentionQueries } from "./retention-query-plans";
import { pushCounterLoadTests } from "./retention-adversarial-counters";
import { evictDurableObject, runInDurableObject } from "cloudflare:test";
import { afterAll,expect,it } from "vitest";
import { loadGateway,fillEvents,privateCall } from "./retention-adversarial-fixture";
import { withControlledGatewayAlarms } from "./helpers";
import { RetentionPushCounts } from "../src/retention-push-counts";
import { downgradePushCountsFixture } from "./retained-history-legacy-fixture";
import { measureRows } from "./retention-incident-fixture";
import { snapshot,assertLedgerAndLinks } from "./retention-invariant-fixture";

it("keeps push counts exact for insert, update, delete and transaction rollback",async()=>{
  const load=await loadGateway(),{gateway,devices}=load;
  await withControlledGatewayAlarms(gateway,async()=>{
    await runInDurableObject(gateway.stub,(_instance,state)=>{
      const sql=state.storage.sql,now=Date.now(),first=devices[0]!.deviceId,second=devices[1]!.deviceId;
      expect(sql.exec("SELECT name FROM sqlite_master WHERE name='retention_push_counts'").toArray()).toHaveLength(1);
      fillEvents(sql,load,4,1);
      const counts=()=>sql.exec("SELECT device_id,delivery_count,cursor FROM retention_push_counts ORDER BY device_id").toArray();
      const check=()=>{
        const expected=sql.exec("SELECT device_id,COUNT(*) AS delivery_count,NULL AS cursor FROM push_deliveries GROUP BY device_id ORDER BY device_id").toArray();
        expect(counts().filter(row=>row.device_id!=="")).toEqual(expected);
        assertLedgerAndLinks(snapshot(sql));
      };
      sql.exec(`INSERT INTO push_deliveries(event_sequence,device_id,next_attempt_at,expires_at,target_revision)
        SELECT sequence,?,?,?,1 FROM app_events`,first,now,now+86400000);
      check();
      sql.exec("UPDATE push_deliveries SET device_id=? WHERE event_sequence=1",second);check();
      sql.exec("UPDATE push_deliveries SET target_revision=2,lease_id='held',lease_until=? WHERE event_sequence=2",now+60000);check();
      sql.exec("INSERT INTO push_deliveries(event_sequence,device_id,next_attempt_at,expires_at,target_revision) VALUES(2,?,?,?,3) ON CONFLICT(event_sequence,device_id) DO UPDATE SET target_revision=excluded.target_revision",first,now,now+86400000);check();
      const before=counts(),ledger=sql.exec("SELECT * FROM retained_totals").toArray();
      expect(()=>state.storage.transactionSync(()=>{
        sql.exec("UPDATE push_deliveries SET device_id=? WHERE event_sequence=2",second);
        sql.exec("DELETE FROM push_deliveries WHERE event_sequence=1");
        sql.exec("INSERT INTO push_deliveries(event_sequence,device_id,next_attempt_at,expires_at,target_revision) VALUES(1,?,?,?,1)",first,now,now+86400000);
        throw new Error("counter_rollback_probe");
      })).toThrow("counter_rollback_probe");
      expect(counts()).toEqual(before);expect(sql.exec("SELECT * FROM retained_totals").toArray()).toEqual(ledger);check();
      sql.exec("DELETE FROM push_deliveries WHERE device_id=?",first);check();
      sql.exec("DELETE FROM push_deliveries");check();
    });
  });
});

it("legacy pages resume after eviction and keep exact small-device fallback and rollback",async()=>{
  const load=await loadGateway(),{gateway,devices}=load;
  const cursor=await withControlledGatewayAlarms(gateway,async()=>{
    const cursor=await runInDurableObject(gateway.stub,async(instance,state)=>{
      const sql=state.storage.sql,now=Date.now();
      fillEvents(sql,load,241,1);
      sql.exec(`INSERT INTO push_deliveries(event_sequence,device_id,next_attempt_at,expires_at,target_revision)
        SELECT sequence,?,?,?,1 FROM app_events`,devices[0]!.deviceId,now,now+86400000);
      downgradePushCountsFixture(sql);
      const upgrade=await measureRows(sql,async()=>instance.testRunMigrations(),state.storage.kv);
      expect(upgrade.rows+upgrade.kvReads).toBeLessThanOrEqual(25000);
      const counts=new RetentionPushCounts(sql);
      expect(counts.pending()).toBe(true);expect(counts.exact(devices[0]!.deviceId)).toBeNull();
      sql.exec("INSERT INTO push_deliveries(event_sequence,device_id,next_attempt_at,expires_at,target_revision) VALUES(1,?,?,?,1)",devices[1]!.deviceId,now,now+86400000);
      expect(counts.exact(devices[1]!.deviceId)).toBe(1);
      // Both sides of the frontier change while initialization is incomplete.
      sql.exec("UPDATE push_deliveries SET device_id=? WHERE event_sequence IN (2,240)",devices[1]!.deviceId);
      sql.exec("DELETE FROM push_deliveries WHERE event_sequence IN (3,239)");
      const assertPrefix=()=>{
        const frontier=sql.exec<{cursor:number}>("SELECT cursor FROM retention_push_counts WHERE device_id=''").one().cursor;
        expect(sql.exec("SELECT device_id,delivery_count FROM retention_push_counts WHERE device_id!='' ORDER BY device_id").toArray()).toEqual(sql.exec("SELECT device_id,COUNT(*) AS delivery_count FROM push_deliveries WHERE rowid<=? GROUP BY device_id ORDER BY device_id",frontier).toArray());
      };
      assertPrefix();
      const before=sql.exec("SELECT * FROM retention_push_counts ORDER BY device_id").toArray();
      expect(()=>state.storage.transactionSync(()=>{counts.advance();throw new Error("page_rollback_probe");})).toThrow("page_rollback_probe");
      expect(sql.exec("SELECT * FROM retention_push_counts ORDER BY device_id").toArray()).toEqual(before);assertPrefix();
      return sql.exec<{cursor:number}>("SELECT cursor FROM retention_push_counts WHERE device_id=''").one().cursor;
    });
    expect(cursor).toBe(80);
    return cursor;
  });
  // The old guard cancels the physical alarm before eviction. Guard the new
  // instance too, before restoring its persisted continuation plan.
  await evictDurableObject(gateway.stub);
  await withControlledGatewayAlarms(gateway,async()=>{
    await runInDurableObject(gateway.stub,instance=>privateCall<Promise<void>>(instance,"scheduleNextAlarm"));
    await runInDurableObject(gateway.stub,async(_instance,state)=>{
      const sql=state.storage.sql,counts=new RetentionPushCounts(sql);
      expect(sql.exec("SELECT cursor FROM retention_push_counts WHERE device_id=''").one().cursor).toBe(cursor);
      let pages=0;
      while(counts.pending()) {
        const page=await measureRows(sql,async()=>state.storage.transactionSync(()=>counts.advance()),state.storage.kv);
        expect(page.rows+page.kvReads).toBeLessThanOrEqual(2000);expect(++pages).toBeLessThan(5);
      }
      expect(pages).toBe(3);
      for(const device of devices.slice(0,2)) expect(counts.exact(device.deviceId)).toBe(sql.exec("SELECT COUNT(*) AS n FROM push_deliveries WHERE device_id=?",device.deviceId).one().n);
      assertLedgerAndLinks(snapshot(sql));
    });
  });
});

// Use the same largest-size case in the focused checks and the full load walk.
pushCounterLoadTests((operation,meter,bound=25000)=>{
  console.warn("RETENTION_PUSH_COUNT_OPERATION "+JSON.stringify({operation,...meter,bound}));
  expect(meter.rows+meter.kvReads,operation+" actual SQL + KV reads").toBeLessThanOrEqual(bound);
});
afterAll(()=>console.warn("RETENTION_QUERY_REGISTRY_COUNTERS "+JSON.stringify([...capturedRetentionQueries].map(([statement,plan])=>({statement,plan})))));
