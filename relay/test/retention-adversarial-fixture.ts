// SPDX-License-Identifier: MIT
import { seedLegacyDevice } from "./legacy-cloud-fixture";
import { expect } from "vitest";
import { enrollGateway } from "./helpers";
import type { GatewayRelay } from "../src";
import { GapBudget } from "../src/retention-gap-budget";
import { RetentionPressure } from "../src/retention-pressure";

export const MANY=100000;
export const sequence=(n=MANY)=>`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<${n})`;
export async function loadGateway() {
  const gateway=await enrollGateway();
  const channels:string[]=[];
  for(let i=0;i<20;i++) channels.push((await gateway.stub.createChannel({...gateway.access,displayName:"Load "+i})).channelId);
  const devices=[];
  for(let i=0;i<10;i++) devices.push(await seedLegacyDevice(gateway));
  return {gateway,channels,devices};
}
export type Load=Awaited<ReturnType<typeof loadGateway>>;
export function fillEvents(sql:SqlStorage,load:Load,count=MANY,deviceCount=1,legacyRecipients=false):void {
  const now=Date.now(),ids=JSON.stringify(load.channels);
  sql.exec(`${sequence(count)} INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
    SELECT 'e'||x,?,'message_created',json_extract(?,'$['||((x-1)%20)||']'),'m'||x,'hermes_to_app',2,1,zeroblob(12),zeroblob(16),?,?,1 FROM n`,now,ids,now+86400000,deviceCount);
  for(const device of load.devices.slice(0,deviceCount)) sql.exec(`INSERT INTO event_recipients(event_sequence,device_id,acknowledged,device_generation)
    SELECT sequence,?,0,? FROM app_events`,device.deviceId,legacyRecipients ? "" : device.deviceGeneration);
  expect(sql.exec("SELECT COUNT(*) AS n FROM app_events").one().n).toBe(count);
  expect(sql.exec("SELECT COUNT(*) AS n FROM event_recipients").one().n).toBe(count*deviceCount);
}
export const receipts=["user_submissions","outbound_requests","app_prompts","app_prompt_answers","app_control_actions"] as const;
export type Receipt=typeof receipts[number];
export function fillReceipt(sql:SqlStorage,load:Load,table:Receipt):void {
  const now=Date.now(),owner=`json_extract(?,'$['||((x-1)%20)||']')`,ids=JSON.stringify(load.channels);
  if(table==="user_submissions") sql.exec(`${sequence()} INSERT INTO user_submissions(channel_id,client_message_id,content_hash,buffer_id,event_id,event_sequence,expires_at)
    SELECT ${owner},'m'||x,'f','b'||x,'e'||x,x,? FROM n`,ids,now+86400000);
  if(table==="outbound_requests") sql.exec(`${sequence()} INSERT INTO outbound_requests(request_id,channel_id,fingerprint_hash,result_json,expires_at)
    SELECT 'r'||x,${owner},'f','{"message_id":"protected"}',? FROM n`,ids,now+86400000);
  if(table==="app_prompts") sql.exec(`${sequence()} INSERT INTO app_prompts(prompt_id,channel_id,prompt_message_id,action_fingerprint_hash,prompt_kind,owner_nonce,owner_connection_nonce,state,owner_evidence,aad_version,snapshot_created_at,snapshot_expires_at,snapshot_revision,created_at,expires_at,revision)
    SELECT 'p'||x,${owner},'m'||x,'f','approval','owner','connection','response_window_closed','unknown',2,?,?,1,?,?,1 FROM n`,ids,now,now+3600000,now,now+86400000);
  if(table==="app_prompt_answers") sql.exec(`${sequence()} INSERT INTO app_prompt_answers(answer_id,prompt_id,channel_id,prompt_message_id,option_id,fingerprint_hash,device_id,device_generation,capability_revision,control_message_id,buffer_id,delivery_connection_nonces_json,state,result_json,created_at,expires_at,revision)
    SELECT 'a'||x,'p'||x,${owner},'m'||x,'once','f','device','generation',1,'c'||x,'b'||x,'[]','outcome_unknown','{}',?,?,1 FROM n`,ids,now,now+86400000);
  if(table==="app_control_actions") sql.exec(`${sequence()} INSERT INTO app_control_actions(client_action_id,fingerprint_hash,channel_id,device_id,device_generation,capability_revision,control_message_id,hermes_connection_nonce,state,result_json,created_at,expires_at)
    SELECT 'a'||x,'f',${owner},'device','generation',1,'c'||x,'connection','reserved',NULL,?,? FROM n`,ids,now,now+86400000);
  expect(sql.exec(`SELECT COUNT(*) AS n FROM ${table}`).one().n).toBe(MANY);
}
export function fillPressure(kv:SyncKvStorage,channel:string):void {
  const pressure=new RetentionPressure(kv);
  pressure.start(channel,Date.now());
  pressure.save(channel,"events2",Array.from({length:MANY},(_,i)=>i+1));
  pressure.markRanked(channel,Date.now()+86400000,MANY);
  kv.put(`retention-refresh:v2:${channel}`,{kind:7,cursor:0,expiry:0,message:"",end:null});
}
export function privateCall<T>(instance:GatewayRelay,name:string,...args:unknown[]):T {
  return Reflect.apply(Reflect.get(instance,name),instance,args) as T;
}

/** Seed a valid sparse tree, with the same 64-way nodes as the live writer.
 * Loading is outside measured entry points. The real ACK trims this tree. */
export function fillLossTree(kv:SyncKvStorage,device:string,generation:string,channel:string,count=100000):void {
  const budget=new GapBudget(kv),key=`retention-gap:v1:index:${device}:${generation}:${channel}:`;
  let id=0;
  let refs:Array<{id:number;last:number;count:number}>=[];
  for(let start=1;start<=count;start+=64) {
    const values=Array.from({length:Math.min(64,count-start+1)},(_,i)=>(start+i)*2);
    budget.put(key+(++id),{values});
    refs.push({id,last:values.at(-1)!,count:values.length});
  }
  while(refs.length>1) {
    const next:typeof refs=[];
    for(let i=0;i<refs.length;i+=64) {
      const children=refs.slice(i,i+64);
      budget.put(key+(++id),{children});
      next.push({id,last:children.at(-1)!.last,count:children.reduce((sum,child)=>sum+child.count,0)});
    }
    refs=next;
  }
  budget.put("retention-gap:v1:next",id);
  budget.put(key,{pending:refs[0]!,reported:null});
}
