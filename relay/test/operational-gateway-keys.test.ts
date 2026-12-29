// SPDX-License-Identifier: MIT
import { dropFingerprintFixtureTags } from "./fingerprint-legacy-fixture";
import { downgradeRetainedHistoryFixture } from "./retained-history-legacy-fixture";
import { env, evictDurableObject, runInDurableObject } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { enrollGateway, qualifyMediaGateway } from "./helpers";
import { openOperationalJson, type OperationalIdentity } from "../src/crypto";

const key1 = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
const key2 = btoa(String.fromCharCode(...new Uint8Array(32).fill(1))).replace(/=+$/, "");
const fid = "c123456789012345678901";
type Gateway = Awaited<ReturnType<typeof enrollGateway>>;
const identity = (g: Gateway) => ({ kind: "gateway" as const, ...g.access });
async function initialization(g: Gateway) {
  const row = await runInDurableObject(g.stub, (_i,s) => s.storage.sql.exec<{
    activation_id:string; credential_nonce:ArrayBuffer; credential_ciphertext:ArrayBuffer;
    credential_format_version:1|2; credential_key_version:number; credential_revision:number;
  }>("SELECT activation_id,credential_nonce,credential_ciphertext,credential_format_version,credential_key_version,credential_revision FROM gateway_meta").one());
  const credentials = await openOperationalJson<{ secret:string;deliveryKey:string;tenant:string;ownerId:string }>({
    formatVersion:row.credential_format_version,keyVersion:row.credential_key_version,nonce:row.credential_nonce,ciphertext:row.credential_ciphertext,
  },{ purpose:"active_gateway",accountId:g.accountId,accountGeneration:g.access.accountGeneration,
    objectId:g.gatewayId,generation:g.access.gatewayGeneration,revision:row.credential_revision },env);
  return { ...g.access,activationId:row.activation_id,...credentials };
}

async function push(g: Gateway) {
  const deviceId = crypto.randomUUID();
  const device = await g.stub.registerDevice({ ...g.access, deviceId });
  await g.stub.registerPushToken({ ...g.access, deviceId, provider: "fcm", token: fid });
  return { deviceId, deviceGeneration: device.deviceGeneration };
}

// Pinned legacy algorithm, kept independent of the current writer (which has no legacy fallback).
async function legacy(value: unknown, id: OperationalIdentity) {
  const e = new TextEncoder();
  const context = [id.purpose,id.accountId,id.accountGeneration,id.objectId,id.generation];
  const master = await crypto.subtle.importKey("raw",e.encode(env.RELAY_INTERNAL_KEY),"HKDF",false,["deriveKey"]);
  const key = await crypto.subtle.deriveKey({ name: "HKDF", hash: "SHA-256",
    salt: await crypto.subtle.digest("SHA-256",e.encode(JSON.stringify(["unbound-relay-operational-key:v1",...context]))),
    info: e.encode(`unbound-relay-operational:${id.purpose}:v1`),
  },master,{ name: "AES-GCM",length: 256 },false,["encrypt"]);
  const nonce = crypto.getRandomValues(new Uint8Array(12));
  const ciphertext = await crypto.subtle.encrypt({ name: "AES-GCM", iv: nonce,
    additionalData: e.encode(JSON.stringify(["unbound-relay-operational-aad:v1",...context,id.revision])),tagLength: 128,
  },key,e.encode(JSON.stringify(value)));
  return { nonce: nonce.buffer, ciphertext };
}

describe("gateway operational key versions", () => {
  it("migrates legacy credential and push tags without rewriting ciphertext, then reads mixed versions after eviction", async () => {
    const g = await enrollGateway(); const init = await initialization(g); const device = await push(g);
    const credentials = await legacy({ secret:g.secret,deliveryKey:g.deliveryKey,tenant:g.tenant,ownerId:init.ownerId }, {
      purpose:"active_gateway",accountId:g.accountId,accountGeneration:g.access.accountGeneration,
      objectId:g.gatewayId,generation:g.access.gatewayGeneration,revision:1,
    });
    const token = await legacy({ provider:"fcm",token:fid }, {
      purpose:"device_push",accountId:g.accountId,accountGeneration:g.access.accountGeneration,
      objectId:`${g.gatewayId}:${device.deviceId}`,generation:`${g.access.gatewayGeneration}:${device.deviceGeneration}`,revision:1,
    });
    await runInDurableObject(g.stub, (_i,s) => {
      // A genuine predecessor has no v17 triggers referencing the old columns.
      downgradeRetainedHistoryFixture(s.storage.sql);
      s.storage.sql.exec("UPDATE gateway_meta SET credential_nonce=?,credential_ciphertext=?",credentials.nonce,credentials.ciphertext);
      s.storage.sql.exec("UPDATE device_push_registrations SET token_nonce=?,token_ciphertext=?",token.nonce,token.ciphertext);
      for (const [table,prefix] of [["gateway_meta","credential"],["device_push_registrations","token"]]) {
        s.storage.sql.exec(`ALTER TABLE ${table} DROP COLUMN ${prefix}_format_version`);
        s.storage.sql.exec(`ALTER TABLE ${table} DROP COLUMN ${prefix}_key_version`);
      }
      dropFingerprintFixtureTags(s.storage.sql);
      s.storage.sql.exec("DELETE FROM _sql_schema_migrations WHERE version=13");
    });
    await evictDurableObject(g.stub);
    expect(await g.stub.initializeEnrollment(init)).toBe(true);
    expect(await g.stub.testReadPushRegistration({ ...g.access,deviceId:device.deviceId })).toMatchObject({ provider:"fcm",token:fid });
    await runInDurableObject(g.stub, (i,s) => {
      const meta = s.storage.sql.exec("SELECT credential_nonce,credential_ciphertext,credential_format_version,credential_key_version FROM gateway_meta").one();
      expect(meta).toEqual({ credential_nonce:credentials.nonce,credential_ciphertext:credentials.ciphertext,credential_format_version:1,credential_key_version:0 });
      expect(s.storage.sql.exec("SELECT token_nonce,token_ciphertext FROM device_push_registrations").one()).toEqual({ token_nonce:token.nonce,token_ciphertext:token.ciphertext });
      expect(i.inspectOperationalKeyUsage(identity(g))).toMatchObject({ state:"KNOWN",requiresLegacyInternalKey:true,
        keyPurposes:expect.arrayContaining([expect.objectContaining({ purpose:"active_gateway",formatVersion:1,keyVersion:0 })]) });
    });
    await push(g);
    await evictDurableObject(g.stub);
    expect(await g.stub.initializeEnrollment(init)).toBe(true);
    expect((await g.stub.inspectOperationalKeyUsage(identity(g))).keyPurposes).toEqual(expect.arrayContaining([
      expect.objectContaining({ purpose:"device_push",formatVersion:1,keyVersion:0,recordCount:1 }),
      expect.objectContaining({ purpose:"device_push",formatVersion:2,keyVersion:1,recordCount:1 }),
    ]));
  });

  it("uses the active version only for new writes and stored versions for old credentials and tokens", async () => {
    const g = await enrollGateway(); const init = await initialization(g); const first = await push(g);
    await runInDurableObject(g.stub, async (i,s) => {
      const bindings = Reflect.get(i,"env"); const ring = bindings.RELAY_OPERATIONAL_KEYS; const active = bindings.RELAY_OPERATIONAL_KEY_VERSION;
      bindings.RELAY_OPERATIONAL_KEYS=JSON.stringify({1:key1,2:key2}); bindings.RELAY_OPERATIONAL_KEY_VERSION="2";
      try {
        const deviceId = crypto.randomUUID(); await i.registerDevice({ ...g.access,deviceId });
        await i.registerPushToken({ ...g.access,deviceId,provider:"fcm",token:fid });
        expect(s.storage.sql.exec<{ token_key_version:number }>("SELECT token_key_version FROM device_push_registrations WHERE device_id=?",deviceId).one().token_key_version).toBe(2);
        expect(await i.initializeEnrollment(init)).toBe(true);
        expect(await i.testReadPushRegistration({ ...g.access,deviceId:first.deviceId })).toMatchObject({ token:fid });
        expect(await i.testReadPushRegistration({ ...g.access,deviceId })).toMatchObject({ token:fid });
      } finally { bindings.RELAY_OPERATIONAL_KEYS=ring; bindings.RELAY_OPERATIONAL_KEY_VERSION=active; }
    });
  });

  it.each(["missing","corrupt"] as const)("fails %s keys without rewriting stored credentials or push ciphertext", async mode => {
    const g = await enrollGateway(); const init = await initialization(g); const device = await push(g);
    await runInDurableObject(g.stub, async (i,s) => {
      const bindings=Reflect.get(i,"env"); const ring=bindings.RELAY_OPERATIONAL_KEYS;
      const before=s.storage.sql.exec("SELECT * FROM device_push_registrations").toArray();
      const credentials=s.storage.sql.exec("SELECT * FROM gateway_meta").toArray();
      bindings.RELAY_OPERATIONAL_KEYS=mode==="missing" ? JSON.stringify({2:key2}) : '{"1":"invalid"}';
      try {
        await expect(i.initializeEnrollment(init)).rejects.toThrow();
        await expect(i.testReadPushRegistration({ ...g.access,deviceId:device.deviceId })).rejects.toThrow();
        await expect(i.registerPushToken({ ...g.access,deviceId:device.deviceId,provider:"fcm",token:fid })).rejects.toThrow();
        expect(s.storage.sql.exec("SELECT * FROM device_push_registrations").toArray()).toEqual(before);
        expect(s.storage.sql.exec("SELECT * FROM gateway_meta").toArray()).toEqual(credentials);
      } finally { bindings.RELAY_OPERATIONAL_KEYS=ring; }
    });
  });

  it.each(["format","version","purpose","revision","identity"] as const)("rejects stored credential %s tampering", async change => {
    const g=await enrollGateway(); const init=await initialization(g); await push(g);
    await runInDurableObject(g.stub, async (i,s) => {
      if(change==="format") s.storage.sql.exec("UPDATE gateway_meta SET credential_format_version=1,credential_key_version=0");
      if(change==="version") s.storage.sql.exec("UPDATE gateway_meta SET credential_key_version=2");
      if(change==="purpose") s.storage.sql.exec("UPDATE gateway_meta SET credential_nonce=(SELECT token_nonce FROM device_push_registrations LIMIT 1),credential_ciphertext=(SELECT token_ciphertext FROM device_push_registrations LIMIT 1)");
      if(change==="revision") s.storage.sql.exec("UPDATE gateway_meta SET credential_revision=credential_revision+1");
      if(change==="identity") s.storage.sql.exec("UPDATE gateway_meta SET gateway_generation=?",crypto.randomUUID());
      await expect(i.initializeEnrollment(init)).rejects.toThrow();
    });
  });

  it.each(["pause","retire"] as const)("does not publish sealed push tokens after %s during crypto", async action => {
    const g=await enrollGateway(); const device=await push(g);
    await runInDurableObject(g.stub, async (i,s) => {
      const before=s.storage.sql.exec("SELECT * FROM device_push_registrations").toArray();
      i.testArmCryptoBarrier("device_push");
      const pending=i.registerPushToken({ ...g.access,deviceId:device.deviceId,provider:"fcm",token:fid }); void pending.catch(()=>undefined);
      await i.testWaitForCryptoBarrier();
      try { expect(i.changeOperation({ identity:identity(g),operationId:crypto.randomUUID(),targetBindingHash:"a".repeat(64),planHash:"b".repeat(64),expectedRevision:0,action })).toMatchObject({ok:true}); }
      finally { i.testReleaseCryptoBarrier(); }
      await expect(pending).rejects.toThrow("operation_paused");
      expect(s.storage.sql.exec("SELECT * FROM device_push_registrations").toArray()).toEqual(before);
    });
  });

  it.each(["gateway_meta", "device_push_registrations"] as const)("rejects partial pre-v13 tags in %s before migration publication", async table => {
    const g = await enrollGateway();
    await runInDurableObject(g.stub, (instance, state) => {
      downgradeRetainedHistoryFixture(state.storage.sql);
      for (const [name, prefix] of [["gateway_meta", "credential"], ["device_push_registrations", "token"]]) {
        state.storage.sql.exec(`ALTER TABLE ${name} DROP COLUMN ${prefix}_key_version`);
        if (name !== table) state.storage.sql.exec(`ALTER TABLE ${name} DROP COLUMN ${prefix}_format_version`);
      }
      dropFingerprintFixtureTags(state.storage.sql);
      state.storage.sql.exec("DELETE FROM _sql_schema_migrations WHERE version = 13");
      const before = state.storage.sql.exec("SELECT name,sql FROM sqlite_master ORDER BY name").toArray();
      expect(() => Reflect.apply(Reflect.get(instance, "addOperationalKeyColumns"), instance, []))
        .toThrow("unsupported_operational_schema");
      expect(state.storage.sql.exec("SELECT MAX(version) AS version FROM _sql_schema_migrations").one().version).toBe(12);
      expect(state.storage.sql.exec("SELECT name,sql FROM sqlite_master ORDER BY name").toArray()).toEqual(before);
    });
  });

  it.each(["pair","nonce","partial"] as const)("reports %s operational metadata unknown without repair", async change => {
    const g=await enrollGateway(); await push(g);
    await runInDurableObject(g.stub, async (i,s) => {
      if(change==="partial") downgradeRetainedHistoryFixture(s.storage.sql);
      if(change==="pair") s.storage.sql.exec("UPDATE gateway_meta SET credential_format_version=2,credential_key_version=0");
      if(change==="nonce") s.storage.sql.exec("UPDATE device_push_registrations SET token_nonce=x'00'");
      if(change==="partial") s.storage.sql.exec("ALTER TABLE device_push_registrations DROP COLUMN token_key_version");
      const before=s.storage.sql.exec("SELECT * FROM gateway_meta").toArray(); const alarm=await s.storage.getAlarm();
      expect(i.inspectOperationalKeyUsage(identity(g))).toMatchObject({ state:"UNKNOWN",keyPurposes:null,operationalKeysKnown:false,inventoryQualified:false });
      expect(s.storage.sql.exec("SELECT * FROM gateway_meta").toArray()).toEqual(before); expect(await s.storage.getAlarm()).toBe(alarm);
    });
  });
  it("keeps legacy schema untouched during cold quarantine inspection", async () => {
    const g=await enrollGateway(); const mode=Reflect.get(env,"RELAY_OPERATIONS_MODE");
    await runInDurableObject(g.stub, (_i,s) => {
      downgradeRetainedHistoryFixture(s.storage.sql);
      for(const [table,prefix] of [["gateway_meta","credential"],["device_push_registrations","token"]]) {
        s.storage.sql.exec(`ALTER TABLE ${table} DROP COLUMN ${prefix}_format_version`);
        s.storage.sql.exec(`ALTER TABLE ${table} DROP COLUMN ${prefix}_key_version`);
      }
      dropFingerprintFixtureTags(s.storage.sql);
      s.storage.sql.exec("DELETE FROM _sql_schema_migrations WHERE version=13");
    });
    Reflect.set(env,"RELAY_OPERATIONS_MODE","quarantine");
    try {
      await evictDurableObject(g.stub);
      await runInDurableObject(g.stub, async (i,s) => {
        const before=s.storage.sql.exec("SELECT name,sql FROM sqlite_master ORDER BY name").toArray(); const alarm=await s.storage.getAlarm();
        expect(i.inspectOperationalKeyUsage(identity(g))).toMatchObject({ state:"UNKNOWN",operationalKeysKnown:false });
        expect(s.storage.sql.exec("SELECT MAX(version) AS version FROM _sql_schema_migrations").one().version).toBe(12);
        expect(s.storage.sql.exec("SELECT name,sql FROM sqlite_master ORDER BY name").toArray()).toEqual(before);
        expect(await s.storage.getAlarm()).toBe(alarm);
      });
    } finally { Reflect.set(env,"RELAY_OPERATIONS_MODE",mode); }
  });

  it("bounds purpose groups and rejects overflow without truncation", async () => {
    const g=await enrollGateway();
    await runInDurableObject(g.stub, (i,s) => {
      for(let version=1;version<=33;version++) s.storage.sql.exec(`INSERT INTO device_push_registrations
        (device_id,provider,token_nonce,token_ciphertext,token_revision,token_format_version,token_key_version)
        SELECT ?,'fcm',credential_nonce,credential_ciphertext,1,2,? FROM gateway_meta`,String(version),version);
      expect(i.inspectOperationalKeyUsage(identity(g))).toMatchObject({ state:"UNKNOWN",keyPurposes:null });
      expect(s.storage.sql.exec("SELECT COUNT(*) AS count FROM device_push_registrations").one().count).toBe(33);
    });
  });

  it("revalidates saved credential tags after held decryption", async () => {
    const g=await enrollGateway(); const init=await initialization(g);
    await runInDurableObject(g.stub, async (i,s) => {
      i.testArmCryptoBarrier("credential");
      const pending=i.initializeEnrollment(init); void pending.catch(()=>undefined);
      await i.testWaitForCryptoBarrier();
      s.storage.sql.exec("UPDATE gateway_meta SET credential_format_version=1,credential_key_version=0");
      i.testReleaseCryptoBarrier();
      await expect(pending).rejects.toThrow("operational_decryption_failed");
    });
  });

  it("recognizes production terminal payload clearing but never certifies missing partial tables", async () => {
    const g=await enrollGateway(); await push(g); await qualifyMediaGateway(g);
    const proof=await g.stub.purgeTerminal({ ...g.access,operationId:crypto.randomUUID(),deadlineAt:Date.now()+5000 });
    expect(proof.outcome).toBe("VERIFIED");
    await evictDurableObject(g.stub);
    expect(await g.stub.inspectOperationalKeyUsage(identity(g))).toMatchObject({ state:"KNOWN",keyPurposes:[],requiresLegacyInternalKey:false,inventoryQualified:false });
    expect(await g.stub.drainOperation(identity(g))).toMatchObject({state:"DRAINED"});
    await runInDurableObject(g.stub, (i,s) => {
      s.storage.sql.exec("DROP TABLE device_push_registrations");
      expect(i.inspectOperationalKeyUsage(identity(g))).toMatchObject({ state:"UNKNOWN",keyPurposes:null,operationalKeysKnown:false });
      expect(i.drainOperation(identity(g))).toMatchObject({state:"UNAVAILABLE"});
    });
  });

});
