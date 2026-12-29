// SPDX-License-Identifier: MIT
import { env, evictDurableObject, runInDurableObject, SELF } from "cloudflare:test";
import { describe, expect, it, vi } from "vitest";
import { enrollGateway, connectHermes, qualifyMediaGateway } from "./helpers";
import { serviceAccountJson } from "./fcm-test-helpers";
import type { OperationChangeInput, OperationIdentity } from "../src/operation-control";

function operation(access: Awaited<ReturnType<typeof enrollGateway>>["access"]): OperationChangeInput {
  return { identity: { kind: "gateway", ...access }, operationId: crypto.randomUUID(),
    targetBindingHash: "a".repeat(64), planHash: "b".repeat(64), expectedRevision: 0, action: "pause" };
}

describe("gateway private operation control", () => {
  it("pauses admissions without altering lifecycle and keeps cleanup available", async () => {
    const g = await enrollGateway();
    const deviceId = crypto.randomUUID();
    await g.stub.registerDevice({ ...g.access, deviceId });
    const input = operation(g.access);
    const before = await runInDurableObject(g.stub, (_i,s) => s.storage.sql.exec("SELECT * FROM gateway_meta").toArray());
    expect(await g.stub.changeOperation(input)).toMatchObject({ ok: true });
    await expect(Promise.resolve(g.stub.getStatus(g.access))).rejects.toThrow("operation_paused");
    await expect(Promise.resolve(g.stub.createChannel({ ...g.access, displayName: "Paused" }))).rejects.toThrow("operation_paused");
    expect(await g.stub.deleteDevice({ ...g.access, deviceId })).toBe(true);
    await runInDurableObject(g.stub, async (i,s) => {
      await i.alarm();
      expect(s.storage.sql.exec("SELECT * FROM gateway_meta").toArray()).toEqual(before);
    });
    expect(await g.stub.drainOperation(input.identity)).toMatchObject({ state: "DRAINED" });
    expect(await g.stub.changeOperation({ ...input, action: "resume", expectedRevision: 1 })).toMatchObject({ ok: true });
    expect(await g.stub.getStatus(g.access)).toBeTruthy();
  });

  it("rejects held decryption after pause and cannot resume past active work", async () => {
    const g = await enrollGateway();
    const input = operation(g.access);
    const deviceId = crypto.randomUUID();
    await g.stub.registerDevice({ ...g.access, deviceId });
    const channel = await g.stub.createChannel({ ...g.access, displayName: "Held" });

    await g.stub.submitUserMessage({ ...g.access, channelId: channel.channelId, clientMessageId: "held", text: "synthetic" });
    await g.stub.testArmCryptoBarrier("decrypt");
    const pending = Promise.resolve(g.stub.readEvents({ ...g.access, deviceId, afterCursor: 0 }));
    void pending.catch(() => undefined);
    await g.stub.testWaitForCryptoBarrier();
    try {
      expect(await g.stub.changeOperation(input)).toMatchObject({ ok: true });
      expect(await g.stub.drainOperation(input.identity)).toMatchObject({ state: "DRAINING" });
      expect(await g.stub.changeOperation({ ...input, action: "resume", expectedRevision: 1 })).toMatchObject({ ok: false, code: "drain_pending" });
    } finally { await g.stub.testReleaseCryptoBarrier(); }
    await expect(pending).rejects.toThrow("operation_paused");
    expect(await g.stub.drainOperation(input.identity)).toMatchObject({ state: "DRAINED" });
  });

  it("permanently retires across eviction and preserves the fence through purge", async () => {
    const g = await enrollGateway(); const input = operation(g.access);
    expect(await g.stub.changeOperation({ ...input, action: "retire" })).toMatchObject({ ok: true });
    expect(await g.stub.purge(g.access)).toBe(true);
    await evictDurableObject(g.stub);
    const restored = env.GATEWAY_RELAY.getByName(g.gatewayId);
    expect(await restored.changeOperation({ ...input, expectedRevision: 1, action: "resume" })).toMatchObject({ ok: false });
    await expect(Promise.resolve(restored.getStatus(g.access))).rejects.toThrow("operation_paused");
    expect((await restored.inspectOperation(input.identity)).control.control?.mode).toBe("retired");
  });

  it("does not let an incorrect identity close sockets or mutate control", async () => {
    const g = await enrollGateway(); const hermes = await connectHermes(g.gatewayId,g.secret);
    const input = operation(g.access);
    const wrong: OperationIdentity = { kind: "gateway", ...g.access, gatewayGeneration: crypto.randomUUID() };
    expect(await g.stub.changeOperation({ ...input, identity: wrong })).toMatchObject({ ok: false, code: "identity_mismatch" });
    expect((await g.stub.inspectOperation(input.identity)).control.control).toBeNull();
    hermes.close();
  });

  it("keeps persisted unknown I/O and unqualified media chains out of drained", async () => {
    const g = await enrollGateway(); const input = operation(g.access);
    await runInDurableObject(g.stub, (_i,s) => {
      const holdId = crypto.randomUUID();
      s.storage.kv.put(`operation-control:v1:object:hold:${holdId}`, {
        identity: input.identity, revision: 0, provisional: false, holdId,
        purpose: "mutation", ownerId: crypto.randomUUID(), maintenance: true,
      });
    });
    await evictDurableObject(g.stub);
    expect(await g.stub.drainOperation(input.identity)).toMatchObject({ state: "UNKNOWN", unknown: 1 });
    expect(await g.stub.changeOperation(input)).toMatchObject({ ok: true });
    expect(await g.stub.changeOperation({ ...input, expectedRevision: 1, action: "resume" })).toMatchObject({ ok: false, code: "drain_pending" });
  });

  it("inspection is metadata only and unknown schemas are never repaired", async () => {
    const g = await enrollGateway(); const input = operation(g.access);
    await runInDurableObject(g.stub, async (i,s) => {
      s.storage.sql.exec("INSERT INTO _sql_schema_migrations(version,applied_at) VALUES (999,0)");
      const before = s.storage.sql.exec("SELECT name,sql FROM sqlite_master ORDER BY name").toArray();
      const alarm = await s.storage.getAlarm();
      expect(i.inspectOperation(input.identity)).toMatchObject({ knownSchema: false, counts: null });
      expect(i.drainOperation(input.identity)).toMatchObject({ state: "UNAVAILABLE" });
      expect(s.storage.sql.exec("SELECT name,sql FROM sqlite_master ORDER BY name").toArray()).toEqual(before);
      expect(await s.storage.getAlarm()).toBe(alarm);
    });
  });

  it("cold quarantine inspects an unsupported schema without migration or alarms", async () => {
    const g = await enrollGateway(); const input = operation(g.access);
    const priorMode = Reflect.get(env, "RELAY_OPERATIONS_MODE");
    await runInDurableObject(g.stub, (_i,s) => {
      s.storage.sql.exec("INSERT INTO _sql_schema_migrations(version,applied_at) VALUES (999,0)");
    });
    Reflect.set(env, "RELAY_OPERATIONS_MODE", "quarantine");
    try {
      await evictDurableObject(g.stub);
      await runInDurableObject(g.stub, async (i,s) => {
        const before = s.storage.sql.exec("SELECT name,sql FROM sqlite_master ORDER BY name").toArray();
        const alarm = await s.storage.getAlarm();
        expect(i.inspectOperation(input.identity)).toMatchObject({ knownSchema: false, control: { deploymentMode: "quarantine" } });
        expect(s.storage.sql.exec("SELECT name,sql FROM sqlite_master ORDER BY name").toArray()).toEqual(before);
        expect(await s.storage.getAlarm()).toBe(alarm);
        await expect(i.purge(g.access)).rejects.toThrow("operation_quarantined");
      });
    } finally { Reflect.set(env,"RELAY_OPERATIONS_MODE",priorMode); }
  });

  it("keeps ambiguous FCM delivery unknown after its promise settles and after eviction", async () => {
    const g = await enrollGateway(); const input = operation(g.access);
    const deviceId = crypto.randomUUID();
    await g.stub.registerDevice({ ...g.access, deviceId });
    await g.stub.registerPushToken({ ...g.access, deviceId, provider: "fcm", token: "c123456789012345678901" });
    const channel = await g.stub.createChannel({ ...g.access, displayName: "Push" });
    await runInDurableObject(g.stub, async (i,state) => state.blockConcurrencyWhile(async () => {
      let enter = () => {}; let release = () => {};
      const entered = new Promise<void>(r => { enter=r; });
      const held = new Promise<void>(r => { release=r; });
      i.testSetFcmSender({ send: async () => { enter(); await held; throw new Error("synthetic_unknown"); } });
      // Keep the automatic alarm from taking the lease before the controlled sender is installed.
      // Use a real incoming send; the owner's own sends no longer queue wakes.
        expect(await Reflect.apply(Reflect.get(i, "handleOutbound"), i, ["push", {
          op: "send", chat_id: channel.channelId, content: "synthetic",
        }])).toMatchObject({ success: true });
        state.storage.sql.exec("UPDATE push_deliveries SET next_attempt_at=0");
      const alarm = i.alarm(); void alarm.catch(() => undefined);
      await entered;
      expect(i.changeOperation(input)).toMatchObject({ ok: true });
      expect(i.drainOperation(input.identity).active).toBeGreaterThan(0);
      release();
      await alarm.catch(error => expect(String(error)).toContain("operation_paused"));
      expect(i.drainOperation(input.identity)).toMatchObject({ state: "UNKNOWN", unknown: 1 });
    }));
    await evictDurableObject(g.stub);
    expect(await g.stub.drainOperation(input.identity)).toMatchObject({ state: "UNKNOWN", unknown: 1 });
  });

  it.each(["put", "get"] as const)("keeps held R2 %s inside the pause fence", async (method) => {
    const g = await enrollGateway(); await qualifyMediaGateway(g);
    const input = operation(g.access);
    await runInDurableObject(g.stub, async (i) => {
      const actual = Reflect.get(env,"HERMES_MEDIA_BUCKET") as R2Bucket;
      const upload = () => i.uploadStockMedia({ ...g.access,
        media: { mime: "application/octet-stream", filename: "synthetic.bin", size: 1 },
        body: new ReadableStream<Uint8Array>({ start(c) { c.enqueue(Uint8Array.of(2)); c.close(); } }),
      });
      const ready = method === "get" ? await upload() : null;
      let enter = () => {}; let release = () => {};
      const entered = new Promise<void>(r => { enter=r; });
      const held = new Promise<void>(r => { release=r; });
      let calls = 0;
      i.testSetMediaBucket(new Proxy(actual, { get(bucket,key) {
        const member = Reflect.get(bucket,key);
        if (key === method) return async (...args: unknown[]) => {
          if (++calls === 1) { enter(); await held; }
          return Reflect.apply(member,bucket,args);
        };
        return typeof member === "function" ? member.bind(bucket) : member;
      } }));
      const pending = ready === null ? upload() : i.downloadStockMedia({ ...g.access, mediaId: ready.id, rangeRequested: false });
      void pending.catch(() => undefined);
      await entered;
      try {
        expect(i.changeOperation(input)).toMatchObject({ ok: true });
        expect(i.drainOperation(input.identity).active).toBeGreaterThan(0);
        expect(i.changeOperation({ ...input, action: "resume", expectedRevision: 1 })).toMatchObject({ ok: false, code: "drain_pending" });
      } finally { release(); }
      await expect(pending).rejects.toThrow("operation_paused");
      i.testSetMediaBucket(actual);
    });
  });

  it("keeps a returned download held and prevents later plaintext while paused", async () => {
    const g = await enrollGateway(); await qualifyMediaGateway(g); const input = operation(g.access);
    await runInDurableObject(g.stub, async (i) => {
      const actual = Reflect.get(env,"HERMES_MEDIA_BUCKET") as R2Bucket;
      const uploaded = await i.uploadStockMedia({ ...g.access,
        media: { mime: "application/octet-stream", filename: "synthetic.bin", size: 1 },
        body: new ReadableStream<Uint8Array>({ start(c) { c.enqueue(Uint8Array.of(2)); c.close(); } }),
      });
      let release = () => {};
      const held = new Promise<void>(r => { release=r; });
      i.testSetMediaBucket(new Proxy(actual, { get(bucket,key) {
        if (key === "get") return async (key: string, options: R2GetOptions) => {
          const stored = await bucket.get(key,options);
          if (stored === null || !("body" in stored)) return stored;
          const reader = stored.body.getReader();
          const body = new ReadableStream<Uint8Array>({ async pull(c) {
            await held;
            const next = await reader.read();
            if (next.done) c.close(); else c.enqueue(next.value);
          }, cancel(reason) { return reader.cancel(reason); } });
          return new Proxy(stored,{ get(o,k) { return k === "body" ? body : Reflect.get(o,k); } });
        };
        const member = Reflect.get(bucket,key);
        return typeof member === "function" ? member.bind(bucket) : member;
      } }));
      const response = await i.downloadStockMedia({ ...g.access, mediaId: uploaded.id, rangeRequested: false });
      expect(i.drainOperation(input.identity)).toMatchObject({ state: "DRAINING", active: 1 });
      expect(i.changeOperation(input)).toMatchObject({ ok: true });
      const body = response.arrayBuffer(); void body.catch(() => undefined);
      release();
      await expect(body).rejects.toThrow("operation_paused");
      i.testSetMediaBucket(actual);
    });
    expect(await g.stub.drainOperation(input.identity)).toMatchObject({ state: "DRAINED", active: 0 });
  });

  it("does not launch FCM after pause during OAuth", async () => {
    const g = await enrollGateway(); const input = operation(g.access);
    const deviceId = crypto.randomUUID();
    await g.stub.registerDevice({ ...g.access, deviceId });
    await g.stub.registerPushToken({ ...g.access, deviceId, provider: "fcm", token: "c123456789012345678901" });
    const channel = await g.stub.createChannel({ ...g.access, displayName: "OAuth" });
    const credentials = await serviceAccountJson();
    // Own alarm ordering: a queued wake must not run before credentials and
    // the OAuth barrier exist, or it correctly enters configuration backoff.
    await runInDurableObject(g.stub, async (i, state) => state.blockConcurrencyWhile(async () => {
      const instanceEnv = Reflect.get(i,"env");
      const original = Reflect.get(instanceEnv,"FCM_SERVICE_ACCOUNT_JSON");
      Reflect.set(instanceEnv,"FCM_SERVICE_ACCOUNT_JSON",credentials);
      let enter = () => {}; let release = () => {};
      const entered = new Promise<void>(r => { enter=r; });
      const held = new Promise<void>(r => { release=r; });
      const requests: string[] = [];
      vi.stubGlobal("fetch", async (request: RequestInfo | URL) => {
        requests.push(String(request)); enter(); await held;
        return Response.json({ access_token: "synthetic", expires_in: 3600 });
      });
      let pending: Promise<void> | undefined;
      try {
        // Use a real incoming send; the owner's own sends no longer queue wakes.
        expect(await Reflect.apply(Reflect.get(i, "handleOutbound"), i, ["oauth", {
          op: "send", chat_id: channel.channelId, content: "synthetic",
        }])).toMatchObject({ success: true });
        state.storage.sql.exec("UPDATE push_deliveries SET next_attempt_at=0");
        pending = i.alarm(); void pending.catch(() => undefined);
        await Promise.race([
          entered,
          pending.then(() => { throw new Error("alarm completed without entering OAuth"); }),
        ]);
        expect(i.changeOperation(input)).toMatchObject({ ok: true });
        release();
        await pending.catch(error => expect(String(error)).toContain("operation_paused"));
        expect(requests).toEqual(["https://oauth2.googleapis.com/token"]);
      } finally {
        release();
        // Settle the owned alarm even when an earlier assertion failed.
        await pending?.catch(() => undefined);
        vi.unstubAllGlobals();
        Reflect.set(instanceEnv,"FCM_SERVICE_ACCOUNT_JSON",original);
      }
    }));
  });

  it("counts actual paused prompt expiry maintenance until its crypto settles", async () => {
    const g = await enrollGateway(); const input = operation(g.access);
    const channel = await g.stub.createChannel({ ...g.access, displayName: "Maintenance" });
    const deviceId = crypto.randomUUID();
    const device = await g.stub.registerDevice({ ...g.access, deviceId });
    await g.stub.putCapabilityProfile({ ...g.access, deviceId, deviceGeneration: device.deviceGeneration,
      expectedRevision: 0, capabilities: ["interactive_prompts"] });
    await g.stub.testSetNewHermesConnectionDescriptorProfile("rich");
    const hermes = await connectHermes(g.gatewayId,g.secret);
    hermes.send({ type: "hello", platform: "relay", botId: "" }); await hermes.next();
    hermes.send({ type: "outbound", requestId: crypto.randomUUID().replaceAll("-", ""), action: {
      op: "prompt", chat_id: channel.channelId, content: "Synthetic approval", prompt_kind: "approval",
      prompt_id: "a1b2c3.1234abcd", options: [{ id: "once", label: "Allow Once", style: "primary" }, { id: "deny", label: "Deny", style: "danger" }], reply_to: null, metadata: {},
    } });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    hermes.close();
    await runInDurableObject(g.stub, async (i,s) => {
      s.storage.sql.exec("UPDATE channels SET archived=1 WHERE channel_id=?",channel.channelId);
      i.testArmCryptoBarrier("prompt_edit");
      expect(i.changeOperation(input)).toMatchObject({ ok: true });
      const pending = i.alarm(); void pending.catch(() => undefined);
      await i.testWaitForCryptoBarrier();
      try {
        expect(i.drainOperation(input.identity)).toMatchObject({ state: "DRAINING" });
        expect(i.changeOperation({ ...input, action: "resume", expectedRevision: 1 })).toMatchObject({ ok: false, code: "drain_pending" });
      } finally { i.testReleaseCryptoBarrier(); }
      await pending;
      expect(s.storage.sql.exec<{ state: string }>("SELECT state FROM app_prompts").one().state).toBe("response_window_closed");
      expect(i.drainOperation(input.identity)).toMatchObject({ state: "DRAINED" });
      expect(i.changeOperation({ ...input, action: "resume", expectedRevision: 1 })).toMatchObject({ ok: true });
    });
  });

  it.each(["pause", "retire"] as const)("fences first credential preparation with %s before gateway metadata exists", async action => {
    const gatewayId = `gw-initial-operation-${crypto.randomUUID()}`;
    const stub = env.GATEWAY_RELAY.getByName(gatewayId);
    const access = { gatewayId, gatewayGeneration: crypto.randomUUID(), accountId: crypto.randomUUID(), accountGeneration: crypto.randomUUID() };
    const input = { ...operation(access), action };
    await stub.testArmCryptoBarrier("credential");
    const pending = Promise.resolve(stub.initializeEnrollment({ ...access, activationId: crypto.randomUUID(),
      secret: "known-gateway-secret-long-enough", deliveryKey: "known-delivery-key-long-enough",
      tenant: "known-tenant-long-enough", ownerId: access.accountId,
    })); void pending.catch(() => undefined);
    await stub.testWaitForCryptoBarrier();
    try {
      expect(await stub.changeOperation(input)).toMatchObject({ ok: true });
      expect((await stub.inspectOperation(input.identity)).control.control?.mode).toBe(action === "pause" ? "paused" : "retired");
    } finally { await stub.testReleaseCryptoBarrier(); }
    await expect(pending).rejects.toThrow("operation_paused");
    await runInDurableObject(stub, (_i,s) => {
      expect(s.storage.sql.exec<{ count: number }>("SELECT COUNT(*) AS count FROM sqlite_master WHERE name='gateway_meta'").one().count).toBe(0);
    });
  });

  it.each(["overflow", "zero", "fractional", "text"] as const)("returns unknown metadata for %s key versions without changing storage", async kind => {
    const g = await enrollGateway(); const input = operation(g.access);
    await runInDurableObject(g.stub, async (i,s) => {
      const versions: SqlStorageValue[] = kind === "overflow" ? Array.from({ length: 33 }, (_v,n) => n+1)
        : [kind === "zero" ? 0 : kind === "fractional" ? 1.5 : "invalid"];
      for (let n=0; n<versions.length; n++) {
        s.storage.sql.exec(`INSERT INTO messages(channel_id,message_id,direction,content_hash,aad_version,key_version,expires_at,created_at,revision)
          VALUES ('synthetic',?,'user','synthetic',1,?,?,0,1)`, String(n), versions[n]!, Date.now()+60_000);
      }
      const before = s.storage.sql.exec("SELECT * FROM messages ORDER BY message_id").toArray();
      const alarm = await s.storage.getAlarm();
      if (kind === "overflow") {
        s.storage.sql.exec("DELETE FROM messages WHERE message_id='32'");
        expect(i.inspectOperation(input.identity).keyVersions?.messages).toHaveLength(32);
        s.storage.sql.exec(`INSERT INTO messages(channel_id,message_id,direction,content_hash,aad_version,key_version,expires_at,created_at,revision)
          VALUES ('synthetic','32','user','synthetic',1,33,?,0,1)`, before.find(row => row.message_id === "32")!.expires_at!);
      }
      expect(i.inspectOperation(input.identity)).toMatchObject({ knownSchema: false, counts: null, keyVersions: null, control: { inventoryQualified: false } });
      expect(s.storage.sql.exec("SELECT * FROM messages ORDER BY message_id").toArray()).toEqual(before);
      expect(await s.storage.getAlarm()).toBe(alarm);
    });
  });

  it("does not expose private operation RPCs as HTTP routes", async () => {
    const g = await enrollGateway();
    for (const path of ["changeOperation", "inspectOperation", "drainOperation", "inspectOperationMedia"]) {
      const response = await SELF.fetch(`https://relay.test/v1/relay/gateways/${g.gatewayId}/${path}`, {
        method: "POST", headers: { authorization: `Bearer test-account:${g.accountId}` }, body: "{}",
      });
      expect(response.status).toBe(404);
    }
  });

  it("certifies coverage for an erased gateway even without a readable payload schema", async () => {
    const g = await enrollGateway();
    const identity = { kind: "gateway" as const, ...g.access };
    expect(await g.stub.purge(g.access)).toBe(true);
    expect(await g.stub.drainOperation(identity)).toMatchObject({ state: "DRAINED" });
    // An erased gateway is not a broken one: the tombstone is the purge result,
    // so coverage must not depend on a payload schema it no longer needs.
    await runInDurableObject(g.stub, (_i, s) => {
      s.storage.sql.exec("UPDATE _sql_schema_migrations SET version=99 WHERE version=19");
    });
    try {
      expect(await g.stub.drainOperation(identity)).toMatchObject({ state: "DRAINED", active: 0, unknown: 0, bounded: true });
      await evictDurableObject(g.stub);
      expect(await g.stub.drainOperation(identity)).toMatchObject({ state: "DRAINED" });
      // The tombstone is still exact evidence: a foreign generation is refused.
      await expect(Promise.resolve(g.stub.drainOperation({ ...identity, gatewayGeneration: crypto.randomUUID() }))).rejects.toThrow();
    } finally {
      await runInDurableObject(g.stub, (_i, s) => {
        s.storage.sql.exec("UPDATE _sql_schema_migrations SET version=19 WHERE version=99");
      });
    }
  });
});
