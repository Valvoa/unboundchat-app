// SPDX-License-Identifier: MIT
import { env, SELF, runInDurableObject } from "cloudflare:test";
import { afterEach, expect, it, vi } from "vitest";
import { ALERT_STATE_KEY, type ServerAlertPayload } from "../src/server-alerts";
import { setCloudMode } from "./cloud-mode-fixture";
import { setPaidCloudPlan } from "./cloud-grant-fixture";
import { fixtureRpcOutcome } from "./stock-fixture";
import { fixture, signature, type Identity } from "./mailbox-fixture";
import { canonical, type AuthChallenge } from "../src/mailbox/wire";
import { connectHermes, enrollGateway, SocketDriver, withControlledGatewayAlarms } from "./helpers";
const sockets: SocketDriver[] = [];
afterEach(() => { for (const socket of sockets.splice(0)) socket.close(); vi.restoreAllMocks(); });
interface AlertState { online: boolean; offline: number | null; next: number }
async function enablePaidAlerts(stub: DurableObjectStub<import("../src/gateway-relay").GatewayRelay>) {
  const grant = await setPaidCloudPlan(stub);
  await runInDurableObject(stub, instance => Reflect.set(instance, "env", { ...Reflect.get(instance, "env"), UNBOUND_SUPABASE_SECRET_KEY: "synthetic-authority-key" }));
  vi.spyOn(globalThis, "fetch").mockImplementation(async () => Response.json([{ revoked: false, cloud_members: { id: grant.member_id, family_id: grant.family_id, revoked: false,
    cloud_subscriptions: { id: grant.family_id, grant_version: grant.grant_version, plan: grant.plan, paid_until: grant.paid_until, revoked_at: 0 } } }]));
}
it.each(["off", "shadow", "on"] as const)("%s: Simple watches the authenticated upstream, ignores phone departure, and reports via a durable alarm", async mode => {
  const gateway = await enrollGateway();
  await setCloudMode(gateway.stub, mode);
  expect(await fixtureRpcOutcome(gateway.stub.configureServerAlerts(gateway.gatewayId, { id: crypto.randomUUID(), alertEntitled: true }))).toMatchObject({ error: { message: "cloud_paid_required" } });
  await enablePaidAlerts(gateway.stub);
  const id = crypto.randomUUID();
  await gateway.stub.registerDevice({ ...gateway.access, deviceId: id });
  await gateway.stub.registerPushToken({ ...gateway.access, deviceId: id, provider: "fcm", token: "c123456789012345678901" });
  const upstream = await connectHermes(gateway.gatewayId, gateway.secret); sockets.push(upstream);
  upstream.send({ type: "hello", platform: "relay", botId: "" }); await upstream.next();
  await withControlledGatewayAlarms(gateway, async alarm => {
    await gateway.stub.configureServerAlerts(gateway.gatewayId, { id, alertEntitled: true });
    const sent: ServerAlertPayload[] = [];
    const start = Date.now();
    await runInDurableObject(gateway.stub, async (instance, state) => {
      Reflect.set(instance, "sendServerAlert", async (_device: string, payload: ServerAlertPayload, current: () => boolean) => {
        expect(current()).toBe(true); sent.push(payload); return { outcome: "success" };
      });
      const pair = new WebSocketPair(); pair[1].serializeAttachment({ role: "app", connectionNonce: crypto.randomUUID() });
      state.acceptWebSocket(pair[1], ["app"]);
      await instance.webSocketClose(pair[1], 1000, "peer_closed", true);
      expect(state.storage.kv.get<AlertState>(ALERT_STATE_KEY)?.offline).toBeNull();
    });
    upstream.close(); await upstream.closed();
    for (let i = 1; i <= 6; i++) {
      await runInDurableObject(gateway.stub, async () => {
        const clock = vi.spyOn(Date, "now").mockReturnValue(start + i * 60000);
        try { await alarm(); } finally { clock.mockRestore(); }
      });
    }
    expect(sent).toHaveLength(1); expect(sent[0]?.event).toBe("server_offline");
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.storage.kv.get<AlertState>(ALERT_STATE_KEY)?.next).toBeGreaterThan(start);
    });
  });
});

it.each(["off", "shadow", "on"] as const)("%s: Encrypted watches only the authenticated mailbox connector, never the phone or live socket", async mode => {
  const f = await fixture(), stub = env.GATEWAY_RELAY.getByName(f.binding);
  await stub.initializeMailbox({ binding: f.binding, connector: f.connector.device, expires: Date.now() + 600000 });
  await setCloudMode(stub, mode);
  async function connect(who: Identity) {
    const response = await SELF.fetch(`https://relay.test/e2e/v1?binding=${f.binding}&endpoint=${who.device.id}`, { headers: { upgrade: "websocket" } });
    expect(response.status).toBe(101); response.webSocket!.accept();
    const socket = new SocketDriver(response.webSocket!); sockets.push(socket);
    const first = await socket.next() as { body: AuthChallenge };
    socket.socket.send(canonical({ type: "auth", provider: "device-key", challenge: first.body, token: null, signature: await signature(who.signing, "transport-auth", first.body) }));
    const auth = await socket.next() as { type: string; session: string }; expect(auth.type).toBe("authenticated");
    return { socket, session: auth.session };
  }
  const boot = await connect(f.connector); boot.socket.socket.send(canonical({ type: "register", list: f.list })); await boot.socket.closed();
  const agent = await connect(f.connector), phone = await connect(f.a);
  await stub.setMailboxPushTarget(phone.session, { provider: "fcm", fid: "c123456789012345678901" });
  expect(await fixtureRpcOutcome(stub.configureServerAlerts(f.binding, { id: f.a.device.id, alertEntitled: true }))).toMatchObject({ error: { message: "cloud_paid_required" } });
  await enablePaidAlerts(stub);
  await stub.configureServerAlerts(f.binding, { id: f.a.device.id, alertEntitled: true });
  phone.socket.close(); await phone.socket.closed();
  await runInDurableObject(stub, (instance, state) => {
    expect(Reflect.apply(Reflect.get(instance, "serverAlertConnected"), instance, [])).toBe(true);
    expect(state.storage.kv.get<AlertState>(ALERT_STATE_KEY)?.offline).toBeNull();
  });
  const sent: ServerAlertPayload[] = [];
  await runInDurableObject(stub, instance => {
    Reflect.set(instance, "sendServerAlert", async (_device: string, payload: ServerAlertPayload, current: () => boolean) => {
      expect(current()).toBe(true); sent.push(payload); return { outcome: "success" };
    });
  });
  const live = await connect(f.connector);
  live.socket.socket.send(canonical({ type: "live_open", extension: "desktop_stream_v1" }));
  expect(await live.socket.next()).toEqual({ type: "live_ready", extension: "desktop_stream_v1" });
  agent.socket.close(); await agent.socket.closed();
  const start = Date.now();
  for (let i = 1; i <= 6; i++) await runInDurableObject(stub, async (instance, state) => {
    const clock = vi.spyOn(Date, "now").mockReturnValue(start + i * 60000);
    try { await instance.alarm(); await state.storage.deleteAlarm(); } finally { clock.mockRestore(); }
  });
  expect(sent.map(s => s.event)).toEqual(["server_offline"]);
  const unauthenticated = await SELF.fetch(`https://relay.test/e2e/v1?binding=${f.binding}&endpoint=${f.connector.device.id}`, { headers: { upgrade: "websocket" } });
  unauthenticated.webSocket!.accept(); const pending = new SocketDriver(unauthenticated.webSocket!); sockets.push(pending); await pending.next();
  await runInDurableObject(stub, instance => expect(Reflect.apply(Reflect.get(instance, "serverAlertConnected"), instance, [])).toBe(false));
});

it("delivers one Paid incident to every Simple device through FCM, APNs and UnifiedPush", async () => {
  const gateway = await enrollGateway();
  await enablePaidAlerts(gateway.stub);
  const topic = "net.unboundchat.app";
  await runInDurableObject(gateway.stub, instance => Object.assign(Reflect.get(instance, "env"), {
    HERMES_APNS_ENABLED: "true", APNS_TEAM_ID: "SYNTH00001", APNS_KEY_ID: "SYNTH00002",
    APNS_PRIVATE_KEY: "-----BEGIN PRIVATE KEY-----\nAA==\n-----END PRIVATE KEY-----", APNS_CREDENTIAL_REVISION: "synthetic-routing",
    APNS_ENVIRONMENT: "sandbox", APNS_TOPIC: topic,
  }));
  const { FcmClient } = await import("../src/fcm"), { ApnsClient } = await import("../src/apns"), { WebPushClient } = await import("../src/webpush");
  const success = { outcome: "success" as const, messageDispatched: true, ioSettlement: "settled" as const };
  const fcm = vi.spyOn(FcmClient.prototype, "sendServerAlert").mockResolvedValue(success);
  const apns = vi.spyOn(ApnsClient.prototype, "sendServerAlert").mockResolvedValue(success);
  const web = vi.spyOn(WebPushClient.prototype, "sendServerAlert").mockResolvedValue(success);
  const key = await crypto.subtle.generateKey({ name: "ECDH", namedCurve: "P-256" }, true, ["deriveBits"]);
  if (!("publicKey" in key)) throw new Error("fixture_key_invalid");
  const raw = await crypto.subtle.exportKey("raw", key.publicKey);
  if (!(raw instanceof ArrayBuffer)) throw new Error("fixture_key_invalid");
  const { base64url } = await import("../src/webpush-crypto");
  const unified = JSON.stringify({ endpoint: "https://push.example.org/synthetic", p256dh: base64url(new Uint8Array(raw)), auth: base64url(new Uint8Array(16).fill(7)) });
  const targets = [
    { provider: "fcm" as const, token: "c123456789012345678901" },
    { provider: "apns" as const, token: "a1".repeat(32), environment: "sandbox" as const, topic },
    { provider: "unifiedpush" as const, token: unified },
  ];
  await withControlledGatewayAlarms(gateway, async alarm => {
    for (const target of targets) {
      const deviceId = crypto.randomUUID();
      await gateway.stub.registerDevice({ ...gateway.access, deviceId });
      await gateway.stub.registerPushToken({ ...gateway.access, deviceId, ...target });
      await gateway.stub.configureServerAlerts(gateway.gatewayId, { id: deviceId, alertEntitled: true });
    }
    const now = Date.now();
    for (let i = 1; i <= 9; i++) await runInDurableObject(gateway.stub, async () => {
      const clock = vi.spyOn(Date, "now").mockReturnValue(now + i * 60000);
      try { await alarm(); } finally { clock.mockRestore(); }
    });
    for (const spy of [fcm, apns, web]) {
      expect(spy).toHaveBeenCalledTimes(1);
      expect(spy.mock.calls[0]![1]).toEqual({ binding: gateway.gatewayId, event: "server_offline", time: expect.any(Number) });
    }
    expect(web.mock.calls[0]![0]).toBe(unified);
  });
});
