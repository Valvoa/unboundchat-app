// SPDX-License-Identifier: MIT
import { paidAccountGrant, enrollPaidGateway } from "./paid-cloud-fixture";
import { syntheticEnrollmentSelection, bindSyntheticTokenRoute, enrollGateway } from "./helpers";
import { env, evictDurableObject, runInDurableObject } from "cloudflare:test";
import { describe, expect, it, vi } from "vitest";
import { RelayAccount } from "../src/relay-account";
import { EnrollmentToken } from "../src/enrollment-token";
import type { OperationChangeInput, OperationIdentity } from "../src/operation-control";
import type { GatewayAccess } from "../src/types";

function change(identity:OperationIdentity, action:OperationChangeInput["action"]="pause"):OperationChangeInput {
  return {identity,action,operationId:crypto.randomUUID(),targetBindingHash:"a".repeat(64),planHash:"b".repeat(64),expectedRevision:0};
}
async function issue(accountId=crypto.randomUUID()) {
  const serviceGrant=paidAccountGrant(accountId);
  const account=env.RELAY_ACCOUNT.getByName(accountId);
  const tokenId=env.ENROLLMENT_TOKEN.newUniqueId();
  const reservation=await account.reserveEnrollment({serviceGrant,accountId,tokenDoId:tokenId.toString(),tokenGeneration:crypto.randomUUID(),expiresInSeconds:300,observedLifecycle:await account.getIssuanceLifecycle(accountId)});
  if(!reservation.ok) throw new Error("test_reservation_failed");
  const token=env.ENROLLMENT_TOKEN.get(tokenId);
  const result=await token.issue({...reservation,expiresInSeconds:300,serviceGrant});
  const secret=result.enrollmentToken.split(".")[1]!;
  const accountIdentity:OperationIdentity={kind:"account",accountId,accountGeneration:reservation.accountGeneration};
  const tokenIdentity:OperationIdentity={kind:"token",accountId,accountGeneration:reservation.accountGeneration,reservationId:reservation.reservationId,tokenDoId:reservation.tokenDoId,tokenGeneration:reservation.tokenGeneration};
  return {accountId,account,token,reservation,secret,accountIdentity,tokenIdentity};
}
async function held(f:Awaited<ReturnType<typeof issue>>) {
  const gatewayId=`gw-operation-${crypto.randomUUID()}`;
    await bindSyntheticTokenRoute(f.token, gatewayId);
  await f.token.testArmCredentialBarrier();
  const result=runInDurableObject(f.token,async instance=>{try{return {value:await instance.redeem({ envelope: syntheticEnrollmentSelection,secret:f.secret,gatewayId}),error:null};}catch(error){return {value:null,error:{message:error instanceof Error ? error.message : "unknown"}};}});
  await f.token.testWaitForCredentialBarrier();
  const prepared=await f.token.readPreparedIdentity(f.reservation);
  if(prepared===null)throw new Error("test_prepared_missing");
  const access:GatewayAccess={accountId:prepared.accountId,accountGeneration:prepared.accountGeneration,gatewayId:prepared.gatewayId,gatewayGeneration:prepared.gatewayGeneration};
  return {result,prepared,access,gatewayId};
}

describe("private account/token operation control",()=>{
  it("persists account pause and exact retry, rejects stale binding, then resumes",async()=>{
    const f=await issue(); const input=change(f.accountIdentity);
    const gatewayId=`gw-settled-${crypto.randomUUID()}`;
    await bindSyntheticTokenRoute(f.token, gatewayId);
    await f.token.redeem({ envelope: syntheticEnrollmentSelection,secret:f.secret,gatewayId});
    expect(await f.account.changeOperation(input)).toMatchObject({ok:true,applied:true,control:{revision:1,mode:"paused"}});
    expect(await f.account.changeOperation(input)).toMatchObject({ok:true,applied:false,control:{revision:1}});
    const before=await f.account.inspectOperation(f.accountIdentity);
    expect(await f.account.changeOperation({...input,planHash:"c".repeat(64),expectedRevision:1,action:"resume"})).toMatchObject({ok:false});
    expect(await f.account.changeOperation({...input,expectedRevision:0,action:"resume"})).toMatchObject({ok:false,code:"revision_conflict"});
    expect(await f.account.inspectOperation(f.accountIdentity)).toEqual(before);
    const newTokenId=env.ENROLLMENT_TOKEN.newUniqueId().toString();
    await runInDurableObject(f.account, async instance=>{ await expect(instance.reserveEnrollment({accountId:f.accountId,tokenDoId:newTokenId,tokenGeneration:crypto.randomUUID(),expiresInSeconds:300,observedLifecycle:{state:"ACTIVE",accountGeneration:f.reservation.accountGeneration}})).rejects.toThrow("operation_paused"); });
    await evictDurableObject(f.account);
    await expect(Promise.resolve(f.account.getIssuanceLifecycle(f.accountId))).rejects.toThrow("operation_paused");
    expect(await f.account.inspectOperation(f.accountIdentity)).toMatchObject({counts:{reservations:1}});
    expect(await f.account.changeOperation({...input,expectedRevision:1,action:"resume"})).toMatchObject({ok:true,control:{revision:2}});
    expect((await issue(f.accountId)).accountId).toBe(f.accountId);
  });

  it("fences held credential preparation on token pause and allows cleanup",async()=>{
    const f=await issue(); const h=await held(f);
    expect(await f.token.changeOperation(change(f.tokenIdentity))).toMatchObject({ok:true});
    expect(await f.token.drainOperation(f.tokenIdentity)).toMatchObject({active:1});
    await f.token.testReleaseCredentialBarrier();
    expect((await h.result).error).toHaveProperty("message","operation_paused");
    expect(await f.account.getActiveGateway(f.accountId,h.gatewayId)).toBeNull();
    await runInDurableObject(f.token, async instance=>{await expect(instance.issue({...f.reservation,expiresInSeconds:300})).rejects.toThrow("operation_paused");});
    expect(await f.token.invalidate(f.reservation)).toBe(true);
    await evictDurableObject(f.token);
    expect(await f.token.inspectOperation(f.tokenIdentity)).toMatchObject({operation:{control:{mode:"paused"}},state:"INVALIDATED"});
    await expect(Promise.resolve(f.token.redeem({ envelope: syntheticEnrollmentSelection,secret:f.secret,gatewayId:h.gatewayId}))).rejects.toThrow("operation_paused");
  });

  it("fences held preparation at the account activation boundary",async()=>{
    const f=await issue(); const h=await held(f);
    expect(await f.account.changeOperation(change(f.accountIdentity))).toMatchObject({ok:true});
    await f.token.testReleaseCredentialBarrier();
    expect((await h.result).error).toHaveProperty("message","operation_paused");
    expect(await f.account.inspectOperation(f.accountIdentity)).toMatchObject({reservations:[{state:"PENDING",gateway_id:null}]});
    expect(await f.token.invalidate(f.reservation)).toBe(true);
  });

  it("retains exact token retirement binding after compaction",async()=>{
    const f=await issue(); const h=await held(f); const input=change(f.tokenIdentity,"retire");
    expect(await f.token.changeOperation(input)).toMatchObject({ok:false,code:"invalid_input"});
    expect(await f.token.changeGatewayOperation({...input,gateway:{...h.access,gatewayGeneration:crypto.randomUUID()}})).toMatchObject({ok:false,code:"identity_mismatch"});
    expect(await f.token.inspectOperation(f.tokenIdentity)).toMatchObject({operation:{control:null}});
    expect(await f.token.changeGatewayOperation({...input,gateway:h.access})).toMatchObject({ok:true});
    await f.token.testReleaseCredentialBarrier();
    expect((await h.result).error).toHaveProperty("message","operation_paused");
    expect(await f.token.invalidate(f.reservation)).toBe(true);
    await evictDurableObject(f.token);
    expect(await f.token.changeGatewayOperation({...input,gateway:h.access})).toMatchObject({ok:true,applied:false});
    expect(await f.token.changeGatewayOperation({...input,gateway:{...h.access,gatewayId:"gw-wrong-retirement"}})).toMatchObject({ok:false,code:"identity_mismatch"});
    await runInDurableObject(f.token, async instance=>{await expect(instance.issue({...f.reservation,expiresInSeconds:300})).rejects.toThrow("operation_paused");});
  });

  it("keeps retired account gateway IDs after cleanup while fresh IDs work",async()=>{
    const f=await issue(); const gatewayId=`gw-retired-${crypto.randomUUID()}`;
    await bindSyntheticTokenRoute(f.token, gatewayId);
    expect(await f.token.redeem({ envelope: syntheticEnrollmentSelection,secret:f.secret,gatewayId})).not.toBeNull();
    const access=await f.account.getActiveGateway(f.accountId,gatewayId);
    if(access===null)throw new Error("test_access_missing");
    const input=change({kind:"gateway",...access},"retire");
    expect(await f.account.changeGatewayOperation(input)).toMatchObject({ok:true});
    expect(await f.token.invalidate(f.reservation)).toBe(true);
    expect(await f.account.inspectOperation(f.accountIdentity)).toMatchObject({counts:{reservations:0}});
    await evictDurableObject(f.account);
    expect(await f.account.changeGatewayOperation(input)).toMatchObject({ok:true,applied:false});
    const reused=await issue(f.accountId);
    await bindSyntheticTokenRoute(reused.token, gatewayId);
    await expect(Promise.resolve(reused.token.redeem({ envelope: syntheticEnrollmentSelection,secret:reused.secret,gatewayId}))).rejects.toThrow("operation_paused");
    const fresh=await issue(f.accountId); const newId=`gw-fresh-${crypto.randomUUID()}`;
    await bindSyntheticTokenRoute(fresh.token, newId);
    expect(await fresh.token.redeem({ envelope: syntheticEnrollmentSelection,secret:fresh.secret,gatewayId:newId})).toMatchObject({gatewayId:newId});
    expect((await fresh.account.listGateways(f.accountId)).map(x=>x.gatewayId)).toEqual([newId]);
  });

  it("reads quarantine identities and unsupported schema without writes or alarms",async()=>{
    const f=await issue();
    await runInDurableObject(f.account,async (_instance,state)=>{
      const before=state.storage.sql.exec("SELECT total_changes() AS n").one(); const alarm=await state.storage.getAlarm();
      const quarantined=new RelayAccount(state,{...env,RELAY_OPERATIONS_MODE:"quarantine"});
      expect(quarantined.inspectOperation(f.accountIdentity)).toMatchObject({matches:true,schemaStatus:"SUPPORTED",counts:{reservations:1}});
      await expect(Promise.resolve(quarantined.alarm())).rejects.toThrow("operation_paused");
      expect(state.storage.sql.exec("SELECT total_changes() AS n").one()).toEqual(before);
      expect(await state.storage.getAlarm()).toBe(alarm);
    });
    await runInDurableObject(f.token,async (_instance,state)=>{
      state.storage.sql.exec("UPDATE _sql_schema_migrations SET version=99 WHERE version=8");
      const before=state.storage.sql.exec("SELECT total_changes() AS n").one(); const alarm=await state.storage.getAlarm();
      const quarantined=new EnrollmentToken(state,{...env,RELAY_OPERATIONS_MODE:"quarantine"});
      const observed=quarantined.inspectOperation(f.tokenIdentity);
      expect(observed).toMatchObject({schemaStatus:"UNSUPPORTED",state:"UNKNOWN",inventoryQualified:false});
      expect(JSON.stringify(observed)).not.toContain(f.secret);
      await expect(Promise.resolve(quarantined.invalidate(f.reservation))).rejects.toThrow("operation_paused");
      expect(state.storage.sql.exec("SELECT total_changes() AS n").one()).toEqual(before);
      expect(await state.storage.getAlarm()).toBe(alarm);
      // Restore the synthetic future version only after the zero-write assertion.
      state.storage.sql.exec("UPDATE _sql_schema_migrations SET version=8 WHERE version=99");
    });
  });

  it("does not migrate an unseen account for quarantine inspection",async()=>{
    const account=env.RELAY_ACCOUNT.getByName(crypto.randomUUID());
    await runInDurableObject(account,async (_instance,state)=>{
      const before=state.storage.sql.exec("SELECT name FROM sqlite_master ORDER BY name").toArray();
      const replica=new RelayAccount(state,{...env,RELAY_OPERATIONS_MODE:"quarantine"});
      expect(replica.inspectOperation({kind:"account",accountId:crypto.randomUUID(),accountGeneration:crypto.randomUUID()})).toMatchObject({state:"UNKNOWN",schemaStatus:"ABSENT",inventoryQualified:false});
      expect(state.storage.sql.exec("SELECT name FROM sqlite_master ORDER BY name").toArray()).toEqual(before);
      expect(await state.storage.getAlarm()).toBeNull();
    });
  });
  it("does not return a held reservation after its durable pause",async()=>{
    const f=await issue();
    const nextId=env.ENROLLMENT_TOKEN.newUniqueId().toString();
    await f.account.testArmReservationBarrier();
    const pending=runInDurableObject(f.account,async instance=>{
      try {await instance.reserveEnrollment({accountId:f.accountId,tokenDoId:nextId,tokenGeneration:crypto.randomUUID(),expiresInSeconds:300,observedLifecycle:{state:"ACTIVE",accountGeneration:f.reservation.accountGeneration}});return "returned";}
      catch(error){return error instanceof Error ? error.message : "unknown";}
    });
    await f.account.testWaitForReservationBarrier();
    expect(await f.account.changeOperation(change(f.accountIdentity))).toMatchObject({ok:true});
    await f.account.testReleaseReservationBarrier();
    expect(await pending).toBe("operation_paused");
    // The reservation already committed before pause and is retained as unfinished inventory.
    expect(await f.account.inspectOperation(f.accountIdentity)).toMatchObject({counts:{reservations:2,pending:2}});
    expect(await f.account.drainOperation(f.accountIdentity)).not.toMatchObject({state:"DRAINED"});
  });

  it("fences issue crypto with a saved identity before the token payload exists",async()=>{
    const accountId=crypto.randomUUID(); const account=env.RELAY_ACCOUNT.getByName(accountId);
    const id=env.ENROLLMENT_TOKEN.newUniqueId();
    const reservation=await account.reserveEnrollment({accountId,tokenDoId:id.toString(),tokenGeneration:crypto.randomUUID(),expiresInSeconds:300,observedLifecycle:{state:"ABSENT"}});
    if(!reservation.ok)throw new Error("test_reservation_failed");
    const token=env.ENROLLMENT_TOKEN.get(id);
    await token.testArmCredentialBarrier();
    const pending=runInDurableObject(token,async instance=>{try{await instance.issue({...reservation,expiresInSeconds:300});return "issued";}catch(error){return error instanceof Error?error.message:"unknown";}});
    await token.testWaitForCredentialBarrier();
    const identity:OperationIdentity={kind:"token",accountId,accountGeneration:reservation.accountGeneration,tokenDoId:reservation.tokenDoId,tokenGeneration:reservation.tokenGeneration,reservationId:reservation.reservationId};
    expect(await token.changeOperation(change(identity))).toMatchObject({ok:true});
    await token.testReleaseCredentialBarrier();
    expect(await pending).toBe("operation_paused");
    await runInDurableObject(token,(_instance,state)=>{expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM enrollment_token").one()).toEqual({n:0});});
    expect(await token.invalidate(reservation)).toBe(true);
  });

  it("rejects direct activation commit after pause without changing its saved tuple",async()=>{
    const f=await issue(); const h=await held(f);
    expect(await f.account.beginActivation(h.prepared)).toBe(true);
    expect(await f.account.changeOperation(change(f.accountIdentity))).toMatchObject({ok:true});
    await runInDurableObject(f.account,instance=>{expect(()=>instance.commitActivation(h.prepared)).toThrow("operation_paused");});
    expect(await f.account.inspectOperation(f.accountIdentity)).toMatchObject({reservations:[{state:"ACTIVATING",gateway_id:h.gatewayId}]});
    await f.token.testReleaseCredentialBarrier(); await h.result;
  });

  it("does not claim a token when account pause wins a held directory completion",async()=>{
    const f=await issue(); const gatewayId=`gw-claim-${crypto.randomUUID()}`;
    await bindSyntheticTokenRoute(f.token, gatewayId);
    await f.token.testArmPostDirectoryBarrier();
    const pending=runInDurableObject(f.token,async instance=>{try{await instance.redeem({ envelope: syntheticEnrollmentSelection,secret:f.secret,gatewayId});return "claimed";}catch(error){return error instanceof Error?error.message:"unknown";}});
    await f.token.testWaitForPostDirectoryBarrier();
    expect(await f.account.changeOperation(change(f.accountIdentity))).toMatchObject({ok:true});
    await f.token.testReleasePostDirectoryBarrier();
    expect(await pending).toBe("operation_paused");
    expect(await f.token.inspectOperation(f.tokenIdentity)).toMatchObject({state:"PREPARED"});
  });

  it("retains unknown admission work across real eviction",async()=>{
    const f=await issue();
    const gatewayId=`gw-unknown-${crypto.randomUUID()}`;
    await bindSyntheticTokenRoute(f.token, gatewayId);
    await runInDurableObject(f.token,async instance=>{await expect(instance.redeem({ envelope: syntheticEnrollmentSelection,secret:f.secret,gatewayId,testFailureAfter:"begin_activation"})).rejects.toThrow("test_injected_lost_response");});
    expect(await f.token.drainOperation(f.tokenIdentity)).toMatchObject({state:"UNKNOWN",unknown:1});
    await evictDurableObject(f.token);
    expect(await f.token.drainOperation(f.tokenIdentity)).toMatchObject({state:"UNKNOWN",unknown:1,active:0});
  });

  it("paginates retained references without returning credential bytes",async()=>{
    const f=await issue(); await issue(f.accountId);
    const first=await f.account.inspectOperation(f.accountIdentity,{limit:1});
    expect(first.reservations).toHaveLength(1); expect(first.nextReservationCursor).not.toBeNull();
    const second=await f.account.inspectOperation(f.accountIdentity,{limit:1,reservationCursor:first.nextReservationCursor!});
    expect(second.reservations).toHaveLength(1); expect(second.nextReservationCursor).toBeNull();
    expect(first.reservations[0]!.reservation_id).not.toBe(second.reservations[0]!.reservation_id);
    const token=await f.token.inspectOperation(f.tokenIdentity);
    const serialized=JSON.stringify(token);
    expect(serialized).not.toContain(f.secret); expect(serialized).not.toContain("ciphertext"); expect(serialized).not.toContain("digest");
  });

  it("does not serve a gateway whose retained scoped retirement control is unreadable",async()=>{
    const f=await issue(); const gatewayId=`gw-corrupt-control-${crypto.randomUUID()}`;
    await bindSyntheticTokenRoute(f.token, gatewayId);
    await f.token.redeem({ envelope: syntheticEnrollmentSelection,secret:f.secret,gatewayId});
    const access=await f.account.getActiveGateway(f.accountId,gatewayId);
    if(access===null)throw new Error("test_access_missing");
    expect(await f.account.changeGatewayOperation(change({kind:"gateway",...access},"retire"))).toMatchObject({ok:true});
    await runInDurableObject(f.account,(instance,state)=>{
      const key=`operation-control:v1:gateway:${gatewayId}:control`;
      const original=state.storage.kv.get<Record<string,unknown>>(key)!;
      state.storage.kv.put(key,{...original,version:99});
      try {
        expect(()=>instance.getActiveGateway(f.accountId,gatewayId)).toThrow("operation_paused");
        expect(()=>instance.listGateways(f.accountId)).toThrow("operation_paused");
      } finally {state.storage.kv.put(key,original);}
    });
  });

  it("counts held claimed-token cleanup before compaction and blocks resume",async()=>{
    const f=await issue(); const gatewayId=`gw-cleanup-hold-${crypto.randomUUID()}`;
    await bindSyntheticTokenRoute(f.token, gatewayId);
    await f.token.redeem({ envelope: syntheticEnrollmentSelection,secret:f.secret,gatewayId});
    const access=await f.account.getActiveGateway(f.accountId,gatewayId);
    if(access===null)throw new Error("test_access_missing");
    expect(await env.GATEWAY_RELAY.getByName(gatewayId).qualifyMediaInventory({...access,mediaAdmissionEpoch:crypto.randomUUID(),qualificationId:"synthetic-workerd-r2-v1",inventoryBaselineId:"synthetic-test-fresh-namespace-v1"})).toBe(true);
    const input=change(f.tokenIdentity);
    expect(await f.token.changeOperation(input)).toMatchObject({ok:true});
    await f.token.testArmTerminalPurgeBarrier();
    const pending=Promise.resolve(f.token.purgeTerminal({...f.reservation,operationId:crypto.randomUUID(),deadlineAt:Date.now()+10_000}));
    void pending.catch(()=>undefined);
    await f.token.testWaitForTerminalPurgeBarrier();
    try {
      expect(await f.token.inspectOperation(f.tokenIdentity)).toMatchObject({state:"CLAIMED"});
      expect(await f.token.drainOperation(f.tokenIdentity)).toMatchObject({state:"DRAINING",active:1});
      expect(await f.token.changeOperation({...input,action:"resume",expectedRevision:1})).toMatchObject({ok:false,code:"drain_pending"});
    } finally {await f.token.testReleaseTerminalPurgeBarrier();}
    expect(await pending).toMatchObject({outcome:"VERIFIED"});
    expect(await f.token.drainOperation(f.tokenIdentity)).toMatchObject({active:0});
  });

  it("keeps a gateway-scoped drain local on inspection and resumes on the target's own evidence",async()=>{
    const g=await enrollPaidGateway();
    const account=env.RELAY_ACCOUNT.getByName(g.accountId);
    const accountIdentity:OperationIdentity={kind:"account",accountId:g.accountId,accountGeneration:g.access.accountGeneration};
    const input=change({kind:"gateway",...g.access});
    expect(await account.changeGatewayOperation(input)).toMatchObject({ok:true,applied:true,control:{revision:1,mode:"paused"}});
    await expect(Promise.resolve(account.getActiveGateway(g.accountId,g.gatewayId))).rejects.toThrow("operation_paused");
    const probe=async()=>runInDurableObject(g.stub,async(_instance,state)=>({changes:state.storage.sql.exec("SELECT total_changes() AS n").one(),alarm:await state.storage.getAlarm()}));
    const before=await probe();
    const paused=await account.inspectOperation(accountIdentity);
    expect(paused.gatewayControls).toHaveLength(1);
    // A clean scope still reports UNAVAILABLE: inspection never asks the target.
    expect(paused.gatewayControls[0]).toMatchObject({state:"KNOWN",identity:{kind:"gateway",gatewayId:g.gatewayId},drain:{state:"UNAVAILABLE",active:0,unknown:0,bounded:true}});
    // The live target neither wrote nor rescheduled: the inspection never reached it.
    expect(await probe()).toEqual(before);
    // Nor did it wake a cold one: a woken object would run migration and recovery.
    await evictDurableObject(g.stub);
    expect(await account.inspectOperation(accountIdentity)).toEqual(paused);
    expect((await probe()).changes).toEqual({n:0});
    await runInDurableObject(account,(_instance,state)=>{
      const getByName=vi.fn();
      for (const mode of [undefined,"quarantine"]) {
        const replica=new RelayAccount(state,{...env,...(mode===undefined?{}:{RELAY_OPERATIONS_MODE:mode}),GATEWAY_RELAY:{getByName} as unknown as typeof env.GATEWAY_RELAY});
        expect(replica.inspectOperation(accountIdentity).gatewayControls[0]).toMatchObject({drain:{state:"UNAVAILABLE"}});
      }
      expect(getByName).not.toHaveBeenCalled();
    });
    // The account's own control is answered from local inventory only.
    expect(await account.drainOperation(accountIdentity)).toMatchObject({state:"DRAINED",pendingReservations:0,cleanupDebt:0});
    expect(await account.changeGatewayOperation({...input,expectedRevision:1,action:"resume"})).toMatchObject({ok:true,applied:true,control:{revision:2,mode:"running"}});
    expect(await account.getActiveGateway(g.accountId,g.gatewayId)).toMatchObject({gatewayId:g.gatewayId});
  });

  it("reports residual account-side gateway cleanup debt as draining and refuses resume",async()=>{
    const g=await enrollPaidGateway();
    const account=env.RELAY_ACCOUNT.getByName(g.accountId);
    const accountIdentity:OperationIdentity={kind:"account",accountId:g.accountId,accountGeneration:g.access.accountGeneration};
    const input=change({kind:"gateway",...g.access});
    const fence=await account.getGatewayForDeletion(g.accountId,g.gatewayId);
    if(fence===null)throw new Error("test_fence_missing");
    expect(await account.changeGatewayOperation(input)).toMatchObject({ok:true});
    // Terminal marking retains the reservation row as unfinished gateway cleanup.
    expect(await account.markGatewayTerminal(fence)).toBe(true);
    const observed=await account.inspectOperation(accountIdentity);
    expect(observed.gatewayControls[0]).toMatchObject({state:"KNOWN",drain:{state:"DRAINING",active:0,unknown:0,bounded:true}});
    expect(observed.counts).toMatchObject({cleanup:1});
    expect(await account.changeGatewayOperation({...input,expectedRevision:1,action:"resume"})).toMatchObject({ok:false,code:"drain_pending"});
    expect((await account.inspectOperation(accountIdentity)).gatewayControls[0]).toMatchObject({control:{revision:1,mode:"paused"}});
  });

  it("never resumes a gateway-scoped control whose target cannot certify itself",async()=>{
    const g=await enrollPaidGateway();
    // Original foreground recipient/review exists before the account is paused.
    const deviceId=crypto.randomUUID();
    await g.stub.registerDevice({...g.access,deviceId});
    const channel=await g.stub.createChannel({...g.access,displayName:"Held"});
    const account=env.RELAY_ACCOUNT.getByName(g.accountId);
    const identity:OperationIdentity={kind:"gateway",...g.access};
    const input=change(identity);
    const resume={...input,expectedRevision:1,action:"resume" as const};
    expect(await account.changeGatewayOperation(input)).toMatchObject({ok:true});
    // A target on an unsupported schema cannot certify its own coverage.
    await runInDurableObject(g.stub,(_instance,state)=>{state.storage.sql.exec("UPDATE _sql_schema_migrations SET version=99 WHERE version=19");});
    try {
      expect(await g.stub.drainOperation(identity)).toMatchObject({state:"UNAVAILABLE"});
      expect(await account.changeGatewayOperation(resume)).toMatchObject({ok:false,code:"drain_pending"});
    } finally {
      await runInDurableObject(g.stub,(_instance,state)=>{state.storage.sql.exec("UPDATE _sql_schema_migrations SET version=19 WHERE version=99");});
    }
    // A target that rejects the readback proves nothing about its obligations.
    await runInDurableObject(g.stub,(_instance,state)=>{state.storage.kv.put("gateway-operation-admission:v1",{...identity,gatewayGeneration:crypto.randomUUID()});});
    try {
      await expect(Promise.resolve(g.stub.drainOperation(identity))).rejects.toThrow();
      expect(await account.changeGatewayOperation(resume)).toMatchObject({ok:false,code:"drain_pending"});
    } finally {
      await runInDurableObject(g.stub,(_instance,state)=>{state.storage.kv.delete("gateway-operation-admission:v1");});
    }
    // A target still draining its own work has outstanding obligations.
    await g.stub.submitUserMessage({...g.access,channelId:channel.channelId,clientMessageId:"held",text:"synthetic"});
    await g.stub.testArmCryptoBarrier("decrypt");
    const held=Promise.resolve(g.stub.readEvents({...g.access,deviceId,afterCursor:0}));
    void held.catch(()=>undefined);
    await g.stub.testWaitForCryptoBarrier();
    try {
      expect(await g.stub.drainOperation(identity)).toMatchObject({state:"DRAINING"});
      expect(await account.changeGatewayOperation(resume)).toMatchObject({ok:false,code:"drain_pending"});
    } finally {await g.stub.testReleaseCryptoBarrier();}
    await held;
    // A wrong-generation subject is refused before any coverage question.
    expect(await account.changeGatewayOperation({...resume,identity:{...identity,gatewayGeneration:crypto.randomUUID()}})).toMatchObject({ok:false,code:"identity_mismatch"});
    expect(await account.changeGatewayOperation({...resume,identity:{...identity,gatewayId:"not a gateway id"}})).toMatchObject({ok:false,code:"invalid_input"});
    // Restoring the target's own evidence is the only thing the resume waited on.
    expect(await g.stub.drainOperation(identity)).toMatchObject({state:"DRAINED"});
    expect(await account.changeGatewayOperation(resume)).toMatchObject({ok:true,control:{revision:2,mode:"running"}});
  });

  it("resumes a gateway-scoped control whose target was erased and compacted",async()=>{
    const f=await issue(); const gatewayId=`gw-erased-scope-${crypto.randomUUID()}`;
    await bindSyntheticTokenRoute(f.token, gatewayId);
    await f.token.redeem({ envelope: syntheticEnrollmentSelection,secret:f.secret,gatewayId});
    const access=await f.account.getActiveGateway(f.accountId,gatewayId);
    if(access===null)throw new Error("test_access_missing");
    const input=change({kind:"gateway",...access});
    expect(await f.account.changeGatewayOperation(input)).toMatchObject({ok:true});
    expect(await env.GATEWAY_RELAY.getByName(gatewayId).purge(access)).toBe(true);
    expect(await f.token.invalidate(f.reservation)).toBe(true);
    // The account owes nothing further and the erased target owes nothing at all.
    expect(await f.account.inspectOperation(f.accountIdentity)).toMatchObject({counts:{reservations:0}});
    expect(await env.GATEWAY_RELAY.getByName(gatewayId).drainOperation({kind:"gateway",...access})).toMatchObject({state:"DRAINED"});
    expect(await f.account.changeGatewayOperation({...input,expectedRevision:1,action:"resume"})).toMatchObject({ok:true,control:{revision:2,mode:"running"}});
  });

  it("answers each scoped control on its own gateway across a page",async()=>{
    const first=await enrollPaidGateway();
    const second=await enrollPaidGateway(first.accountId);
    const account=env.RELAY_ACCOUNT.getByName(first.accountId);
    const accountIdentity:OperationIdentity={kind:"account",accountId:first.accountId,accountGeneration:first.access.accountGeneration};
    const inputs=new Map([first,second].map((gateway)=>[gateway.gatewayId,change({kind:"gateway",...gateway.access})]));
    for (const [,input] of inputs) {
      expect(await account.changeGatewayOperation(input)).toMatchObject({ok:true});
    }
    const observed=await account.inspectOperation(accountIdentity);
    expect(observed.gatewayControls).toHaveLength(2);
    expect(observed.nextGatewayCursor).toBeNull();
    expect(observed.gatewayControls.map((row)=>(row as {identity:{gatewayId:string}}).identity.gatewayId).sort())
      .toEqual([first.gatewayId,second.gatewayId].sort());
    for (const row of observed.gatewayControls) {
      expect(row).toMatchObject({state:"KNOWN",drain:{state:"UNAVAILABLE",bounded:true}});
    }
    const paged=await account.inspectOperation(accountIdentity,{limit:1});
    expect(paged.gatewayControls).toHaveLength(1);
    expect(paged.nextGatewayCursor).not.toBeNull();
    // Each scoped control still resumes against its own target only.
    for (const [,input] of inputs) {
      expect(await account.changeGatewayOperation({...input,expectedRevision:1,action:"resume"})).toMatchObject({ok:true,control:{revision:2,mode:"running"}});
    }
  });

});
