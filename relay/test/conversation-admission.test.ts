// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { isV3Contract } from "../src/conversation-protocol";
import { conversationFixture, conversationRequest, textAction } from "./conversation-fixture";
import { connectStockFixtureHermes, fixtureRpcOutcome } from "./stock-fixture";
import { createDescriptorFrame } from "../src/protocol";

describe("v3 conversation admission", () => {
  it("accepts over 32 conversations without a new channel row", async () => {
    const setup=await conversationFixture();
    for (let n=0;n<40;n++) {
      const response=await conversationRequest(setup,"actions","POST",textAction(setup.root.channelId));
      expect(response.status).toBe(201);
      expect(isV3Contract("MessageAccepted",await response.json())).toBe(true);
    }
    await runInDurableObject(setup.gateway.stub,(_instance,state) => {
      expect(state.storage.sql.exec<{n:number}>("SELECT COUNT(*) AS n FROM channels").one().n).toBe(1);
      expect(state.storage.sql.exec<{n:number}>("SELECT COUNT(*) AS n FROM relay_conversations").one().n).toBe(41);
      expect(state.storage.sql.exec<{n:number}>("SELECT queued AS n FROM conversation_bucket_usage WHERE channel_id=?",setup.root.channelId).one().n).toBe(40);
    });
  },20_000);

  it("replays the full action and rejects changed content or a sibling ID",async () => {
    const setup=await conversationFixture(),action=textAction(setup.root.channelId);
    const first=await conversationRequest(setup,"actions","POST",action);
    expect(first.status).toBe(201);
    const saved=await first.json();
    expect(await (await conversationRequest(setup,"actions","POST",action)).json()).toEqual(saved);
    for (const changed of [{...action,text:"changed"},{...action,conversationId:crypto.randomUUID()}]) {
      const response=await conversationRequest(setup,"actions","POST",changed);
      expect(response.status).toBe(409);
      expect(await response.json()).toEqual({error:"idempotency_conflict"});
    }
    await runInDurableObject(setup.gateway.stub,(_instance,state) => {
      expect(state.storage.sql.exec<{n:number}>("SELECT COUNT(*) AS n FROM relay_conversations").one().n).toBe(2);
    });
  });

  it("keeps the root and refuses late stock output after delete",async () => {
    const setup=await conversationFixture(),action=textAction(setup.root.channelId);
    expect((await conversationRequest(setup,"actions","POST",action)).status).toBe(201);
    const hermes=await connectStockFixtureHermes(setup.gateway);
    hermes.send({type:"hello",platform:"relay",botId:""});
    expect(await hermes.next()).toEqual(createDescriptorFrame("linked"));
    const inbound=await hermes.next() as {bufferId:string;event:{source:unknown}};
    expect(inbound.event.source).toMatchObject({chat_id:setup.root.channelId,chat_type:"thread",thread_id:action.conversationId});
    hermes.send({type:"inbound_ack",bufferId:inbound.bufferId});
    const deletion={channelId:setup.root.channelId,clientActionId:crypto.randomUUID(),expectedRevision:1};
    const response=await conversationRequest(setup,`conversations/${action.conversationId}`,"DELETE",deletion);
    expect(response.status).toBe(200);
    const tombstone=await response.json();
    expect(isV3Contract("ConversationDescriptor",tombstone)).toBe(true);
    expect(await (await conversationRequest(setup,`conversations/${action.conversationId}`,"DELETE",deletion)).json()).toEqual(tombstone);
    hermes.send({type:"outbound",requestId:crypto.randomUUID(),action:{op:"send",chat_id:setup.root.channelId,
      content:"late",metadata:{thread_id:action.conversationId}}});
    expect(await hermes.next()).toMatchObject({result:{success:false}});
    const retry=await conversationRequest(setup,"actions","POST",{...action,clientMessageId:crypto.randomUUID()});
    expect(retry.status).toBe(410);
    expect(await retry.json()).toEqual({error:"conversation_deleted"});
    const sibling=await conversationRequest(setup,"actions","POST",textAction(setup.root.channelId));
    expect(sibling.status).toBe(201);
    await runInDurableObject(setup.gateway.stub,(_instance,state) => {
      expect(state.storage.sql.exec<{n:number}>("SELECT COUNT(*) AS n FROM channels").one().n).toBe(1);
      expect(state.storage.sql.exec<{n:number}>("SELECT COUNT(*) AS n FROM messages WHERE channel_id=?",action.conversationId).one().n).toBe(0);
    });
    hermes.close();
  });

  it("pins list paging to a topology revision",async () => {
    const setup=await conversationFixture();
    const first=await (await conversationRequest(setup,"conversations","GET",undefined,{after:"0",limit:"1"})).json() as {topologyRevision:number};
    expect((await conversationRequest(setup,"actions","POST",textAction(setup.root.channelId))).status).toBe(201);
    const raced=await conversationRequest(setup,"conversations","GET",undefined,{after:"1",topologyRevision:String(first.topologyRevision)});
    expect(raced.status).toBe(409);
    expect(await raced.json()).toEqual({error:"topology_changed"});
  });

  it("keeps unknown replies and controls from creating identities",async () => {
    const setup=await conversationFixture();
    const address={channelId:setup.root.channelId,conversationId:crypto.randomUUID()};
    for (const action of [
      {...textAction(address.channelId,address.conversationId),type:"send_reply",replyToMessageId:"missing"},
      {...address,type:"stop_run",clientActionId:crypto.randomUUID()},
      {...address,type:"answer_prompt",answerId:crypto.randomUUID(),promptMessageId:"missing",promptId:"abcdef.12345678",optionId:"once"},
    ]) expect((await conversationRequest(setup,"actions","POST",action)).status).toBe(404);
    await runInDurableObject(setup.gateway.stub,(_instance,state) => {
      expect(state.storage.sql.exec<{n:number}>("SELECT COUNT(*) AS n FROM relay_conversations").one().n).toBe(1);
    });
  });
});

it("does not assign virtual event debt to v1/v2 devices",async () => {
  const setup=await conversationFixture();
  const oldId=crypto.randomUUID();
  const old=await setup.gateway.stub.registerDevice({...setup.gateway.access,deviceId:oldId});
  const action=textAction(setup.root.channelId);
  expect((await conversationRequest(setup,"actions","POST",action)).status).toBe(201);
  const collision=await fixtureRpcOutcome(setup.gateway.stub.submitUserMessage({...setup.gateway.access,channelId:setup.root.channelId,
    clientMessageId:action.clientMessageId,text:action.text}));
  expect(collision).toMatchObject({error:{message:"idempotency_conflict"}});
  await runInDurableObject(setup.gateway.stub,(_instance,state) => {
    expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM event_recipients WHERE device_id=?",oldId).one().n).toBe(0);
  });
  const v1=await setup.gateway.stub.readEvents({...setup.gateway.access,deviceId:oldId,afterCursor:0});
  expect(v1.events).toEqual([]);
  const v2=await setup.gateway.stub.readEventsV2({...setup.gateway.access,deviceId:oldId,deviceGeneration:old.deviceGeneration,
    acceptedCapabilities:["typed_text_actions","typed_text_events","history_gaps"],afterCursor:0});
  expect(v2.kind).toBe("gap");expect(v2.events).toEqual([]);
  expect(await setup.gateway.stub.listChannels(setup.gateway.access)).toHaveLength(1);
});

it("rechecks the device profile after first-send crypto and rolls back creation",async () => {
  const setup=await conversationFixture(),action=textAction(setup.root.channelId);
  await setup.gateway.stub.testArmCryptoBarrier("submit");
  const pending=conversationRequest(setup,"actions","POST",action);
  await setup.gateway.stub.testWaitForCryptoBarrier();
  await setup.gateway.stub.putCapabilityProfile({...setup.gateway.access,...setup.profile,expectedRevision:setup.profile.capabilityRevision,capabilities:[]});
  await setup.gateway.stub.testReleaseCryptoBarrier();
  const response=await pending;
  expect(response.status).toBe(409);
  expect(await response.json()).toEqual({error:"stale_capability_profile"});
  await runInDurableObject(setup.gateway.stub,(_instance,state) => {
    expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM relay_conversations").one().n).toBe(1);
    expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM messages").one().n).toBe(0);
  });
});

it.each([
  [255,false,"conversation_quota_exceeded"],
  [4095,true,"conversation_identity_quota_exceeded"],
] as const)("bounds conversation creation with %s existing identities",async (count,deleted,error) => {
  const setup=await conversationFixture();
  const ids=Array.from({length:count},()=>crypto.randomUUID());
  await runInDurableObject(setup.gateway.stub,(_instance,state) => state.storage.transactionSync(() => {
    state.storage.sql.exec(`INSERT INTO relay_conversations
      SELECT value,?,value,NULL,NULL,NULL,'user',NULL,NULL,0,1,1,1,?
      FROM json_each(?)`,setup.root.channelId,deleted ? 1 : null,JSON.stringify(ids));
  }));
  const response=await conversationRequest(setup,"actions","POST",textAction(setup.root.channelId));
  expect(response.status).toBe(429);
  expect(await response.json()).toEqual({error});
  await runInDurableObject(setup.gateway.stub,(_instance,state) => {
    expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM relay_conversations").one().n).toBe(count+1);
    expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM messages").one().n).toBe(0);
  });
},20_000);
