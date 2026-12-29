// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import { expect,it,vi } from "vitest";
import { enrollGateway,withControlledGatewayAlarms } from "./helpers";
import { loadGateway,sequence,privateCall } from "./retention-adversarial-fixture";
import { measureRows } from "./retention-incident-fixture";

type Meter={rows:number;written:number;kvReads:number;kvWrites:number;kvCalls:number};
export function branchLoadTests(check:(operation:string,meter:Meter,bound?:number)=>void):void {
  it("child delete pages parent receipts when 9999 results name another child",async()=>{
    const {gateway,channels}=await loadGateway();
    await withControlledGatewayAlarms(gateway,async alarm=>{
      await runInDurableObject(gateway.stub,async(instance,state)=>{
        const sql=state.storage.sql,now=Date.now(),child=channels[19]!,parent=channels[0]!;
        sql.exec("UPDATE channels SET parent_channel_id=? WHERE channel_id=?",parent,child);
        sql.exec(`${sequence()} INSERT INTO outbound_requests(request_id,channel_id,fingerprint_hash,result_json,expires_at)
          SELECT 'parent-'||x,json_extract(?,'$['||((x-1)%10)||']'),'f',?,? FROM n`,JSON.stringify(channels),JSON.stringify({success:true,thread_id:"another-child"}),now+86400000);
        sql.exec("UPDATE outbound_requests SET result_json=? WHERE request_id='parent-99991'",JSON.stringify({success:true,thread_id:child}));
        check("child-delete-parent-receipts",await measureRows(sql,()=>instance.deleteChannel({...gateway.access,channelId:child}),state.storage.kv));
        check("child-delete-parent-alarm",await measureRows(sql,()=>alarm(),state.storage.kv));
        // The result must eventually be rewritten, without one turn walking
        // all of its parent's unrelated receipts.
        for(let i=0;i<60;i++) {
          const result=String(sql.exec("SELECT result_json FROM outbound_requests WHERE request_id='parent-99991'").one().result_json);
          if(!result.includes(child)) break;
          check("child-delete-page-"+i,await measureRows(sql,()=>alarm(),state.storage.kv));
        }
        expect(String(sql.exec("SELECT result_json FROM outbound_requests WHERE request_id='parent-99991'").one().result_json)).not.toContain(child);
      });
    });
  },120000);

  it("expired prompt receipts with surviving event references cannot force an expiry scan",async()=>{
    const load=await loadGateway(),{gateway}=load;
    await withControlledGatewayAlarms(gateway,async alarm=>{
      await runInDurableObject(gateway.stub,async(instance,state)=>{
        const {fillEvents,fillReceipt}=await import("./retention-adversarial-fixture");
        const sql=state.storage.sql;
        fillEvents(sql,load);
        fillReceipt(sql,load,"app_prompts");
        sql.exec("UPDATE app_prompts SET state='response_window_closed',expires_at=?",Date.now()-1);
        check("expired-protected-prompt-receipts",await measureRows(sql,()=>alarm(),state.storage.kv));
      });
    });
  },120000);
  it("legacy reads reject a 100000-row expired prefix in bounded work",async()=>{
    const load=await loadGateway(),{gateway}=load;
    await withControlledGatewayAlarms(gateway,async()=>{
      await runInDurableObject(gateway.stub,async(instance,state)=>{
        const {fillEvents}=await import("./retention-adversarial-fixture");
        fillEvents(state.storage.sql,load);
        state.storage.sql.exec("UPDATE app_events SET expires_at=?",Date.now()-1);
        check("legacy-expired-events",await measureRows(state.storage.sql,()=>instance.readEvents({...gateway.access,deviceId:load.devices[0]!.deviceId,afterCursor:0}),state.storage.kv));
        check("legacy-owner-expired-events",await measureRows(state.storage.sql,()=>instance.readEvents({...gateway.access,afterCursor:0}),state.storage.kv));
        const key="retention-legacy-page:v1:"+load.devices[0]!.deviceId;
        let through=state.storage.kv.get<{through:number}>(key)!.through;
        for(let page=0;page<25 && through<100000;page++) {
          check("legacy-prefix-page-"+page,await measureRows(state.storage.sql,()=>instance.readEvents({...gateway.access,deviceId:load.devices[0]!.deviceId,afterCursor:0}),state.storage.kv));
          const next=state.storage.kv.get<{through:number}>(key)!.through;
          expect(next,"invisible legacy pages must keep their place").toBeGreaterThan(through);through=next;
        }
        expect(through).toBe(100000);
        await instance.submitUserMessage({...gateway.access,channelId:load.channels[0]!,clientMessageId:"after-prefix",text:"visible"});
        const visible=await measureRows(state.storage.sql,()=>instance.readEvents({...gateway.access,deviceId:load.devices[0]!.deviceId,afterCursor:0}),state.storage.kv);
        check("legacy-visible-after-prefix",visible);
        expect(visible.result.events).toHaveLength(1);expect(visible.result.events[0]!.messageId).toBe("after-prefix");
      });
    });
  },120000);

  it("legacy invisible pages leave room for a partially used expiry budget",async()=>{
    const load=await loadGateway(),{gateway,channels,devices}=load;
    await withControlledGatewayAlarms(gateway,async()=>{
      await runInDurableObject(gateway.stub,async(instance,state)=>{
        const {fillEvents}=await import("./retention-adversarial-fixture");
        const sql=state.storage.sql,now=Date.now();
        fillEvents(sql,load);
        for(const channel of channels) await instance.deleteChannel({...gateway.access,channelId:channel});
        const home=(await instance.createChannel({...gateway.access,displayName:"After cleanup"})).channelId;
        sql.exec(`${sequence(199)} INSERT INTO app_control_actions(client_action_id,fingerprint_hash,channel_id,device_id,device_generation,capability_revision,control_message_id,hermes_connection_nonce,state,result_json,created_at,expires_at)
          SELECT 'expiry-'||x,'f',?,'device','generation',1,'control-'||x,'connection','requested','{}',?,? FROM n`,home,now,now-1);
        const clock=vi.spyOn(Date,"now").mockReturnValue(Date.now()+61000);
        try {check("legacy-invisible-after-199-expiries",await measureRows(sql,()=>instance.readEvents({...gateway.access,deviceId:devices[0]!.deviceId,afterCursor:0}),state.storage.kv));expect(sql.exec("SELECT COUNT(*) AS n FROM app_control_actions").one().n).toBe(0);}
        finally {clock.mockRestore();}
      });
    });
  },120000);

  it.each(["user_submissions","app_control_actions"] as const)("measures channel receipt eviction at both caps: %s",async table=>{
    const load=await loadGateway(),{gateway,channels}=load;
    await withControlledGatewayAlarms(gateway,async alarm=>{
      await runInDurableObject(gateway.stub,async(instance,state)=>{
        const {fillEvents,fillReceipt}=await import("./retention-adversarial-fixture");
        const {RetentionPressure}=await import("../src/retention-pressure");
        const sql=state.storage.sql,now=Date.now(),channel=channels[0]!;
        if(table==="user_submissions") {
          fillEvents(sql,load);
          sql.exec("UPDATE app_events SET channel_id=? WHERE channel_id=?",channel,channels[1]!);
        }
        fillReceipt(sql,load,table);
        sql.exec(`UPDATE ${table} SET channel_id=? WHERE channel_id=?`,channel,channels[1]!);
        const identity=table==="user_submissions" ? "client_message_id" : "client_action_id";
        const row=sql.exec<{rowid:number;expires_at:number;identity:string}>(`SELECT rowid,expires_at,${identity} AS identity FROM ${table} WHERE channel_id=? ORDER BY rowid LIMIT 1`,channel).one();
        if(table==="user_submissions") {
          const event=sql.exec<{event_sequence:number}>("SELECT event_sequence FROM user_submissions WHERE rowid=?",row.rowid).one();
          sql.exec("DELETE FROM event_recipients WHERE event_sequence=?",event.event_sequence);
          sql.exec("DELETE FROM app_events WHERE sequence=?",event.event_sequence);
        } else {
          sql.exec("UPDATE app_control_actions SET state='requested',result_json='{}' WHERE rowid=?",row.rowid);
          // Leave global headroom to exercise the channel guard specifically.
          sql.exec("UPDATE app_control_actions SET expires_at=? WHERE rowid=(SELECT rowid FROM app_control_actions WHERE channel_id!=? ORDER BY rowid DESC LIMIT 1)",now-1,channel);
          await alarm();
        }
        const pressure=new RetentionPressure(state.storage.kv);
        pressure.start(channel,now);pressure.save(channel,table,[row]);pressure.markRanked(channel,now+86400000,100000);
        state.storage.kv.put("retention-refresh:v2:"+channel,{kind:7,cursor:0,expiry:0,message:"",end:null});
        check(table+"-channel-receipt-eviction",await measureRows(sql,()=>instance.submitUserMessage({...gateway.access,channelId:channel,clientMessageId:"scoped-eviction",text:"hello"}),state.storage.kv));
        expect(sql.exec(`SELECT 1 FROM ${table} WHERE rowid=?`,row.rowid).toArray()).toHaveLength(0);
      });
    });
  },120000);

  it("100000 outbound receipts all fail live-prompt protection filters",async()=>{
    const load=await loadGateway(),{gateway,channels}=load;
    await withControlledGatewayAlarms(gateway,async alarm=>{
      await runInDurableObject(gateway.stub,async(instance,state)=>{
        const {fillReceipt}=await import("./retention-adversarial-fixture");
        const {RetentionPressure}=await import("../src/retention-pressure");
        const {withCleanupBudget}=await import("../src/retention-cleanup");
        const sql=state.storage.sql,now=Date.now();
        fillReceipt(sql,load,"outbound_requests");
        // A real bounded ranking grant permits the twenty live snapshots next
        // to a full receipt table. No quota trigger or cap is changed.
        const pressure=new RetentionPressure(state.storage.kv),cleanup=privateCall<object>(instance,"cleanup");
        pressure.start("",now);
        state.storage.kv.put("retention-refresh:v2:",{kind:0,cursor:0,expiry:0,message:"",end:null});
        expect(withCleanupBudget(()=>Reflect.apply(Reflect.get(cleanup,"reserveRankingAdmission"),cleanup,["",now]))).toBe(true);
        for(const channel of channels) sql.exec(`INSERT INTO app_prompts(prompt_id,channel_id,prompt_message_id,action_fingerprint_hash,prompt_kind,owner_nonce,owner_connection_nonce,state,owner_evidence,aad_version,key_version,nonce,ciphertext,snapshot_created_at,snapshot_expires_at,snapshot_revision,created_at,expires_at,revision)
          VALUES(?,?,'protected','f','approval','owner','connection','open','unknown',2,1,zeroblob(12),zeroblob(16),?,?,1,?,?,1)`,"protected-"+channel,channel,now,now+3600000,now,now+86400000);
        expect(sql.exec(`SELECT COUNT(*) AS n FROM outbound_requests r JOIN app_prompts p
          ON p.channel_id=r.channel_id AND p.prompt_message_id=json_extract(r.result_json,'$.message_id')
          WHERE p.key_version IS NOT NULL AND p.snapshot_expires_at>?`,now).one().n).toBe(100000);
        const sent=await measureRows(sql,()=>instance.submitUserMessage({...gateway.access,channelId:channels[0]!,clientMessageId:"protected-outbound",text:"hello"}),state.storage.kv);
        check("outbound-all-protected-send",sent);
        expect(sent.result.channelId).toBe(channels[0]);
        check("outbound-all-protected-alarm",await measureRows(sql,()=>alarm(),state.storage.kv));
        expect(sql.exec("SELECT COUNT(*) AS n FROM outbound_requests").one().n).toBe(100000);
        sql.exec("UPDATE app_prompts SET state='response_window_closed',key_version=NULL,nonce=NULL,ciphertext=NULL");
      });
    });
  },120000);

  it("a real send resumes channel ranking beyond its saved event boundary",async()=>{
    const load=await loadGateway(),{gateway,channels}=load;
    await withControlledGatewayAlarms(gateway,async()=>{
      await runInDurableObject(gateway.stub,async(instance,state)=>{
        const {fillEvents}=await import("./retention-adversarial-fixture");
        const {RetentionPressure}=await import("../src/retention-pressure");
        fillEvents(state.storage.sql,load);
        const channel=channels[0]!,pressure=new RetentionPressure(state.storage.kv);
        pressure.start(channel,Date.now());pressure.markThrough(channel,0);pressure.markDeadline(channel,Date.now()+86400000);
        state.storage.kv.put("retention-refresh:v2:"+channel,{kind:1,cursor:0,expiry:0,message:"",end:null});
        state.storage.kv.delete("retention-guards:v3:user_submissions");
        check("channel-ranking-catch-up-send",await measureRows(state.storage.sql,()=>instance.submitUserMessage({...gateway.access,channelId:channel,clientMessageId:"channel-catch-up",text:"hello"}),state.storage.kv));
        expect(pressure.rankedThrough(channel)).toBeGreaterThan(0);
      });
    });
  },120000);

  it("a receipt ranking cursor seeks directly into an equal-expiry suffix",async()=>{
    const load=await loadGateway(),{gateway}=load;
    await withControlledGatewayAlarms(gateway,async alarm=>{
      await runInDurableObject(gateway.stub,async(_instance,state)=>{
        const {fillReceipt}=await import("./retention-adversarial-fixture");
        const {RetentionPressure}=await import("../src/retention-pressure");
        const sql=state.storage.sql;
        fillReceipt(sql,load,"app_prompt_answers");
        const last=sql.exec<{rowid:number;expires_at:number}>("SELECT rowid,expires_at FROM app_prompt_answers ORDER BY rowid DESC LIMIT 1").one();
        new RetentionPressure(state.storage.kv).start("",Date.now());
        state.storage.kv.put("retention-refresh:v2:",{kind:3,cursor:99900,expiry:last.expires_at,message:"",end:{...last,message_id:""}});
        check("deep-receipt-ranking",await measureRows(sql,()=>alarm(),state.storage.kv));
      });
    });
  },120000);

  it("covers the one-time first-device snapshot at its 2000 active-event cap",async()=>{
    const gateway=await enrollGateway(),channels:string[]=[];
    for(let i=0;i<32;i++) channels.push((await gateway.stub.createChannel({...gateway.access,displayName:"First "+i})).channelId);
    await withControlledGatewayAlarms(gateway,async()=>{
      await runInDurableObject(gateway.stub,async(instance,state)=>{
        const sql=state.storage.sql,now=Date.now();
        sql.exec(`${sequence(2000)} INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
          SELECT 'first'||x,?,'message_created',json_extract(?,'$['||((x-1)%32)||']'),'first'||x,'hermes_to_app',2,1,zeroblob(12),zeroblob(16),?,0,1 FROM n`,now,JSON.stringify(channels),now+86400000);
        sql.exec("INSERT INTO active_event_refs SELECT sequence,channel_id,28 FROM app_events");
        // Deleted-channel unowned history has already lost dispatch refs. Its
        // expired rows must not participate in a first device custody claim.
        sql.exec(`${sequence(98000)} INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
          SELECT 'gone'||x,?,'message_created','gone-channel-'||(x%32),'gone'||x,'hermes_to_app',2,1,zeroblob(12),zeroblob(16),?,0,1 FROM n`,now,now-1);
        expect(sql.exec("SELECT COUNT(*) AS n FROM active_event_refs").one().n).toBe(2000);
        // This one-time custody claim has 2000 writes, rather than the 200-row
        // deletion allowance. Keep its synchronous ownership semantics and
        // publish the separate fixed bound; it cannot recur for later devices.
        check("first-device-snapshot-2000",await measureRows(sql,()=>instance.registerDevice({...gateway.access,deviceId:crypto.randomUUID()}),state.storage.kv),100000);
      });
    });
  },120000);

  it("alarms clear finished push fences and expired bound/unbound media actions",async()=>{
    const load=await loadGateway(),{gateway,channels,devices}=load;
    await withControlledGatewayAlarms(gateway,async alarm=>{
      await runInDurableObject(gateway.stub,async(_instance,state)=>{
        const sql=state.storage.sql,now=Date.now();
        sql.exec("INSERT INTO retention_push_supersessions VALUES(?,?,?)",channels[0]!,1,now-1);
        for(const [id,media] of [["unbound",null],["bound","fenced-object"]] as const) sql.exec(`INSERT INTO media_actions(media_action_id,state,media_id,device_id,device_generation,created_at,expires_at,revision)
          VALUES(?,'cancelled',?,?,?,?,?,1)`,id,media,devices[0]!.deviceId,devices[0]!.deviceGeneration,now-31*86400000,now-1);
        sql.exec(`INSERT INTO media_objects(media_id,media_action_id,r2_key,state,direction,plaintext_size,encoded_size,physical_attempt_id,envelope_key_version,r2_etag,created_at,expires_at,revision)
          VALUES('fenced-object','bound','fenced-key','FENCED','app_to_hermes',1,1,'attempt',1,'etag',?,?,1)`,now-31*86400000,now-1);
        check("cleanup-marker-and-action-expiry",await measureRows(sql,()=>alarm(),state.storage.kv));
        expect(sql.exec("SELECT 1 FROM retention_push_supersessions").toArray()).toHaveLength(0);
        expect(sql.exec("SELECT 1 FROM media_actions").toArray()).toHaveLength(0);
      });
    });
  },120000);

  it("a byte-full gateway defers optional push backfill without a scan",async()=>{
    const load=await loadGateway(),{gateway,devices}=load;
    await withControlledGatewayAlarms(gateway,async alarm=>{
      await runInDurableObject(gateway.stub,async(instance,state)=>{
        const {fillEvents}=await import("./retention-adversarial-fixture");
        const {MAX_RETAINED_BYTES}=await import("../src/retained-limits");
        const sql=state.storage.sql;
        fillEvents(sql,load);
        instance.testSetFcmSender({send:async()=>({outcome:"configuration",ioSettlement:"settled"})});
        await instance.registerPushToken({...gateway.access,deviceId:devices[0]!.deviceId,provider:"fcm",token:"c".repeat(32)});
        const goal=MAX_RETAINED_BYTES-64*1024-100;
        const bytes=()=>Number(sql.exec("SELECT bytes FROM retained_totals WHERE singleton=1").one().bytes);
        // Real ciphertext shapes stay below the 4096-character text envelope.
        // SQL guards stay installed while this reaches the hard byte edge.
        const add=Math.floor((goal-bytes())/100000);
        expect(add).toBeLessThan(4096);
        sql.exec("UPDATE app_events SET ciphertext=zeroblob(?)",16+add);
        const extra=goal-bytes();
        sql.exec("UPDATE app_events SET ciphertext=zeroblob(?) WHERE sequence=100000",16+add+extra);
        expect(bytes()).toBe(goal);
        check("byte-full-push-backfill-alarm",await measureRows(sql,()=>alarm(),state.storage.kv));
      });
    });
  },120000);

}
