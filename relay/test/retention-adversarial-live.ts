// SPDX-License-Identifier: MIT
import { runInDurableObject,SELF } from "cloudflare:test";
import { expect,it,vi } from "vitest";
import { MAX_APP_EVENTS } from "../src/limits";
import { fixedBaseV2Capabilities } from "../src/app-protocol";
import { qualifyMediaGateway,withControlledGatewayAlarms } from "./helpers";
import { connectStockFixtureHermes } from "./stock-fixture";
import { fillEvents,loadGateway,privateCall,sequence } from "./retention-adversarial-fixture";
import { measureGatewayRows,measureRows } from "./retention-incident-fixture";

type Meter={rows:number;written:number;kvReads:number;kvWrites:number;kvCalls:number};
export function liveLoadTests(check:(operation:string,meter:Meter,bound?:number)=>void):void {
  it("real request, socket media and prompt paths with 100000 retained events",async()=>{
    const load=await loadGateway(),{gateway,channels,devices}=load;
    check("media-admission",await measureGatewayRows(gateway,()=>qualifyMediaGateway(gateway)));
    await gateway.stub.testSetNewHermesConnectionDescriptorProfile("rich");
    const device=devices[0]!;
    const profile=await gateway.stub.putCapabilityProfile({...gateway.access,...device,expectedRevision:0,capabilities:["history_gap_counts","interactive_prompts","private_media"]});
    const admission={...gateway.access,...device,capabilityRevision:profile.capabilityRevision,
      acceptedCapabilities:[...fixedBaseV2Capabilities,"history_gap_counts","interactive_prompts","private_media"] as const};
    await withControlledGatewayAlarms(gateway,async alarm=>{
      const socket=await connectStockFixtureHermes(gateway);
      try {
        socket.send({type:"hello",platform:"relay",botId:""});await socket.next();
        await runInDurableObject(gateway.stub,(_instance,state)=>fillEvents(state.storage.sql,load));
        const request=await measureGatewayRows(gateway,()=>SELF.fetch(`https://relay.test/v1/relay/gateways/${gateway.gatewayId}/messages`,{
          method:"POST",headers:{authorization:`Bearer test-account:${gateway.accountId}`,"content-type":"application/json"},
          body:JSON.stringify({channelId:channels[1]!,clientMessageId:"load-http",text:"hello"}),
        }));
        expect(request.result.status).toBe(201);check("http-user-send",request);
        await runInDurableObject(gateway.stub,async(instance,state)=>{
          const sql=state.storage.sql,server=state.getWebSockets("hermes")[0]!;
          let result:{success:boolean;message_id:string}|undefined;
          const original=server.send.bind(server);
          server.send=data=>{if(typeof data==="string") for(const line of data.trim().split("\n")) {
            const frame=JSON.parse(line) as {type:string;result:typeof result};if(frame.type==="outbound_result") result=frame.result;
          } original(data);};
          try {
            check("socket-prompt-create",await measureRows(sql,()=>instance.webSocketMessage(server,JSON.stringify({type:"outbound",requestId:"abcdef1234567890abcdef1234567890",action:{
              op:"prompt",chat_id:channels[1]!,content:"Approve?",prompt_kind:"approval",prompt_id:"abcdef.12345678",timeout_s:3600,
              options:[{id:"once",label:"Allow Once",style:"primary"},{id:"deny",label:"Deny",style:"danger"}],reply_to:null,metadata:{},
            }})),state.storage.kv));
            expect(result).toMatchObject({success:true});
            check("prompt-answer",await measureRows(sql,()=>instance.submitPromptAnswer({...admission,type:"answer_prompt",channelId:channels[1]!,promptId:"abcdef.12345678",promptMessageId:result!.message_id,optionId:"once",answerId:crypto.randomUUID()}),state.storage.kv));
            const body=new TextEncoder().encode("load media");
            const sha256=[...new Uint8Array(await crypto.subtle.digest("SHA-256",body))].map(x=>x.toString(16).padStart(2,"0")).join("");
            const mediaActionId=crypto.randomUUID(),clientMessageId=crypto.randomUUID();
            const upload=await measureRows(sql,()=>instance.uploadAppMedia({...admission,media:{mediaActionId,clientMessageId,channelId:channels[1]!,mediaKind:"document",mime:"text/plain",filename:"load.txt",size:body.length,declaredSha256:sha256},body:new ReadableStream({start(c){c.enqueue(body);c.close();}})}),state.storage.kv);
            check("media-upload",upload);
            const mediaId=upload.result.status.mediaId!;
            const media=await measureRows(sql,()=>instance.submitUserMedia({...admission,action:{type:"send_media",channelId:channels[1]!,clientMessageId,mediaActionId,mediaId,mediaKind:"document",caption:"load"}}),state.storage.kv);
            check("user-media-send",media);
            check("socket-media-inbound-ack",await measureRows(sql,()=>instance.webSocketMessage(server,JSON.stringify({type:"inbound_ack",bufferId:media.result.bufferId})),state.storage.kv));
            // The object is real; every large link has a retained event owner.
            sql.exec("INSERT OR IGNORE INTO media_links(media_id,link_kind,link_id,expires_at) SELECT ?,'app_event',event_id,expires_at FROM app_events",mediaId);
            expect(Number(sql.exec("SELECT COUNT(*) AS n FROM media_links").one().n)).toBeGreaterThanOrEqual(100000);
            sql.exec("UPDATE event_recipients SET responsibility='media_required',media_id=?,capability_revision_at_event=? WHERE device_id=? AND event_sequence<=100000",mediaId,profile.capabilityRevision,device.deviceId);
            check("media-missing-dispositions-100000",await measureRows(sql,async()=>{
              await expect(instance.acknowledge({...admission,throughCursor:100000})).rejects.toThrow("media_disposition_required");
            },state.storage.kv));
            const incomplete=Array.from({length:MAX_APP_EVENTS},()=>({eventId:crypto.randomUUID(),mediaId,disposition:"failed" as const,reason:"user_declined" as const}));
            check("media-insufficient-dispositions-"+MAX_APP_EVENTS,await measureRows(sql,async()=>{
              await expect(instance.acknowledge({...admission,throughCursor:100000,mediaDispositions:incomplete})).rejects.toThrow("media_disposition_required");
            },state.storage.kv));
            expect(sql.exec("SELECT last_ack_cursor FROM devices WHERE device_id=?",device.deviceId).one().last_ack_cursor).toBe(0);
            sql.exec("UPDATE event_recipients SET responsibility='fallback_only',media_id=NULL,capability_revision_at_event=0 WHERE device_id=? AND event_sequence<=100000",device.deviceId);
            check("media-ack",await measureRows(sql,()=>instance.acknowledge({...admission,throughCursor:media.result.sequence,mediaDispositions:[{eventId:media.result.eventId,mediaId,disposition:"saved",size:body.length,sha256}]}),state.storage.kv));
            sql.exec("DELETE FROM media_links WHERE media_id=?",mediaId);
            const oldest=sql.exec<{event_id:string;sequence:number}>("SELECT event_id,sequence FROM app_events ORDER BY sequence LIMIT 1").one();
            sql.exec("INSERT INTO media_links(media_id,link_kind,link_id,expires_at) VALUES(?,'app_event',?,?)",mediaId,oldest.event_id,Date.now()+86400000);
            sql.exec("UPDATE app_events SET expires_at=? WHERE sequence=?",Date.now()-1,oldest.sequence);
            check("media-expiry-alarm",await measureRows(sql,()=>alarm(),state.storage.kv));
            // Keep all other prompts alive; only this valid encrypted snapshot expires.
            const deadline=Number(sql.exec("SELECT snapshot_expires_at FROM app_prompts WHERE prompt_id='abcdef.12345678'").one().snapshot_expires_at);
            const clock=vi.spyOn(Date,"now").mockReturnValue(deadline+1);
            try {check("prompt-expiry-alarm",await measureRows(sql,()=>alarm(),state.storage.kv));}
            finally {clock.mockRestore();}
            check("links-channel-delete",await measureRows(sql,()=>instance.deleteChannel({...gateway.access,channelId:channels[2]!}),state.storage.kv));
          } finally {server.send=original;}
        });
      } finally {socket.close();}
    });
  },120000);

  it("full live queue and live prompt inventory preserve their hard caps",async()=>{
    const load=await loadGateway(),{gateway,channels}=load;
    for(let i=channels.length;i<32;i++) channels.push((await gateway.stub.createChannel({...gateway.access,displayName:"Queue "+i})).channelId);
    await withControlledGatewayAlarms(gateway,async alarm=>{
      await runInDurableObject(gateway.stub,async(instance,state)=>{
        const sql=state.storage.sql,now=Date.now(),ids=JSON.stringify(channels);
        sql.exec(`${sequence(500)} INSERT INTO inbound_queue(buffer_id,channel_id,client_message_id,aad_version,direction,key_version,nonce,ciphertext,expires_at,created_at,revision)
          SELECT 'q'||x,json_extract(?,'$['||((x-1)%32)||']'),'q'||x,2,'app_to_hermes',1,zeroblob(12),zeroblob(16),?,?,1 FROM n`,ids,now+86400000,now);
        expect(sql.exec("SELECT COUNT(*) AS n FROM inbound_queue").one().n).toBe(500);
        // One expired slot; the other 499 must fail the cleanup filter.
        sql.exec("UPDATE inbound_queue SET expires_at=? WHERE sequence=1",now-1);
        check("full-queue-admission",await measureRows(sql,()=>instance.submitUserMessage({...gateway.access,channelId:channels[0]!,clientMessageId:"queue-load",text:"hello"}),state.storage.kv));
        expect(sql.exec("SELECT COUNT(*) AS n FROM inbound_queue").one().n).toBe(500);
        // Active snapshots have a separate hard 2000-slot cap; ordinary
        // history can hold 100000 terminal prompt receipts, tested separately.
        sql.exec(`${sequence(1999)} INSERT INTO app_prompts(prompt_id,channel_id,prompt_message_id,action_fingerprint_hash,prompt_kind,owner_nonce,owner_connection_nonce,state,owner_evidence,aad_version,key_version,nonce,ciphertext,snapshot_created_at,snapshot_expires_at,snapshot_revision,created_at,expires_at,revision)
          SELECT 'live'||x,json_extract(?,'$['||((x-1)%32)||']'),'live'||x,'f','approval','owner','connection','open','unknown',2,1,zeroblob(12),zeroblob(16),?,?,1,?,?,1 FROM n`,ids,now,now+3600000,now,now+86400000);
        check("live-prompts-alarm",await measureRows(sql,()=>alarm(),state.storage.kv));
        // Exercise both local and global expiry queue branches.
        sql.exec("UPDATE inbound_queue SET expires_at=? WHERE sequence<=50",now-1);
        check("queue-expiry-alarm",await measureRows(sql,()=>alarm(),state.storage.kv));
        const serving=Reflect.get(instance,"operationServingAvailable");
        Reflect.set(instance,"operationServingAvailable",()=>false);
        try {check("serving-paused-push",await measureRows(sql,()=>privateCall<Promise<void>>(instance,"deliverDuePushes",privateCall(instance,"meta"),now),state.storage.kv));}
        finally {Reflect.set(instance,"operationServingAvailable",serving);}
        // These are synthetic future snapshots. Do not leave fake ciphertext
        // for a later test's deliberately advanced clock to try to decrypt.
        sql.exec("UPDATE app_prompts SET state='response_window_closed',key_version=NULL,nonce=NULL,ciphertext=NULL");
      });
    });
  },120000);
}
