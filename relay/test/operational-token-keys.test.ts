// SPDX-License-Identifier: MIT
import { syntheticEnrollmentSelection, bindSyntheticTokenRoute } from "./helpers";
import { env, evictDurableObject, runInDurableObject } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { EnrollmentToken } from "../src/enrollment-token";
import { openOperationalJson, sealOperationalJson, signEnrollmentToken, type OperationalIdentity } from "../src/crypto";
import type { OperationIdentity } from "../src/operation-control";

const key1 = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
const key2 = "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE";
const rotated = { ...env, RELAY_OPERATIONAL_KEYS: JSON.stringify({1:key1,2:key2}), RELAY_OPERATIONAL_KEY_VERSION:"2" };

async function fixture(prepared = false) {
  const accountId = crypto.randomUUID();
  const account = env.RELAY_ACCOUNT.getByName(accountId);
  const id = env.ENROLLMENT_TOKEN.newUniqueId();
  const reservation = await account.reserveEnrollment({accountId, tokenDoId:id.toString(), tokenGeneration:crypto.randomUUID(), expiresInSeconds:300, observedLifecycle:{state:"ABSENT"}});
  if (!reservation.ok) throw new Error("fixture_reservation_failed");
  const token = env.ENROLLMENT_TOKEN.get(id);
  const input = {...reservation, expiresInSeconds:300};
  const issued = await token.issue(input);
  const secret = issued.enrollmentToken.split(".")[1]!;
  const gatewayId = `gw-key-${crypto.randomUUID()}`;
  await bindSyntheticTokenRoute(token, gatewayId);
  if (prepared) await runInDurableObject(token, async instance => {
    await expect(instance.redeem({ envelope: syntheticEnrollmentSelection,secret,gatewayId,testFailureAfter:"begin_activation"})).rejects.toThrow("test_injected_lost_response");
  });
  const identity: OperationIdentity = {kind:"token", accountId, accountGeneration:reservation.accountGeneration,
    tokenDoId:reservation.tokenDoId,tokenGeneration:reservation.tokenGeneration,reservationId:reservation.reservationId};
  return {account,token,input,issued,secret,gatewayId,identity};
}

type Fixture = Awaited<ReturnType<typeof fixture>>;
interface Saved extends Record<string, SqlStorageValue> {
  token_secret_nonce:ArrayBuffer; token_secret_ciphertext:ArrayBuffer;
  token_secret_format_version:1|2; token_secret_key_version:number;
  credential_nonce:ArrayBuffer; credential_ciphertext:ArrayBuffer;
  credential_format_version:1|2; credential_key_version:number;
  credential_revision:number; gateway_id:string; gateway_generation:string;
}
function identityFor(f:Fixture,row:Saved,purpose:"enrollment_token"|"prepared_gateway"):OperationalIdentity {
  const prepared = purpose === "prepared_gateway";
  return {purpose,accountId:f.input.accountId,accountGeneration:f.input.accountGeneration,
    objectId:prepared ? `${f.input.tokenDoId}:${row.gateway_id}` : f.input.tokenDoId,
    generation:prepared ? `${f.input.tokenGeneration}:${row.gateway_generation}` : f.input.tokenGeneration,
    revision:prepared ? row.credential_revision : 1};
}
async function saved(f:Fixture) {
  return runInDurableObject(f.token, (_instance,state)=>state.storage.sql.exec<Saved>("SELECT * FROM enrollment_token WHERE singleton=1").one());
}

// Reproduce the immutable pre-migration format, without using the new writer.
async function legacySeal(value:unknown, identity:OperationalIdentity) {
  const encoder=new TextEncoder();
  const tuple=[identity.purpose,identity.accountId,identity.accountGeneration,identity.objectId,identity.generation];
  const master=await crypto.subtle.importKey("raw",encoder.encode(env.RELAY_INTERNAL_KEY),"HKDF",false,["deriveKey"]);
  const key=await crypto.subtle.deriveKey({name:"HKDF",hash:"SHA-256",
    salt:await crypto.subtle.digest("SHA-256",encoder.encode(JSON.stringify(["unbound-relay-operational-key:v1",...tuple]))),
    info:encoder.encode(`unbound-relay-operational:${identity.purpose}:v1`)},master,{name:"AES-GCM",length:256},false,["encrypt"]);
  const nonce=crypto.getRandomValues(new Uint8Array(12));
  const ciphertext=await crypto.subtle.encrypt({name:"AES-GCM",iv:nonce,
    additionalData:encoder.encode(JSON.stringify(["unbound-relay-operational-aad:v1",...tuple,identity.revision]))},key,encoder.encode(JSON.stringify(value)));
  return {nonce:nonce.buffer,ciphertext};
}

describe("token operational key storage",()=>{
  it.each([true,false])("requires an explicit ring for fresh issue (configured=%s)",async configured=>{
    const accountId=crypto.randomUUID();
    const account=env.RELAY_ACCOUNT.getByName(accountId);
    const id=env.ENROLLMENT_TOKEN.newUniqueId();
    const reservation=await account.reserveEnrollment({accountId,tokenDoId:id.toString(),tokenGeneration:crypto.randomUUID(),expiresInSeconds:300,observedLifecycle:{state:"ABSENT"}});
    if (!reservation.ok) throw new Error("fixture_reservation_failed");
    const token=env.ENROLLMENT_TOKEN.get(id);
    await runInDurableObject(token,async (_instance,state)=>{
      const replica=new EnrollmentToken(state,{...rotated,RELAY_OPERATIONAL_KEYS:configured?rotated.RELAY_OPERATIONAL_KEYS:""});
      const pending=replica.issue({...reservation,expiresInSeconds:300});
      if (configured) {
        const issued=await pending;
        const row=state.storage.sql.exec<Saved>("SELECT * FROM enrollment_token").one();
        expect(row).toMatchObject({token_secret_format_version:2,token_secret_key_version:2});
        const value=await openOperationalJson<{secret:string}>({formatVersion:row.token_secret_format_version,keyVersion:row.token_secret_key_version,nonce:row.token_secret_nonce,ciphertext:row.token_secret_ciphertext},
          {purpose:"enrollment_token",accountId,accountGeneration:reservation.accountGeneration,objectId:reservation.tokenDoId,generation:reservation.tokenGeneration,revision:1},rotated);
        expect(value.secret).toBe(issued.enrollmentToken.split(".")[1]);
      } else {
        await expect(pending).rejects.toThrow("invalid_operational_keys");
        expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM enrollment_token").one()).toEqual({n:0});
      }
    });
  });

  it("migrates both legacy purposes byte-for-byte and reconstructs their readers",async()=>{
    const f=await fixture(true);
    // A pre-schema9 token also carried the exact legacy enrollment envelope.
    f.issued.enrollmentToken = await signEnrollmentToken(f.input.tokenDoId, f.secret, env.RELAY_INTERNAL_KEY);
    const before=await saved(f);
    const values: Awaited<ReturnType<typeof legacySeal>>[]=[];
    for (const [prefix,purpose] of [["token_secret","enrollment_token"],["credential","prepared_gateway"]] as const) {
      const identity=identityFor(f,before,purpose);
      const value=await openOperationalJson({formatVersion:before[`${prefix}_format_version`],keyVersion:before[`${prefix}_key_version`],nonce:before[`${prefix}_nonce`],ciphertext:before[`${prefix}_ciphertext`]},identity,env);
      values.push(await legacySeal(value,identity));
    }
    await runInDurableObject(f.token,async (_instance,state)=>{
      state.storage.sql.exec("UPDATE enrollment_token SET token_secret_nonce=?,token_secret_ciphertext=?,credential_nonce=?,credential_ciphertext=?",values[0]!.nonce,values[0]!.ciphertext,values[1]!.nonce,values[1]!.ciphertext);
      for (const column of ["token_secret_format_version","token_secret_key_version","credential_format_version","credential_key_version"]) state.storage.sql.exec(`ALTER TABLE enrollment_token DROP COLUMN ${column}`);
      for (const column of ["claimed_at","envelope_format_version","enrollment_signing_key_version","gateway_id_key_version","assigned_gateway_id"]) state.storage.sql.exec(`ALTER TABLE enrollment_token DROP COLUMN ${column}`);
      state.storage.sql.exec("DELETE FROM _sql_schema_migrations WHERE version>=8");
      const changes=state.storage.sql.exec("SELECT total_changes() AS n").one();
      const alarm=await state.storage.getAlarm();
      const quarantine=new EnrollmentToken(state,{...env,RELAY_OPERATIONS_MODE:"quarantine"});
      expect(quarantine.inspectOperation(f.identity)).toMatchObject({schemaVersion:7,schemaStatus:"UNSUPPORTED",state:"UNKNOWN",operationalKeysKnown:false,keyPurposes:null});
      expect(state.storage.sql.exec("SELECT total_changes() AS n").one()).toEqual(changes);
      expect(await state.storage.getAlarm()).toBe(alarm);
    });
    await evictDurableObject(f.token);
    expect(await f.token.issue(f.input)).toEqual(f.issued);
    const migrated=await saved(f);
    expect(migrated).toMatchObject({token_secret_format_version:1,token_secret_key_version:0,credential_format_version:1,credential_key_version:0});
    expect(new Uint8Array(migrated.token_secret_nonce)).toEqual(new Uint8Array(values[0]!.nonce));
    expect(new Uint8Array(migrated.token_secret_ciphertext)).toEqual(new Uint8Array(values[0]!.ciphertext));
    expect(new Uint8Array(migrated.credential_nonce)).toEqual(new Uint8Array(values[1]!.nonce));
    expect(new Uint8Array(migrated.credential_ciphertext)).toEqual(new Uint8Array(values[1]!.ciphertext));
    expect(await f.token.inspectOperation(f.identity)).toMatchObject({operationalKeysKnown:true,keyPurposes:[
      {family:"operational",purpose:"enrollment_token",formatVersion:1,keyVersion:0,recordCount:1},
      {family:"operational",purpose:"prepared_gateway",formatVersion:1,keyVersion:0,recordCount:1}]});
    expect(await f.token.redeem({ envelope: {formatVersion:1,signingKeyVersion:0,routingKeyVersion:0},secret:f.secret,gatewayId:f.gatewayId})).toMatchObject({gatewayId:f.gatewayId});
  });

  it("reads the saved version after rotation and tags fresh preparation with the selected version",async()=>{
    const f=await fixture(); const original=await saved(f);
    await runInDurableObject(f.token,async (_instance,state)=>{
      const replica=new EnrollmentToken(state,rotated);
      expect(await replica.issue(f.input)).toEqual(f.issued);
      expect(await replica.redeem({ envelope: syntheticEnrollmentSelection,secret:f.secret,gatewayId:f.gatewayId})).toMatchObject({gatewayId:f.gatewayId});
    });
    const after=await saved(f);
    expect(after).toMatchObject({token_secret_format_version:2,token_secret_key_version:1,credential_format_version:2,credential_key_version:2});
    expect(new Uint8Array(after.token_secret_ciphertext)).toEqual(new Uint8Array(original.token_secret_ciphertext));
    await evictDurableObject(f.token);
    await runInDurableObject(f.token,async (_instance,state)=>{
      const replica=new EnrollmentToken(state,{...rotated,RELAY_OPERATIONAL_KEY_VERSION:"1"});
      expect(await replica.redeem({ envelope: syntheticEnrollmentSelection,secret:f.secret,gatewayId:f.gatewayId})).toMatchObject({gatewayId:f.gatewayId});
      const inventory=replica.inspectOperation(f.identity);
      expect(inventory.keyPurposes).toMatchObject([{keyVersion:1},{keyVersion:2}]);
    });
  });

  it.each(["enrollment_token","prepared_gateway"] as const)("rejects a missing saved key for %s without modifying encrypted rows",async purpose=>{
    const f=await fixture(purpose==="prepared_gateway"); const before=await saved(f);
    await runInDurableObject(f.token,async (_instance,state)=>{
      const replica=new EnrollmentToken(state,{...rotated,RELAY_OPERATIONAL_KEYS:JSON.stringify({2:key2})});
      const result=purpose==="enrollment_token" ? replica.issue(f.input) : replica.redeem({ envelope: syntheticEnrollmentSelection,secret:f.secret,gatewayId:f.gatewayId});
      await expect(result).rejects.toThrow("missing_operational_key_version");
      expect(state.storage.sql.exec("SELECT * FROM enrollment_token WHERE singleton=1").one()).toEqual(before);
    });
  });

  it.each(["purpose","identity","version","revision"] as const)("rejects prepared credential %s substitution without publication",async mutation=>{
    const f=await fixture(true); const row=await saved(f);
    const identity=identityFor(f,row,"prepared_gateway");
    const value=await openOperationalJson({formatVersion:row.credential_format_version,keyVersion:row.credential_key_version,nonce:row.credential_nonce,ciphertext:row.credential_ciphertext},identity,env);
    const wrong=await sealOperationalJson(value,{...identity,...(mutation==="purpose"?{purpose:"active_gateway" as const}:mutation==="identity"?{generation:crypto.randomUUID()}:mutation==="revision"?{revision:2}:{})},env);
    await runInDurableObject(f.token,async (instance,state)=>{
      state.storage.sql.exec("UPDATE enrollment_token SET credential_nonce=?,credential_ciphertext=?,credential_key_version=?",wrong.nonce,wrong.ciphertext,mutation==="version"?2:1);
      const before=state.storage.sql.exec("SELECT * FROM enrollment_token").one();
      const replica=new EnrollmentToken(state,rotated);
      await expect(replica.redeem({ envelope: syntheticEnrollmentSelection,secret:f.secret,gatewayId:f.gatewayId})).rejects.toThrow("operational_decryption_failed");
      expect(state.storage.sql.exec("SELECT * FROM enrollment_token").one()).toEqual(before);
    });
    expect(await f.account.getActiveGateway(f.input.accountId,f.gatewayId)).toBeNull();
  });

  it.each(["partial","nonce","tag","empty_tag","text","missing_column"] as const)("reports malformed %s inventory as unknown with zero quarantine writes",async malformed=>{
    const f=await fixture();
    await runInDurableObject(f.token,async (_instance,state)=>{
      const mutations={empty_tag:"UPDATE enrollment_token SET credential_nonce=NULL,credential_ciphertext=NULL,credential_format_version=2,credential_key_version=0",partial:"UPDATE enrollment_token SET token_secret_nonce=NULL",nonce:"UPDATE enrollment_token SET token_secret_nonce=zeroblob(11)",tag:"UPDATE enrollment_token SET token_secret_format_version=2,token_secret_key_version=0",text:"UPDATE enrollment_token SET token_secret_ciphertext='ciphertext'",missing_column:"ALTER TABLE enrollment_token DROP COLUMN token_secret_key_version"};
      state.storage.sql.exec(mutations[malformed]);
      const before=state.storage.sql.exec("SELECT total_changes() AS n").one();
      const alarm=await state.storage.getAlarm();
      const replica=new EnrollmentToken(state,{...env,RELAY_OPERATIONS_MODE:"quarantine"});
      expect(replica.inspectOperation(f.identity)).toMatchObject({state:"UNKNOWN",operationalKeysKnown:false,keyPurposes:null});
      expect(replica.drainOperation(f.identity)).toMatchObject({state:"UNKNOWN"});
      expect(state.storage.sql.exec("SELECT total_changes() AS n").one()).toEqual(before);
      expect(await state.storage.getAlarm()).toBe(alarm);
      // Synthetic corrupt-schema fixtures must not leave a future alarm wake.
      await state.storage.deleteAlarm();
    });
  });

  it.each(["pause","invalidate"] as const)("does not publish a held versioned credential after %s",async action=>{
    const f=await fixture(true);
    await f.token.testArmCredentialBarrier();
    const pending=runInDurableObject(f.token,async instance=>{
      try {await instance.redeem({ envelope: syntheticEnrollmentSelection,secret:f.secret,gatewayId:f.gatewayId});return "published";}
      catch(error){return error instanceof Error ? error.message : "unknown";}
    });
    await f.token.testWaitForCredentialBarrier();
    if(action==="pause") expect(await f.token.changeOperation({identity:f.identity,action:"pause",operationId:crypto.randomUUID(),targetBindingHash:"a".repeat(64),planHash:"b".repeat(64),expectedRevision:0})).toMatchObject({ok:true});
    else expect(await f.token.invalidate(f.input)).toBe(true);
    await f.token.testReleaseCredentialBarrier();
    expect(await pending).toBe(action==="pause" ? "operation_paused" : "enrollment_token_lifecycle_changed");
    expect(await f.account.getActiveGateway(f.input.accountId,f.gatewayId)).toBeNull();
  });

  it("discards a held credential read when its saved key tag changes",async()=>{
    const f=await fixture(true);
    await f.token.testArmCredentialBarrier();
    const pending=runInDurableObject(f.token,async instance=>{
      try {await instance.redeem({ envelope: syntheticEnrollmentSelection,secret:f.secret,gatewayId:f.gatewayId});return "published";}
      catch(error){return error instanceof Error ? error.message : "unknown";}
    });
    await f.token.testWaitForCredentialBarrier();
    await runInDurableObject(f.token,(_instance,state)=>{state.storage.sql.exec("UPDATE enrollment_token SET credential_key_version=2");});
    await f.token.testReleaseCredentialBarrier();
    expect(await pending).toBe("enrollment_token_lifecycle_changed");
    expect(await f.account.getActiveGateway(f.input.accountId,f.gatewayId)).toBeNull();
  });
});
