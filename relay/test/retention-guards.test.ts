// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import type { RetentionCleanup } from "../src/retention-cleanup";
import { expect, it } from "vitest";
import { enrollGateway, withControlledGatewayAlarms, connectHermes } from "./helpers";
import { downgradeRetentionAdmissionFixture } from "./retained-history-legacy-fixture";
import { assertLedgerAndLinks, fuzzLimits, injectLimits, snapshot } from "./retention-invariant-fixture";
import { measureGatewayRows, measureRows } from "./retention-incident-fixture";

it("rolls back a lazy SQL guard upgrade and its KV receipt, then retries it", async () => {
  const gateway=await enrollGateway();
  const channel=await gateway.stub.createChannel({...gateway.access,displayName:"Guard rollback"});
  await withControlledGatewayAlarms(gateway,async ()=> {
    await runInDurableObject(gateway.stub,async (instance,state)=> {
      const sql=state.storage.sql;
      downgradeRetentionAdmissionFixture(sql,state.storage.kv);
      instance.testRunMigrations();
      const guards=()=>sql.exec("SELECT name,sql FROM sqlite_master WHERE name IN ('retained_outbound_requests_insert','retained_outbound_requests_update') ORDER BY name").toArray();
      const before=guards(), beforeData=snapshot(sql);
      expect(String(before[0]!.sql)).not.toContain("FROM retention_admission");
      let fail=true;
      const run=()=>Reflect.apply(Reflect.get(instance,"commitAlarmMutation"),instance,[()=> {
        Reflect.apply(Reflect.get(instance,"mutateSql"),instance,[`INSERT INTO outbound_requests(request_id,channel_id,fingerprint_hash,result_json,expires_at)
          VALUES ('guard-rollback',?,'fixture','{}',?)`,channel.channelId,Date.now()+86400000]);
        if (fail) throw new Error("forced_guard_rollback");
      }]);
      expect(run).toThrow("forced_guard_rollback");
      expect(guards()).toEqual(before);
      expect(snapshot(sql)).toEqual(beforeData);
      expect(state.storage.kv.get("retention-guards:v3:outbound_requests")).toBeUndefined();
      fail=false;
      const count=await measureRows(sql,async()=>run(),state.storage.kv);
      expect(count.rows+count.kvReads).toBeLessThanOrEqual(25000);
      expect(String(guards()[0]!.sql)).toContain("FROM retention_admission");
      expect(state.storage.kv.get("retention-guards:v3:outbound_requests")).toBe(true);
      assertLedgerAndLinks(snapshot(sql));
    });
  });
});

it("admits at both caps and keeps another channel working with genuine old SQL guards",async()=> {
  const gateway=await enrollGateway(), channels:string[]=[];
  for (let i=0;i<2;i++) channels.push((await gateway.stub.createChannel({...gateway.access,displayName:"Concurrent "+i})).channelId);
  for (let i=0;i<2;i++) await gateway.stub.registerDevice({...gateway.access,deviceId:crypto.randomUUID()});
  await withControlledGatewayAlarms(gateway,async()=> {
    const socket=await connectHermes(gateway.gatewayId,gateway.secret);
    try {
      socket.send({type:"hello",platform:"relay",botId:""}); await socket.next();
      await runInDurableObject(gateway.stub,(instance,state)=> {
        const sql=state.storage.sql, now=Date.now();
        downgradeRetentionAdmissionFixture(sql,state.storage.kv);
        instance.testRunMigrations();
        injectLimits(instance,sql,{...fuzzLimits,events:400,channelEvents:400,receipts:4000,channelReceipts:1000});
        sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<400)
          INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
          SELECT 'pending-'||x,?,'message_created',?,'pending-'||x,'hermes_to_app',2,1,zeroblob(12),zeroblob(16),?,2,1 FROM n`,now,channels[0]!,now+86400000);
        sql.exec(`INSERT INTO event_recipients(event_sequence,device_id,acknowledged,device_generation)
          SELECT e.sequence,d.device_id,0,d.device_generation FROM app_events e CROSS JOIN devices d`);
      });
      const first=await measureGatewayRows(gateway,async()=> {
        socket.send({type:"outbound",requestId:"cold-old-guards",action:{op:"send",chat_id:channels[0]!,content:"admit me"}});
        return socket.next(15000);
      });
      expect(first.result).toMatchObject({result:{success:true}});
      expect(first.rows+first.kvReads).toBeLessThanOrEqual(25000);
      const other=await measureGatewayRows(gateway,()=>gateway.stub.submitUserMessage({...gateway.access,channelId:channels[1]!,clientMessageId:crypto.randomUUID(),text:"other channel"}));
      expect(other.result.channelId).toBe(channels[1]);
      expect(other.rows+other.kvReads).toBeLessThanOrEqual(25000);
      await runInDurableObject(gateway.stub,(_instance,state)=> {
        expect(state.storage.sql.exec("SELECT events FROM retained_totals").one().events).toBe(402);
        assertLedgerAndLinks(snapshot(state.storage.sql));
      });
      console.log("retention-old-guards-pending",JSON.stringify({first:first.rows+first.kvReads,otherChannel:other.rows+other.kvReads}));
    } finally {socket.close();}
  });
},60000);

it("reuses a reserve grant rolled back inside admission before a second cap retry",async()=> {
  const gateway=await enrollGateway();
  const channel=await gateway.stub.createChannel({...gateway.access,displayName:"Nested grant rollback"});
  for (let i=0;i<2;i++) await gateway.stub.registerDevice({...gateway.access,deviceId:crypto.randomUUID()});
  await withControlledGatewayAlarms(gateway,async()=> {
    await runInDurableObject(gateway.stub,(instance,state)=> {
      const sql=state.storage.sql, now=Date.now();
      injectLimits(instance,sql,{...fuzzLimits,events:400,channelEvents:400});
      sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<400)
        INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
        SELECT 'nested-'||x,?,'message_created',?,'nested-'||x,'hermes_to_app',2,1,zeroblob(12),zeroblob(16),?,2,1 FROM n`,now,channel.channelId,now+86400000);
      sql.exec(`INSERT INTO event_recipients(event_sequence,device_id,acknowledged,device_generation)
        SELECT e.sequence,d.device_id,0,d.device_generation FROM app_events e CROSS JOIN devices d`);
      // Prompt edits call admitEvent inside their own savepoint. Its channel
      // grant must roll back with that edit if the gateway cap then rejects it.
      const run=()=>Reflect.apply(Reflect.get(instance,"commitAlarmMutation"),instance,[()=> {
        Reflect.set(instance,"retentionWriteChannel",channel.channelId);
        const cleanup=Reflect.apply(Reflect.get(instance,"cleanup"),instance,[]) as RetentionCleanup;
        cleanup.admitEvent(channel.channelId,now);
        Reflect.apply(Reflect.get(instance,"mutateSql"),instance,[`INSERT INTO app_events
          (event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
          VALUES ('after-nested',?,'message_created',?,'after-nested','hermes_to_app',2,1,zeroblob(12),zeroblob(16),?,0,1)`,now,channel.channelId,now+86400000]);
      }]);
      expect(run,"a rolled-back grant must not prevent admission on retry").not.toThrow();
      expect(sql.exec("SELECT events FROM retained_totals").one().events).toBe(401);
      assertLedgerAndLinks(snapshot(sql));
    });
  });
});
