// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import { expect,it,vi } from "vitest";
import { conversationCapabilities,conversationFixture,conversationQuery,conversationRequest } from "./conversation-fixture";
import { qualifyMediaGateway } from "./helpers";
import { fixtureAppFetch } from "./stock-fixture";
import { isV3Contract,MAX_KNOWN_CONVERSATION_IDENTITIES_PER_GATEWAY,MAX_LIVE_CONVERSATIONS_PER_GATEWAY } from "../src/conversation-protocol";
import { CloudBindingPlan,cloudQuotaCheck } from "../src/grants/cloud-plan";
import { MAX_INBOUND_QUEUE,MAX_REFERENCED_MEDIA_BYTES,MAX_REFERENCED_MEDIA_OBJECTS } from "../src/limits";
import { acquireMediaControl,acquireMediaStream } from "../src/private-media";
import { MAX_CHANNEL_ACTIVE_EVENTS,MAX_CHANNEL_INBOUND_QUEUE,MAX_RETAINED_BYTES,MAX_RETAINED_EVENTS,MAX_RETAINED_RECEIPTS } from "../src/retained-limits";

it("keeps an upload provisional and refuses reuse in another conversation",async () => {
  const setup=await conversationFixture();
  await qualifyMediaGateway(setup.gateway);
  const bytes=new TextEncoder().encode("synthetic media");
  const digest=[...new Uint8Array(await crypto.subtle.digest("SHA-256",bytes))].map(n=>n.toString(16).padStart(2,"0")).join("");
  const conversationId=crypto.randomUUID(),clientMessageId=crypto.randomUUID(),mediaActionId=crypto.randomUUID();
  const headers={"content-type":"application/octet-stream","content-length":String(bytes.byteLength),"x-media-filename-utf8":btoa("test.bin").replace(/=+$/,""),
    "x-hermes-channel-id":setup.root.channelId,"x-hermes-conversation-id":conversationId,"x-client-message-id":clientMessageId,
    "x-media-action-id":mediaActionId,"x-media-kind":"document","x-media-sha256":digest};
  const upload=await fixtureAppFetch(setup.gateway,`media?${conversationQuery(setup.profile)}`,{method:"POST",body:bytes,headers});
  expect(upload.status).toBe(201);
  const status=await upload.json() as {mediaId:string;uploadIntent:unknown};
  expect(isV3Contract("MediaActionStatus",status)).toBe(true);
  await runInDurableObject(setup.gateway.stub,(_instance,state) => {
    expect(state.storage.sql.exec("SELECT 1 FROM relay_conversations WHERE conversation_id=?",conversationId).toArray()).toEqual([]);
  });
  const wrong=await fixtureAppFetch(setup.gateway,`media?${conversationQuery(setup.profile)}`,{method:"POST",body:bytes,headers:{...headers,"x-hermes-conversation-id":crypto.randomUUID()}});
  expect(wrong.status).toBe(409);
  const legacyQuery=conversationQuery(setup.profile);legacyQuery.set("protocolVersion","2");
  legacyQuery.set("accept",conversationCapabilities.filter(name=>name!=="conversation_threads").join(","));
  const hidden=await fixtureAppFetch(setup.gateway,`media-actions/${mediaActionId}?${legacyQuery}`);
  expect(hidden.status).toBe(404);expect(await hidden.json()).toEqual({error:"media_action_not_found"});
  const action={type:"send_media",channelId:setup.root.channelId,conversationId,clientMessageId,mediaActionId,mediaId:status.mediaId,mediaKind:"document",caption:"Synthetic caption"};
  const sent=await conversationRequest(setup,"actions","POST",action);
  expect(sent.status).toBe(201);
  expect(isV3Contract("MessageAccepted",await sent.json())).toBe(true);
  const committed=await conversationRequest(setup,`media-actions/${mediaActionId}`);
  expect(isV3Contract("MediaActionStatus",await committed.json())).toBe(true);
  expect((await fixtureAppFetch(setup.gateway,`media-actions/${mediaActionId}?${legacyQuery}`)).status).toBe(404);
  await runInDurableObject(setup.gateway.stub,(_instance,state) => {
    expect(state.storage.sql.exec("SELECT thread_id FROM relay_conversations WHERE conversation_id=?",conversationId).one().thread_id).toBe(conversationId);
  });
  expect((await conversationRequest(setup,`conversations/${conversationId}`,"PATCH",{
    channelId:setup.root.channelId,clientActionId:crypto.randomUUID(),expectedRevision:1,title:"Synthetic private media title",
  })).status).toBe(200);
  expect((await conversationRequest(setup,`conversations/${conversationId}`,"DELETE",{
    channelId:setup.root.channelId,clientActionId:crypto.randomUUID(),expectedRevision:2,
  })).status).toBe(200);
  expect(await setup.gateway.stub.listChannels(setup.gateway.access)).toHaveLength(1);
  const proof=await setup.gateway.stub.purgeTerminal({...setup.gateway.access,operationId:crypto.randomUUID(),deadlineAt:Date.now()+5000});
  expect(proof).toMatchObject({outcome:"VERIFIED",payloadAbsent:true,mediaAbsence:{payloadObjectCount:0,unresolvedWriterCount:0,unresolvedControlCount:0}});
  await runInDurableObject(setup.gateway.stub,(_instance,state)=>{
    for(const table of ["relay_conversations","conversation_bucket_usage","conversation_dispatch_cursors","media_actions","media_links"])
      expect(state.storage.sql.exec(`SELECT COUNT(*) AS n FROM ${table}`).one().n,table).toBe(0);
  });
});


it("projects v3 uploads in a physical legacy conversation through the unchanged v2 status shape",async()=>{
  const setup=await conversationFixture();await qualifyMediaGateway(setup.gateway);
  const bytes=new TextEncoder().encode("bytes"),mediaActionId=crypto.randomUUID();
  const digest=[...new Uint8Array(await crypto.subtle.digest("SHA-256",bytes))].map(n=>n.toString(16).padStart(2,"0")).join("");
  const uploaded=await fixtureAppFetch(setup.gateway,`media?${conversationQuery(setup.profile)}`,{method:"POST",body:bytes,headers:{
    "content-type":"application/octet-stream","content-length":String(bytes.length),"x-media-filename-utf8":btoa("test.bin").replace(/=+$/,""),
    "x-hermes-channel-id":setup.root.channelId,"x-hermes-conversation-id":setup.root.channelId,"x-client-message-id":crypto.randomUUID(),
    "x-media-action-id":mediaActionId,"x-media-kind":"document","x-media-sha256":digest,
  }});
  expect(uploaded.status).toBe(201);
  const query=conversationQuery(setup.profile);query.set("protocolVersion","2");query.set("accept",conversationCapabilities.filter(name=>name!=="conversation_threads").join(","));
  const response=await fixtureAppFetch(setup.gateway,`media-actions/${mediaActionId}?${query}`);
  expect(response.status).toBe(200);
  const status=await response.json() as {protocolVersion:number;uploadIntent:Record<string,unknown>};
  expect(status.protocolVersion).toBe(2);expect(status.uploadIntent.channelId).toBe(setup.root.channelId);
  expect(status.uploadIntent).not.toHaveProperty("rootChannelId");expect(status.uploadIntent).not.toHaveProperty("conversationId");
});

it("gets v3 media context for a photo send and Retry with the same profile", async () => {
  const setup = await conversationFixture();
  await qualifyMediaGateway(setup.gateway);
  for (let attempt = 0; attempt < 2; attempt++) {
    const response = await conversationRequest(setup,
      `devices/${setup.profile.deviceId}/media-context`);
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({
      protocolVersion: 3, type: "media_context",
      gatewayId: setup.gateway.gatewayId,
      accountGeneration: setup.gateway.access.accountGeneration,
      gatewayGeneration: setup.gateway.access.gatewayGeneration,
      deviceId: setup.profile.deviceId,
      deviceGeneration: setup.profile.deviceGeneration,
      capabilityRevision: setup.profile.capabilityRevision,
    });
  }
  expect((await conversationRequest(setup,
    `devices/${crypto.randomUUID()}/media-context`)).status).toBe(422);
  expect((await conversationRequest(setup,
    `devices/${setup.profile.deviceId}/media-context`, "GET", undefined,
    {capabilityRevision: String(setup.profile.capabilityRevision + 1)})).status).toBe(409);
});

it("cancels a v3 upload intent and rejects a DELETE body", async () => {
  const setup = await conversationFixture();
  await qualifyMediaGateway(setup.gateway);
  const actionId = crypto.randomUUID();
  const path = `media-actions/${actionId}`;
  expect((await conversationRequest(setup, path, "DELETE", {unexpected:true})).status).toBe(422);
  expect((await conversationRequest(setup, path, "DELETE")).status).toBe(204);
  expect((await conversationRequest(setup, path, "DELETE")).status).toBe(204);
  const response = await conversationRequest(setup, path);
  expect(response.status).toBe(200);
  expect(await response.json()).toMatchObject({protocolVersion:3, state:"cancelled", mediaActionId:actionId});
});

type ConversationSetup = Awaited<ReturnType<typeof conversationFixture>>;
const sentinelFilename="sentinel-private-filename.bin",sentinelCaption="sentinel private caption";

async function uploadReadyMedia(setup: ConversationSetup, conversationId=crypto.randomUUID()) {
  const bytes=new TextEncoder().encode("sentinel private media body");
  const digest=[...new Uint8Array(await crypto.subtle.digest("SHA-256",bytes))].map(n=>n.toString(16).padStart(2,"0")).join("");
  const clientMessageId=crypto.randomUUID(),mediaActionId=crypto.randomUUID();
  const upload=()=>fixtureAppFetch(setup.gateway,`media?${conversationQuery(setup.profile)}`,{method:"POST",body:bytes,headers:{
    "content-type":"application/octet-stream","content-length":String(bytes.byteLength),"x-media-filename-utf8":btoa(sentinelFilename).replace(/=+$/,""),
    "x-hermes-channel-id":setup.root.channelId,"x-hermes-conversation-id":conversationId,"x-client-message-id":clientMessageId,
    "x-media-action-id":mediaActionId,"x-media-kind":"document","x-media-sha256":digest,
  }});
  return {upload,action:{type:"send_media",channelId:setup.root.channelId,conversationId,clientMessageId,mediaActionId,mediaId:"",mediaKind:"document",caption:sentinelCaption}};
}

function captureRelayLogs() {
  const spies=(["log","info","warn","error"] as const).map(name=>vi.spyOn(console,name).mockImplementation(()=>undefined));
  return {
    refusals:()=>spies[2]!.mock.calls.flatMap(([line])=>{
      if (typeof line !== "string") return [];
      try { const parsed=JSON.parse(line) as {event?:unknown}; return parsed.event === "media_action_refused" ? [parsed] : []; }
      catch { return []; }
    }),
    text:()=>JSON.stringify(spies.flatMap(spy=>spy.mock.calls)),
    restore:()=>{ for (const spy of spies) spy.mockRestore(); },
  };
}

function expectNoPrivateData(text: string, setup: ConversationSetup, action: Record<string,string>) {
  for (const sentinel of [sentinelFilename,sentinelCaption,"sentinel private media body",setup.gateway.gatewayId,setup.root.channelId,
    action.conversationId!,action.clientMessageId!,action.mediaActionId!,action.mediaId!]) expect(text).not.toContain(sentinel);
}

async function sendState(setup: ConversationSetup, mediaActionId: string) {
  return runInDurableObject(setup.gateway.stub,(_instance,state)=>({
    action:state.storage.sql.exec<{state:string;submission_event_sequence:number|null}>(
      "SELECT state,submission_event_sequence FROM media_actions WHERE media_action_id=?",mediaActionId).one(),
    submissions:state.storage.sql.exec<{n:number}>("SELECT COUNT(*) AS n FROM user_submissions").one().n,
    queued:state.storage.sql.exec<{n:number}>("SELECT COUNT(*) AS n FROM inbound_queue WHERE buffer_id NOT LIKE 'capacity-%'").one().n,
  }));
}

const referencedObjects=(count:number,size:number)=>`WITH RECURSIVE numbers(value) AS (SELECT 1 UNION ALL SELECT value+1 FROM numbers WHERE value<${count})
  INSERT INTO media_objects(media_id,media_action_id,r2_key,state,direction,plaintext_size,encoded_size,physical_attempt_id,envelope_key_version,r2_etag,created_at,expires_at,revision)
  SELECT 'capacity-' || value,'capacity-action-' || value,'capacity-key-' || value,'READY_REFERENCED','hermes_to_app',${size},${size},'capacity-attempt-' || value,1,'etag',?,?,1 FROM numbers`;

const queuedMessages=(count:number,channel:string)=>`WITH RECURSIVE numbers(value) AS (SELECT 1 UNION ALL SELECT value+1 FROM numbers WHERE value<${count})
  INSERT INTO inbound_queue(buffer_id,channel_id,client_message_id,aad_version,direction,key_version,nonce,ciphertext,expires_at,created_at,revision)
  SELECT 'capacity-' || value,'${channel}','capacity-message-' || value,1,'app_to_hermes',1,zeroblob(0),zeroblob(0),?,?,1 FROM numbers`;
const conversations=(count:number,deleted:boolean)=>`WITH RECURSIVE numbers(value) AS (SELECT 1 UNION ALL SELECT value+1 FROM numbers WHERE value<${count})
  INSERT INTO relay_conversations SELECT 'capacity-' || value,?,'capacity-' || value,NULL,NULL,NULL,'user',NULL,NULL,0,1,1,1,${deleted ? 1 : "NULL"} FROM numbers`;
// Synthetic refs with no app_events row, so dispatch release cannot free them.
const activeRefs=(count:number,channel:string)=>`WITH RECURSIVE numbers(value) AS (SELECT 1 UNION ALL SELECT value+1 FROM numbers WHERE value<${count})
  INSERT INTO active_event_refs(sequence,channel_id,byte_cost) SELECT 1000000000+value,'${channel}',0 FROM numbers`;
const quota=(error:string)=>({status:429,body:{error},cloud:false,root:false});
const retained=(column:string,value:number)=>[`retained_${column}`,(sql:SqlStorage)=>sql.exec(`UPDATE retained_totals SET ${column}=? WHERE singleton=1`,value),
  {status:503,body:{error:"temporarily_unavailable"},cloud:false,root:true}] as const;

it.each([
  ["referenced_bytes",(sql:SqlStorage,now:number)=>sql.exec(referencedObjects(1,MAX_REFERENCED_MEDIA_BYTES),now,now+60_000),quota("media_quota_exceeded")],
  ["referenced_count",(sql:SqlStorage,now:number)=>sql.exec(referencedObjects(MAX_REFERENCED_MEDIA_OBJECTS,1),now,now+60_000),quota("media_quota_exceeded")],
  ["inbound_queue",(sql:SqlStorage,now:number)=>sql.exec(queuedMessages(MAX_INBOUND_QUEUE,"capacity-channel"),now+60_000,now),quota("media_quota_exceeded")],
  ["channel_inbound_queue",(sql:SqlStorage,now:number,root:string)=>sql.exec(queuedMessages(MAX_CHANNEL_INBOUND_QUEUE,root),now+60_000,now),
    {...quota("inbound_queue_quota_exceeded"),root:true}],
  ["inventory_unavailable",(sql:SqlStorage)=>sql.exec(`INSERT INTO media_object_writes
    (write_id,media_id,r2_key,write_kind,state,condition_etag,result_etag,result_size,writer_may_exist,qualification_id,lifecycle_revision,object_revision,created_at,settled_at)
    SELECT 'capacity-write','capacity-orphan','capacity-orphan-key',write_kind,state,condition_etag,result_etag,result_size,writer_may_exist,
      qualification_id,lifecycle_revision,object_revision,created_at,settled_at FROM media_object_writes LIMIT 1`),quota("media_quota_exceeded")],
  ["conversation_live",(sql:SqlStorage,_now:number,root:string)=>sql.exec(conversations(MAX_LIVE_CONVERSATIONS_PER_GATEWAY-1,false),root),
    quota("conversation_quota_exceeded")],
  ["conversation_identity",(sql:SqlStorage,_now:number,root:string)=>sql.exec(conversations(MAX_KNOWN_CONVERSATION_IDENTITIES_PER_GATEWAY-1,true),root),
    quota("conversation_identity_quota_exceeded")],
  // A new conversation has no bucket at the event-room check; the event row
  // then counts against the full root bucket. Only a new conversation reaches this refusal.
  ["active_dispatch",(sql:SqlStorage,_now:number,root:string)=>sql.exec(activeRefs(MAX_CHANNEL_ACTIVE_EVENTS,root)),
    quota("active_dispatch_quota_exceeded")],
  retained("receipts",MAX_RETAINED_RECEIPTS),
  retained("events",MAX_RETAINED_EVENTS),
  retained("bytes",MAX_RETAINED_BYTES-65_536),
  ["cloud_history",retained("receipts",MAX_RETAINED_RECEIPTS)[1],{...quota("cloud_history_capacity_exceeded"),cloud:true,root:true}],
] as const)("names the %s refusal of a ready media send and accepts the same send once capacity returns",async (reason,exhaust,refusal) => {
  const setup=await conversationFixture();
  await qualifyMediaGateway(setup.gateway);
  const media=await uploadReadyMedia(setup,refusal.root ? setup.root.channelId : undefined);
  const uploaded=await media.upload();
  expect(uploaded.status).toBe(201);
  const action={...media.action,mediaId:(await uploaded.json() as {mediaId:string}).mediaId};
  const totals=await runInDurableObject(setup.gateway.stub,(_instance,state)=>{
    const before=state.storage.sql.exec<{bytes:number;events:number;receipts:number}>("SELECT bytes,events,receipts FROM retained_totals WHERE singleton=1").one();
    exhaust(state.storage.sql,Date.now(),setup.root.channelId);
    return before;
  });
  const ready=await sendState(setup,action.mediaActionId);
  // Paid history turns a retained-history refusal into the cloud plan's own.
  const cloud=refusal.cloud ? [vi.spyOn(CloudBindingPlan.prototype,"retentionState").mockReturnValue("paid"),
    vi.spyOn(CloudBindingPlan.prototype,"check").mockImplementation((code,count)=>cloudQuotaCheck("on",code,count))] : [];
  const logs=captureRelayLogs();
  try {
    const refused=await conversationRequest(setup,"actions","POST",action);
    expect(refused.status).toBe(refusal.status);
    expect(await refused.json()).toEqual(refusal.body);
    expect(logs.refusals()).toEqual([{event:"media_action_refused",stage:"send",reason}]);
    expectNoPrivateData(logs.text(),setup,action);
  } finally { logs.restore(); for (const spy of cloud) spy.mockRestore(); }
  expect(await sendState(setup,action.mediaActionId)).toEqual(ready);
  expect(ready).toMatchObject({action:{state:"ready",submission_event_sequence:null},submissions:0,queued:0});
  await runInDurableObject(setup.gateway.stub,(_instance,state)=>{
    state.storage.sql.exec("DELETE FROM media_objects WHERE media_id LIKE 'capacity-%'");
    state.storage.sql.exec("DELETE FROM inbound_queue WHERE buffer_id LIKE 'capacity-%'");
    state.storage.sql.exec("DELETE FROM media_object_writes WHERE media_id='capacity-orphan'");
    state.storage.sql.exec("DELETE FROM relay_conversations WHERE conversation_id LIKE 'capacity-%'");
    state.storage.sql.exec("DELETE FROM active_event_refs WHERE sequence>1000000000");
    state.storage.sql.exec("UPDATE retained_totals SET bytes=?,events=?,receipts=? WHERE singleton=1",totals.bytes,totals.events,totals.receipts);
  });
  const acceptedLogs=captureRelayLogs();
  try {
    const accepted=await conversationRequest(setup,"actions","POST",action);
    expect(accepted.status).toBe(201);
    expect(await accepted.json()).toMatchObject({type:"message_accepted",messageId:action.clientMessageId,conversationId:action.conversationId});
    expect(acceptedLogs.refusals()).toEqual([]);
  } finally { acceptedLogs.restore(); }
  const committed=await sendState(setup,action.mediaActionId);
  expect(committed.action.state).toBe("committed");
  expect(committed).toMatchObject({submissions:1,queued:1});
},20_000);

it("names a busy media upload slot and admits the same upload once the slot returns",async () => {
  const setup=await conversationFixture();
  await qualifyMediaGateway(setup.gateway);
  const media=await uploadReadyMedia(setup);
  const held=[acquireMediaStream(setup.gateway.access.gatewayGeneration),acquireMediaStream(setup.gateway.access.gatewayGeneration)];
  const logs=captureRelayLogs();
  try {
    expect(held.every(release=>release !== null)).toBe(true);
    const busy=await media.upload();
    expect(busy.status).toBe(429);
    expect(busy.headers.get("retry-after")).toBe("1");
    expect(await busy.json()).toEqual({error:"media_admission_busy"});
    expect(logs.refusals()).toEqual([{event:"media_action_refused",stage:"upload",reason:"stream_busy"}]);
    expectNoPrivateData(logs.text(),setup,{...media.action,mediaId:"unassigned-media-id"});
  } finally { for (const release of held) release?.(); logs.restore(); }
  await expectUploadAccepted(media,201);
});

async function expectUploadAccepted(media: Awaited<ReturnType<typeof uploadReadyMedia>>, status: number) {
  const logs=captureRelayLogs();
  try {
    const uploaded=await media.upload();
    expect(uploaded.status).toBe(status);
    const body=await uploaded.json() as {mediaId:string};
    expect(body).toMatchObject({mediaActionId:media.action.mediaActionId,state:"ready"});
    expect(logs.refusals()).toEqual([]);
    return body.mediaId;
  } finally { logs.restore(); }
}

it("names a busy media upload slot when replaying a ready upload and replays it once the slot returns",async () => {
  const setup=await conversationFixture();
  await qualifyMediaGateway(setup.gateway);
  const media=await uploadReadyMedia(setup);
  const mediaId=await expectUploadAccepted(media,201);
  const held=[acquireMediaStream(setup.gateway.access.gatewayGeneration),acquireMediaStream(setup.gateway.access.gatewayGeneration)];
  const logs=captureRelayLogs();
  try {
    expect(held.every(release=>release !== null)).toBe(true);
    const busy=await media.upload();
    expect(busy.status).toBe(429);
    expect(busy.headers.get("retry-after")).toBe("1");
    expect(await busy.json()).toEqual({error:"media_admission_busy"});
    expect(logs.refusals()).toEqual([{event:"media_action_refused",stage:"upload",reason:"stream_busy"}]);
    expectNoPrivateData(logs.text(),setup,{...media.action,mediaId});
  } finally { for (const release of held) release?.(); logs.restore(); }
  await expectUploadAccepted(media,200);
});

it("names a busy media control slot during upload and admits the same upload once the slot returns",async () => {
  const setup=await conversationFixture();
  await qualifyMediaGateway(setup.gateway);
  const media=await uploadReadyMedia(setup);
  const held=[acquireMediaControl(setup.gateway.access.gatewayGeneration),acquireMediaControl(setup.gateway.access.gatewayGeneration)];
  const logs=captureRelayLogs();
  try {
    expect(held.every(release=>release !== null)).toBe(true);
    const busy=await media.upload();
    expect(busy.status).toBe(429);
    expect(busy.headers.get("retry-after")).toBe("1");
    expect(await busy.json()).toEqual({error:"media_admission_busy"});
    expect(logs.refusals()).toEqual([{event:"media_action_refused",stage:"upload",reason:"control_busy"}]);
    expectNoPrivateData(logs.text(),setup,{...media.action,mediaId:"unassigned-media-id"});
  } finally { for (const release of held) release?.(); logs.restore(); }
  // The refused attempt already recorded the action, so the retry replays it.
  await expectUploadAccepted(media,200);
});
