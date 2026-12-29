// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { ApnsClient, type ApnsSendResult } from "../src/apns";
import type { GatewayRelay } from "../src/gateway-relay";
import { connectHermes, enrollGateway, withControlledGatewayAlarms } from "./helpers";
import { createDescriptorFrame } from "../src/protocol";

const topic = "net.unboundchat.app", token = "a1".repeat(16);
type Gateway = Awaited<ReturnType<typeof enrollGateway>>;
async function register(gateway: Gateway, deviceId: string, known: boolean, newDevice = true, selectedToken = token) {
  if (newDevice) await gateway.stub.registerDevice({ ...gateway.access, deviceId });
  if (!known) return gateway.stub.registerPushToken({ ...gateway.access, deviceId, provider: "apns", token: selectedToken });
  await runInDurableObject(gateway.stub, instance => registerInOwner(instance, gateway, deviceId, selectedToken));
}
async function registerInOwner(instance: GatewayRelay, gateway: Gateway, deviceId: string, selectedToken: string) {
    const bindings = Reflect.get(instance, "env");
    const fields = { HERMES_APNS_ENABLED: "true", APNS_TEAM_ID: "SYNTH00001", APNS_KEY_ID: "SYNTH00002",
      APNS_PRIVATE_KEY: "-----BEGIN PRIVATE KEY-----\nAA==\n-----END PRIVATE KEY-----", APNS_CREDENTIAL_REVISION: "synthetic-queue-only",
      APNS_ENVIRONMENT: "sandbox", APNS_TOPIC: topic };
    const original = new Map(Object.keys(fields).map(key => [key, Object.getOwnPropertyDescriptor(bindings, key)]));
    Object.assign(bindings, fields);
    try { await instance.registerPushToken({ ...gateway.access, deviceId, provider: "apns", token: selectedToken, environment: "sandbox", topic }); }
    finally { for (const [key, value] of original) { if (value === undefined) Reflect.deleteProperty(bindings, key); else Object.defineProperty(bindings, key, value); } }
}

async function enqueue(gateway: Gateway) {
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Synthetic APNs recipient" });
  const socket = await connectHermes(gateway.gatewayId, gateway.secret);
  try {
    socket.send({ type: "hello", platform: "relay", botId: "" });
    expect(await socket.next()).toEqual(createDescriptorFrame("linked"));
    socket.send({ type: "outbound", requestId: crypto.randomUUID(), action: { op: "send", chat_id: channel.channelId,
      message_id: "synthetic-apns-wake", content: "synthetic private body must never enter wake" } });
    expect(await socket.next()).toMatchObject({ result: { success: true } });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec("UPDATE push_deliveries SET next_attempt_at=0,lease_id=NULL,lease_until=0");
    });
  } finally { socket.close(); }
}
function sender(response: () => Promise<Response>, timeout = 1000) {
  return new ApnsClient({ environment: "sandbox", topic, configurationHash: "1".repeat(64), isCurrent: () => true,
    issue: async () => { const issuedAt = Date.now(); return { token: "head.claims.signature", configurationHash: "1".repeat(64), issuedAt, reuseUntil: issuedAt + 40 * 60 * 1000 }; },
    requestTimeoutMs: timeout, fetcher: response });
}
describe("durable provider-neutral APNs wake ownership", () => {
  it("keeps legacy unknown context encrypted and without dispatch or manufactured time", async () => {
    const gateway = await enrollGateway(), deviceId = crypto.randomUUID();
    await withControlledGatewayAlarms(gateway, async alarm => {
      await register(gateway, deviceId, false); await enqueue(gateway);
      let calls = 0;
      await runInDurableObject(gateway.stub, (instance, state) => {
        instance.testSetApnsSender(sender(async () => { calls++; return new Response(null); }));
        const row = state.storage.sql.exec<{ registered_at: number | null; token_ciphertext: ArrayBuffer }>("SELECT registered_at,token_ciphertext FROM device_push_registrations").one();
        expect(row.registered_at).toBeNull(); expect(new TextDecoder().decode(row.token_ciphertext)).not.toContain(token);
        expect(state.storage.sql.exec<{ count: number }>("SELECT COUNT(*) AS count FROM push_deliveries").one().count).toBe(0);
      });
      await runInDurableObject(gateway.stub, () => alarm()); expect(calls).toBe(0);
      expect(await gateway.stub.testReadPushRegistration({ ...gateway.access, deviceId })).toEqual({ provider: "apns", token, tokenRevision: 1 });
    });
  });
  it.each(["before", "current"] as const)("deletes a captured target only for %s registration timestamp authority", async timing => {
    const gateway = await enrollGateway(), deviceId = crypto.randomUUID();
    await withControlledGatewayAlarms(gateway, async alarm => {
      await register(gateway, deviceId, true); await enqueue(gateway);
      await runInDurableObject(gateway.stub, (instance, state) => {
        const row = state.storage.sql.exec<{ registered_at: number }>("SELECT registered_at FROM device_push_registrations").one();
        instance.testSetApnsSender(sender(async () => Response.json({ reason: "Unregistered", timestamp: row.registered_at - (timing === "before" ? 1 : 0) }, { status: 410 })));
      });
      await runInDurableObject(gateway.stub, () => alarm());
      await runInDurableObject(gateway.stub, (_instance, state) => {
        expect(state.storage.sql.exec<{ count: number }>("SELECT COUNT(*) AS count FROM device_push_registrations").one().count).toBe(timing === "before" ? 1 : 0);
        expect(state.storage.sql.exec<{ push_revision: number }>("SELECT push_revision FROM devices WHERE device_id=?", deviceId).one().push_revision).toBe(timing === "before" ? 1 : 2);
        expect(state.storage.sql.exec<{ failure_count: number }>("SELECT failure_count FROM push_provider_admission WHERE provider='fcm'").one().failure_count).toBe(0);
      });
    });
  });
  it("backs off only APNs and preserves original job expiry after actual provider failure", async () => {
    const gateway = await enrollGateway(), deviceId = crypto.randomUUID();
    await withControlledGatewayAlarms(gateway, async alarm => {
      await register(gateway, deviceId, true); await enqueue(gateway);
      const before = await runInDurableObject(gateway.stub, (instance, state) => {
        instance.testSetApnsSender(sender(async () => Response.json({ reason: "ServiceUnavailable" }, { status: 503 })));
        return state.storage.sql.exec<{ expires_at: number }>("SELECT expires_at FROM push_deliveries").one().expires_at;
      });
      const started = Date.now(); await runInDurableObject(gateway.stub, () => alarm());
      await runInDurableObject(gateway.stub, (_instance, state) => {
        const rows = state.storage.sql.exec<{ provider: string; failure_count: number; not_before: number }>("SELECT provider,failure_count,not_before FROM push_provider_admission ORDER BY provider").toArray();
        expect(rows[0]).toMatchObject({ provider: "apns", failure_count: 1 });
        expect(rows[0]!.not_before).toBeGreaterThanOrEqual(started + 15 * 60 * 1000);
        expect(rows[1]).toEqual({ provider: "fcm", failure_count: 0, not_before: 0 });
        expect(state.storage.sql.exec<{ expires_at: number }>("SELECT expires_at FROM push_deliveries").one().expires_at).toBe(before);
      });
    });
  });
  it("an actual old410 response cannot delete a newly encrypted registration revision", async () => {
    const gateway = await enrollGateway(), deviceId = crypto.randomUUID();
    let enter!: () => void, respond!: (response: Response) => void;
    const began = new Promise<void>(resolve => { enter = resolve; });
    const response = new Promise<Response>(resolve => { respond = resolve; });
    await withControlledGatewayAlarms(gateway, async alarm => {
      await register(gateway, deviceId, true); await enqueue(gateway);
      // The original held alarm and its public replacement registration share
      // one actual owner context, like the existing FCM credential races.
      await runInDurableObject(gateway.stub, async (instance, state) => {
        const client = sender(async () => { enter(); return response; });
        instance.testSetApnsSender(client);
        const pending = alarm();
        const observed = pending.then(() => null, error => error);
        try {
          await began;
          await registerInOwner(instance, gateway, deviceId, "bb".repeat(32));
          respond(Response.json({ reason: "Unregistered", timestamp: Date.now() }, { status: 410 }));
          expect(await observed).toBeNull(); await pending;
          expect(await instance.testReadPushRegistration({ ...gateway.access, deviceId })).toEqual({ provider: "apns", token: "bb".repeat(32), tokenRevision: 2 });
          expect(state.storage.sql.exec<{ push_revision: number }>("SELECT push_revision FROM devices WHERE device_id=?", deviceId).one().push_revision).toBe(2);
          expect(state.storage.sql.exec<{ count: number }>("SELECT COUNT(*) AS count FROM push_terminal_failure_state").one().count).toBe(0);
          expect(state.storage.sql.exec<{ target_revision: number }>("SELECT target_revision FROM push_deliveries").one().target_revision).toBe(2);
        } finally { respond(new Response(null)); await observed; await client.join(); }
      });
    });
  });
  it("retains the original raw cancel hold and refuses another dispatch until actual settlement", async () => {
    const gateway = await enrollGateway(), deviceId = crypto.randomUUID();
    let release!: () => void, calls = 0;
    const held = new Promise<void>(resolve => { release = resolve; });
    let original: ApnsSendResult | undefined;
    await withControlledGatewayAlarms(gateway, async alarm => {
      await register(gateway, deviceId, true); await enqueue(gateway);
      const client = sender(async () => { calls++; return new Response(new ReadableStream<Uint8Array>({
        start(controller) { controller.enqueue(new Uint8Array(4097)); }, cancel() { return held; },
      }), { status: 503 }); }, 20);
      await runInDurableObject(gateway.stub, instance => instance.testSetApnsSender({ send: async (...args) => original = await client.send(...args) }));
      try {
        await runInDurableObject(gateway.stub, () => alarm());
        expect(original?.ioSettlement).toBe("unknown");
        await runInDurableObject(gateway.stub, (_instance, state) => {
          expect([...state.storage.kv.list({ prefix: "operation-control:v1:object:hold:" })]).toHaveLength(1);
          state.storage.sql.exec("UPDATE push_provider_admission SET not_before=0");
          state.storage.sql.exec("UPDATE push_deliveries SET next_attempt_at=0,lease_id=NULL,lease_until=0");
        });
        await register(gateway, deviceId, true, false, "bb".repeat(32));
        await runInDurableObject(gateway.stub, () => alarm()); expect(calls).toBe(1);
        expect(await gateway.stub.testReadPushRegistration({ ...gateway.access, deviceId })).toMatchObject({ tokenRevision: 2 });
        release(); await original?.whenSettled; await client.join();
        await runInDurableObject(gateway.stub, (_instance, state) => {
          expect([...state.storage.kv.list({ prefix: "operation-control:v1:object:hold:" })]).toHaveLength(0);
        });
      } finally { release(); await client.join(); }
    });
  });
});
