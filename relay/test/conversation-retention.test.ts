// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { ConversationStore } from "../src/conversation-store";
import { RetainedHistory } from "../src/retained-history";
import { RetentionCleanup, withCleanupBudget } from "../src/retention-cleanup";
import { conversationFixture, conversationRequest, textAction } from "./conversation-fixture";
import { connectStockFixtureHermes } from "./stock-fixture";
import { createDescriptorFrame } from "../src/protocol";

describe("conversation bucket fairness",() => {
  it("does not sell another queue allowance for each thread",async () => {
    const setup=await conversationFixture();
    for(let n=0;n<64;n++) expect((await conversationRequest(setup,"actions","POST",textAction(setup.root.channelId))).status).toBe(201);
    const extra=await conversationRequest(setup,"actions","POST",textAction(setup.root.channelId));
    expect(extra.status).toBe(429);
    expect(await extra.json()).toEqual({error:"inbound_queue_quota_exceeded"});
    const other=await setup.gateway.stub.createChannel({...setup.gateway.access,displayName:"Other root"});
    expect((await conversationRequest(setup,"actions","POST",textAction(other.channelId))).status).toBe(201);
    await runInDurableObject(setup.gateway.stub,(_instance,state) => {
      const sql=state.storage.sql;
      expect(sql.exec("SELECT queued FROM conversation_bucket_usage WHERE channel_id=?",setup.root.channelId).one().queued).toBe(64);
      const run=sql.exec.bind(sql),queries:string[]=[];
      sql.exec=function<R extends Record<string,SqlStorageValue>>(query:string,...bindings:SqlStorageValue[]) {
        queries.push(query);return run<R>(query,...bindings);
      };
      try {new RetainedHistory(sql).hasActiveRoom(1,1,other.channelId);}
      finally {sql.exec=run;}
      expect(queries.filter(query=>query.includes("FROM channels c CROSS JOIN conversation_bucket_usage"))).toHaveLength(1);
      expect(queries.find(query=>query.includes("FROM channels c CROSS JOIN conversation_bucket_usage"))).toContain("LIMIT 32");
      expect(queries.some(query=>/FROM retained_usage WHERE active_slots/.test(query))).toBe(false);
    });
  },25_000);

  it("rotates roots, then conversations, while keeping each queue in order",async () => {
    const setup=await conversationFixture();
    const second=await setup.gateway.stub.createChannel({...setup.gateway.access,displayName:"Second root"});
    const a=textAction(setup.root.channelId),b=textAction(setup.root.channelId),c=textAction(second.channelId);
    for(const action of [a,{...a,clientMessageId:crypto.randomUUID(),text:"second in a"},b,c])
      expect((await conversationRequest(setup,"actions","POST",action)).status).toBe(201);
    const hermes=await connectStockFixtureHermes(setup.gateway);
    hermes.send({type:"hello",platform:"relay",botId:""});
    expect(await hermes.next()).toEqual(createDescriptorFrame("linked"));
    const routes:string[]=[];
    for(let n=0;n<4;n++) {
      const frame=await hermes.next() as {bufferId:string;event:{text:string;source:{chat_id:string;thread_id:string}}};
      routes.push(frame.event.source.thread_id);
      if(n === 0) expect(frame.event.source.thread_id).toBe(a.conversationId);
      if(n === 1) expect(frame.event.source.chat_id).toBe(second.channelId);
      hermes.send({type:"inbound_ack",bufferId:frame.bufferId});
    }
    expect(routes.filter(id=>id === a.conversationId)).toHaveLength(2);
    expect(routes.indexOf(b.conversationId)).toBeLessThan(routes.lastIndexOf(a.conversationId));
    hermes.close();
  });

  it("bounds missed detail at 3,200 rows while keeping loss visible",async () => {
    const setup=await conversationFixture();
    await runInDurableObject(setup.gateway.stub,(_instance,state) => state.storage.transactionSync(() => {
      const sql=state.storage.sql,store=new ConversationStore(sql,state.storage.kv);
      const ids=Array.from({length:33},()=>crypto.randomUUID());
      for(const id of ids) store.create({id,root:setup.root.channelId,origin:"user",now:Date.now()});
      for(let n=0;n<3200;n++) sql.exec(`INSERT INTO history_gap_counts(device_id,channel_id,device_generation,from_cursor,through_cursor,message_count)
        VALUES(?,?,?,0,1,1)`,n<33 ? setup.profile.deviceId : crypto.randomUUID(),ids[n%ids.length]!,setup.profile.deviceGeneration);
      const cleanup=new RetentionCleanup(sql,()=>{throw new Error("unexpected_event_remove");},()=>{throw new Error("unexpected_queue_remove");},"{}",state.storage.kv);
      const missing=crypto.randomUUID();
      withCleanupBudget(()=>cleanup.recordMissed({sequence:2,event_id:crypto.randomUUID(),channel_id:missing,message_id:crypto.randomUUID(),snapshot_count:1},[{device_id:setup.profile.deviceId,device_generation:setup.profile.deviceGeneration}]));
      expect(sql.exec("SELECT COUNT(*) AS n FROM history_gap_counts").one().n).toBe(3200);
      expect(cleanup.missedConversations(setup.profile.deviceId,setup.profile.deviceGeneration,0,2)).toEqual({countsComplete:false});
      expect(cleanup.missed(setup.profile.deviceId,setup.profile.deviceGeneration,0,2)).toEqual([]);
      expect(cleanup.missedConversations(setup.profile.deviceId,setup.profile.deviceGeneration,0,1).missed).toHaveLength(33);
    }));
  });
});
