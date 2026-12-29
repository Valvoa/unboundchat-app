// SPDX-License-Identifier: MIT
import { describe, expect, it, vi } from "vitest";
import type { WakeJob } from "../src/mailbox/mailbox";
import { MailboxTransport } from "../src/mailbox/transport";
import { MemoryMailboxStorage } from "../src/mailbox/storage";
import { DeviceKeyAuthProvider } from "../src/mailbox/auth";
import { C, canonical, digest, randomHex } from "../src/mailbox/wire";
import { base64url } from "../src/webpush-crypto";
import { fixture, signature, identity } from "./mailbox-fixture";

async function setup() {
  const f = await fixture(), store = new MemoryMailboxStorage();
  const sendWake = vi.fn(async (_job: WakeJob) => true);
  const transport = new MailboxTransport(store, { accept() {}, sockets: () => [], alarm: async () => {}, sendWake }, {} as Env);
  const box = transport.box;
  box.provision({ binding: f.binding, connector: f.connector.device, expires: Date.now() + 600000 });
  const provider = new DeviceKeyAuthProvider(store);
  async function login(who = f.connector) {
    const challenge = await provider.challenge("https://relay.test", f.binding, who.device.id);
    return box.authenticate({ type: "auth", provider: "device-key", challenge, token: null, signature: await signature(who.signing, "transport-auth", challenge) }, randomHex(16), "https://relay.test", provider);
  }
  await box.register((await login()).id, f.list);
  const member = await login(f.a), connectorSession = await login();
  const replies: unknown[] = [];
  const socket = { deserializeAttachment: () => ({ role: "mailbox", session: member.id, connection: member.connection, origin: member.origin }),
    send: (s: string) => replies.push(JSON.parse(s)), close() {} } as unknown as WebSocket;
  async function push(target: unknown, extra = {}) {
    await transport.message(socket, canonical({ type: "push_target", body: { target }, ...extra }));
    return replies.pop();
  }
  return { ...f, box, store, transport, sendWake, member, connectorSession, login, push, replies };
}
const target = { provider: "fcm", fid: `c${"A".repeat(21)}` };

describe("mailbox_push_v1", () => {
  it("does not send without a target, registers over member auth, wakes with only section 18 fields, and clears", async () => {
    const f = await setup(), logs = vi.spyOn(console, "log");
    // Publish signed ciphertext using the fixture closure's default connector.
    await f.box.publish(f.connectorSession.id, await f.envelope(undefined, 1, "attention"));
    await f.transport.alarm();
    expect(f.sendWake).not.toHaveBeenCalled();
    expect(await f.push(target)).toEqual({ type: "push_target_ok" });
    await f.box.publish(f.connectorSession.id, await f.envelope(undefined, 2, "attention"));
    await f.transport.alarm();
    expect(f.sendWake).toHaveBeenCalledTimes(1);
    expect(f.sendWake.mock.calls[0]![0].payload).toEqual({ v: 1, binding: f.binding, device: f.a.device.id, epoch: 1, cursor: 2 });
    expect(await f.push(null)).toEqual({ type: "push_target_ok" });
    expect(f.box.pushTarget(f.a.device.id)).toBeUndefined();
    expect(JSON.stringify(logs.mock.calls)).not.toContain(target.fid);
    expect(JSON.stringify(logs.mock.calls)).toContain("mailbox_push_registration.ok");
    logs.mockRestore();
  });

  it("refuses connector, wrong-binding, unauthenticated and revoked sessions; deletes credentials immediately", async () => {
    const f = await setup();
    expect(() => f.box.setPushTarget(f.connectorSession.id, target)).toThrow("forbidden");
    expect(() => f.box.setPushTarget(randomHex(32), target)).toThrow("unauthenticated");
    f.store.put(`session:${f.member.id}`, { ...f.member, binding: "gw-other" });
    expect(await f.push(target)).toEqual({ type: "error", code: "unauthenticated" });
    const fresh = await f.login(f.a);
    f.box.setPushTarget(fresh.id, target);
    const body = { ...f.list.body, epoch: 2, previous: await digest(C(f.list)),
      connector: { ...f.list.body.connector, enc_key: randomHex(32), key_id: randomHex(16) },
      devices: [ { ...f.b.device, enc_key: randomHex(32), key_id: randomHex(16) } ] };
    await f.box.register(f.connectorSession.id, { body, signer: "owner", signature: await signature(f.owner.signing, "device-list", { body, signer: "owner" }) });
    expect(f.box.pushTarget(f.a.device.id)).toBeUndefined();
    expect(() => f.box.setPushTarget(fresh.id, target)).toThrow("unauthenticated");
    const b = await f.login(f.b); f.box.setPushTarget(b.id, target);
    f.box.deleteBinding();
    expect(f.store.scan("target:", 32)).toEqual([]);
    expect(f.box.pushTarget(f.b.device.id)).toBeUndefined();
  });

  it("validates APNs and UnifiedPush credentials without exposing them in logs", async () => {
    const f = await setup(), logs = vi.spyOn(console, "log");
    try {
      const apns = { provider: "apns", token: "aa".repeat(32), environment: "production", topic: "com.marko.unboundchat" };
      expect(await f.push(apns)).toEqual({ type: "push_target_ok" });
      const pair = await crypto.subtle.generateKey({ name: "ECDH", namedCurve: "P-256" }, true, ["deriveBits"]) as CryptoKeyPair;
      const endpoint = "https://ntfy.sh/PRIVATE_ENDPOINT_CANARY";
      const token = JSON.stringify({ endpoint, p256dh: base64url(new Uint8Array(await crypto.subtle.exportKey("raw", pair.publicKey) as ArrayBuffer)), auth: base64url(new Uint8Array(16).fill(7)) });
      expect(await f.push({ provider: "unifiedpush", token })).toEqual({ type: "push_target_ok" });
      expect(f.box.pushTarget(f.a.device.id)).toEqual({ provider: "unifiedpush", token });
      const privateToken = JSON.stringify({ ...JSON.parse(token), endpoint: "https://127.0.0.1/push" });
      expect(await f.push({ provider: "unifiedpush", token: privateToken })).toEqual({ type: "error", code: "invalid_shape" });
      await expect(f.login(await identity())).rejects.toThrow();
      const lines = JSON.stringify(logs.mock.calls);
      expect(lines).not.toContain(apns.token); expect(lines).not.toContain(endpoint); expect(lines).not.toContain(token);
    } finally { logs.mockRestore(); }
  });

  it("rejects malformed provider shapes and enforces a persistent per-device change limit", async () => {
    const f = await setup();
    const logs = vi.spyOn(console, "log");
    try {
      for (const invalid of [false, [], {}, { ...target, extra: 1 }, { provider: "other" }, { ...target, fid: "secret-invalid" },
        { provider: "unifiedpush", token: 1 }, { provider: "unifiedpush", token: "{}" },
        { provider: "apns", token: "aa", environment: "production", topic: "net.unboundchat.app" },
        { provider: "apns", token: "aa".repeat(32), environment: "other", topic: "net.unboundchat.app" },
        { provider: "apns", token: "aa".repeat(32), environment: ["production"], topic: "net.unboundchat.app" }]) {
        expect(await f.push(invalid)).toEqual({ type: "error", code: "invalid_shape" });
      }
      expect(await f.push(target, { device: f.b.device.id })).toEqual({ type: "error", code: "invalid_shape" });
      for (let i = 0; i < 10; i++) expect(await f.push({ ...target, fid: `c${String(i).padStart(21, "A")}` })).toEqual({ type: "push_target_ok" });
      // A reconnect/transport replacement cannot reset the persisted counter.
      expect(await f.push(target)).toEqual({ type: "error", code: "rate_limited" });
      const prior = f.box.pushTarget(f.a.device.id)!;
      expect(await f.push(prior)).toEqual({ type: "push_target_ok" });
      f.store.put(`target-rate:${f.a.device.id}`, { until: Date.now() - 1, count: 10 });
      expect(await f.push(null)).toEqual({ type: "push_target_ok" });
      expect(JSON.stringify(logs.mock.calls)).toContain("rate_limited");
      expect(JSON.stringify(logs.mock.calls)).not.toContain("secret-invalid");
    } finally { logs.mockRestore(); }
  });
});


it.each(["paused", "quarantine"])("keeps due wakes without spinning or sending in %s mode", async mode => {
  const f = await setup(), alarm = vi.fn(async (_at: number | null) => {});
  await f.push(target);
  await f.box.publish(f.connectorSession.id, await f.envelope(undefined, 1, "attention"));
  f.store.put("last_phone_activity", Date.now() - 91 * 86400000);
  const environment = { RELAY_OPERATIONS_MODE: mode } as Env;
  const transport = new MailboxTransport(f.store, { accept() {}, sockets: () => [], alarm, sendWake: f.sendWake }, environment);
  for (let i = 0; i < 3; i++) await transport.alarm();
  expect(f.sendWake).not.toHaveBeenCalled();
  expect(f.store.scan("wake:", 32)).toHaveLength(2);
  for (const [at] of alarm.mock.calls) expect(at! - Date.now()).toBeGreaterThan(1000);
  await f.transport.alarm();
  expect(f.sendWake).toHaveBeenCalledTimes(1);
});
