// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import { expect,it } from "vitest";
import { RetentionPushCounts } from "../src/retention-push-counts";
import { downgradePushCountsFixture } from "./retained-history-legacy-fixture";
import { withControlledGatewayAlarms } from "./helpers";
import { fillEvents,loadGateway } from "./retention-adversarial-fixture";
import { measureRows } from "./retention-incident-fixture";

type Meter={rows:number;written:number;kvReads:number;kvWrites:number;kvCalls:number};
export function pushCounterLoadTests(check:(operation:string,meter:Meter,bound?:number)=>void):void {
  it("measures a full 100000-job legacy counter upgrade, including mid-upgrade invalid target",async()=>{
    const load=await loadGateway(),{gateway,devices}=load;
    await withControlledGatewayAlarms(gateway,async alarm=>{
      await runInDurableObject(gateway.stub,async(instance,state)=>{
        const sql=state.storage.sql,now=Date.now(),device=devices[0]!.deviceId;
        fillEvents(sql,load,100000,1);
        sql.exec(`INSERT INTO push_deliveries(event_sequence,device_id,next_attempt_at,expires_at,target_revision)
          SELECT event_sequence,device_id,?,?,1 FROM event_recipients`,now,now+86400000);
        await instance.registerPushToken({...gateway.access,deviceId:device,provider:"fcm",token:"c".repeat(32)});
        downgradePushCountsFixture(sql);
        const started=performance.now();
        const upgrade=await measureRows(sql,async()=>instance.testRunMigrations(),state.storage.kv);
        const elapsedMs=performance.now()-started;
        check("push-count-legacy-upgrade",upgrade);
        expect(elapsedMs).toBeLessThan(1000);
        const counts=new RetentionPushCounts(sql);
        expect(sql.exec("SELECT cursor FROM retention_push_counts WHERE device_id=''").one().cursor).toBe(80);
        expect(counts.exact(device)).toBeNull();
        instance.testSetFcmSender({send:async()=>({outcome:"permanent_invalid_target",ioSettlement:"settled",messageDispatched:true})});
        check("push-count-legacy-invalid-alarm",await measureRows(sql,()=>alarm(),state.storage.kv));
        expect(sql.exec("SELECT COUNT(*) AS n FROM push_terminal_failure_state").one().n).toBe(0);
        expect(sql.exec("SELECT COUNT(*) AS n FROM push_deliveries").one().n).toBe(100000);
        expect(sql.exec("SELECT COUNT(*) AS n FROM device_push_registrations").one().n).toBe(1);
        expect(sql.exec("SELECT cursor FROM retention_push_counts WHERE device_id=''").one().cursor).toBe(160);
        // Exercise the bounded small-device fallback in the measured source walk.
        check("push-count-legacy-small-fallback",await measureRows(sql,async()=>{expect(counts.exact(devices[1]!.deviceId)).toBe(0);},state.storage.kv),100);
        let pages=0,max:Meter={rows:0,written:0,kvReads:0,kvWrites:0,kvCalls:0},totalReads=upgrade.rows+upgrade.kvReads;
        while(counts.pending()) {
          const page=await measureRows(sql,async()=>state.storage.transactionSync(()=>counts.advance()),state.storage.kv);
          expect(page.rows+page.kvReads).toBeLessThanOrEqual(2000);
          if(page.rows+page.kvReads>max.rows+max.kvReads) max=page;
          totalReads+=page.rows+page.kvReads;
          expect(++pages).toBeLessThanOrEqual(1250);
        }
        check("push-count-legacy-page-max",max,2000);
        expect(counts.exact(device)).toBe(100000);
        sql.exec("UPDATE push_deliveries SET next_attempt_at=0 WHERE event_sequence IN (SELECT event_sequence FROM push_deliveries LIMIT 80)");
        check("push-count-legacy-finished-invalid-alarm",await measureRows(sql,()=>alarm(),state.storage.kv));
        expect(sql.exec("SELECT failed_rows FROM push_terminal_failure_state").one().failed_rows).toBe(100000);
        expect(counts.exact(device)).toBe(sql.exec("SELECT COUNT(*) AS n FROM push_deliveries WHERE device_id=?",device).one().n);
        (Reflect.get(globalThis,"__console") as Console ?? console).warn("RETENTION_PUSH_COUNT_UPGRADE "+JSON.stringify({jobs:100000,initialPageRows:80,alarmPageRows:80,remainingPages:pages,maxPageReads:max.rows+max.kvReads,totalReads,elapsedMs}));
      });
    });
  },120000);
}
