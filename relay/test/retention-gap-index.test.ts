// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import { expect, it } from "vitest";
import { RetentionGapIndex } from "../src/retention-gap-index";
import { fixedBaseV2Capabilities } from "../src/app-protocol";
import { connectHermes, enrollGateway, withControlledGatewayAlarms } from "./helpers";
import { measureRows } from "./retention-incident-fixture";
import { rng } from "./retention-invariant-fixture";
import { fillLossTree } from "./retention-adversarial-fixture";

it("subtracts only the evicted messages covered by an ACK of an earlier real page", async () => {
  const gateway = await enrollGateway(), deviceId = crypto.randomUUID();
  const device = await gateway.stub.registerDevice({ ...gateway.access, deviceId });
  const profile = await gateway.stub.putCapabilityProfile({ ...gateway.access, ...device, expectedRevision:0, capabilities:["history_gap_counts"] });
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName:"ACK race" });
  await withControlledGatewayAlarms(gateway, async () => {
    const socket = await connectHermes(gateway.gatewayId,gateway.secret);
    try {
      socket.send({ type:"hello",platform:"relay",botId:"" }); await socket.next();
      for (let i=1;i<=8;i++) {
        socket.send({ type:"outbound",requestId:"partial-ack-"+i,action:{ op:"send",chat_id:channel.channelId,content:"event "+i } });
        expect(await socket.next()).toMatchObject({ result:{ success:true } });
      }
      const admission = { ...gateway.access,...device,capabilityRevision:profile.capabilityRevision,
        acceptedCapabilities:[...fixedBaseV2Capabilities,"history_gap_counts" as const] };
      expect(await gateway.stub.readEventsV2({ ...admission,afterCursor:0,limit:5 })).toMatchObject({ kind:"events",nextCursor:5 });
      await runInDurableObject(gateway.stub,(instance,state) => {
        Reflect.apply(Reflect.get(instance,"commitAlarmMutation"),instance,[() => {
          for (const sequence of [2,6]) Reflect.apply(Reflect.get(instance,"removeRetainedEvent"),instance,[
            state.storage.sql.exec("SELECT sequence,event_id,channel_id,message_id FROM app_events WHERE sequence=?",sequence).one(),Date.now()]);
        }]);
      });
      await gateway.stub.acknowledge({ ...admission,throughCursor:5 });
      expect(await gateway.stub.readEventsV2({ ...admission,afterCursor:5 })).toMatchObject({ kind:"gap",nextCursor:6,
        gap:{ missed:[{ channelId:channel.channelId,messageCount:1 }] } });
      await gateway.stub.acknowledge({ ...admission,throughCursor:6 });
      await runInDurableObject(gateway.stub,(_instance,state) => {
        expect(state.storage.sql.exec("SELECT * FROM history_gap_counts").toArray()).toHaveLength(0);
      });
    } finally { socket.close(); }
  });
});

it("bounds a large out-of-order loss prefix and reclaims frozen and pending trees safely", async () => {
  const gateway = await enrollGateway();
  await runInDurableObject(gateway.stub,async (_instance,state) => {
    const kv = state.storage.kv, index = new RetentionGapIndex(kv), random = rng(160003);
    const values = Array.from({ length:8192 },(_,i)=>i+1);
    for (let i=values.length-1;i>0;i--) { const j=random(i+1); [values[i],values[j]]=[values[j]!,values[i]!]; }
    const reported = new Set(values.slice(0,4096)), pending = new Set(values.slice(4096));
    for (const value of reported) index.add("device","generation","channel",value);
    index.freeze("device","generation","channel");
    for (const value of pending) index.add("device","generation","channel",value);
    const measured = await measureRows(state.storage.sql,async () => {
      expect(index.acknowledge("device","generation","channel",4000,false)).toEqual({
        pending:[...pending].filter(x=>x<=4000).length,reported:[...reported].filter(x=>x<=4000).length });
    },kv);
    expect(measured.kvReads,"prefix reads depend on tree height").toBeLessThanOrEqual(40);
    expect(index.acknowledge("device","generation","channel",4000,true)).toEqual({
      pending:0,reported:[...reported].filter(x=>x>4000).length });
    index.forget("device","generation","channel");
    index.add("device","generation","channel",9000);
    for (let i=0;i<100 && index.hasGarbage();i++) index.drainGarbage();
    expect(index.hasGarbage()).toBe(false);
    expect(index.acknowledge("device","generation","channel",9000,false)).toEqual({ pending:1,reported:0 });
  });
});

it("caps gateway-wide loss evidence including garbage left by repeated eviction", async () => {
  const gateway=await enrollGateway();
  await runInDurableObject(gateway.stub,(_instance,state)=>{
    const index=new RetentionGapIndex(state.storage.kv,262144);
    for(let cycle=0;cycle<8;cycle++) {
      for(let sequence=1;sequence<=10000;sequence++) index.add("device","generation","channel",cycle*20000+sequence*2);
      index.forget("device","generation","channel");
    }
    const bytes=[...state.storage.kv.list({prefix:"retention-gap:v1:"})].reduce((sum,[key,value])=>sum+new TextEncoder().encode(key+JSON.stringify(value)).byteLength+128,0);
    expect(bytes,"gateway gap bytes must include unreachable trees awaiting GC").toBeLessThanOrEqual(262144);
  });
},30000);

it("stores a long consecutive loss as a range and keeps prefix counts exact",async()=>{
  const gateway=await enrollGateway();
  await runInDurableObject(gateway.stub,(_instance,state)=>{
    const index=new RetentionGapIndex(state.storage.kv);
    for(let i=1;i<=20000;i++) expect(index.add("device","generation","channel",i)).toBe(true);
    const bytes=[...state.storage.kv.list({prefix:"retention-gap:v1:"})].reduce((sum,[key,value])=>sum+new TextEncoder().encode(key+JSON.stringify(value)).byteLength+128,0);
    expect(bytes).toBeLessThan(2048);
    expect(index.acknowledge("device","generation","channel",15000,false)).toEqual({pending:15000,reported:0});
  });
},30000);

it("keeps new saturated losses after an ACK of a frozen saturated report",async()=>{
  const gateway=await enrollGateway();
  await runInDurableObject(gateway.stub,(_instance,state)=>{
    const index=new RetentionGapIndex(state.storage.kv,131072);
    expect(index.add("device","generation","channel",1)).toBe(false);
    index.freeze("device","generation","channel");
    expect(()=>index.freeze("device","generation","channel")).toThrow("retention_gap_report_already_frozen");
    expect(index.add("device","generation","channel",3)).toBe(false);
    expect(index.acknowledge("device","generation","channel",2,true).saturated).toBe(true);
    expect(index.acknowledge("device","generation","channel",Infinity,true)).toEqual({pending:0,reported:0});
  });
});

it("upgrades an old unmetered gap store in bounded pages",async()=>{
  const gateway=await enrollGateway();
  await runInDurableObject(gateway.stub,async(_instance,state)=>{
    const kv=state.storage.kv;
    // Test migration without replaying 12,000 insertions: the existing sparse
    // tree fixture retains all losses in 194 records, spanning three real pages.
    fillLossTree(kv,"device","generation","channel",12000);
    kv.delete("retention-gap-budget:v1");
    let upgraded=new RetentionGapIndex(kv);
    let turns=0,maxReads=0;
    while(upgraded.hasGarbage()) {
      const measured=await measureRows(state.storage.sql,async()=>upgraded.drainGarbage(),kv);
      maxReads=Math.max(maxReads,measured.kvReads);
      expect(++turns).toBeLessThan(100);
      // Resume from the persisted meter/cursor rather than object-local state.
      upgraded=new RetentionGapIndex(kv);
    }
    expect(turns).toBeGreaterThanOrEqual(3);
    expect(maxReads).toBeLessThanOrEqual(170);
    const bytes=[...kv.list({prefix:"retention-gap:v1:"})].reduce((sum,[key,value])=>sum+new TextEncoder().encode(key+JSON.stringify(value)).byteLength+128,0);
    expect(kv.get("retention-gap-budget:v1")).toEqual({bytes,cursor:"",phase:"ready"});
    expect(upgraded.acknowledge("device","generation","channel",12000,false)).toEqual({pending:6000,reported:0});
    expect(upgraded.acknowledge("device","generation","channel",Infinity,false)).toEqual({pending:6000,reported:0});
  });
});

it("keeps new exact losses after a saturated report when byte room returns",async()=>{
  const gateway=await enrollGateway();
  await runInDurableObject(gateway.stub,(_instance,state)=>{
    const full=new RetentionGapIndex(state.storage.kv,131072);
    expect(full.add("device","generation","channel",1)).toBe(false);
    full.freeze("device","generation","channel");
    const room=new RetentionGapIndex(state.storage.kv);
    expect(room.add("device","generation","channel",3)).toBe(true);
    expect(room.acknowledge("device","generation","channel",2,true)).toEqual({pending:0,reported:0,minimumPending:1});
    expect(room.acknowledge("device","generation","channel",3,false)).toEqual({pending:1,reported:0});
  });
});

it("shrinks an over-budget legacy store in saved pages without dropping its frozen bucket",async()=>{
  const gateway=await enrollGateway();
  await runInDurableObject(gateway.stub,async(_instance,state)=>{
    const kv=state.storage.kv,index=new RetentionGapIndex(kv);
    for(let i=1;i<=12000;i++) index.add("device","generation","channel",i*2);
    index.freeze("device","generation","channel");
    kv.delete("retention-gap-budget:v1");
    const upgraded=new RetentionGapIndex(kv,131072);
    let turns=0,maxReads=0;
    while(upgraded.hasGarbage()) {
      const measured=await measureRows(state.storage.sql,async()=>upgraded.drainGarbage(),kv);
      maxReads=Math.max(maxReads,measured.kvReads);
      expect(++turns).toBeLessThan(100);
    }
    const bytes=[...kv.list({prefix:"retention-gap:v1:"})].reduce((sum,[key,value])=>sum+new TextEncoder().encode(key+JSON.stringify(value)).byteLength+128,0);
    expect(bytes).toBeLessThanOrEqual(131072);
    expect(maxReads).toBeLessThanOrEqual(400);
    expect(upgraded.acknowledge("device","generation","channel",10,false).saturated).toBe(true);
    expect(upgraded.acknowledge("device","generation","channel",Infinity,true)).toEqual({pending:0,reported:0});
  });
},30000);

it("shares one byte budget across devices and channels, with an exact byte recount",async()=>{
  const gateway=await enrollGateway();
  await runInDurableObject(gateway.stub,(_instance,state)=>{
    const kv=state.storage.kv,index=new RetentionGapIndex(kv,262144);
    let saturated=0;
    for(let device=0;device<5;device++) for(let channel=0;channel<8;channel++) {
      for(let sequence=1;sequence<=500;sequence++) if(!index.add("device-"+device,"generation","channel-"+channel,sequence*2)) saturated++;
    }
    const bytes=[...kv.list({prefix:"retention-gap:v1:"})].reduce((sum,[key,value])=>sum+new TextEncoder().encode(key+JSON.stringify(value)).byteLength+128,0);
    expect(bytes).toBeLessThanOrEqual(262144);
    expect(kv.get<{bytes:number}>("retention-gap-budget:v1")!.bytes).toBe(bytes);
    expect(saturated).toBeGreaterThan(0);
    expect(index.acknowledge("device-0","generation","channel-0",400,false)).toEqual({pending:200,reported:0});
    console.warn("retention-push-work-bounds-gap-budget",JSON.stringify({devices:5,channels:8,attempts:20000,bytes,saturated}));
  });
},30000);
