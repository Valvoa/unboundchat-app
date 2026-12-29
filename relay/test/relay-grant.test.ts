// SPDX-License-Identifier: MIT
import { enrollOnGateway as enrollGateway } from "./cloud-mode-fixture";
import { env, SELF, runInDurableObject } from "cloudflare:test";
import { afterEach, expect, it, vi } from "vitest";
import { requestRelayGrant, relayGrantProofBytes, proveRelayGrant, currentGrantAuthority } from "../src/grants/relay-grant";
import { encode64, SERVICE_PAID_STORAGE_BYTES } from "../src/grants/service-grant";
import { cloudSigningKey, paidCloudGrant, signCloudGrant } from "./cloud-grant-fixture";
import vectors from "../../test/fixtures/cloud_grant_v1.json";
import { withControlledGatewayAlarms } from "./helpers";
import { createRelayWorker } from "../src/index";
import { fixtureRpcOutcome } from "./stock-fixture";

afterEach(() => vi.restoreAllMocks());
function grantEnvironment() { return { ...env, CLOUD_PLAN_ENFORCEMENT: "on", CLOUD_GRANT_PUBLIC_KEYS: JSON.stringify({ "test-v1": vectors.publicKey }), UNBOUND_SUPABASE_SECRET_KEY: "synthetic-service-role" }; }
function authority(grant: ReturnType<typeof paidCloudGrant>) {
  return [{ revoked: false, cloud_members: { id: grant.member_id, family_id: grant.family_id, revoked: false, cloud_subscriptions: { id: grant.family_id, grant_version: grant.grant_version, plan: grant.plan, paid_until: grant.paid_until, revoked_at: 0 } } }];
}
async function proof(context: string, token: string) {
  const body = { key: vectors.publicKey, issued: Math.floor(Date.now() / 1000), nonce: crypto.randomUUID().replaceAll("-", "") + crypto.randomUUID().replaceAll("-", "") };
  return { ...body, signature: encode64(new Uint8Array(await crypto.subtle.sign("Ed25519", await cloudSigningKey(), relayGrantProofBytes(context, token, body)))) };
}
it("requires device possession, current membership, and a one-use proof", async () => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const grant = paidCloudGrant(), token = await signCloudGrant(grant), context = "POST https://relay.test/cloud-test";
  vi.spyOn(globalThis, "fetch").mockImplementation(async () => Response.json(authority(grant)));
  const signed = await proof(context, token), environment = grantEnvironment();
  expect(await proveRelayGrant(context, token, signed, environment)).toEqual(grant);
  expect(await proveRelayGrant(context, token, signed, environment)).toBeNull();
  expect(await proveRelayGrant("POST https://relay.test/another-binding", token, await proof(context, token), environment)).toBeNull();
  const revoked = authority(grant); revoked[0]!.cloud_members.revoked = true;
  vi.mocked(fetch).mockResolvedValue(Response.json(revoked));
  expect(await proveRelayGrant(context, token, await proof(context, token), environment)).toBeNull();
  const output = JSON.stringify(logs.mock.calls);
  expect(output).toContain("cloud.grant.ok"); expect(output).toContain("grant_proof_replay"); expect(output).toContain("grant_revoked");
  expect(output).not.toContain(token); expect(output).not.toContain(grant.family_id);
});
it("defaults missing, malformed, expired and unavailable authority to Free, with fixed logs", async () => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {}), environment = grantEnvironment();
  const url = "https://relay.test/cloud-test", context = `POST ${url}`;
  expect(await requestRelayGrant(new Request(url), environment)).toBeNull();
  expect(await requestRelayGrant(new Request(url, { headers: { "x-unbound-service-grant": "invalid", "x-unbound-service-proof": "{" } }), environment)).toBeNull();
  const grant = paidCloudGrant(Math.floor(Date.now() / 1000) - 901), token = await signCloudGrant(grant);
  expect(await proveRelayGrant(context, token, await proof(context, token), environment)).toBeNull();
  expect(JSON.stringify(logs.mock.calls)).toContain("cloud.grant.expired");
  const active = paidCloudGrant(), valid = await signCloudGrant(active);
  vi.spyOn(globalThis, "fetch").mockRejectedValue(new Error("private-canary"));
  expect(await proveRelayGrant(context, valid, await proof(context, valid), environment)).toBeNull();
  expect(JSON.stringify(logs.mock.calls)).not.toContain("private-canary");
  vi.mocked(fetch).mockRejectedValue(new DOMException("private-canary", "TimeoutError"));
  expect(await proveRelayGrant(context, valid, await proof(context, valid), environment)).toBeNull();
  expect(JSON.stringify(logs.mock.calls)).toContain("cloud.grant.timedOut");
});
it("enforces Free device and binding caps through the public HTTP API", async () => {
  const gateway = await enrollGateway(), headers = { authorization: `Bearer test-account:${gateway.accountId}`, "content-type": "application/json" };
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  for (let i = 0; i < 3; i++) {
    const response = await SELF.fetch(`https://relay.test/v1/relay/gateways/${gateway.gatewayId}/devices`, { method: "POST", headers, body: JSON.stringify({ deviceId: crypto.randomUUID() }) });
    expect(response.status).toBe(i < 2 ? 201 : 429);
    if (i === 2) expect(await response.json()).toEqual({ error: "cloud_device_quota_exceeded" });
  }
  const response = await SELF.fetch("https://relay.test/v1/relay/enrollment-tokens", { method: "POST", headers, body: "{}" });
  expect(response.status).toBe(429);
  expect(await response.json()).toEqual({ error: "cloud_binding_quota_exceeded" });
  expect(JSON.stringify(logs.mock.calls)).toContain("cloud_device_quota_exceeded");
});

it("checks paid alert rights from billing after the phone's short write grant expires", async () => {
  const grant = paidCloudGrant();
  vi.spyOn(globalThis, "fetch").mockImplementation(async () => Response.json(authority(grant)));
  vi.spyOn(Date, "now").mockReturnValue((grant.exp + 60) * 1000);
  expect((await currentGrantAuthority(grantEnvironment(), grant)).paid).toBe(true);
  const refunded = authority(grant); refunded[0]!.cloud_members.cloud_subscriptions.revoked_at = grant.exp;
  vi.mocked(fetch).mockImplementation(async () => Response.json(refunded));
  expect((await currentGrantAuthority(grantEnvironment(), grant)).paid).toBe(false);
});
it("admits ten Paid devices through signed HTTP grants and retains data through the lapse window", async () => {
  const gateway = await enrollGateway(), grant = paidCloudGrant(), token = await signCloudGrant(grant), environment = grantEnvironment();
  const now = Date.now();
  vi.spyOn(globalThis, "fetch").mockImplementation(async () => Response.json(authority(grant)));
  const worker = createRelayWorker(async () => ({ ok: true, account: { accountId: gateway.accountId } }));
  const ids: string[] = [];
  for (let i = 0; i < 11; i++) {
    const url = `https://relay.test/v1/relay/gateways/${gateway.gatewayId}/devices`;
    const deviceId = crypto.randomUUID(); ids.push(deviceId);
    const signed = await proof(`POST ${url}`, token);
    const response = await worker.fetch(new Request(url, { method: "POST", headers: { "content-type": "application/json", "x-unbound-service-grant": token, "x-unbound-service-proof": JSON.stringify(signed) }, body: JSON.stringify({ deviceId }) }), environment);
    expect(response.status).toBe(i < 10 ? 201 : 429);
    if (i === 10) expect(await response.json()).toEqual({ error: "cloud_device_quota_exceeded" });
  }
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Retention fixture" });
  await gateway.stub.submitUserMessage({ ...gateway.access, channelId: channel.channelId, clientMessageId: "retained", text: "synthetic content" });
  await runInDurableObject(gateway.stub, async instance => {
    const clock = vi.spyOn(Date, "now").mockReturnValue(now + 8 * 86400000);
    try {
      expect((await instance.readEvents({ ...gateway.access, deviceId: ids[0], afterCursor: 0 })).events).toMatchObject([{ content: "synthetic content" }]);
      clock.mockReturnValue(now + 31 * 86400000);
      for (let i = 0; i < 8; i++) await instance.getStatus(gateway.access);
      // Archive download is owned by the binding, independently of a phone's
      // shorter transport lease and recipient generation.
      expect((await instance.readEvents({ ...gateway.access, afterCursor: 0 })).events).toMatchObject([{ content: "synthetic content" }]);
      clock.mockReturnValue(now + 39 * 86400000);
      expect((await instance.readEvents({ ...gateway.access, afterCursor: 0 })).events).toHaveLength(0);
    } finally { clock.mockRestore(); }
  });
});
it("keeps the member device count correct when two devices join one binding together", async () => {
  const a = await enrollGateway(), b = await enrollGateway(), grant = paidCloudGrant();
  await a.stub.applyCloudGrant(a.access, grant); await b.stub.applyCloudGrant(b.access, grant);
  for (let i = 0; i < 8; i++) await a.stub.registerDevice({ ...a.access, deviceId: crypto.randomUUID() });
  await Promise.all([a.stub.registerDevice({ ...a.access, deviceId: crypto.randomUUID() }), a.stub.registerDevice({ ...a.access, deviceId: crypto.randomUUID() })]);
  expect(await fixtureRpcOutcome(b.stub.registerDevice({ ...b.access, deviceId: crypto.randomUUID() }))).toMatchObject({ error: { message: "cloud_device_quota_exceeded" } });
});


it("returns an idle binding's shared quota credit and device slots after alarm expiry cleanup", async () => {
  const gateway = await enrollGateway(), channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Quota cleanup" });
  await withControlledGatewayAlarms(gateway, async alarm => {
    for (let i = 0; i < 2; i++) await gateway.stub.registerDevice({ ...gateway.access, deviceId: crypto.randomUUID() });
    for (let i = 0; i < 8; i++) await gateway.stub.submitUserMessage({ ...gateway.access, channelId: channel.channelId,
      clientMessageId: `expiry-${i}`, text: "x".repeat(4000) });
    const before = await runInDurableObject(gateway.stub, (_instance, state) => {
      const bytes = state.storage.kv.get<{ bytes: number }>("cloud:budget:v1")!.bytes;
      for (const table of ["app_events", "inbound_queue", "messages", "devices"]) state.storage.sql.exec(`UPDATE ${table} SET expires_at=?`, Date.now() - 1);
      return bytes;
    });
    await runInDurableObject(gateway.stub, async (_instance, state) => {
      await alarm();
      expect(state.storage.kv.get<{ bytes: number }>("cloud:budget:v1")!.bytes).toBeLessThan(before - 32000);
    });
    const member = await runInDurableObject(gateway.stub, (_instance, state) => state.storage.kv.get<{member:string}>("cloud:budget:v1")!.member);
    const pool = `resources:${member}`;
    await runInDurableObject(env.ABUSE_GUARD.getByName(`cloud-pool:${pool}`), (_instance, state) => {
      expect(state.storage.kv.get<Record<string, {devices:string[]}>>("cloud:allocations:v1")![gateway.gatewayId]!.devices).toEqual([]);
    });
  });
});

it("keeps Simple ciphertext readable after an immediate downgrade retention pass", async () => {
  const gateway = await enrollGateway(), grant = paidCloudGrant(), deviceId = crypto.randomUUID();
  await gateway.stub.applyCloudGrant(gateway.access, grant);
  await gateway.stub.registerDevice({ ...gateway.access, deviceId });
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Authenticated retention" });
  await gateway.stub.submitUserMessage({ ...gateway.access, channelId: channel.channelId, clientMessageId: "preserved", text: "retained payload" });
  await gateway.stub.applyCloudGrant(gateway.access, null);
  for (let i = 0; i < 8; i++) await gateway.stub.getStatus(gateway.access);
  await runInDurableObject(gateway.stub, (_instance, state) => {
    expect(state.storage.sql.exec<{expires_at:number}>("SELECT expires_at FROM app_events").one().expires_at).toBe(grant.download_until * 1000);
  });
  expect((await gateway.stub.readEvents({ ...gateway.access, deviceId, afterCursor: 0 })).events).toMatchObject([{ content: "retained payload" }]);
  expect(await gateway.stub.testReadMessageContent({ access: gateway.access, channelId: channel.channelId, messageId: "preserved" })).toBe("retained payload");
});

it("counts a member's devices across Paid and Free binding tiers", async () => {
  const a = await enrollGateway(), b = await enrollGateway(), grant = paidCloudGrant();
  await a.stub.applyCloudGrant(a.access, grant); await b.stub.applyCloudGrant(b.access, grant);
  for (let i = 0; i < 10; i++) await a.stub.registerDevice({ ...a.access, deviceId: crypto.randomUUID() });
  await b.stub.applyCloudGrant(b.access, null);
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  expect(await fixtureRpcOutcome(b.stub.registerDevice({ ...b.access, deviceId: crypto.randomUUID() }))).toMatchObject({ error: { message: "cloud_device_quota_exceeded" } });
  expect(JSON.stringify(log.mock.calls)).toContain("cloud_device_quota_exceeded");
});

it("preserves Paid entitlement across an HTTP acknowledgement with no write grant", async () => {
  const gateway = await enrollGateway(), deviceId = crypto.randomUUID(), grant = paidCloudGrant();
  await gateway.stub.applyCloudGrant(gateway.access, grant);
  await gateway.stub.registerDevice({ ...gateway.access, deviceId });
  const worker = createRelayWorker(async () => ({ ok: true, account: { accountId: gateway.accountId } }));
  const response = await worker.fetch(new Request(`https://relay.test/v1/relay/gateways/${gateway.gatewayId}/devices/${deviceId}/ack`, {
    method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ throughCursor: 0 }),
  }), grantEnvironment());
  expect(response.status).toBe(200);
  await runInDurableObject(gateway.stub, (_instance,state) => expect(state.storage.kv.get<{grant:{exp:number}}>("cloud:plan:v1")!.grant.exp).toBe(grant.exp));
});

it("does not promote a sixth member binding after paid admission is refused", async () => {
  const grant = paidCloudGrant();
  for (let i=0;i<5;i++) {
    const gateway = await enrollGateway(); await gateway.stub.applyCloudGrant(gateway.access,grant);
    if (i===0) await gateway.stub.applyCloudGrant(gateway.access,null);
  }
  const sixth = await enrollGateway(), log = vi.spyOn(console,"log").mockImplementation(() => {});
  expect(await fixtureRpcOutcome(sixth.stub.applyCloudGrant(sixth.access,grant))).toMatchObject({error:{message:"cloud_binding_quota_exceeded"}});
  await runInDurableObject(sixth.stub, (_instance,state) => expect(state.storage.kv.get<{grant:{exp:number}} | null>("cloud:plan:v1")?.grant).toBeUndefined());
  expect(JSON.stringify(log.mock.calls)).toContain("cloud.grant.blocked");
});

it("returns a new member slot when shared-volume admission fails, then permits retry", async () => {
  const grant = paidCloudGrant(), a = await enrollGateway(), b = await enrollGateway();
  await a.stub.applyCloudGrant(a.access,grant);
  const pool = `family:${grant.family_id}`, shared = env.ABUSE_GUARD.getByName(`cloud-pool:${pool}`);
  // Fill the signed decimal capacity exactly; 50 GiB exceeds the 50 GB cap
  // and would fail before exercising the reservation rollback below.
  expect((await shared.cloudAllocate(pool,{binding:a.gatewayId,member:grant.member_id,bytes:SERVICE_PAID_STORAGE_BYTES,paid:true},"on")).ok).toBe(true);
  const log = vi.spyOn(console,"log").mockImplementation(() => {});
  expect(await fixtureRpcOutcome(b.stub.applyCloudGrant(b.access,grant))).toMatchObject({error:{message:"cloud_storage_quota_exceeded"}});
  await runInDurableObject(env.ABUSE_GUARD.getByName(`cloud-pool:resources:${grant.member_id}`),(_instance,state)=>{
    expect(Object.hasOwn(state.storage.kv.get<Record<string,unknown>>("cloud:allocations:v1")!,b.gatewayId)).toBe(false);
  });
  expect(JSON.stringify(log.mock.calls)).toContain("cloud_storage_quota_exceeded");
  expect((await shared.cloudAllocate(pool,{binding:a.gatewayId,member:grant.member_id,bytes:0,paid:true},"on")).ok).toBe(true);
  await b.stub.applyCloudGrant(b.access,grant);
  await runInDurableObject(b.stub,(_instance,state)=>expect(state.storage.kv.get<{grant:{exp:number}}>("cloud:plan:v1")!.grant.exp).toBe(grant.exp));
});
