// SPDX-License-Identifier: MIT
import { env, runInDurableObject, evictDurableObject, runDurableObjectAlarm } from "cloudflare:test";
import { afterEach, beforeEach, expect, test, vi } from "vitest";
import { createRelayWorker } from "../src/index";
import { deriveGuestNetworkNames, selectAbuseBucketKeys } from "../src/crypto";
import { verifyBootProof } from "../src/mailbox/guest-admission";
import { canonical, digest, randomHex, DAY, type AuthChallenge, type Envelope } from "../src/mailbox/wire";
import { SocketDriver } from "./helpers";
import { identity, signature, type Identity } from "./mailbox-fixture";
import { BootCreationBudget } from "../src/mailbox/boot-creation-budget";
import { MemoryMailboxStorage, SqlMailboxStorage } from "../src/mailbox/storage";
import { BootAllocationGrants } from "../src/mailbox/boot-grants";
import { paidCloudGrant, signCloudGrant } from "./cloud-grant-fixture";
import { encode64 } from "../src/grants/service-grant";
import { relayGrantProofBytes } from "../src/grants/relay-grant";
import grantVector from "../../test/fixtures/cloud_grant_v1.json";
import { captureRelayClockOwner, pinRelayClock } from "./relay-clock";

afterEach(() => vi.restoreAllMocks());
beforeEach(async () => {
  // Nested RPC writes are shared by the installed runtime. Reset only the
  // singleton test coordinator; other scopes use distinct fixture identities.
  await runInDurableObject(env.ABUSE_GUARD.getByName("guest-global:v1"), async (_instance, state) => {
    await state.storage.deleteAll();
    await state.storage.deleteAlarm();
  });
});
let fixtureIp = 1;
async function setupFixture(device?: Identity) {
  const phone = await identity(), owner = await identity(), admission = device ?? await identity();
  phone.device.admin = true;
  const now = Date.now(), operation = randomHex(16);
  const setup = { extension: "boot_pairing_v1", mode: "e2e_v1", url: "wss://relay.test/e2e/v1", operation_id: operation, binding: `gw-byoc-${operation}`, pair_id: randomHex(16), issued: now, expires: now + 600000, owner_key: owner.device.sign_key, device: phone.device, device_nonce: randomHex(32), provider: "manual" };
  return { setup, phone, owner, admission, ip: `198.18.${Math.floor(fixtureIp / 256)}.${fixtureIp++ % 256}`, body: { setup, setup_signature: await signature(phone.signing, "boot-setup", setup) } };
}
async function proofRequest(f: Awaited<ReturnType<typeof setupFixture>>, operation = "grant", grant?: string, change: Record<string, unknown> = {}, ip = f.ip) {
  const url = `https://relay.test/e2e/v1?binding=${f.setup.binding}`;
  const body = canonical({ extension: "boot_pairing_v1", operation, body: { ...f.body, ...grant ? { grant } : {} } });
  const proof = { v: 1, method: "POST", url, body_sha256: await digest(new TextEncoder().encode(body)), admission_key: f.admission.device.sign_key, time: Date.now(), nonce: randomHex(16), ...change };
  const signed = { ...proof, signature: await signature(f.admission.signing, "boot-admission", proof) };
  const header = btoa(canonical(signed)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  return new Request(url, { method: "POST", body, headers: { "x-unbound-boot-proof": header, "cf-connecting-ip": ip } });
}
const accountAuthorityRpc = (path: string) => [
  "/rest/v1/rpc/is_own_auth_session_live",
  "/rest/v1/rpc/register_mailbox_account_admission",
  "/rest/v1/rpc/check_mailbox_auth_admission",
].includes(path);
const environment = (mode = "on"): Env => ({ ...env, GUEST_ADMISSION_MODE: mode });
const worker = () => createRelayWorker();
async function noBinding(f: Awaited<ReturnType<typeof setupFixture>>) {
  await runInDurableObject(env.GATEWAY_RELAY.getByName(f.setup.binding), (_instance, state) => {
    expect(state.storage.sql.exec("SELECT name FROM sqlite_master WHERE name IN ('e2e_mailbox','gateway_meta')").toArray()).toEqual([]);
    expect(state.storage.kv.get("gateway-binding-mode:v1")).toBeUndefined();
  });
}

test("Guest admission kill switch (mode off) and invalid configuration fail closed before binding storage", async () => {
  const f = await setupFixture(), logs = vi.spyOn(console, "log").mockImplementation(() => {});
  for (const mode of ["off", "unknown"]) {
    const result = await worker().fetch(await proofRequest(f), environment(mode));
    expect(result.status).toBe(403); expect(await result.json()).toEqual({ error: "guest_admission_disabled" });
  }
  await noBinding(f);
  expect(JSON.stringify(logs.mock.calls)).toContain('guest_admission_disabled');
  expect(JSON.stringify(logs.mock.calls)).toContain('guest_admission_mode_invalid');
});

test("valid proof grants and reserves with the stable device principal, reusing every permit", async () => {
  const f = await setupFixture(), e = environment(), logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const external = vi.spyOn(globalThis, "fetch").mockImplementation(async () => { throw new Error("guest_must_not_call_supabase"); });
  const first = await worker().fetch(await proofRequest(f), e);
  expect(first.status).toBe(200);
  const issued = await first.json() as { grant: string; candidate_token: string };
  const request = await proofRequest(f, "reserve", issued.grant);
  const reserved = await worker().fetch(request, e);
  expect(reserved.status).toBe(200); expect(await reserved.json()).toEqual({ type: "reserved" });
  expect((await worker().fetch(await proofRequest(f, "reserve", issued.grant, {}, "198.51.100.6"), e)).status).toBe(200);
  expect(external).not.toHaveBeenCalled();
  await runInDurableObject(env.GATEWAY_RELAY.getByName(f.setup.binding), (_instance, state) => {
    const row = state.storage.sql.exec<{ value: string }>("SELECT value FROM e2e_mailbox WHERE key='boot:route'").one();
    const saved = JSON.parse(row.value);
    expect(saved.principal).toEqual({ kind: "device", key: f.admission.device.sign_key });
    expect(saved.account).toBeUndefined();
    expect(state.storage.kv.get("gateway-binding-mode:v1")).toBe("e2e_v1");
  });
  const device = env.ABUSE_GUARD.getByName(`boot-device:${f.admission.device.sign_key}`);
  await runInDurableObject(device, (_instance, state) => {
    expect(state.storage.sql.exec("SELECT key FROM e2e_mailbox WHERE key LIKE 'guest:device:%'").toArray()).toHaveLength(1);
  });
  const allLogs = JSON.stringify(logs.mock.calls);
  expect(allLogs).toContain('cloud.guest_admission.ok');
  for (const sensitive of [f.admission.device.sign_key, f.setup.device.sign_key, f.setup.binding, f.ip, "198.51.100.6", request.headers.get("x-unbound-boot-proof")!, issued.grant, issued.candidate_token]) expect(allLogs).not.toContain(sensitive);
});

test.each(["manual", "hetzner", "digitalOcean"].flatMap(provider => [false, true].map(guest => ({ provider, guest }))))
("public ingress completes grant → reserve → receipt (provider=$provider, guest=$guest)", async ({ provider, guest }) => {
  const f = await setupFixture(), e = environment(), relay = worker();
  f.setup.provider = provider;
  f.setup.expires = f.setup.issued + (provider === "manual" ? 10 : 30) * 60000;
  f.body.setup_signature = await signature(f.phone.signing, "boot-setup", f.setup);
  const connector = await identity(), account = crypto.randomUUID(), session = crypto.randomUUID();
  const bearer = `Bearer synthetic.${btoa(JSON.stringify({ sub: account, session_id: session }))}.fixture`;
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const external = vi.spyOn(globalThis, "fetch").mockImplementation(async input => {
    if (guest) throw Error("guest_must_not_call_supabase");
    const operation = new URL(String(input)).pathname;
    return Response.json(accountAuthorityRpc(operation) ? true : { id: account });
  });
  const url = `https://relay.test/e2e/v1?binding=${f.setup.binding}`;
  const operations: string[] = [];
  async function post(operation: string, body: unknown) {
    operations.push(operation);
    const request = operation === "grant" || operation === "reserve"
      ? await proofRequest(f, operation, (body as { grant?: string }).grant)
      : new Request(url, { method: "POST", body: canonical({ extension: "boot_pairing_v1", operation, body }) });
    if (!guest && (operation === "grant" || operation === "reserve")) {
      request.headers.delete("x-unbound-boot-proof");
      request.headers.set("authorization", bearer);
    }
    const response = await relay.fetch(request, e);
    const result = await response.json();
    expect(response.status, `${operation}: ${canonical(result)}`).toBe(200);
    return result as Record<string, unknown>;
  }
  async function envelope(from = connector, to = f.phone): Promise<Envelope> {
    const unsigned = { header: { v: 1 as const, mode: "e2e_v1" as const, binding: f.setup.binding, epoch: 1, sender: from.device.id, seq: 1, id: randomHex(16), time: Date.now(), notify_class: "silent" as const, bucket: 1024, nonce: randomHex(12), recipients: [{ id: to.device.id, key_id: to.device.key_id }] }, wraps: [{ id: to.device.id, enc: randomHex(32), ct: randomHex(48) }], ciphertext: randomHex(1040) };
    return { ...unsigned, signature: await signature(from.signing, "envelope", unsigned) };
  }
  const issued = await post("grant", f.body);
  expect(issued.type).toBe("boot_grant");
  // Grant issues a capability; only reserve creates boot:route. The app's
  // bootstrap coordinator sends this exact next operation for cloud setups.
  await runInDurableObject(env.GATEWAY_RELAY.getByName(f.setup.binding), (instance, state) => {
    if (!guest) (Reflect.get(instance, "env") as Env).UNBOUND_SUPABASE_SECRET_KEY = "synthetic-authority";
    expect(state.storage.sql.exec("SELECT key FROM e2e_mailbox WHERE key='boot:route'").toArray()).toEqual([]);
  });
  expect(await post("reserve", { ...f.body, grant: issued.grant })).toEqual({ type: "reserved" });
  const server = { setup_hash: await digest(new TextEncoder().encode(canonical(f.setup))), server_id: provider === "manual" ? `manual-${f.setup.operation_id}` : "42" };
  expect(await post("server", { ...server, signature: await signature(f.phone.signing, "boot-server", server) })).toEqual({ type: "server_bound" });
  const announced = await envelope();
  expect(await post("announce", { connector: connector.device, envelope: announced, candidate_token: issued.candidate_token })).toEqual({ type: "announced" });
  async function poll() {
    const body = { endpoint: f.phone.device.id, expires: Date.now() + 30000 };
    return post("poll", { ...body, signature: await signature(f.phone.signing, "boot-poll", body) });
  }
  expect(await poll()).toMatchObject({ candidates: [{ connector: connector.device, envelope: announced }], receipt: null });
  const selection = { connector: connector.device, transcript_hash: randomHex(32), envelope: await envelope(f.phone, connector) };
  expect(await post("select", { ...selection, signature: await signature(f.phone.signing, "boot-select", selection) })).toEqual({ type: "selected" });
  const response = await relay.fetch(new Request(`${url}&endpoint=${connector.device.id}`, { headers: { upgrade: "websocket" } }), e);
  expect(response.status).toBe(101); response.webSocket!.accept();
  const socket = new SocketDriver(response.webSocket!);
  try {
    const challenge = await socket.next() as { body: AuthChallenge };
    socket.socket.send(canonical({ type: "auth", provider: "device-key", challenge: challenge.body, token: null, signature: await signature(connector.signing, "transport-auth", challenge.body) }));
    expect(await socket.next()).toMatchObject({ type: "authenticated" });
    const body = { v: 1, binding: f.setup.binding, epoch: 1, previous: "00".repeat(32), owner_key: f.setup.owner_key, connector: connector.device, devices: [f.phone.device] };
    socket.socket.send(canonical({ type: "register", list: { body, signer: "owner", signature: await signature(f.owner.signing, "device-list", { body, signer: "owner" }) } }));
    await socket.closed();
  } finally { socket.close(); await socket.closed(); }
  const receipt = await envelope();
  expect(await post("result", { envelope: receipt })).toEqual({ type: "completed" });
  expect(await poll()).toMatchObject({ receipt });
  expect(operations).toEqual(["grant", "reserve", "server", "announce", "poll", "select", "result", "poll"]);
  if (guest) expect(external).not.toHaveBeenCalled();
  const allLogs = JSON.stringify(logs.mock.calls);
  for (const sensitive of [f.admission.device.sign_key, f.setup.device.sign_key, f.setup.binding, f.ip, String(issued.grant), String(issued.candidate_token)]) expect(allLogs).not.toContain(sensitive);
});

test("cancel after a Guest grant is idempotent without a route or permanent debt", async (ctx) => {
  const owner = captureRelayClockOwner(ctx);
  const f = await setupFixture(), e = environment(), relay = worker();
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  expect((await relay.fetch(await proofRequest(f), e)).status).toBe(200);
  const stub = env.GATEWAY_RELAY.getByName(f.setup.binding);
  const issuer = env.ABUSE_GUARD.getByName(`boot-device:${f.admission.device.sign_key}`);
  logs.mockClear();
  const request = new Request(`https://relay.test/e2e/v1?binding=${f.setup.binding}`, {
    method: "POST", body: canonical({ extension: "boot_pairing_v1", operation: "cancel", body: {
      signature: await signature(f.phone.signing, "boot-cancel", { pair_id: f.setup.pair_id }),
    } }),
  });
  for (let attempt = 0; attempt < 2; attempt++) {
    const response = await relay.fetch(request.clone(), e);
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ type: "cancelled" });
  }
  expect(logs).toHaveBeenCalledWith(JSON.stringify({ code: "boot_pairing_mailbox_started", operation: "cancel" }));
  expect(logs).toHaveBeenCalledWith(expect.stringContaining('"code":"boot_pairing_mailbox_ok","operation":"cancel"'));
  expect(JSON.stringify(logs.mock.calls)).not.toContain("boot_pairing_mailbox_failed");
  expect(JSON.stringify(logs.mock.calls)).not.toContain("pair_used");
  expect(JSON.stringify(logs.mock.calls)).not.toContain('"operation":"reserve"');
  await runInDurableObject(stub, (_instance, state) => {
    expect(state.storage.sql.exec("SELECT key FROM e2e_mailbox WHERE key='boot:route'").toArray()).toEqual([]);
    const pending = state.storage.sql.exec<{ value: string }>("SELECT value FROM e2e_mailbox WHERE key='boot:grant'").one();
    expect(JSON.parse(pending.value)).toMatchObject({ cancelled: true });
  });
  // Cancellation cannot release admission budgets early, but an unconsumed
  // grant must never become a permanent live-slot charge when it expires.
  await runInDurableObject(issuer, (_instance, state) => {
    expect(state.storage.kv.get("boot:allocations")).toEqual([
      expect.objectContaining({ binding: f.setup.binding, expires: f.setup.expires, consumed: false }),
    ]);
    expect(state.storage.kv.get("boot:debt")).toBeUndefined();
    expect(state.storage.kv.get("boot:consumed") ?? []).toEqual([]);
  });
  const clock = await pinRelayClock(owner, f.setup.expires + 1, [issuer]);
  try {
    await runDurableObjectAlarm(issuer);
    await runInDurableObject(issuer, (_instance, state) => {
      expect(state.storage.kv.get("boot:allocations")).toEqual([]);
      expect(state.storage.kv.get("boot:debt")).toBeUndefined();
      expect(state.storage.kv.get("boot:consumed") ?? []).toEqual([]);
    });
    await runInDurableObject(stub, (_instance, state) => {
      expect(state.storage.sql.exec("SELECT key FROM e2e_mailbox WHERE key='boot:route'").toArray()).toEqual([]);
    });
  } finally { await clock.restore(); }
});

test("Guest proof admissions return deleted slots across eight rolling-day cycles", async (ctx) => {
  const owner = captureRelayClockOwner(ctx);
  const device = await identity(), e = environment(), start = Date.now();
  const issuer = env.ABUSE_GUARD.getByName(`boot-device:${device.device.sign_key}`);
  for (let i = 0; i < 9; i++) {
    const f = await setupFixture(device), stub = env.GATEWAY_RELAY.getByName(f.setup.binding);
    const names = await deriveGuestNetworkNames(selectAbuseBucketKeys(e), f.ip);
    const clock = await pinRelayClock(owner, start + i * DAY, [issuer, stub, env.ABUSE_GUARD.getByName("guest-global:v1"), ...names.map(n => env.ABUSE_GUARD.getByName(n.name))]);
    try {
      f.setup.issued = Date.now(); f.setup.expires = Date.now() + 600000;
      f.body.setup_signature = await signature(f.phone.signing, "boot-setup", f.setup);
      const grant = await worker().fetch(await proofRequest(f), e);
      expect(grant.status).toBe(200);
      const issued = await grant.json() as { grant: string };
      const reserved = await worker().fetch(await proofRequest(f, "reserve", issued.grant), e);
      expect(reserved.status).toBe(200);
      await stub.deleteMailbox(); await stub.deleteMailbox();
      expect(await stub.getBindingMode()).toBe("e2e_v1");
      await runInDurableObject(issuer, (_instance, state) => {
        expect(state.storage.kv.get("boot:allocations")).toEqual([]);
        expect(state.storage.kv.get("boot:debt")).toBeUndefined();
      });
    } finally { await clock.restore(); }
  }
});

test.each(["forged", "url", "body", "method", "stale", "future", "oversize", "shape", "padding"])("rejects %s proof before binding storage and logs its code", async kind => {
  const f = await setupFixture(), changes: Record<string, unknown> = {};
  if (kind === "url") changes.url = "https://relay.test/e2e/v1?binding=gw-other";
  if (kind === "body") changes.body_sha256 = randomHex(32);
  if (kind === "method") changes.method = "GET";
  if (kind === "stale") changes.time = Date.now() - 60001;
  if (kind === "future") changes.time = Date.now() + 120000;
  if (kind === "shape") changes.extra = 1;
  const request = await proofRequest(f, "grant", undefined, changes);
  if (kind === "forged") {
    const proof = JSON.parse(atob(request.headers.get("x-unbound-boot-proof")!.replace(/-/g, "+").replace(/_/g, "/")));
    proof.signature = "00".repeat(64);
    request.headers.set("x-unbound-boot-proof", btoa(canonical(proof)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, ""));
  }
  if (kind === "oversize") request.headers.set("x-unbound-boot-proof", "a".repeat(4097));
  if (kind === "padding") request.headers.append("x-unbound-boot-proof", "=");
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const response = await worker().fetch(request, environment());
  expect(response.status).toBe(401); expect(await response.json()).toEqual({ error: "boot_proof_invalid" });
  expect(JSON.stringify(logs.mock.calls)).toContain('boot_proof_invalid');
  for (const privateValue of [f.admission.device.sign_key, request.headers.get("x-unbound-boot-proof")!, f.ip]) expect(JSON.stringify(logs.mock.calls)).not.toContain(privateValue);
  await noBinding(f);
});

test("proof binds exact body bytes and request method, accepts the 60-second boundary", async () => {
  const f = await setupFixture(), request = await proofRequest(f), body = new Uint8Array(await request.clone().arrayBuffer());
  expect((await verifyBootProof(request, body)).principal.key).toBe(f.admission.device.sign_key);
  const proof = JSON.parse(atob(request.headers.get("x-unbound-boot-proof")!.replace(/-/g, "+").replace(/_/g, "/")));
  expect((await verifyBootProof(request, body, proof.time + 60000)).principal.kind).toBe("device");
  await expect(verifyBootProof(request, body, proof.time + 60001)).rejects.toThrow("boot_proof_invalid");
  await expect(verifyBootProof(new Request(request.url, { headers: request.headers }), body)).rejects.toThrow("boot_proof_invalid");
  await expect(verifyBootProof(request, new TextEncoder().encode(new TextDecoder().decode(body) + " "))).rejects.toThrow("boot_proof_invalid");
});

test("replayed nonce survives eviction, fails with logged code and creates no new binding storage", async () => {
  const f = await setupFixture(), request = await proofRequest(f), e = environment();
  expect((await worker().fetch(request.clone(), e)).status).toBe(200);
  await evictDurableObject(env.ABUSE_GUARD.getByName(`boot-device:${f.admission.device.sign_key}`));
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const denied = await worker().fetch(request.clone(), e);
  expect(denied.status).toBe(409); expect(await denied.json()).toEqual({ error: "boot_proof_replayed" });
  expect(JSON.stringify(logs.mock.calls)).toContain("boot_proof_replayed");
});

test("per-device pending/daily limits are independent of network and preserve eight live slots", async () => {
  const device = await identity(), first = await setupFixture(device), second = await setupFixture(device), third = await setupFixture(device), e = environment();
  const one = await worker().fetch(await proofRequest(first), e), two = await worker().fetch(await proofRequest(second), e);
  expect(one.status).toBe(200); expect(two.status).toBe(200);
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const denied = await worker().fetch(await proofRequest(third), e);
  expect(denied.status).toBe(429); expect(await denied.json()).toEqual({ error: "guest_quota_device" });
  expect(JSON.stringify(logs.mock.calls)).toContain("guest_quota_device"); await noBinding(third);
  const issued = await one.json() as { grant: string };
  expect((await worker().fetch(await proofRequest(first, "reserve", issued.grant), e)).status).toBe(200);
  const thirdGrant = await worker().fetch(await proofRequest(third), e);
  expect(thirdGrant.status).toBe(200);
  const secondIssued = await two.json() as { grant: string }, thirdIssued = await thirdGrant.json() as { grant: string };
  expect((await worker().fetch(await proofRequest(second, "reserve", secondIssued.grant), e)).status).toBe(200);
  expect((await worker().fetch(await proofRequest(third, "reserve", thirdIssued.grant), e)).status).toBe(200);
  const fourth = await setupFixture(device);
  expect(await (await worker().fetch(await proofRequest(fourth), e)).json()).toEqual({ error: "guest_quota_device" });
  let now = Date.now(); const store = new MemoryMailboxStorage(), grants = new BootAllocationGrants(store, () => now);
  for (let i = 0; i < 8; i++) {
    const scope = { principal: { kind: "device" as const, key: device.device.sign_key }, binding: `gw-${i}`, setup_hash: randomHex(32), expires: now + 600000 };
    const grant = grants.mint(scope); await grants.consume(scope, grant.grant); now += DAY;
    grants.compact();
  }
  expect(store.get("boot:debt")).toBeUndefined();
  expect(store.get<unknown[]>("boot:consumed")).toHaveLength(8); expect(store.get("boot:allocations")).toEqual([]);
  expect(() => grants.mint({ principal: { kind: "device", key: device.device.sign_key }, binding: "gw-ninth", setup_hash: randomHex(32), expires: now + 600000 })).toThrow("guest_quota_device");
});

test("network budgets enforce exact-IP hour and rolling day limits", () => {
  let now = Date.now(); const budget = new BootCreationBudget(new MemoryMailboxStorage(), () => now);
  for (let batch = 0; batch < 3; batch++) { for (let i = 0; i < 6; i++) budget.network(`${batch}:${i}`, false); expect(() => budget.network(`denied:${batch}`, false)).toThrow("guest_quota_network"); now += 3600000; }
  budget.network("18", false); budget.network("19", false); expect(() => budget.network("20", false)).toThrow("guest_quota_network");
  now += DAY; expect(() => budget.network("new-day", false)).not.toThrow();
});

test("IPv6 aliases share exact buckets, distinct addresses share /64 budgets, domains and rotation retain daily debt", async () => {
  const current = "current-synthetic-abuse-key-xxxxxxxxxxxx", previous = "previous-synthetic-abuse-key-xxxxxxxxxxx", cutover = Math.floor(Date.now() / 1000);
  const e = { RELAY_ABUSE_KEY: current, RELAY_ABUSE_PREVIOUS_KEY: previous, RELAY_ABUSE_CUTOVER_AT: String(cutover) };
  const alias = await deriveGuestNetworkNames(selectAbuseBucketKeys(e), "2001:0db8:0:1::1");
  expect(await deriveGuestNetworkNames(selectAbuseBucketKeys(e), "2001:db8:0:1:0:0:0:1")).toEqual(alias);
  const other = await deriveGuestNetworkNames(selectAbuseBucketKeys(e), "2001:db8:0:1::2");
  expect(other.filter(n => n.prefix)).toEqual(alias.filter(n => n.prefix));
  expect(other.filter(n => !n.prefix)).not.toEqual(alias.filter(n => !n.prefix));
  expect(new Set(alias.map(n => n.name)).size).toBe(4);
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  for (let i = 0; i < 12; i++) expect((await env.ABUSE_GUARD.getByName(alias[1]!.name).guestNetworkPermit(alias[1]!.name, randomHex(32), true)).ok).toBe(true);
  expect(await env.ABUSE_GUARD.getByName(other[1]!.name).guestNetworkPermit(other[1]!.name, randomHex(32), true)).toMatchObject({ ok: false, code: "guest_quota_network" });
  expect(JSON.stringify(logs.mock.calls)).toContain("guest_quota_network");
  const clock = vi.spyOn(Date, "now").mockReturnValue((cutover + 7200) * 1000);
  expect(await deriveGuestNetworkNames(selectAbuseBucketKeys(e), "2001:db8:0:1::1")).toEqual(alias);
  clock.mockReturnValue((cutover + 86400) * 1000);
  expect(await deriveGuestNetworkNames(selectAbuseBucketKeys(e), "2001:db8:0:1::1")).toEqual(alias.slice(2));
});

test("/64 rolling day limit persists after each hourly window", () => {
  let now = Date.now(); const budget = new BootCreationBudget(new MemoryMailboxStorage(), () => now);
  for (let batch = 0; batch < 3; batch++) { for (let i = 0; i < 12; i++) budget.network(`${batch}:${i}`, true); now += 3600000; }
  for (let i = 0; i < 4; i++) budget.network(`last:${i}`, true);
  expect(() => budget.network("over", true)).toThrow("guest_quota_network");
});

test("global daily ceiling is atomic across concurrent RPCs, evictions deduplicate 80/95/100 alerts", async (ctx) => {
  const owner = captureRelayClockOwner(ctx);
  const stub = env.ABUSE_GUARD.getByName("guest-global:v1"), logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const operations = Array.from({ length: 1001 }, () => randomHex(32));
  const at = Math.floor(Date.now() / DAY) * DAY + DAY / 2;
  const clock = await pinRelayClock(owner, at, [stub]);
  try {
    // Establish yesterday-independent usage below every alert in one fixture
    // commit. The 1,001 concurrent RPCs replay 799 receipts and race 202 new
    // operations across all three thresholds and the exact daily ceiling.
    // This avoids timing 1,000 separate disk commits on the shared CI host.
    await runInDurableObject(stub, (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      store.transaction(() => {
        const budget = new BootCreationBudget(store);
        for (const operation of operations.slice(0, 799)) budget.global(operation);
      });
      expect(store.get(`guest:day:${Math.floor(at / DAY)}`)).toBe(799);
    });
    const results = await Promise.all(operations.map(operation => stub.guestGlobalPermit(operation)));
    expect(results.filter(r => r.ok)).toHaveLength(1000);
    expect(results.filter(r => !r.ok)).toEqual([{ ok: false, code: "guest_quota_global", status: 429 }]);
    await evictDurableObject(stub);
    expect(await stub.guestGlobalPermit(randomHex(32))).toMatchObject({ ok: false, code: "guest_quota_global" });
    const events = logs.mock.calls.map(c => JSON.parse(String(c[0]))).filter(r => r.code === "cloud.guest_admission.alert");
    expect(events.map(e => [e.errorCode, e.count])).toEqual([["guest_global_80", 800], ["guest_global_95", 950], ["guest_global_100", 1000]]);
    expect(JSON.stringify(logs.mock.calls)).toContain("guest_quota_global");
  } finally { await clock.restore(); }
});

test("UTC rollover preserves operation receipts and never recharges a lost reply", () => {
  let now = Math.floor(Date.now() / DAY) * DAY + DAY - 1;
  const store = new MemoryMailboxStorage(), budget = new BootCreationBudget(store, () => now);
  budget.global("lost-reply");
  for (let i = 1; i < 1000; i++) budget.global(String(i));
  expect(() => budget.global("refused")).toThrow("guest_quota_global");
  now += 2;
  const reopened = new BootCreationBudget(store, () => now);
  reopened.global("lost-reply");
  expect(store.get(`guest:day:${Math.floor(now / DAY)}`)).toBeUndefined();
  for (let i = 0; i < 1000; i++) reopened.global(`new:${i}`);
  expect(() => reopened.global("refused-today")).toThrow("guest_quota_global");
  const network = new BootCreationBudget(new MemoryMailboxStorage(), () => now);
  network.network("lost", false);
  network.network("lost", false);
  for (let i = 0; i < 5; i++) network.network(`other:${i}`, false);
  expect(() => network.network("over", false)).toThrow("guest_quota_network");
});

test("alarm bounds cleanup, continues overdue work, compacts consumed credentials and preserves live slots", async (ctx) => {
  const owner = captureRelayClockOwner(ctx);
  const key = randomHex(32), stub = env.ABUSE_GUARD.getByName(`boot-device:${key}`);
  const clock = await pinRelayClock(owner, Date.now() + DAY, [stub]);
  try {
    await runInDurableObject(stub, (_instance, state) => {
      state.storage.sql.exec("CREATE TABLE IF NOT EXISTS e2e_mailbox (key TEXT PRIMARY KEY, value TEXT NOT NULL, expires INTEGER)");
      for (let i = 0; i < 300; i++) state.storage.sql.exec("INSERT INTO e2e_mailbox VALUES(?, 'true', ?)", `guest:nonce:${i}`, Date.now() - 1);
      state.storage.kv.put("boot:allocations", [{ principal: { kind: "device", key }, binding: "gw-expired", setup_hash: randomHex(32), expires: Date.now() - 1, grant: randomHex(32), candidate_token: randomHex(32), consumed: true }]);
      return state.storage.setAlarm(Date.now() + 1);
    });
    const logs = vi.spyOn(console, "log").mockImplementation(() => {});
    for (const remaining of [182, 64, 0]) {
      await runDurableObjectAlarm(stub);
      await runInDurableObject(stub, async (_instance, state) => {
        expect(state.storage.sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM e2e_mailbox").one().n).toBe(remaining);
        expect(state.storage.kv.get("boot:debt")).toBeUndefined();
        expect(state.storage.kv.get("boot:consumed")).toEqual([{ principal: { kind: "device", key }, binding: "gw-expired", retired: false }]);
        expect(state.storage.kv.get("boot:allocations")).toEqual([]);
        expect(await state.storage.getAlarm()).toEqual(remaining ? expect.any(Number) : null);
      });
    }
    expect(JSON.stringify(logs.mock.calls)).toContain("cloud.guest_cleanup.ok");
  } finally { await clock.restore(); }
});

test.each(["off", "on"])("account and service-grant boot admission remain available with Guest mode %s", async mode => {
  for (const kind of ["account", "service"]) {
    const f = await setupFixture(), stub = env.GATEWAY_RELAY.getByName(f.setup.binding);
    const account = crypto.randomUUID(), session = crypto.randomUUID();
    const bearer = `Bearer synthetic.${btoa(JSON.stringify({ sub: account, session_id: session }))}.fixture`;
    const grant = paidCloudGrant();
    grant.device_key = encode64(Uint8Array.from(f.admission.device.sign_key.match(/../g)!, byte => parseInt(byte, 16)));
    const token = await signCloudGrant(grant);
    await runInDurableObject(stub, instance => {
      Reflect.set(instance, "env", Object.assign({}, Reflect.get(instance, "env"), { GUEST_ADMISSION_MODE: mode, CLOUD_GRANT_PUBLIC_KEYS: JSON.stringify({ "test-v1": grantVector.publicKey }), UNBOUND_SUPABASE_SECRET_KEY: "synthetic-authority" }));
    });
    const auth = vi.spyOn(globalThis, "fetch").mockImplementation(async input => String(input).includes("/auth/v1/user")
      ? Response.json({ id: account })
      : accountAuthorityRpc(new URL(String(input)).pathname) ? Response.json(true)
      : Response.json([{ revoked: false, cloud_members: { id: grant.member_id, family_id: grant.family_id, revoked: false, cloud_subscriptions: { id: grant.family_id, grant_version: grant.grant_version, plan: grant.plan, paid_until: grant.paid_until, revoked_at: 0 } } }]));
    try {
      let issued: { grant: string } | undefined;
      for (const operation of ["grant", "reserve"]) {
        const request = await proofRequest(f, operation, issued?.grant);
        request.headers.set("x-unbound-boot-proof", "invalid-but-account-and-service-paths-ignore-it");
        if (kind === "account") request.headers.set("authorization", bearer);
        else {
          request.headers.set("x-unbound-service-grant", token);
          const proof = { key: grant.device_key, issued: Math.floor(Date.now() / 1000), nonce: randomHex(32) };
          const bytes = relayGrantProofBytes(`POST ${request.url}`, token, proof);
          request.headers.set("x-unbound-service-proof", JSON.stringify({ ...proof, signature: encode64(new Uint8Array(await crypto.subtle.sign("Ed25519", f.admission.signing, bytes))) }));
        }
        const result = await worker().fetch(request, environment(mode));
        expect(result.status).toBe(200);
        if (operation === "grant") issued = await result.json() as { grant: string };
        else expect(await result.json()).toEqual({ type: "reserved" });
      }
    } finally { auth.mockRestore(); }
  }
});

test("network refusal is logged and never constructs binding storage", async () => {
  const f = await setupFixture(), e = environment(), ip = "203.0.113.73";
  const networks = await deriveGuestNetworkNames(selectAbuseBucketKeys(e), ip), network = networks[0]!;
  for (let i = 0; i < 6; i++) expect((await e.ABUSE_GUARD.getByName(network.name).guestNetworkPermit(network.name, randomHex(32), false)).ok).toBe(true);
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const denied = await worker().fetch(await proofRequest(f, "grant", undefined, {}, ip), e);
  expect(denied.status).toBe(429); expect(await denied.json()).toEqual({ error: "guest_quota_network" });
  expect(JSON.stringify(logs.mock.calls)).toContain("guest_quota_network"); expect(JSON.stringify(logs.mock.calls)).not.toContain(ip);
  await noBinding(f);
  await runInDurableObject(env.ABUSE_GUARD.getByName(`boot-device:${f.admission.device.sign_key}`), (_instance, state) => expect(state.storage.kv.get("boot:allocations") ?? []).toEqual([]));
});

test("global refusal is logged before binding storage", async () => {
  const f = await setupFixture(), stub = env.ABUSE_GUARD.getByName("guest-global:v1");
  await runInDurableObject(stub, (_instance, state) => {
    state.storage.sql.exec("CREATE TABLE IF NOT EXISTS e2e_mailbox (key TEXT PRIMARY KEY, value TEXT NOT NULL, expires INTEGER)");
    state.storage.sql.exec("INSERT OR REPLACE INTO e2e_mailbox VALUES(?, '1000', ?)", `guest:day:${Math.floor(Date.now() / DAY)}`, Date.now() + DAY);
  });
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const denied = await worker().fetch(await proofRequest(f), environment());
  expect(denied.status).toBe(429); expect(await denied.json()).toEqual({ error: "guest_quota_global" });
  expect(JSON.stringify(logs.mock.calls)).toContain("guest_quota_global"); await noBinding(f);
  await runInDurableObject(env.ABUSE_GUARD.getByName(`boot-device:${f.admission.device.sign_key}`), (_instance, state) => expect(state.storage.kv.get("boot:allocations") ?? []).toEqual([]));
});

test("lost network RPC reply retains charge and retry reuses its durable operation", async () => {
  const f = await setupFixture(), e = environment(), ip = "203.0.113.99";
  const name = (await deriveGuestNetworkNames(selectAbuseBucketKeys(e), ip))[0]!.name;
  const actual = e.ABUSE_GUARD.getByName(name);
  const original = e.ABUSE_GUARD.getByName.bind(e.ABUSE_GUARD);
  const calls: string[] = [];
  let lost = false;
  const get = vi.spyOn(e.ABUSE_GUARD, "getByName").mockImplementation((target, options) => {
    if (target !== name) return original(target, options);
    return new Proxy(actual, { get(object, field) {
      if (field === "guestNetworkPermit") return async (bucket: string, operation: string, prefix: boolean) => {
        calls.push(operation);
        const charged = await object.guestNetworkPermit(bucket, operation, prefix);
        if (!lost) { lost = true; throw new Error("synthetic_lost_reply"); }
        return charged;
      };
      return Reflect.get(object, field);
    } });
  });
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  try {
    const failed = await worker().fetch(await proofRequest(f, "grant", undefined, {}, ip), e);
    expect(failed.status).toBe(503); expect(await failed.json()).toEqual({ error: "temporarily_unavailable" }); await noBinding(f);
    expect((await worker().fetch(await proofRequest(f, "grant", undefined, {}, ip), e)).status).toBe(200);
    expect(calls).toHaveLength(2); expect(calls[0]).toBe(calls[1]);
    await runInDurableObject(actual, (_instance, state) => expect(state.storage.sql.exec("SELECT key FROM e2e_mailbox WHERE key LIKE 'guest:network:%'").toArray()).toHaveLength(1));
    expect(JSON.stringify(logs.mock.calls)).toContain("temporarily_unavailable");
  } finally { get.mockRestore(); }
});

test("nonce retention is bounded and expired entries are reclaimed", async () => {
  const principal = { kind: "device" as const, key: randomHex(32) }, stub = env.ABUSE_GUARD.getByName(`boot-device:${principal.key}`);
  const nonce = randomHex(16), acceptedAt = Date.now();
  expect(await stub.guestNonce(principal, nonce)).toEqual({ ok: true, accepted: true });
  await runInDurableObject(stub, (_instance, state) => {
    const receipt = state.storage.sql.exec<{ expires: number; value: string }>("SELECT expires,value FROM e2e_mailbox WHERE key=?", `guest:nonce:${nonce}`).one();
    expect(receipt.expires).toBeGreaterThanOrEqual(acceptedAt + 120000);
    expect(receipt.expires).toBeLessThanOrEqual(Date.now() + 120000);
    expect(JSON.parse(receipt.value)).toBe(receipt.expires);
  });
  expect(await stub.guestNonce(principal, nonce)).toEqual({ ok: true, accepted: false });
  for (let i = 1; i < 128; i++) expect(await stub.guestNonce(principal, randomHex(16))).toEqual({ ok: true, accepted: true });
  expect(await stub.guestNonce(principal, randomHex(16))).toEqual({ ok: false, code: "boot_proof_invalid", status: 401 });
  await runInDurableObject(stub, (_instance, state) => {
    state.storage.sql.exec("UPDATE e2e_mailbox SET expires=?, value=? WHERE key LIKE 'guest:nonce:%'", Date.now() - 1, String(Date.now() - 1));
  });
  expect(await stub.guestNonce(principal, nonce)).toEqual({ ok: true, accepted: true });
});

test("delayed alarm cleanup cannot hide live network charges behind stale receipts", async () => {
  const name = `guest-network:${randomHex(32)}`, stub = env.ABUSE_GUARD.getByName(name);
  await runInDurableObject(stub, (_instance, state) => {
    state.storage.sql.exec("CREATE TABLE IF NOT EXISTS e2e_mailbox (key TEXT PRIMARY KEY, value TEXT NOT NULL, expires INTEGER)");
    for (let i = 0; i < 150; i++) state.storage.sql.exec("INSERT INTO e2e_mailbox VALUES(?, ?, ?)", `guest:network:000-${i}`, String(Date.now() - DAY - 1), Date.now() - 1);
  });
  for (let i = 0; i < 6; i++) expect((await stub.guestNetworkPermit(name, randomHex(32), false)).ok).toBe(true);
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  expect(await stub.guestNetworkPermit(name, randomHex(32), false)).toEqual({ ok: false, code: "guest_quota_network", status: 429 });
  expect(JSON.stringify(logs.mock.calls)).toContain("guest_quota_network");
});

test("device and setup substitution cannot reuse an admitted grant", async () => {
  const f = await setupFixture(), first = await worker().fetch(await proofRequest(f), environment());
  expect(first.status).toBe(200);
  const issued = await first.json() as { grant: string };
  const impostor = { ...f, admission: await identity() };
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const denied = await worker().fetch(await proofRequest(impostor, "reserve", issued.grant), environment());
  expect(denied.status).toBe(401); expect(await denied.json()).toEqual({ error: "unauthenticated" });
  expect(JSON.stringify(logs.mock.calls)).toContain("unauthenticated");
});

test("Guest reserve can recover a lost directory-pin reply without another permit or allocation", async () => {
  const f = await setupFixture(), e = environment();
  const issued = await (await worker().fetch(await proofRequest(f), e)).json() as { grant: string };
  const stub = env.GATEWAY_RELAY.getByName(f.setup.binding);
  await runInDurableObject(stub, instance => {
    const environment = Reflect.get(instance, "env") as Env;
    const original = environment.GATEWAY_DIRECTORY.getByName.bind(environment.GATEWAY_DIRECTORY);
    let lost = false;
    const get = vi.spyOn(environment.GATEWAY_DIRECTORY, "getByName").mockImplementation((name, options) => {
      const actual = original(name, options);
      return new Proxy(actual, { get(object, key) {
        if (key === "pinMailboxMode") return async (binding: string) => {
          const pinned = await object.pinMailboxMode(binding);
          if (!lost) { lost = true; throw new Error("synthetic_lost_pin_reply"); }
          return pinned;
        };
        return Reflect.get(object, key);
      } });
    });
    // Restore the injected method at the end of the enclosing test via vi.
    expect(get).toBeDefined();
  });
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const first = await worker().fetch(await proofRequest(f, "reserve", issued.grant), e);
  expect(first.status).toBe(503); expect(await first.json()).toEqual({ error: "temporarily_unavailable" });
  await runInDurableObject(env.ABUSE_GUARD.getByName(`boot-device:${f.admission.device.sign_key}`), (_instance, state) => {
    expect(state.storage.kv.get<{ consumed: boolean }[]>("boot:allocations")![0]!.consumed).toBe(false);
  });
  expect(await env.GATEWAY_DIRECTORY.getByName(f.setup.binding).getBindingMode(f.setup.binding)).toBe("e2e_v1");
  expect(await stub.getBindingMode()).toBe("legacy");
  expect((await worker().fetch(await proofRequest(f, "reserve", issued.grant), e)).status).toBe(200);
  await runInDurableObject(env.ABUSE_GUARD.getByName(`boot-device:${f.admission.device.sign_key}`), (_instance, state) => {
    expect(state.storage.kv.get<unknown[]>("boot:allocations")).toHaveLength(1);
    expect(state.storage.sql.exec("SELECT key FROM e2e_mailbox WHERE key LIKE 'guest:device:%'").toArray()).toHaveLength(1);
  });
  expect(JSON.stringify(logs.mock.calls)).toContain("boot_pairing_admission_failed");
});

test("abuse-key rotation cannot reset a rolling daily network allowance after the one-hour ingress overlap", async () => {
  const cutover = Math.floor(Date.now() / 1000) - 7200;
  const config = { ...environment(), RELAY_ABUSE_KEY: "rotation-current-xxxxxxxxxxxxxxxxxxxx", RELAY_ABUSE_PREVIOUS_KEY: "rotation-previous-xxxxxxxxxxxxxxxxxxx", RELAY_ABUSE_CUTOVER_AT: String(cutover) };
  const names = await deriveGuestNetworkNames(selectAbuseBucketKeys(config), "203.0.113.123");
  expect(names).toHaveLength(2);
  const previous = names[0]!;
  await runInDurableObject(env.ABUSE_GUARD.getByName(previous.name), (_instance, state) => {
    state.storage.sql.exec("CREATE TABLE IF NOT EXISTS e2e_mailbox (key TEXT PRIMARY KEY, value TEXT NOT NULL, expires INTEGER)");
    for (let i = 0; i < 20; i++) state.storage.sql.exec("INSERT INTO e2e_mailbox VALUES(?, ?, ?)", `guest:network:${i}`, String(Date.now() - 7200000), Date.now() + DAY - 7200000);
  });
  const f = await setupFixture(), logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const result = await worker().fetch(await proofRequest(f, "grant", undefined, {}, "203.0.113.123"), config);
  expect(result.status).toBe(429); expect(await result.json()).toEqual({ error: "guest_quota_network" }); await noBinding(f);
  expect(JSON.stringify(logs.mock.calls)).toContain("guest_quota_network");
});

test("concurrent retries of one global operation survive eviction with exactly one daily charge", async () => {
  const stub = env.ABUSE_GUARD.getByName("guest-global:v1"), operation = randomHex(32);
  expect((await Promise.all(Array.from({ length: 16 }, () => stub.guestGlobalPermit(operation)))).every(result => result.ok)).toBe(true);
  await evictDurableObject(stub);
  expect((await stub.guestGlobalPermit(operation)).ok).toBe(true);
  await runInDurableObject(stub, (_instance, state) => {
    const row = state.storage.sql.exec<{ value: string }>("SELECT value FROM e2e_mailbox WHERE key=?", `guest:day:${Math.floor(Date.now() / DAY)}`).one();
    expect(JSON.parse(row.value)).toBe(1);
    expect(state.storage.sql.exec("SELECT key FROM e2e_mailbox WHERE key LIKE 'guest:global:%'").toArray()).toHaveLength(1);
  });
});


test("a rolled-back global charge emits no alert; retry commits and emits once", () => {
  const store = new MemoryMailboxStorage(), day = Math.floor(Date.now() / DAY);
  store.put(`guest:day:${day}`, 799);
  let fail = true;
  const budget = new BootCreationBudget({
    get: key => store.get(key), put: (key, value, expires) => store.put(key, value, expires), scan: (prefix, limit) => store.scan(prefix, limit),
    transaction: work => store.transaction(() => { const result = work(); if (fail) throw new Error("synthetic_commit_failure"); return result; }),
  });
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  expect(() => budget.global("retry")).toThrow("synthetic_commit_failure");
  expect(logs).not.toHaveBeenCalled(); expect(store.get(`guest:day:${day}`)).toBe(799);
  fail = false;
  budget.global("retry"); budget.global("retry");
  expect(logs).toHaveBeenCalledTimes(1);
  expect(String(logs.mock.calls[0]![0])).toContain('"errorCode":"guest_global_80"');
});
