// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import { afterAll, expect, it } from "vitest";
import { RetentionPressure } from "../src/retention-pressure";
import { enrollGateway, withControlledGatewayAlarms } from "./helpers";
import { measureRows } from "./retention-incident-fixture";
import { capturedRetentionQueries, captureRetentionPlan } from "./retention-query-plans";

afterAll(()=>(Reflect.get(globalThis,"__console") as Console ?? console).warn("RETENTION_QUERY_REGISTRY_EXTRA "+JSON.stringify([...capturedRetentionQueries].map(([statement,plan])=>({statement,plan})))));

it("rejects an indexed push search that filters history before LIMIT",async()=>{
  const gateway=await enrollGateway();
  await runInDurableObject(gateway.stub,(_instance,state)=>{
    expect(captureRetentionPlan(state.storage.sql.exec.bind(state.storage.sql),`SELECT event_sequence,device_id FROM push_deliveries
      WHERE next_attempt_at<=? AND expires_at>? AND (lease_id IS NULL OR lease_until<=?)
      AND NOT EXISTS (SELECT 1 FROM app_events e JOIN retention_push_supersessions s ON s.channel_id=e.channel_id
        WHERE e.sequence=push_deliveries.event_sequence AND e.sequence<s.before_sequence)
      ORDER BY next_attempt_at LIMIT ?`,[Date.now(),Date.now(),Date.now(),20])).not.toEqual([]);
  });
});

it.each(["reset","stop"] as const)("%s detaches 100000 saved IDs without reading their pages",async method=>{
  const gateway=await enrollGateway();
  await withControlledGatewayAlarms(gateway,async()=>{
    await runInDurableObject(gateway.stub,async(_instance,state)=>{
      const kv=state.storage.kv,pressure=new RetentionPressure(kv);
      pressure.start("channel",Date.now());
      pressure.save("channel","events0",Array.from({length:100000},(_,i)=>i+1));
      pressure.save("channel","fresh:outbound_requests",["fresh"]);
      const measured=await measureRows(state.storage.sql,async()=>{ if(method==="reset") pressure.reset("channel",true); else pressure.stop("channel"); },kv);
      (Reflect.get(globalThis,"__console") as Console ?? console).warn("RETENTION_REVIEW6_KV "+JSON.stringify({method,...measured}));
      expect(measured.kvReads,"reset/stop must swap a pointer, not list all pages").toBeLessThanOrEqual(20);
      expect(pressure.shift("channel","events0")).toBeUndefined();
      if(method==="reset") expect(pressure.shift("channel","fresh:outbound_requests")).toBe("fresh");
    });
  });
});

it("an alarm pages 100000 superseded push jobs before checking eligibility",async()=>{
  const gateway=await enrollGateway();
  const channel=await gateway.stub.createChannel({...gateway.access,displayName:"Push page"});
  const device=await gateway.stub.registerDevice({...gateway.access,deviceId:crypto.randomUUID()});
  await withControlledGatewayAlarms(gateway,async alarm=>{
    await runInDurableObject(gateway.stub,async(instance,state)=>{
      const sql=state.storage.sql,now=Date.now();
      sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<10000)
        INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
        SELECT 'six-'||x,?,'message_created',?,'six-'||x,'hermes_to_app',2,1,zeroblob(12),zeroblob(16),?,10,1 FROM n`,now,channel.channelId,now+86400000);
      for(let i=0;i<10;i++) sql.exec(`INSERT INTO push_deliveries(event_sequence,device_id,next_attempt_at,expires_at,target_revision)
        SELECT sequence,?,?,?,1 FROM app_events`,i===0 ? device.deviceId : "device-"+i,now,now+86400000);
      sql.exec("INSERT INTO retention_push_supersessions VALUES(?,?,?)",channel.channelId,10001,now+1000);
      sql.exec("UPDATE retention_cleanup SET due=?",now+86400000);
      instance.testSetFcmSender({send:async()=>({outcome:"configuration",ioSettlement:"settled"})});
      const measured=await measureRows(sql,()=>alarm(),state.storage.kv);
      (Reflect.get(globalThis,"__console") as Console ?? console).warn("REVIEW6_PUSH_ALARM "+JSON.stringify(measured));
      expect(measured.rows+measured.kvReads,"superseded push alarm actual reads").toBeLessThanOrEqual(25000);
    });
  });
},60000);

it("garbage pages share the 200-row budget and never delete a new generation",async()=>{
  const { withCleanupBudget,spendCleanupRow }=await import("../src/retention-cleanup");
  const gateway=await enrollGateway();
  await runInDurableObject(gateway.stub,async(_instance,state)=>{
    const pressure=new RetentionPressure(state.storage.kv),sql=state.storage.sql;
    pressure.save("channel","events0",Array.from({length:100000},(_,i)=>i+1));
    pressure.save("channel","fresh:outbound_requests",["legacy-fresh"]);
    pressure.reset("channel",true);
    pressure.save("channel","events0",[900001]);
    pressure.save("channel","fresh:messages",["new-fresh"]);
    const held=await measureRows(sql,async()=>withCleanupBudget(()=>{spendCleanupRow(200);pressure.drainGarbage();}),state.storage.kv);
    expect(held.kvReads).toBeLessThanOrEqual(1);
    for(let i=0;i<55;i++) {
      const batch=await measureRows(sql,async()=>withCleanupBudget(()=>pressure.drainGarbage()),state.storage.kv);
      expect(batch.kvReads).toBeLessThanOrEqual(45);
    }
    expect(pressure.hasGarbage()).toBe(false);
    expect(pressure.shift("channel","events0")).toBe(900001);
    expect(pressure.shift("channel","fresh:outbound_requests")).toBe("legacy-fresh");
    expect(pressure.shift("channel","fresh:messages")).toBe("new-fresh");
    pressure.reset("channel",true);
    pressure.save("channel","events0",[900002]);
    for(let i=0;i<5;i++) withCleanupBudget(()=>pressure.drainGarbage());
    expect(pressure.shift("channel","events0")).toBe(900002);
  });
});

it("reclaims the small generation record after stopped lists are collected",async()=>{
  const {withCleanupBudget}=await import("../src/retention-cleanup");
  const gateway=await enrollGateway();
  await runInDurableObject(gateway.stub,(_instance,state)=>{
    const pressure=new RetentionPressure(state.storage.kv);
    for(let i=0;i<100;i++) {
      pressure.start("gone-"+i,Date.now());pressure.save("gone-"+i,"events0",[1]);pressure.stop("gone-"+i);
      for(let n=0;n<3;n++) withCleanupBudget(()=>pressure.drainGarbage());
    }
    expect([...state.storage.kv.list({prefix:"retention-pressure:v1:generation:"})],"stopped generations must not accumulate per deleted channel").toHaveLength(0);
  });
});

it("observes late SQL writes without consuming the owner's cursor",async()=>{
  const {observeSqlCursor}=await import("../src/sql-budget");
  const gateway=await enrollGateway();
  await runInDurableObject(gateway.stub,(_instance,state)=>{
    const sql=state.storage.sql;
    sql.exec("CREATE TABLE cursor_probe(value INTEGER)");
    let written=0;
    const cursor=observeSqlCursor(sql.exec("INSERT INTO cursor_probe VALUES(1),(2),(3),(4),(5) RETURNING value"),()=>{},()=>{throw new Error("incomplete_probe");},delta=>{written+=delta;});
    expect(cursor.toArray()).toHaveLength(5);
    expect(written).toBe(5);
    sql.exec("DROP TABLE cursor_probe");
  });
});

it("adopts old physical queue headers and keeps fresh receipts through garbage collection",async()=>{
  const {withCleanupBudget}=await import("../src/retention-cleanup");
  const gateway=await enrollGateway();
  await runInDurableObject(gateway.stub,async(_instance,state)=>{
    const kv=state.storage.kv,pressure=new RetentionPressure(kv),root="retention-pressure:v1:queue:legacy:";
    kv.put(root+"events0",{head:0,tail:100000});
    for(let page=0;page<1000;page++) kv.put(root+"events0:"+page,Array.from({length:100},(_,i)=>page*100+i+1));
    kv.put(root+"fresh:receipt",{head:0,tail:1});kv.put(root+"fresh:receipt:0",["kept"]);
    const reset=await measureRows(state.storage.sql,async()=>pressure.reset("legacy",true),kv);
    expect(reset.kvReads).toBeLessThanOrEqual(20);
    pressure.save("legacy","events0",[900001]);
    for(let i=0;i<55;i++) withCleanupBudget(()=>pressure.drainGarbage());
    expect(pressure.shift("legacy","events0")).toBe(900001);
    expect(pressure.shift("legacy","fresh:receipt")).toBe("kept");
  });
});

it("collects fenced media links in capped turns and preserves a live owner",async()=>{
  const {withCleanupBudget}=await import("../src/retention-cleanup");
  const gateway=await enrollGateway();
  await runInDurableObject(gateway.stub,async(instance,state)=>{
    const sql=state.storage.sql,kv=state.storage.kv,now=Date.now();
    const cleanup=Reflect.apply(Reflect.get(instance,"cleanup"),instance,[]) as import("../src/retention-cleanup").RetentionCleanup;
    for(const id of ["old","live"]) {
      sql.exec(`INSERT INTO media_objects(media_id,media_action_id,r2_key,state,direction,plaintext_size,encoded_size,physical_attempt_id,envelope_key_version,r2_etag,created_at,expires_at,revision)
        VALUES(?,?,?,?,'app_to_hermes',1,1,'attempt',1,NULL,?,?,1)`,id,id,id,id==="old" ? "FENCED" : "READY_REFERENCED",now,now+86400000);
    }
    sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<1000)
      INSERT INTO media_links SELECT 'old','app_event','event-'||x,? FROM n`,now+86400000);
    sql.exec("INSERT INTO media_links VALUES('live','app_event','kept',?)",now+86400000);
    kv.put("retention-media-links:v1:live",true);
    withCleanupBudget(()=>cleanup.removeFencedMediaLinks("old"));
    expect(sql.exec("SELECT COUNT(*) AS n FROM media_links WHERE media_id='old'").one().n).toBe(980);
    for(let turn=0;turn<55;turn++) {
      const before=Number(sql.exec("SELECT COUNT(*) AS n FROM media_links WHERE media_id='old'").one().n);
      const batch=await measureRows(sql,async()=>withCleanupBudget(()=>cleanup.drainGapGarbage()),kv);
      expect(batch.rows+batch.kvReads).toBeLessThanOrEqual(25000);
      const after=Number(sql.exec("SELECT COUNT(*) AS n FROM media_links WHERE media_id='old'").one().n);
      expect(before-after).toBeLessThanOrEqual(200);
    }
    expect(sql.exec("SELECT 1 FROM media_objects WHERE media_id='old'").toArray()).toHaveLength(0);
    expect(sql.exec("SELECT 1 FROM media_links WHERE media_id='live'").toArray()).toHaveLength(1);
    expect([...kv.list({prefix:"retention-media-links:v1:"})]).toHaveLength(0);
  });
});

it.each(["unpaged","oversized"] as const)("rejects a %s required-media ACK search",async mode=>{
  const gateway=await enrollGateway();
  await runInDurableObject(gateway.stub,(_instance,state)=>{
    const query=`SELECT r.*,e.event_id FROM event_recipients r INDEXED BY event_recipients_media_ack JOIN app_events e
      ON e.sequence=r.event_sequence WHERE r.device_id=? AND r.acknowledged=0
      AND r.event_sequence>? AND r.event_sequence<=? AND r.responsibility='media_required' ORDER BY r.event_sequence`;
    expect(captureRetentionPlan(state.storage.sql.exec.bind(state.storage.sql),query+(mode==="oversized" ? " LIMIT ?" : ""),
      mode==="oversized" ? ["device",0,100000,2002] : ["device",0,100000])).not.toEqual([]);
  });
});

it("pages media debt before joining a mostly missing legacy parent history",async()=>{
  const gateway=await enrollGateway();
  const channel=await gateway.stub.createChannel({...gateway.access,displayName:"Legacy media"});
  const device=await gateway.stub.registerDevice({...gateway.access,deviceId:crypto.randomUUID()});
  await withControlledGatewayAlarms(gateway,async()=>{
    await runInDurableObject(gateway.stub,async(instance,state)=>{
      const sql=state.storage.sql,now=Date.now(),mediaId=crypto.randomUUID();
      sql.exec(`INSERT INTO app_events(sequence,event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
        VALUES(100000,?,?,'message_created',?,'tail','hermes_to_app',2,1,zeroblob(12),zeroblob(16),?,1,1)`,crypto.randomUUID(),now,channel.channelId,now+86400000);
      sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<100000)
        INSERT INTO event_recipients(event_sequence,device_id,acknowledged,device_generation,capability_revision_at_event,responsibility,media_id)
        SELECT x,?,0,?,0,'media_required',? FROM n`,device.deviceId,device.deviceGeneration,mediaId);
      const gap=await measureRows(sql,()=>instance.readEventsV2({...gateway.access,...device,afterCursor:0,limit:1}),state.storage.kv);
      expect(gap.result.kind).toBe("gap");
      expect(gap.result.nextCursor).toBe(1);
      (Reflect.get(globalThis,"__console") as Console ?? console).warn("REVIEW6_MEDIA_ORPHAN_GAP "+JSON.stringify({rows:gap.rows,written:gap.written,kvReads:gap.kvReads,kvWrites:gap.kvWrites,kvCalls:gap.kvCalls}));
      expect(gap.rows+gap.kvReads).toBeLessThanOrEqual(25000);
      const measured=await measureRows(sql,async()=>{
        await expect(instance.acknowledge({...gateway.access,deviceId:device.deviceId,throughCursor:100000})).rejects.toThrow("media_disposition_required");
      },state.storage.kv);
      (Reflect.get(globalThis,"__console") as Console ?? console).warn("REVIEW6_MEDIA_ORPHAN_ACK "+JSON.stringify(measured));
      expect(measured.rows+measured.kvReads).toBeLessThanOrEqual(25000);
      expect(sql.exec("SELECT last_ack_cursor FROM devices WHERE device_id=?",device.deviceId).one().last_ack_cursor).toBe(0);
    });
  });
},60000);
