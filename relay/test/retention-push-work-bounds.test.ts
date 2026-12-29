// SPDX-License-Identifier: MIT
import { seedLegacyDevice } from "./legacy-cloud-fixture";
import { runInDurableObject } from "cloudflare:test";
import { expect, it } from "vitest";
import { RetentionCleanup, spendCleanupRow, withCleanupBudget } from "../src/retention-cleanup";
import { connectHermes, enrollGateway, withControlledGatewayAlarms } from "./helpers";
import { measureGatewayRows, measureRows, seedHeldPushJobs } from "./retention-incident-fixture";

it("a quiet-channel send never searches another channel's 100000 push jobs", async () => {
  const gateway = await enrollGateway();
  const quiet = await gateway.stub.createChannel({ ...gateway.access,displayName:"Quiet" });
  const busy = await gateway.stub.createChannel({ ...gateway.access,displayName:"Busy" });
  await withControlledGatewayAlarms(gateway,async () => {
    await runInDurableObject(gateway.stub,async (_instance,state) => {
      const sql=state.storage.sql,now=Date.now();
      // These leases are only inspected by the busy-channel alarm below;
      // seed their final state instead of updating all 100000 jobs later.
      seedHeldPushJobs(sql,busy.channelId,now);
      expect(sql.exec("SELECT COUNT(*) AS n FROM push_deliveries").one().n).toBe(100000);
      const cleanup=new RetentionCleanup(sql,()=>{},()=>{},"{}",state.storage.kv);
      const measured=await measureRows(sql,async()=>withCleanupBudget(()=>cleanup.queuePushSupersession(quiet.channelId,10001,now)),state.storage.kv);
      console.warn("retention-push-work-bounds-quiet-push",JSON.stringify(measured));
      expect(measured.rows+measured.kvReads,"quiet push probe must use the channel index").toBeLessThan(1000);
      sql.exec("INSERT INTO retention_push_supersessions VALUES(?,?,?)",quiet.channelId,10001,now);
      const quietAlarm=await measureRows(sql,async()=>withCleanupBudget(()=>cleanup.drainSupersededPushes(now,quiet.channelId)),state.storage.kv);
      expect(quietAlarm.rows+quietAlarm.kvReads).toBeLessThan(1000);
      console.warn("retention-push-work-bounds-quiet-push-alarm",JSON.stringify(quietAlarm));
      withCleanupBudget(()=>cleanup.queuePushSupersession(busy.channelId,10001,now));
      const alarms:number[]=[];
      for(let i=0;i<2;i++) {
        const turn=await measureRows(sql,async()=>withCleanupBudget(()=>new RetentionCleanup(sql,()=>{},()=>{},"{}",state.storage.kv).drainSupersededPushes(now,busy.channelId)),state.storage.kv);
        alarms.push(turn.rows+turn.kvReads);
        expect(alarms.at(-1)).toBeLessThanOrEqual(25000);
      }
      expect(state.storage.kv.get<{cursor:number}>(`retention-push-scan:v1:${busy.channelId}`)!.cursor).toBe(400);
      console.warn("retention-push-work-bounds-held-push-alarms",JSON.stringify(alarms));
    });
    const socket=await connectHermes(gateway.gatewayId,gateway.secret);
    try {
      socket.send({type:"hello",platform:"relay",botId:""}); await socket.next();
      const send=await measureGatewayRows(gateway,async()=>{
        socket.send({type:"outbound",requestId:"quiet-push-send",action:{op:"send",chat_id:quiet.channelId,content:"quiet send"}});
        expect(await socket.next()).toMatchObject({result:{success:true}});
      },true);
      console.warn("retention-push-work-bounds-quiet-send",JSON.stringify(send));
      expect(send.statements!.reduce((sum,row)=>sum+row.rows,0)).toBe(send.rows);
      expect(send.statements!.reduce((sum,row)=>sum+row.written,0)).toBe(send.written);
      expect(send.rows+send.kvReads).toBeLessThanOrEqual(3000);
    } finally {socket.close();}
  });
});

it("expiry charges the shared work limit for ten-device snapshots", async () => {
  const gateway=await enrollGateway();
  const channel=await gateway.stub.createChannel({...gateway.access,displayName:"Expiry"});
  for(let i=0;i<10;i++) await seedLegacyDevice(gateway);
  await withControlledGatewayAlarms(gateway,async()=>{
    await runInDurableObject(gateway.stub,async(instance,state)=>{
      const sql=state.storage.sql,now=Date.now();
      sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<200)
        INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
        SELECT 'expired-'||x,?,'message_created',?,'expired-'||x,'hermes_to_app',2,1,zeroblob(12),zeroblob(16),?,10,1 FROM n`,now-1000,channel.channelId,now-1);
      sql.exec(`INSERT INTO event_recipients(event_sequence,device_id,acknowledged,device_generation)
        SELECT e.sequence,d.device_id,0,d.device_generation FROM app_events e CROSS JOIN devices d`);
      const measured=await measureRows(sql,async()=>withCleanupBudget(()=>Reflect.apply(Reflect.get(instance,"purgeExpiredRows"),instance,[now])),state.storage.kv);
      const remaining=sql.exec<{n:number}>("SELECT COUNT(*) AS n FROM app_events").one().n;
      console.warn("retention-push-work-bounds-ten-device-expiry",JSON.stringify({...measured,deleted:200-remaining}));
      expect(200-remaining,"ten-device expiry must spend five slots per event").toBe(40);
      expect(measured.rows+measured.kvReads).toBeLessThanOrEqual(25000);
    });
  });
});

it("revisits a saved push page when an unknown lease settles behind its cursor",async()=>{
  const gateway=await enrollGateway(),channel=await gateway.stub.createChannel({...gateway.access,displayName:"Lease page"});
  await withControlledGatewayAlarms(gateway,async()=>{
    await runInDurableObject(gateway.stub,(_instance,state)=>{
      const sql=state.storage.sql,now=Date.now();
      for(let i=1;i<=3;i++) {
        sql.exec(`INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
          VALUES(?,?,'message_created',?,?,'hermes_to_app',2,1,zeroblob(12),zeroblob(16),?,1,1)`,"lease-"+i,now,channel.channelId,"lease-"+i,now+86400000);
        sql.exec(`INSERT INTO push_deliveries(event_sequence,device_id,next_attempt_at,expires_at,target_revision,lease_id,lease_until)
          VALUES(?,'device',?,?,1,?,?)`,i,now,now+86400000,i===1 ? "unknown" : null,now+60000);
      }
      const cleanup=new RetentionCleanup(sql,()=>{},()=>{},"{}",state.storage.kv);
      withCleanupBudget(()=>{
        cleanup.queuePushSupersession(channel.channelId,4,now);
        spendCleanupRow(199);
        cleanup.drainSupersededPushes(now,channel.channelId);
      });
      sql.exec("UPDATE push_deliveries SET lease_id=NULL,lease_until=0 WHERE event_sequence=1");
      withCleanupBudget(()=>cleanup.drainSupersededPushes(now,channel.channelId));
      withCleanupBudget(()=>cleanup.drainSupersededPushes(now,channel.channelId));
      expect(sql.exec("SELECT COUNT(*) AS n FROM push_deliveries").one().n,"settled old lease must be revisited").toBe(0);
    });
  });
});
