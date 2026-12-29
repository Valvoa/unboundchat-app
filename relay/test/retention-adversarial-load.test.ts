// SPDX-License-Identifier: MIT
import { pushCounterLoadTests } from "./retention-adversarial-counters";
import { mediaCleanupLoadTests } from "./retention-adversarial-media";
import { pushOutcomeLoadTests } from "./retention-adversarial-push";
import { branchLoadTests } from "./retention-adversarial-branches";
import { liveLoadTests } from "./retention-adversarial-live";
import { retentionInvariantWalk } from "./retention-invariant-walk";
import { capturedRetentionQueries } from "./retention-query-plans";
import { uncoveredStatements } from "./retention-source-coverage";
import { runInDurableObject } from "cloudflare:test";
import { afterAll,expect,it } from "vitest";
import { RetentionPressure } from "../src/retention-pressure";
import { fixedBaseV2Capabilities } from "../src/app-protocol";
import { connectHermes,withControlledGatewayAlarms } from "./helpers";
import { measureRows,measureGatewayRows } from "./retention-incident-fixture";
import { fillLossTree,fillEvents,fillReceipt,fillPressure,loadGateway,receipts,sequence,privateCall } from "./retention-adversarial-fixture";

// The real request/socket/alarm walk covers state transitions and failures as
// well as the large fixtures below. Keep the same invariant oracle.
retentionInvariantWalk(3,false);

type Measurement={operation:string;rows:number;written:number;kvReads:number;kvWrites:number;kvCalls:number;bound:number};
const measurements:Measurement[]=[];
function check(operation:string,m:Omit<Measurement,"operation"|"bound">,bound=25000):void {
  const row={operation,rows:m.rows,written:m.written,kvReads:m.kvReads,kvWrites:m.kvWrites,kvCalls:m.kvCalls,bound};
  measurements.push(row);
  console.warn("RETENTION_LOAD_OPERATION "+JSON.stringify(row));
  expect(m.rows+m.kvReads,operation+" actual SQL + KV reads").toBeLessThanOrEqual(bound);
}

it("old-schema gateways at every full channel and gateway cap",async()=>{
  const {preMigrationWalk}=await import("./retention-premigration-walk");
  await preMigrationWalk(160008,true,check);
},120000);
mediaCleanupLoadTests(check);
pushOutcomeLoadTests(check);
pushCounterLoadTests(check);
liveLoadTests(check);
branchLoadTests(check);

it("100000 active debts: real sends, wide ACK, device return/revoke/expiry, gap read and delete",async()=>{
  const load=await loadGateway(),{gateway,channels,devices}=load;
  await withControlledGatewayAlarms(gateway,async alarm=>{
    const socket=await connectHermes(gateway.gatewayId,gateway.secret);
    try {
      socket.send({type:"hello",platform:"relay",botId:""});await socket.next();
      await runInDurableObject(gateway.stub,(_instance,state)=>{
        // The shipped legacy blank generation keeps ID ownership and fits
        // ten debts per event under the real byte cap: one million recipients.
        fillEvents(state.storage.sql,load,100000,10,true);
        fillPressure(state.storage.kv,"");
        state.storage.sql.exec("UPDATE retention_cleanup SET due=0");
      });
      for(let i=0;i<3;i++) {
        const send=await measureGatewayRows(gateway,async()=>{
          socket.send({type:"outbound",requestId:"load-send-"+i,action:{op:"send",chat_id:channels[1]!,content:"load"}});
          expect(await socket.next()).toMatchObject({result:{success:true}});
        });
        check("hermes-send-"+i,send,i===0 ? 25000 : 3000);
      }
      await runInDurableObject(gateway.stub,async(instance,state)=>{
        const sql=state.storage.sql;
        check("user-send",await measureRows(sql,()=>instance.submitUserMessage({...gateway.access,channelId:channels[1]!,clientMessageId:"load-user",text:"hello"}),state.storage.kv),3000);
        check("gateway-status",await measureRows(sql,()=>instance.getStatus(gateway.access),state.storage.kv));
        check("alarm-active",await measureRows(sql,()=>alarm(),state.storage.kv));
        check("ack-wide-text",await measureRows(sql,()=>instance.acknowledge({...gateway.access,...devices[0]!,throughCursor:100000}),state.storage.kv));
        sql.exec("UPDATE devices SET expires_at=? WHERE device_id=?",Date.now()+20*86400000,devices[1]!.deviceId);
        check("device-return",await measureRows(sql,()=>instance.registerDevice({...gateway.access,deviceId:devices[1]!.deviceId}),state.storage.kv));
        check("device-revoke",await measureRows(sql,()=>instance.deleteDevice({...gateway.access,deviceId:devices[2]!.deviceId}),state.storage.kv));
        sql.exec("UPDATE devices SET expires_at=? WHERE device_id=?",Date.now()-1,devices[3]!.deviceId);
        check("alarm-device-expiry",await measureRows(sql,()=>alarm(),state.storage.kv));
        check("channel-delete",await measureRows(sql,()=>instance.deleteChannel({...gateway.access,channelId:channels[2]!}),state.storage.kv));
        check("alarm-channel-delete",await measureRows(sql,()=>alarm(),state.storage.kv));
        sql.exec("UPDATE app_events SET expires_at=?",Date.now()-1);
        sql.exec("UPDATE devices SET last_ack_cursor=0 WHERE device_id=?",devices[0]!.deviceId);
        sql.exec("UPDATE event_recipients SET acknowledged=0 WHERE device_id=?",devices[0]!.deviceId);
        check("alarm-ten-device-expiry",await measureRows(sql,()=>alarm(),state.storage.kv));
        const profile=await instance.putCapabilityProfile({...gateway.access,...devices[0]!,expectedRevision:0,capabilities:["history_gap_counts"]});
        const admission={...gateway.access,...devices[0]!,capabilityRevision:profile.capabilityRevision,acceptedCapabilities:[...fixedBaseV2Capabilities,"history_gap_counts" as const]};
        const page=await measureRows(sql,()=>instance.readEventsV2({...admission,afterCursor:0}),state.storage.kv);
        check("gap-expired-prefix",page);
        expect(page.result.kind).toBe("gap");
        check("gap-ack",await measureRows(sql,()=>instance.acknowledge({...admission,throughCursor:page.result.nextCursor}),state.storage.kv));
      });
    } finally {socket.close();}
  });
},120000);

it.each(receipts)("100000 %s receipts reject most cleanup filters",async table=>{
  const load=await loadGateway(),{gateway,channels}=load;
  await withControlledGatewayAlarms(gateway,async alarm=>{
    await runInDurableObject(gateway.stub,async(instance,state)=>{
      const sql=state.storage.sql;
      if(table==="user_submissions" || table==="app_prompts") fillEvents(sql,load);
      fillReceipt(sql,load,table);
      if(table==="app_control_actions") {
        const row=sql.exec<{rowid:number;expires_at:number;identity:string}>("SELECT rowid,expires_at,client_action_id AS identity FROM app_control_actions ORDER BY rowid LIMIT 1").one();
        sql.exec("UPDATE app_control_actions SET state='requested',result_json='{}' WHERE rowid=?",row.rowid);
        const pressure=new RetentionPressure(state.storage.kv);
        pressure.start("",Date.now());pressure.save("",table,[row]);pressure.markRanked("",Date.now()+86400000,0);
      }
      check(table+"-send",await measureRows(sql,()=>instance.submitUserMessage({...gateway.access,channelId:channels[0]!,clientMessageId:"receipt-load",text:"hello"}),state.storage.kv));
      check(table+"-alarm",await measureRows(sql,()=>alarm(),state.storage.kv));
      check(table+"-delete",await measureRows(sql,()=>instance.deleteChannel({...gateway.access,channelId:channels[0]!}),state.storage.kv));
      sql.exec(`UPDATE ${table} SET expires_at=? WHERE rowid IN (SELECT rowid FROM ${table} LIMIT 30)`,Date.now()-1);
      check(table+"-expiry",await measureRows(sql,()=>alarm(),state.storage.kv));
    });
  });
},120000);

it("100000 messages, dispatches and owned push jobs stay bounded",async()=>{
  const load=await loadGateway(),{gateway,channels}=load;
  await withControlledGatewayAlarms(gateway,async alarm=>{
    await runInDurableObject(gateway.stub,async(instance,state)=>{
      const sql=state.storage.sql,now=Date.now();
      fillEvents(sql,load,100000,1);
      sql.exec(`INSERT INTO push_deliveries(event_sequence,device_id,next_attempt_at,expires_at,target_revision)
        SELECT event_sequence,device_id,?,?,1 FROM event_recipients`,now,now+86400000);
      sql.exec(`${sequence()} INSERT INTO push_dispatches(sequence,payload_json,expires_at) SELECT x,'{}',? FROM n`,now+86400000);
      sql.exec(`${sequence()} INSERT INTO messages(channel_id,message_id,direction,content_hash,aad_version,key_version,nonce,ciphertext,expires_at,created_at,revision)
        SELECT json_extract(?,'$['||((x-1)%20)||']'),'old'||x,'hermes','f',2,1,zeroblob(12),zeroblob(16),?,?,1 FROM n`,JSON.stringify(channels),now+86400000,now);
      for(const table of ["push_deliveries","push_dispatches","messages"]) expect(sql.exec(`SELECT COUNT(*) AS n FROM ${table}`).one().n).toBe(100000);
      instance.testSetFcmSender({send:async()=>({outcome:"configuration",ioSettlement:"settled"})});
      check("push-register-eligible",await measureRows(sql,()=>instance.registerPushToken({...gateway.access,deviceId:load.devices[0]!.deviceId,provider:"fcm",token:"c".repeat(32)}),state.storage.kv));
      check("push-rotate-eligible",await measureRows(sql,()=>instance.registerPushToken({...gateway.access,deviceId:load.devices[0]!.deviceId,provider:"fcm",token:"d".repeat(32)}),state.storage.kv));
      const serving=Reflect.get(instance,"operationServingAvailable");
      Reflect.set(instance,"operationServingAvailable",()=>false);
      try {check("push-paused-backlog",await measureRows(sql,()=>privateCall<Promise<void>>(instance,"deliverDuePushes",privateCall(instance,"meta"),Date.now()),state.storage.kv));}
      finally {Reflect.set(instance,"operationServingAvailable",serving);}
      check("push-eligible-alarm",await measureRows(sql,()=>alarm(),state.storage.kv));
      const cleanup=privateCall<import("../src/retention-cleanup").RetentionCleanup>(instance,"cleanup");
      const {withCleanupBudget}=await import("../src/retention-cleanup");
      check("push-queue-supersession",await measureRows(sql,async()=>withCleanupBudget(()=>cleanup.queuePushSupersession(channels[0]!,100001,now)),state.storage.kv));
      for(const channel of channels.slice(1)) sql.exec("INSERT INTO retention_push_supersessions VALUES(?,?,?)",channel,100001,now+1000);
      check("push-superseded-alarm-1",await measureRows(sql,()=>alarm(),state.storage.kv));
      check("push-superseded-alarm-2",await measureRows(sql,()=>alarm(),state.storage.kv));
      check("push-backfill",await measureRows(sql,()=>instance.registerPushToken({...gateway.access,deviceId:load.devices[0]!.deviceId,provider:"fcm",token:"c".repeat(32)}),state.storage.kv));
      sql.exec("UPDATE push_deliveries SET lease_id='held',lease_until=?",now+60000);
      check("push-held-alarm",await measureRows(sql,()=>alarm(),state.storage.kv));
      sql.exec("UPDATE push_dispatches SET expires_at=? WHERE sequence>10000 AND sequence<=10030",now-1);
      check("dispatch-expiry",await measureRows(sql,()=>alarm(),state.storage.kv));
      sql.exec("UPDATE app_events SET expires_at=?",now-1);
      check("push-history-expiry",await measureRows(sql,()=>alarm(),state.storage.kv));
    });
  });
},120000);

it("100000 saved losses and saved rank IDs: gap ACK and alarm garbage",async()=>{
  const load=await loadGateway(),{gateway,channels,devices}=load;
  await withControlledGatewayAlarms(gateway,async alarm=>{
    await runInDurableObject(gateway.stub,async(instance,state)=>{
      const kv=state.storage.kv,sql=state.storage.sql,device=devices[0]!,channel=channels[0]!;
      fillLossTree(kv,device.deviceId,device.deviceGeneration,channel);
      sql.exec("INSERT INTO history_gap_counts(device_id,channel_id,device_generation,from_cursor,through_cursor,message_count) VALUES(?,?,?,0,200000,100000)",device.deviceId,channel,device.deviceGeneration);
      fillPressure(kv,"");
      const now=Date.now();
      // A retained row divides the missing prefix from later missing history.
      // The high watermark survives deletion, exactly as production does.
      for(const sequence of [100001,200000]) sql.exec(`INSERT INTO app_events(sequence,event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
        VALUES(?,?,?,'message_created',?,?,'hermes_to_app',2,1,zeroblob(12),zeroblob(16),?,1,1)`,sequence,"gap-"+sequence,now,channel,"gap-"+sequence,now+86400000);
      sql.exec("DELETE FROM app_events WHERE sequence=200000");
      sql.exec("INSERT INTO event_recipients(event_sequence,device_id,acknowledged,device_generation) VALUES(100001,?,0,?)",device.deviceId,device.deviceGeneration);
      const profile=await instance.putCapabilityProfile({...gateway.access,...device,expectedRevision:0,capabilities:["history_gap_counts"]});
      const base={...gateway.access,...device,capabilityRevision:profile.capabilityRevision,acceptedCapabilities:[...fixedBaseV2Capabilities]};
      const prefix=await measureRows(sql,()=>instance.readEventsV2({...base,afterCursor:0}),kv);
      check("gap-large-prefix-read",prefix);expect(prefix.result).toMatchObject({kind:"gap",nextCursor:100000});
      check("gap-prefix-ack",await measureRows(sql,()=>instance.acknowledge({...gateway.access,...device,throughCursor:100000}),kv));
      expect(sql.exec("SELECT message_count FROM history_gap_counts WHERE device_id=?",device.deviceId).one().message_count).toBe(50000);
      sql.exec("DELETE FROM event_recipients WHERE event_sequence=100001");
      sql.exec("DELETE FROM app_events WHERE sequence=100001");
      const counted=await measureRows(sql,()=>instance.readEventsV2({...base,acceptedCapabilities:[...fixedBaseV2Capabilities,"history_gap_counts"],afterCursor:100000}),kv);
      check("gap-count-read",counted);expect(counted.result).toMatchObject({kind:"gap",nextCursor:200000,gap:{missed:[{channelId:channel,messageCount:50000}]}});
      check("gap-count-ack",await measureRows(sql,()=>instance.acknowledge({...gateway.access,...device,throughCursor:200000}),kv));
      sql.exec("UPDATE devices SET expires_at=? WHERE device_id=?",Date.now()+20*86400000,device.deviceId);
      check("rank-device-return",await measureRows(sql,()=>instance.registerDevice({...gateway.access,deviceId:device.deviceId}),kv));
      check("gap-garbage-alarm",await measureRows(sql,()=>alarm(),kv));
    });
  });
},120000);

afterAll(()=>{
  const missing=uncoveredStatements(capturedRetentionQueries.keys());
  (Reflect.get(globalThis,"__console") as Console ?? console).warn("RETENTION_SOURCE_MISSING "+JSON.stringify(missing));
  (Reflect.get(globalThis,"__console") as Console ?? console).warn("RETENTION_LOAD_QUERIES "+JSON.stringify([...capturedRetentionQueries].map(([statement,plan])=>({statement,plan}))));
  (Reflect.get(globalThis,"__console") as Console ?? console).warn("RETENTION_ADVERSARIAL_MEASUREMENTS "+JSON.stringify(measurements));
  expect(missing,"every current retention SQL source form needs a measured entry point").toEqual([]);
  const status=measurements.every(row=>row.rows+row.kvReads<=row.bound) ? "OK" : "FAILED";
  (Reflect.get(globalThis,"__console") as Console ?? console).warn("RETENTION_ADVERSARIAL_LOAD_"+status+" operations="+measurements.length+" maxReads="+Math.max(...measurements.map(row=>row.rows+row.kvReads)));
});
