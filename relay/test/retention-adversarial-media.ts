// SPDX-License-Identifier: MIT
import { env,runInDurableObject } from "cloudflare:test";
import { expect,it } from "vitest";
import { fixedBaseV2Capabilities } from "../src/app-protocol";
import { qualifyMediaGateway,withControlledGatewayAlarms } from "./helpers";
import { fillEvents,loadGateway } from "./retention-adversarial-fixture";
import { measureRows } from "./retention-incident-fixture";

type Meter={rows:number;written:number;kvReads:number;kvWrites:number;kvCalls:number};
export function mediaCleanupLoadTests(check:(operation:string,meter:Meter,bound?:number)=>void):void {
  it.each(["stock-collision","many-links","collision-retry","collision-expiry","head-recovery","head-unknown","head-absent","delete-unknown"] as const)("measures media cleanup branches with retained history: %s",async mode=>{
    const load=await loadGateway(),{gateway,devices,channels}=load;
    await qualifyMediaGateway(gateway);
    const device=devices[0]!;
    const profile=await gateway.stub.putCapabilityProfile({...gateway.access,...device,expectedRevision:0,capabilities:["private_media"]});
    const admission={...gateway.access,...device,capabilityRevision:profile.capabilityRevision,acceptedCapabilities:[...fixedBaseV2Capabilities,"private_media"] as const};
    await withControlledGatewayAlarms(gateway,async alarm=>{
      await runInDurableObject(gateway.stub,async(instance,state)=>{
        const sql=state.storage.sql,actual=Reflect.get(env,"HERMES_MEDIA_BUCKET") as R2Bucket;
        fillEvents(sql,load);
        const body=Uint8Array.of(2),sha256=[...new Uint8Array(await crypto.subtle.digest("SHA-256",body))].map(x=>x.toString(16).padStart(2,"0")).join("");
        const mediaActionId=crypto.randomUUID(),clientMessageId=crypto.randomUUID();
        const input=()=>({...admission,media:{mediaActionId,clientMessageId,channelId:channels[0]!,mediaKind:"document" as const,mime:"text/plain",filename:"branch.txt",size:1,declaredSha256:sha256},body:new ReadableStream<Uint8Array>({start(c){c.enqueue(body);c.close();}})});
        const cancel={...admission,mediaActionId};
        const proxy=(overrides:Record<string,unknown>)=>new Proxy(actual,{get(bucket,key){const override=Reflect.get(overrides,key);if(override!==undefined) return override;const value=Reflect.get(bucket,key);return typeof value==="function" ? value.bind(bucket) : value;}});
        try {
          if(mode==="stock-collision") {
            instance.testSetMediaBucket(proxy({put:async()=>null}));
            check("media-stock-collision-cleanup",await measureRows(sql,async()=>{
              await expect(instance.uploadStockMedia({...gateway.access,media:{mime:"text/plain",filename:"stock.txt",size:1},body:input().body})).rejects.toThrow("media_outcome_unknown");
            },state.storage.kv));
            return;
          }
          if(mode.startsWith("collision")) {
            instance.testSetMediaBucket(proxy({put:async()=>null}));
            check("media-"+mode+"-upload",await measureRows(sql,async()=>{await expect(instance.uploadAppMedia(input())).rejects.toThrow("media_outcome_unknown");},state.storage.kv));
            if(mode==="collision-retry") {
              instance.testSetMediaBucket(actual);
              check("media-collision-retry",await measureRows(sql,()=>instance.uploadAppMedia(input()),state.storage.kv));
            } else {
              sql.exec("UPDATE media_actions SET expires_at=? WHERE media_action_id=?",Date.now()-1,mediaActionId);
              sql.exec("UPDATE media_objects SET expires_at=? WHERE media_action_id=?",Date.now()-1,mediaActionId);
              check("media-collision-expiry",await measureRows(sql,()=>alarm(),state.storage.kv));
            }
            return;
          }
          if(mode.startsWith("head-")) {
            instance.testSetMediaBucket(proxy({put:(async(key,value,options)=>{await actual.put(key,value,options);throw new Error("unknown_initial_marker");}) as R2Bucket["put"]}));
            check("media-"+mode+"-unknown-create",await measureRows(sql,async()=>{await expect(instance.uploadAppMedia(input())).rejects.toThrow();},state.storage.kv));
            instance.testSetMediaBucket(mode==="head-unknown" ? proxy({head:async()=>{throw new Error("unknown_head");}}) : mode==="head-absent" ? proxy({head:async()=>null}) : actual);
            check("media-"+mode+"-cancel",await measureRows(sql,()=>instance.cancelMediaAction(cancel),state.storage.kv));
            return;
          }
          const uploaded=await instance.uploadAppMedia(input()),mediaId=uploaded.status.mediaId!;
          if(mode==="many-links") {
            // Defensive SQL-valid fanout: every link has a retained event owner.
            // This is stronger than the small fanout of an ordinary upload.
            sql.exec("INSERT INTO media_links(media_id,link_kind,link_id,expires_at) SELECT ?,'app_event',event_id,expires_at FROM app_events",mediaId);
          }
          check("media-"+mode+"-cancel",await measureRows(sql,()=>instance.cancelMediaAction(cancel),state.storage.kv));
          if(mode==="delete-unknown") instance.testSetMediaBucket(proxy({delete:(async(key)=>{await actual.delete(key);throw new Error("unknown_delete");}) as R2Bucket["delete"]}));
          check("media-"+mode+"-alarm",await measureRows(sql,()=>alarm(),state.storage.kv));
          if(mode==="delete-unknown") expect(sql.exec("SELECT state FROM media_object_writes WHERE write_kind='DELETE'").one().state).toBe("WRITE_UNKNOWN");
        } finally {instance.testSetMediaBucket(actual);}
      });
    });
  },120000);
}
