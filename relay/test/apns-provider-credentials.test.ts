// SPDX-License-Identifier: MIT
import { env, evictDurableObject, runInDurableObject } from "cloudflare:test";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { ApnsProviderCredentials, APNS_PROVIDER_OWNER, apnsConfigurationHash, readApnsConfiguration } from "../src/apns-provider-credentials";
import { OperationControl } from "../src/operation-control";
import { randomSecret, signApnsProviderProof, type ApnsProviderProofInput } from "../src/crypto";

const topic = "net.unboundchat.app";
async function configuration() {
  const keys = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
  if (!("privateKey" in keys) || !("publicKey" in keys)) throw new Error("fixture_wrong_ec_key_pair");
  const exported = await crypto.subtle.exportKey("pkcs8", keys.privateKey);
  if (!(exported instanceof ArrayBuffer)) throw new Error("fixture_wrong_pkcs8_format");
  const bytes = new Uint8Array(exported);
  const pem = `-----BEGIN PRIVATE KEY-----\n${btoa(String.fromCharCode(...bytes))}\n-----END PRIVATE KEY-----`;
  return { keys, fields: { HERMES_APNS_ENABLED: "true", APNS_TEAM_ID: "SYNTH00001", APNS_KEY_ID: "SYNTH00002",
    APNS_PRIVATE_KEY: pem, APNS_CREDENTIAL_REVISION: "synthetic-original-1", APNS_ENVIRONMENT: "sandbox", APNS_TOPIC: topic } };
}
type Configuration = Awaited<ReturnType<typeof configuration>>;
const provider = () => env.APNS_PROVIDER_CREDENTIALS.getByName(APNS_PROVIDER_OWNER);
async function withProvider<T>(config: Configuration,
  work: (instance: import("../src/apns-provider-credentials").ApnsProviderCredentials,
    state: DurableObjectState, bindings: Env,
    input: ApnsProviderProofInput, proof: string) => Promise<T>,
  operation: ApnsProviderProofInput["operation"] = "issue") {
  return runInDurableObject(provider(), async (instance, state) => {
    if (!(instance instanceof ApnsProviderCredentials)) throw new Error("fixture_wrong_provider_class");
    const bindings = Reflect.get(instance, "env") as Env;
    const original = new Map(Object.keys(config.fields).map(key => [key, Object.getOwnPropertyDescriptor(bindings, key)]));
    Object.assign(bindings, config.fields);
    try {
      const selected = readApnsConfiguration(bindings);
      if (selected === null) throw new Error("invalid_synthetic_configuration");
      const input = { ownerId: state.id.toString(), configurationHash: await apnsConfigurationHash(selected),
        operation, nonce: randomSecret(), expiresAt: Date.now() + 10_000 };
      return await work(instance, state, bindings, input, await signApnsProviderProof(input, bindings));
    } finally {
      for (const [key, descriptor] of original) {
        if (descriptor === undefined) Reflect.deleteProperty(bindings, key);
        else Object.defineProperty(bindings, key, descriptor);
      }
    }
  });
}
// Each case owns the same designated deployment identity in its exclusively
// synthetic namespace. Persistence/restart assertions remain inside each case.
// Previous held invocations must have released/joined in their own finally.
beforeEach(async () => {
  await runInDurableObject(provider(), async (_instance, state) => {
    await state.storage.deleteAll();
  });
  await evictDurableObject(provider());
});
afterEach(() => vi.restoreAllMocks());
describe("shared provider-owned APNs credentials", () => {
  it.each(["LF", "CRLF", "wrapped whitespace"])("signs a genuine PKCS8 key with %s PEM formatting", async format => {
    const config = await configuration();
    if (format === "CRLF") config.fields.APNS_PRIVATE_KEY = config.fields.APNS_PRIVATE_KEY.replaceAll("\n", "\r\n");
    if (format === "wrapped whitespace") {
      const lines = config.fields.APNS_PRIVATE_KEY.split("\n");
      config.fields.APNS_PRIVATE_KEY = `${lines[0]}\n${lines[1]!.match(/.{1,32}/g)!.join(" \r\n\t")}\n${lines[2]}\r\n`;
    }
    await withProvider(config, async (instance, _state, _bindings, input, proof) => {
      const issued = await instance.issue(input, proof);
      const parts = issued.token.split(".");
      const signature = Uint8Array.from(atob(parts[2]!.replaceAll("-", "+").replaceAll("_", "/").padEnd(Math.ceil(parts[2]!.length / 4) * 4, "=")), c => c.charCodeAt(0));
      expect(await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, config.keys.publicKey,
        signature, new TextEncoder().encode(`${parts[0]}.${parts[1]}`))).toBe(true);
    });
  });
  it.each(["prefix", "suffix", "duplicate", "wrong envelope", "empty", "misplaced padding", "incomplete base64", "noncanonical padding", "oversized"])(
    "refuses %s credential input before schema or signing effects", async kind => {
      const config = await configuration();
      const pem = config.fields.APNS_PRIVATE_KEY;
      const lines = pem.split("\n");
      const invalid = kind === "prefix" ? `unrelated\n${pem}` :
        kind === "suffix" ? `${pem}\nunrelated` :
        kind === "duplicate" ? `${pem}\n${pem}` :
        kind === "wrong envelope" ? pem.replaceAll("PRIVATE KEY", "PUBLIC KEY") :
        kind === "empty" ? `${lines[0]}\n\n${lines[2]}` :
        kind === "misplaced padding" ? `${lines[0]}\nA===\n${lines[2]}` :
        kind === "incomplete base64" ? `${lines[0]}\nAAA\n${lines[2]}` :
        kind === "noncanonical padding" ? `${lines[0]}\nAB==\n${lines[2]}` :
        `${lines[0]}\n${"A".repeat(4096)}\n${lines[2]}`;
      await runInDurableObject(provider(), async (instance, state) => {
        if (!(instance instanceof ApnsProviderCredentials)) throw new Error("fixture_wrong_provider_class");
        const bindings = Reflect.get(instance, "env") as Env;
        expect(readApnsConfiguration({ ...bindings, ...config.fields, APNS_PRIVATE_KEY: invalid })).toBeNull();
        const original = Object.keys(config.fields).map(key => [key, Object.getOwnPropertyDescriptor(bindings, key)] as const);
        Object.assign(bindings, config.fields, { APNS_PRIVATE_KEY: invalid });
        const signing = vi.spyOn(crypto.subtle, "sign");
        try {
          const input: ApnsProviderProofInput = { ownerId: state.id.toString(), configurationHash: "a".repeat(64),
            operation: "issue", nonce: randomSecret(), expiresAt: Date.now() + 10_000 };
          await expect(instance.issue(input, "invalid-proof")).rejects.toThrow("apns_provider_refused");
          expect(signing).not.toHaveBeenCalled();
          expect(state.storage.sql.exec<{ count: number }>("SELECT COUNT(*) AS count FROM sqlite_master WHERE name='provider_floor'").one().count).toBe(0);
        } finally {
          signing.mockRestore();
          for (const [key, descriptor] of original) {
            if (descriptor === undefined) Reflect.deleteProperty(bindings, key);
            else Object.defineProperty(bindings, key, descriptor);
          }
        }
      });
    },
  );
  it("persists one encrypted forty-minute JWT across concurrent callers and genuine restart", async () => {
    const config = await configuration();
    const token = await withProvider(config, async (instance, state, bindings, input, proof) => {
      const other = { ...input, nonce: randomSecret() };
      const [a, b] = await Promise.all([instance.issue(input, proof), instance.issue(other, await signApnsProviderProof(other, bindings))]);
      expect(a).toEqual(b); expect(a.reuseUntil - a.issuedAt).toBe(40 * 60 * 1000);
      const parts = a.token.split(".");
      const decode = (value: string) => Uint8Array.from(atob(value.replaceAll("-", "+").replaceAll("_", "/").padEnd(Math.ceil(value.length / 4) * 4, "=")), c => c.charCodeAt(0));
      expect(JSON.parse(new TextDecoder().decode(decode(parts[0]!)))).toEqual({ alg: "ES256", kid: "SYNTH00002" });
      expect(JSON.parse(new TextDecoder().decode(decode(parts[1]!)))).toEqual({ iss: "SYNTH00001", iat: Math.floor(a.issuedAt / 1000) });
      expect(await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, config.keys.publicKey, decode(parts[2]!), new TextEncoder().encode(`${parts[0]}.${parts[1]}`))).toBe(true);
      const row = state.storage.sql.exec<{ revision: number; ciphertext: ArrayBuffer; nonce: ArrayBuffer; reuse_until: number }>("SELECT revision,ciphertext,nonce,reuse_until FROM provider_token").one();
      expect(row.revision).toBe(1); expect(row.nonce.byteLength).toBe(12); expect(row.reuse_until).toBe(a.reuseUntil);
      expect(new TextDecoder().decode(row.ciphertext)).not.toContain(a.token);
      expect(state.storage.sql.exec<{ count: number }>("SELECT COUNT(*) AS count FROM provider_token").one().count).toBe(1);
      return a;
    });
    await evictDurableObject(provider());
    expect(await withProvider(config, (instance, _state, _env, input, proof) => instance.issue(input, proof))).toEqual(token);
  });
  it("refuses wrong configuration/proof without schema or signing effects", async () => {
    const config = await configuration();
    await withProvider(config, async (instance, state, _bindings, input, proof) => {
      await expect(instance.issue({ ...input, configurationHash: "a".repeat(64) }, proof)).rejects.toThrow("apns_provider_refused");
      await expect(instance.issue(input, "v1.1." + "0".repeat(64))).rejects.toThrow("apns_provider_refused");
      expect(state.storage.sql.exec<{ count: number }>("SELECT COUNT(*) AS count FROM sqlite_master WHERE type='table' AND name NOT GLOB 'sqlite_*' AND name NOT IN ('_cf_KV','_cf_METADATA')").one().count).toBe(0);
    });
  });
  it("does not initialize a foreign provider object even with a valid internal proof", async () => {
    const config = await configuration();
    const foreign = env.APNS_PROVIDER_CREDENTIALS.get(env.APNS_PROVIDER_CREDENTIALS.newUniqueId());
    await runInDurableObject(foreign, async (instance, state) => {
    if (!(instance instanceof ApnsProviderCredentials)) throw new Error("fixture_wrong_provider_class");
      const bindings = Reflect.get(instance, "env") as Env;
      const originals = Object.fromEntries(Object.keys(config.fields).map(key => [key, Object.getOwnPropertyDescriptor(bindings, key)]));
      Object.assign(bindings, config.fields);
      try {
        const current = readApnsConfiguration(bindings)!;
        const input = { ownerId: state.id.toString(), configurationHash: await apnsConfigurationHash(current), operation: "issue" as const, nonce: randomSecret(), expiresAt: Date.now() + 10000 };
        await expect(instance.issue(input, await signApnsProviderProof(input, bindings))).rejects.toThrow("apns_provider_refused");
        expect(state.storage.sql.exec<{ count: number }>("SELECT COUNT(*) AS count FROM sqlite_master WHERE name='provider_token'").one().count).toBe(0);
      } finally { for (const [key, value] of Object.entries(originals)) { if (value === undefined) Reflect.deleteProperty(bindings, key); else Object.defineProperty(bindings, key, value); } }
    });
  });
  it("retains the durable issuance floor across an interrupted pre-publication reservation", async () => {
    const config = await configuration();
    await withProvider(config, async (instance, state, _bindings, input, proof) => {
      const issued = await instance.issue(input, proof);
      state.storage.sql.exec("DELETE FROM provider_token");
      const before = state.storage.sql.exec("SELECT * FROM provider_floor").one();
      await expect(instance.issue(input, proof)).rejects.toThrow("apns_provider_issuance_floor");
      expect(state.storage.sql.exec("SELECT * FROM provider_floor").one()).toEqual(before);
      expect(before.last_issued_at).toBe(issued.issuedAt);
    });
    await evictDurableObject(provider());
    await expect(withProvider(config, (instance, _state, _env, input, proof) => instance.issue(input, proof))).rejects.toThrow("apns_provider_issuance_floor");
  });
  it("refuses backward time without deleting the exact encrypted token or floor", async () => {
    const config = await configuration();
    await withProvider(config, async (instance, state, _bindings, input, proof) => {
      const issued = await instance.issue(input, proof);
      const rows = state.storage.sql.exec("SELECT * FROM provider_token").toArray();
      state.storage.sql.exec("UPDATE provider_floor SET last_issued_at=?", issued.issuedAt + 60_000);
      await expect(instance.issue(input, proof)).rejects.toThrow("apns_provider_clock_refused");
      expect(state.storage.sql.exec("SELECT * FROM provider_token").toArray()).toEqual(rows);
    });
  });
  it("keeps token bytes and original deadline while rewrapping to the current operational key", async () => {
    const config = await configuration();
    await withProvider(config, async (instance, state, bindings, input, proof) => {
      const issued = await instance.issue(input, proof);
      const ring = bindings.RELAY_OPERATIONAL_KEYS, version = bindings.RELAY_OPERATIONAL_KEY_VERSION;
      bindings.RELAY_OPERATIONAL_KEYS = JSON.stringify({ 1: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", 2: "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE" });
      bindings.RELAY_OPERATIONAL_KEY_VERSION = "2";
      try {
        expect(await instance.issue(input, proof)).toEqual(issued);
        expect(state.storage.sql.exec<{ key_version: number; reuse_until: number }>("SELECT key_version,reuse_until FROM provider_token").one()).toEqual({ key_version: 2, reuse_until: issued.reuseUntil });
        const inspect = { ...input, operation: "inspect" as const };
        expect((await instance.inspect(inspect, await signApnsProviderProof(inspect, bindings))).keyUsage).toEqual([
          { family: "operational", purpose: "apns_provider_token", formatVersion: 2, keyVersion: 2, recordCount: 1,
            byteCount: state.storage.sql.exec<{ bytes: number }>("SELECT LENGTH(nonce)+LENGTH(ciphertext) AS bytes FROM provider_token").one().bytes },
        ]);
      } finally { bindings.RELAY_OPERATIONAL_KEYS = ring; bindings.RELAY_OPERATIONAL_KEY_VERSION = version; }
    });
  });
  it("joins actual held ECDSA signing and refuses configuration departure without publishing ciphertext", async () => {
    const config = await configuration();
    await withProvider(config, async (instance, state, bindings, input, proof) => {
      let entered!: () => void, release!: () => void;
      const began = new Promise<void>(resolve => { entered = resolve; });
      const held = new Promise<void>(resolve => { release = resolve; });
      const original = crypto.subtle.sign.bind(crypto.subtle);
      const spy = vi.spyOn(crypto.subtle, "sign").mockImplementation(async (algorithm, key, data) => {
        if (typeof algorithm !== "string" && algorithm.name === "ECDSA") { entered(); await held; }
        return original(algorithm, key, data);
      });
      const pending = instance.issue(input, proof);
      const rejection = pending.then(() => null, error => error);
      try {
        await began;
        expect(state.storage.sql.exec<{ count: number }>("SELECT COUNT(*) AS count FROM provider_token").one().count).toBe(0);
        expect(state.storage.sql.exec<{ revision: number }>("SELECT revision FROM provider_floor").one().revision).toBe(1);
        Reflect.set(bindings, "APNS_CREDENTIAL_REVISION", "2");
        release();
        expect(await rejection).toBeInstanceOf(Error);
        await expect(pending).rejects.toThrow("apns_configuration_departed");
        expect(state.storage.sql.exec<{ count: number }>("SELECT COUNT(*) AS count FROM provider_token").one().count).toBe(0);
        Reflect.set(bindings, "APNS_CREDENTIAL_REVISION", config.fields.APNS_CREDENTIAL_REVISION);
        await expect(instance.issue(input, proof)).rejects.toThrow("apns_provider_refused");
        expect(state.storage.sql.exec<{ revision: number }>("SELECT revision FROM provider_floor").one().revision).toBe(1);
      } finally { release(); await rejection; spy.mockRestore(); }
    });
  });
  it("disabled sending still exposes exact encrypted key debt and refuses premature retirement", async () => {
    const config = await configuration();
    await withProvider(config, async (instance, state, bindings, input, proof) => {
      const issued = await instance.issue(input, proof);
      const before = state.storage.sql.exec("SELECT * FROM provider_token").one();
      Reflect.set(bindings, "HERMES_APNS_ENABLED", "false");
      const inspect = { ...input, operation: "inspect" as const };
      expect((await instance.inspect(inspect, await signApnsProviderProof(inspect, bindings))).keyUsage).toHaveLength(1);
      const retire = { ...input, operation: "retire" as const };
      expect(await instance.retire(retire, await signApnsProviderProof(retire, bindings),
        { revision: 1, reuseUntil: issued.reuseUntil, keyVersion: 1 })).toBe(false);
      expect(state.storage.sql.exec("SELECT * FROM provider_token").one()).toEqual(before);
      await expect(instance.issue(input, proof)).rejects.toThrow("apns_provider_refused");
    });
  });
  it("reads the exact unused deployment provider without SQL activation or account authority", async () => {
    await runInDurableObject(provider(), async (instance, state) => {
    if (!(instance instanceof ApnsProviderCredentials)) throw new Error("fixture_wrong_provider_class");
      const identity = { kind: "provider" as const, provider: "apns" as const, providerDoId: state.id.toString() };
      expect(instance.inspectOperation(identity)).toMatchObject({ identity, schemaVersion: 0, schemaStatus: "EMPTY",
        providerState: { floor: 0, revision: 0, configurationHash: null }, inventoryQualified: false });
      expect(instance.inspectOperationalKeyUsage(identity)).toEqual({ identity, state: "KNOWN", operationalKeysKnown: true,
        keyPurposes: [], requiresLegacyInternalKey: false, inventoryQualified: false });
      expect(state.storage.sql.exec<{ count: number }>("SELECT COUNT(*) AS count FROM sqlite_master WHERE name='provider_floor'").one().count).toBe(0);
      expect(() => instance.inspectOperation({ ...identity, providerDoId: "f".repeat(64) })).toThrow("apns_provider_refused");
      expect(instance.changeOperation({ identity, operationId: crypto.randomUUID(), targetBindingHash: "a".repeat(64),
        planHash: "b".repeat(64), expectedRevision: 0, action: "pause" })).toMatchObject({ ok: true, applied: true, control: { revision: 1, mode: "paused" } });
      expect(await instance.drainOperation(identity)).toEqual({ state: "DRAINED", active: 0, unknown: 0, bounded: true });
      expect(instance.inspectOperation(identity)).toMatchObject({ schemaVersion: 0, schemaStatus: "EMPTY" });
      expect(state.storage.sql.exec<{ count: number }>("SELECT COUNT(*) AS count FROM sqlite_master WHERE name='provider_floor'").one().count).toBe(0);
    });
  });
  it("persistent pause closes issuance synchronously and drains only after actual original signing joins", async () => {
    const config = await configuration();
    await withProvider(config, async (instance, state, _bindings, input, proof) => {
      const identity = { kind: "provider" as const, provider: "apns" as const, providerDoId: state.id.toString() };
      let enter!: () => void, release!: () => void;
      const began = new Promise<void>(resolve => { enter = resolve; });
      const held = new Promise<void>(resolve => { release = resolve; });
      const original = crypto.subtle.sign.bind(crypto.subtle);
      const spy = vi.spyOn(crypto.subtle, "sign").mockImplementation(async (algorithm, key, data) => {
        if (typeof algorithm !== "string" && algorithm.name === "ECDSA") { enter(); await held; }
        return original(algorithm, key, data);
      });
      const pending = instance.issue(input, proof);
      const observed = pending.then(() => null, error => error);
      let draining: Promise<unknown> | undefined;
      try {
        await began;
        const originalFloor = state.storage.sql.exec<{ last_issued_at: number }>("SELECT last_issued_at FROM provider_floor").one().last_issued_at;
        expect(originalFloor).toBeGreaterThan(0);
        expect(instance.inspectOperation(identity).operation.drain).toMatchObject({ state: "DRAINING", active: 1, unknown: 0 });
        const change = { identity, operationId: crypto.randomUUID(), targetBindingHash: "a".repeat(64), planHash: "b".repeat(64), expectedRevision: 0, action: "pause" as const };
        expect(instance.changeOperation(change)).toMatchObject({ ok: true, applied: true, control: { revision: 1, mode: "paused" } });
        expect(instance.changeOperation(change)).toMatchObject({ ok: true, applied: false, control: { revision: 1 } });
        await expect(instance.issue(input, proof)).rejects.toThrow("operation_paused");
        let drained = false; draining = instance.drainOperation(identity).then(value => { drained = true; return value; });
        await Promise.resolve(); await Promise.resolve(); expect(drained).toBe(false);
        expect(instance.inspectOperationalKeyUsage(identity)).toMatchObject({ state: "UNKNOWN", operationalKeysKnown: false });
        expect(state.storage.sql.exec<{ revision: number }>("SELECT revision FROM provider_floor").one().revision).toBe(1);
        release(); await expect(pending).rejects.toThrow("operation_paused");
        expect(await draining).toEqual({ state: "DRAINED", active: 0, unknown: 0, bounded: true });
        expect(state.storage.sql.exec<{ count: number }>("SELECT COUNT(*) AS count FROM provider_token").one().count).toBe(0);
        expect(instance.inspectOperation(identity).providerState).toEqual({ floor: originalFloor, revision: 1, configurationHash: null });
      } finally { release(); await observed; await draining; spy.mockRestore(); }
    });
  });
  it("a genuine reconstructed provider never adopts an original unresolved crypto owner as current zero", async () => {
    await runInDurableObject(provider(), (_instance, state) => {
      const identity = { kind: "provider" as const, provider: "apns" as const, providerDoId: state.id.toString() };
      // This is the actual persistent OperationControl record format/native SQL
      // storage, not an invented signer response or a platform retirement claim.
      const original = new OperationControl(state.storage, { RELAY_OPERATIONS_MODE: "serving" }, () => identity, undefined, () => true);
      original.beginIo("crypto");
      expect(original.drainStatus()).toMatchObject({ state: "DRAINING", active: 1 });
    });
    await evictDurableObject(provider());
    const config = await configuration();
    await withProvider(config, async (instance, state, _env, input, proof) => {
      const identity = { kind: "provider" as const, provider: "apns" as const, providerDoId: state.id.toString() };
      expect(await instance.drainOperation(identity)).toMatchObject({ state: "UNKNOWN", active: 0, unknown: 1 });
      expect(instance.inspectOperationalKeyUsage(identity)).toMatchObject({ state: "UNKNOWN", operationalKeysKnown: false });
      await expect(instance.issue(input, proof)).rejects.toThrow("apns_provider_native_debt_unknown");
      expect(state.storage.sql.exec<{ count: number }>("SELECT COUNT(*) AS count FROM sqlite_master WHERE name='provider_floor'").one().count).toBe(0);
      expect([...state.storage.kv.list({ prefix: "operation-control:v1:object:hold:" })]).toHaveLength(1);
    });
  });
  it("an old alarm cannot delete a reused live token or its issuance floor", async () => {
    const config = await configuration();
    await withProvider(config, async (instance, state, _bindings, input, proof) => {
      const token = await instance.issue(input, proof);
      const before = state.storage.sql.exec("SELECT * FROM provider_token").one();
      await instance.alarm();
      expect(state.storage.sql.exec("SELECT * FROM provider_token").one()).toEqual(before);
      expect(await state.storage.getAlarm()).toBe(token.reuseUntil);
      expect(state.storage.sql.exec<{ last_issued_at: number }>("SELECT last_issued_at FROM provider_floor").one().last_issued_at).toBe(token.issuedAt);
    });
  });
});
