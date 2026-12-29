// SPDX-License-Identifier: MIT
import registry from "./retention-query-plan-registry.json";
import { ABSOLUTE_MAX_RETENTION_MS } from "../src/limits";
import { RetentionCleanup,withCleanupBudget } from "../src/retention-cleanup";
import { measureRows } from "./retention-incident-fixture";
import { testFid } from "./fcm-test-helpers";
import { afterAll,expect,it } from "vitest";
import { runInDurableObject } from "cloudflare:test";
import { enrollGateway, withControlledGatewayAlarms } from "./helpers";
import { capturedRetentionQueries,captureRetentionPlan,unreviewedScans } from "./retention-query-plans";

it("rejects an unbounded table or index scan even with LIMIT 1",async()=>{
  const gateway=await enrollGateway();
  await runInDurableObject(gateway.stub,(_instance,state)=>{
    const sql=state.storage.sql;
    expect(captureRetentionPlan(sql.exec.bind(sql),"SELECT COUNT(*) AS count FROM push_deliveries WHERE device_id=?",["quiet"])).not.toEqual([]);
    expect(captureRetentionPlan(sql.exec.bind(sql),"SELECT rowid,device_id FROM push_deliveries WHERE rowid>? ORDER BY rowid LIMIT ?",[0,81])).toContain("push_count_page_exceeds_80_rows");
    expect(captureRetentionPlan(sql.exec.bind(sql),"SELECT event_sequence FROM push_deliveries WHERE device_id=? LIMIT ?",["quiet",82])).toContain("push_count_fallback_exceeds_81_rows");
    expect(captureRetentionPlan(sql.exec.bind(sql),"SELECT 1 FROM push_deliveries p CROSS JOIN app_events e ON e.sequence=p.event_sequence WHERE e.channel_id=? LIMIT 1",["quiet"])).not.toEqual([]);
    expect(captureRetentionPlan(sql.exec.bind(sql),"SELECT sequence FROM app_events WHERE channel_id=? AND sequence>? ORDER BY sequence LIMIT ?",["quiet",0,80])).toEqual([]);
    expect(unreviewedScans("SELECT * FROM app_events e WHERE e.message_id=? LIMIT 1",["SCAN e"])).toEqual(["SCAN e"]);
    expect(unreviewedScans("SELECT * FROM main.APP_EVENTS AS E WHERE E.message_id=? LIMIT 1",["SCAN E"])).toEqual(["SCAN E"]);
    expect(unreviewedScans("SELECT * FROM messages r WHERE EXISTS(SELECT 1 FROM devices r)",["SCAN r"])).toEqual(["SCAN r"]);
    expect(unreviewedScans("SELECT sequence FROM app_events ORDER BY message_id LIMIT 1",["SCAN app_events","USE TEMP B-TREE FOR ORDER BY"])).toEqual(["SCAN app_events"]);
  });
});

it("guards channel deletion, gap deletion, push backfill and supersession too",async()=>{
  const gateway=await enrollGateway();
  const channel=await gateway.stub.createChannel({...gateway.access,displayName:"All cleanup paths"});
  const device=await gateway.stub.registerDevice({...gateway.access,deviceId:crypto.randomUUID()});
  await withControlledGatewayAlarms(gateway,async()=>{
    await runInDurableObject(gateway.stub,async(instance,state)=>{
      const sql=state.storage.sql,now=Date.now();
      for(let i=1;i<=3;i++) sql.exec(`INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
        VALUES(?,?,'message_created',?,?,'hermes_to_app',2,1,zeroblob(12),zeroblob(16),?,1,1)`,"plan-event-"+i,now,channel.channelId,"plan-message-"+i,now+86400000);
      sql.exec("INSERT INTO event_recipients(event_sequence,device_id,acknowledged,device_generation) SELECT sequence,?,0,? FROM app_events",device.deviceId,device.deviceGeneration);
      instance.testSetFcmSender({send:async()=>({outcome:"configuration",ioSettlement:"settled"})});
      await measureRows(sql,()=>instance.registerPushToken({...gateway.access,deviceId:device.deviceId,provider:"fcm",token:testFid}),state.storage.kv);
      await measureRows(sql,async()=>withCleanupBudget(()=>{
        const cleanup=Reflect.apply(Reflect.get(instance,"cleanup"),instance,[]) as RetentionCleanup;
        cleanup.queuePushSupersession(channel.channelId,4,now);
        cleanup.drainSupersededPushes(now,channel.channelId);
        Reflect.apply(Reflect.get(instance,"commitAlarmMutation"),instance,[()=>Reflect.apply(Reflect.get(instance,"removeRetainedEvent"),instance,[sql.exec("SELECT sequence,event_id,channel_id,message_id,snapshot_count FROM app_events WHERE sequence=1").one(),now])]);
      }),state.storage.kv);
      await measureRows(sql,async()=>withCleanupBudget(()=>{
        const cleanup=Reflect.apply(Reflect.get(instance,"cleanup"),instance,[]) as RetentionCleanup;
        cleanup.drainBackfills(now+2000);
      }),state.storage.kv);
      await measureRows(sql,()=>instance.deleteChannel({...gateway.access,channelId:channel.channelId}),state.storage.kv);
      await measureRows(sql,async()=>Reflect.apply(Reflect.get(instance,"commitAlarmMutation"),instance,[()=>{
        const cleanup=Reflect.apply(Reflect.get(instance,"cleanup"),instance,[]) as RetentionCleanup;
        cleanup.drainDeletedChannels(now+2000,channel.channelId);
      }]),state.storage.kv);
      sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<1000)
        INSERT INTO media_actions(media_action_id,state,device_id,device_generation,created_at,expires_at,revision)
        SELECT 'expired-action-'||x,'cancelled',?,?,?, ?,1 FROM n`,device.deviceId,device.deviceGeneration,now-ABSOLUTE_MAX_RETENTION_MS-1,now-1);
      const meta=Reflect.apply(Reflect.get(instance,"meta"),instance,[]);
      await measureRows(sql,()=>withCleanupBudget(()=>Reflect.apply(Reflect.get(instance,"expireMediaObjects"),instance,[meta,now]) as Promise<void>),state.storage.kv);
      expect(sql.exec("SELECT COUNT(*) AS n FROM media_actions").one().n).toBe(800);
    });
  });
});
afterAll(()=>(Reflect.get(globalThis,"__console") as Console ?? console).warn("RETENTION_QUERY_REGISTRY_EXTRA "+JSON.stringify([...capturedRetentionQueries].map(([statement,plan])=>({statement,plan})))));

it("replays every saved SQL statement from the three-seed walk and cleanup paths",async()=>{
  expect(registry.length).toBeGreaterThan(200);
  const gateway=await enrollGateway();
  await runInDurableObject(gateway.stub,(_instance,state)=>{
    const sql=state.storage.sql;
    for(const entry of registry) {
      expect(["plan_only","reject"]).toContain(entry.expected);
      const bindings:SqlStorageValue[]=Array.from({length:(entry.statement.match(/\?/g) ?? []).length},()=>null);
      if(entry.statement.endsWith("LIMIT ?") || entry.statement.includes("responsibility='media_required'") && entry.statement.includes("LIMIT ?")) bindings[bindings.length-1]=80;
      const violations=captureRetentionPlan(sql.exec.bind(sql),entry.statement,bindings);
      if(entry.expected==="reject") expect(violations,entry.statement).not.toEqual([]);
      else expect(violations,entry.statement).toEqual([]);
    }
    const tables=["app_events","event_recipients","push_dispatches","push_deliveries","messages","media_links","media_actions","user_submissions","app_prompts","app_prompt_answers","app_control_actions","inbound_queue","history_gap_counts","retained_usage","retention_admission"];
    for(const table of tables) expect(registry.some(entry=>new RegExp(`\\b${table}\\b`).test(entry.statement)),table).toBe(true);
  });
});


it.each([false,true])("bounds first-device backlog admission with conversation capability=%s",async(initialConversationThreads)=>{
  const gateway=await enrollGateway();const channel=await gateway.stub.createChannel({...gateway.access,displayName:"Backlog root"});
  await gateway.stub.submitUserMessage({...gateway.access,channelId:channel.channelId,clientMessageId:crypto.randomUUID(),text:"Synthetic retained backlog"});
  await withControlledGatewayAlarms(gateway,async()=>{
    await runInDurableObject(gateway.stub,async(instance,state)=>{
      const deviceId=crypto.randomUUID();
      const measured=await measureRows(state.storage.sql,()=>instance.registerDevice({...gateway.access,deviceId,initialConversationThreads}),state.storage.kv);
      expect(measured.result.deviceId).toBe(deviceId);
      const history=await measureRows(state.storage.sql,()=>instance.readEvents({...gateway.access,deviceId,afterCursor:0}),state.storage.kv);
      expect(history.result.events[0]?.content).toBe("Synthetic retained backlog");
      expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM event_recipients WHERE device_id=?",deviceId).one().n).toBe(1);
      expect(state.storage.sql.exec("SELECT capability_names FROM devices WHERE device_id=?",deviceId).one().capability_names).toBe(initialConversationThreads ? "conversation_threads" : "");
    });
  });
});
