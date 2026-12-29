// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import { expect,it } from "vitest";
import { withControlledGatewayAlarms } from "./helpers";
import { fillEvents,loadGateway } from "./retention-adversarial-fixture";
import { measureRows } from "./retention-incident-fixture";

type Meter={rows:number;written:number;kvReads:number;kvWrites:number;kvCalls:number};
export function pushOutcomeLoadTests(check:(operation:string,meter:Meter,bound?:number)=>void):void {
  it("measures real push retry, stale-snapshot refresh and successful cleanup",async()=>{
    const load=await loadGateway(),{gateway,devices}=load;
    await withControlledGatewayAlarms(gateway,async alarm=>{
      await runInDurableObject(gateway.stub,async(instance,state)=>{
        const sql=state.storage.sql,device=devices[0]!;
        fillEvents(sql,load,1,1);
        await instance.registerPushToken({...gateway.access,deviceId:device.deviceId,provider:"fcm",token:"c".repeat(32)});
        instance.testSetFcmSender({send:async()=>({outcome:"transient",ioSettlement:"settled",messageDispatched:true})});
        check("push-job-retry-alarm",await measureRows(sql,()=>alarm(),state.storage.kv));
        expect(sql.exec("SELECT attempt_count FROM push_deliveries").one().attempt_count).toBe(1);
        sql.exec("UPDATE push_deliveries SET next_attempt_at=?",Date.now()-1);
        instance.testSetFcmSender({send:async()=>{
          // A concurrent admitted device mutation invalidates the snapshot;
          // the old result must release its lease without removing the job.
          sql.exec("UPDATE devices SET revision=revision+1 WHERE device_id=?",device.deviceId);
          return {outcome:"success",ioSettlement:"settled",messageDispatched:true};
        }});
        check("push-stale-snapshot-alarm",await measureRows(sql,()=>alarm(),state.storage.kv));
        expect(sql.exec("SELECT COUNT(*) AS n FROM push_deliveries").one().n).toBe(1);
        sql.exec("UPDATE push_deliveries SET next_attempt_at=?",Date.now()-1);
        instance.testSetFcmSender({send:async()=>({outcome:"success",ioSettlement:"settled",messageDispatched:true})});
        check("push-success-alarm",await measureRows(sql,()=>alarm(),state.storage.kv));
        expect(sql.exec("SELECT COUNT(*) AS n FROM push_deliveries").one().n).toBe(0);
      });
    });
  });

  it("invalid push target cleanup cannot count a 100000-job device backlog",async()=>{
    const load=await loadGateway(),{gateway,devices}=load;
    await withControlledGatewayAlarms(gateway,async alarm=>{
      await runInDurableObject(gateway.stub,async(instance,state)=>{
        const sql=state.storage.sql,now=Date.now();
        fillEvents(sql,load,100000,1);
        sql.exec(`INSERT INTO push_deliveries(event_sequence,device_id,next_attempt_at,expires_at,target_revision)
          SELECT event_sequence,device_id,?,?,1 FROM event_recipients`,now,now+86400000);
        instance.testSetFcmSender({send:async()=>({outcome:"permanent_invalid_target",ioSettlement:"settled",messageDispatched:true})});
        await instance.registerPushToken({...gateway.access,deviceId:devices[0]!.deviceId,provider:"fcm",token:"c".repeat(32)});
        check("push-invalid-target-alarm",await measureRows(sql,()=>alarm(),state.storage.kv));
        expect(sql.exec("SELECT failed_rows FROM push_terminal_failure_state").one().failed_rows).toBe(100000);
      });
    });
  },120000);
}
