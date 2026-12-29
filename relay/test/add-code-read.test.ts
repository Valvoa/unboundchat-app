// SPDX-License-Identifier: MIT
import { env, SELF, runInDurableObject, evictDurableObject, runDurableObjectAlarm } from "cloudflare:test";
import { afterEach, expect, it, vi } from "vitest";
import { AddCodeReadMailbox } from "../src/mailbox/add-code-read";
import { addCodeObjectName } from "../src/mailbox/add-code";
import { MemoryMailboxStorage, SqlMailboxStorage } from "../src/mailbox/storage";
import { MailboxTransport } from "../src/mailbox/transport";
import { createRelayWorker } from "../src/index";
import { C, canonical, digest, hex, randomHex, utf8, type AuthChallenge } from "../src/mailbox/wire";
import type { Session } from "../src/mailbox/auth";
import { fixture, identity, signature, type Identity } from "./mailbox-fixture";
import { SocketDriver } from "./helpers";
import { setCloudMode } from "./cloud-mode-fixture";

afterEach(() => vi.restoreAllMocks());
async function signed<T>(who: Identity, label: string, body: T) {
  const prefix = utf8(`UnboundChat/trusted_add_code_v1/r6/${label}\0`), encoded = C(body);
  const bytes = new Uint8Array(prefix.length + encoded.length); bytes.set(prefix); bytes.set(encoded, prefix.length);
  return { body, signature: hex(new Uint8Array(await crypto.subtle.sign("Ed25519", who.signing, bytes))) };
}
function response(request_id: string, terminal = false) {
  return { type: terminal ? "add_terminal_result" : "add_code_status_result", request_id, enc: randomHex(32), ciphertext: "ac".repeat(65552) };
}
async function setup() {
  const f = await fixture(), joiner = await identity(), outsider = await identity();
  f.a.device.admin = true;
  let now = Date.now();
  const store = new MemoryMailboxStorage(), reads = new AddCodeReadMailbox(store, () => now);
  const listHash = await digest(C(f.list));
  const session = (who: Identity): Session => ({ id: randomHex(16), connection: randomHex(16), origin: "https://relay.test", subject: who.device.id, endpoint: who.device.id, binding: f.binding, provider: "device-key", epoch: 1, listHash, expires: now + 3600000 });
  const member = (frame: unknown, who = f.connector) => reads.member(frame, session(who), f.list, () => {}, "member-ip");
  const route = { pair_id: randomHex(16), offer_hash: randomHex(32), issued: now, expires: now + 600000, requester: f.a.device, joiner: joiner.device, transcript_hash: randomHex(32) };
  const plan = { plan_id: randomHex(16), pair_id: route.pair_id, offer_hash: route.offer_hash, plan_binding_hash: randomHex(32), predecessor_epoch: 1, predecessor_hash: listHash, survivors: f.list.body.devices.map(device => ({ device, proposal_key: null as string | null })) };
  await member({ type: "add_code_status_register", route });
  const join = async (changes = {}, who = joiner) => ({ type: "add_code_join_status", request: await signed(who, "join-status", { extension: "trusted_add_code_v1", revision: 6, binding: f.binding, pair_id: route.pair_id, offer_hash: route.offer_hash, transcript_hash: route.transcript_hash, device_id: joiner.device.id, request_id: randomHex(16), ...changes }) });
  const evidence = async (changes = {}, who = f.b) => ({ type: "add_terminal_fetch", request: await signed(who, "survivor-evidence-request", { extension: "trusted_add_code_v1", revision: 6, binding: f.binding, pair_id: plan.pair_id, offer_hash: plan.offer_hash, plan_id: plan.plan_id, plan_binding_hash: plan.plan_binding_hash, predecessor_epoch: plan.predecessor_epoch, predecessor_hash: plan.predecessor_hash, device_id: f.b.device.id, request_id: randomHex(16), recipient: "predecessor", ...changes }) });
  const aRequest = () => ({ type: "add_code_status_fetch", pair_id: route.pair_id, offer_hash: route.offer_hash, request_id: randomHex(16) });
  function advance(ms: number) { now += ms; for (const key of store.expired(now, 4096)) store.delete(key); }
  return { ...f, joiner, outsider, reads, store, member, route, plan, join, evidence, aRequest, advance, session };
}
function capture() { return vi.spyOn(console, "log").mockImplementation(() => {}); }
async function rejection(work: Promise<unknown>, errorCode: string, logs: ReturnType<typeof capture>) {
  const before = logs.mock.calls.length;
  await expect(work).rejects.toMatchObject({ code: errorCode });
  expect(logs.mock.calls.slice(before - 1).some(([line]) => JSON.parse(String(line)).code === "add_code.read.failed" && JSON.parse(String(line)).errorCode === errorCode)).toBe(true);
}

it("queues A and B status before commit, caches lost replies, and fetches a new opaque committed result after expiry", async () => {
  const f = await setup();
  const a = f.aRequest(), b = await f.join();
  expect(await f.member(a, f.a)).toEqual({ type: "add_code_read_pending", request_id: a.request_id });
  expect(await f.reads.request(b, f.binding, "ip")).toEqual({ type: "add_code_read_pending", request_id: b.request.body.request_id });
  const polled = await f.member({ type: "add_code_read_poll", limit: 8 });
  expect(polled).toMatchObject({ type: "add_code_read_requests", requests: expect.arrayContaining([{ kind: "a_status", endpoint: f.a.device.id, request: a }, { kind: "join_status", endpoint: f.joiner.device.id, request: b }]) });
  const beforeCommit = response(b.request.body.request_id);
  await f.member({ type: "add_code_read_result", request_id: b.request.body.request_id, response: beforeCommit });
  // Simulate the client losing its first reply and reconnecting.
  expect(await new AddCodeReadMailbox(f.store).request(b, f.binding, "other-ip")).toEqual(beforeCommit);
  expect(await f.reads.request(b, f.binding, "ip")).toEqual(beforeCommit);
  f.advance(600001);
  const afterExpiry = await f.join(), aAfter = f.aRequest();
  await f.reads.request(afterExpiry, f.binding, "ip"); await f.member(aAfter, f.a);
  const committed = response(afterExpiry.request.body.request_id), aCommitted = response(aAfter.request_id);
  await f.member({ type: "add_code_read_result", request_id: afterExpiry.request.body.request_id, response: committed });
  await f.member({ type: "add_code_read_result", request_id: aAfter.request_id, response: aCommitted });
  expect(await f.reads.request(afterExpiry, f.binding, "ip")).toEqual(committed);
  expect(await f.member(aAfter, f.a)).toEqual(aCommitted);
  expect(f.store.get("adc-read:status:" + f.route.pair_id)).toEqual(f.route);
  expect(f.store.scan("pair:", 1)).toEqual([]); expect(f.store.scan("envelope:", 1)).toEqual([]);
});

it("verifies saved B keys and exact offer/TH, restricts A to its original current endpoint, and logs failures without canaries", async () => {
  const logs = capture(), f = await setup();
  for (const [changes, who] of [[{}, f.outsider], [{ offer_hash: randomHex(32) }, f.joiner], [{ transcript_hash: randomHex(32) }, f.joiner], [{ device_id: f.outsider.device.id }, f.outsider]] as const) {
    await rejection(f.reads.request(await f.join(changes, who), f.binding, randomHex(8)), "unavailable", logs);
  }
  await rejection(f.member(f.aRequest(), f.b), "unavailable", logs);
  await rejection(f.member({ type: "add_code_read_poll", limit: 1 }, f.a), "forbidden", logs);
  const nullTH = await f.join({ transcript_hash: null });
  expect(await f.reads.request(nullTH, f.binding, "ip")).toMatchObject({ type: "add_code_read_pending" });
  await rejection(f.reads.request({ type: "add_code_join_status", request: { body: "BODY_CANARY", signature: "KEY_CANARY" } }, f.binding, "IP_CANARY"), "invalid_shape", logs);
  const output = JSON.stringify(logs.mock.calls);
  for (const canary of ["BODY_CANARY", "KEY_CANARY", "IP_CANARY", f.route.offer_hash, f.route.transcript_hash, f.joiner.device.sign_key, f.joiner.device.enc_key]) expect(output).not.toContain(canary);
});

it("retains exact survivor authorization beyond grace and current membership, accepts only saved proposal slots", async () => {
  const logs = capture(), f = await setup();
  await f.member({ type: "add_code_plan_register", route: f.plan });
  f.advance(1200001);
  const req = await f.evidence();
  // No registry, App stream or current-list lookup is needed by this channel.
  expect(await f.reads.request(req, f.binding, "ip")).toMatchObject({ type: "add_code_read_pending" });
  const result = response(req.request.body.request_id, true);
  await f.member({ type: "add_code_read_result", request_id: req.request.body.request_id, response: result });
  expect(await f.reads.request(req, f.binding, "ip")).toEqual(result);
  f.advance(61000);
  await rejection(f.reads.request(await f.evidence({ recipient: "proposal" }), f.binding, "ip"), "unavailable", logs);
  const proposal = randomHex(32); f.plan.survivors.find(s => s.device.id === f.b.device.id)!.proposal_key = proposal;
  await f.member({ type: "add_code_plan_register", route: f.plan });
  expect(await f.reads.request(await f.evidence({ recipient: "proposal" }), f.binding, "ip")).toMatchObject({ type: "add_code_read_pending" });
  const changed = structuredClone(f.plan); changed.survivors.find(s => s.device.id === f.b.device.id)!.proposal_key = randomHex(32);
  await rejection(f.member({ type: "add_code_plan_register", route: changed }), "idempotency_conflict", logs);
});

it("returns the same generic unavailable for unknown, unauthorized, B and every mismatched plan association", async () => {
  const logs = capture(), f = await setup();
  await f.member({ type: "add_code_plan_register", route: f.plan });
  const cases = [{ plan_id: randomHex(16) }, { pair_id: randomHex(16) }, { offer_hash: randomHex(32) }, { plan_binding_hash: randomHex(32) }, { predecessor_epoch: 2 }, { predecessor_hash: randomHex(32) }, { binding: "gw-other" }];
  for (const change of cases) { f.advance(61000); await rejection(f.reads.request(await f.evidence(change), f.binding, "ip"), "unavailable", logs); }
  f.advance(61000);
  await rejection(f.reads.request(await f.evidence({}, f.outsider), f.binding, "ip"), "unavailable", logs);
  await rejection(f.reads.request(await f.evidence({ device_id: f.joiner.device.id }, f.joiner), f.binding, "ip"), "unavailable", logs);
  const extraKey = await f.evidence();
  await rejection(f.reads.request({ ...extraKey, request: { ...extraKey.request, enc_key: "REPLACEMENT_KEY_CANARY" } }, f.binding, "ip"), "invalid_shape", logs);
  expect(JSON.stringify(logs.mock.calls)).not.toContain("REPLACEMENT_KEY_CANARY");
});

it("bounds grace and response retention without extending the offer and preserves lifetime plan slots", async () => {
  const logs = capture(), f = await setup();
  await f.member({ type: "add_code_plan_register", route: f.plan });
  const b = await f.join(); await f.reads.request(b, f.binding, "ip");
  const result = response(b.request.body.request_id); await f.member({ type: "add_code_read_result", request_id: b.request.body.request_id, response: result });
  f.advance(60000);
  expect(f.store.scan("adc-read:job:", 64)).toEqual([]);
  await rejection(f.member({ type: "add_code_read_result", request_id: b.request.body.request_id, response: result }), "unavailable", logs);
  await rejection(f.member({ type: "add_code_status_register", route: { ...f.route, expires: f.route.expires + 1 } }), "idempotency_conflict", logs);
  f.advance(1140000);
  await rejection(f.reads.request(await f.join(), f.binding, "ip"), "unavailable", logs);
  expect(await f.member(f.aRequest(), f.a)).toMatchObject({ type: "add_code_read_pending" });
  await rejection(f.member(f.aRequest(), f.joiner), "unavailable", logs);
  f.list.body.devices.push(f.joiner.device);
  expect(await f.member(f.aRequest(), f.joiner)).toMatchObject({ type: "add_code_read_pending" });
  expect(f.store.scan("adc-read:plan:", 4096)).toHaveLength(1);
  expect(await f.reads.request(await f.evidence(), f.binding, "ip")).toMatchObject({ type: "add_code_read_pending" });
  f.store.put("deleted", true);
  await rejection(f.reads.request(await f.evidence(), f.binding, "ip"), "unavailable", logs);
});

it("enforces one evidence request in flight, immutable request IDs, wire limits and receipt capacity without eviction", async () => {
  const logs = capture(), f = await setup();
  await f.member({ type: "add_code_plan_register", route: f.plan });
  const e = await f.evidence(); await f.reads.request(e, f.binding, "ip");
  expect(await f.reads.request(e, f.binding, "ip")).toMatchObject({ type: "add_code_read_pending" });
  await rejection(f.reads.request(await f.evidence(), f.binding, "ip"), "request_in_flight", logs);
  await rejection(f.reads.request(await f.evidence({ recipient: "predecessor", request_id: e.request.body.request_id, plan_id: randomHex(16) }), f.binding, "ip"), "unavailable", logs);
  const b = await f.join(); await f.reads.request(b, f.binding, "ip2");
  await rejection(f.reads.request(await f.join({ request_id: b.request.body.request_id, transcript_hash: null }), f.binding, "ip2"), "idempotency_conflict", logs);
  await rejection(f.reads.request({ type: "add_terminal_fetch", request: "WIRE_CANARY".repeat(300) }, f.binding, "ip"), "limit_exceeded", logs);
  await rejection(f.member({ type: "add_code_read_result", request_id: b.request.body.request_id, response: { ...response(b.request.body.request_id), ciphertext: "aa" } }), "invalid_shape", logs);
  for (let i = 0; i < 4095; i++) f.store.put(`adc-read:plan:${i}`, f.plan);
  await rejection(f.member({ type: "add_code_status_register", route: { ...f.route, pair_id: randomHex(16) } }), "quota_exceeded", logs);
  expect(f.store.scan("adc-read:plan:", 4097)).toHaveLength(4096);
  expect(JSON.stringify(logs.mock.calls)).not.toContain("WIRE_CANARY");
});

it("persists evidence and status rate budgets across recreation and backward clock movement", async () => {
  const logs = capture(), f = await setup();
  await f.member({ type: "add_code_plan_register", route: f.plan });
  const e = await f.evidence();
  for (let i = 0; i < 6; i++) await f.reads.request(e, f.binding, `ip${i}`);
  await rejection(new AddCodeReadMailbox(f.store).request(e, f.binding, "fresh-ip"), "quota_exceeded", logs);
  f.advance(-1000);
  await rejection(f.reads.request(e, f.binding, "other-ip"), "quota_exceeded", logs);
});

it("keeps status pair, evidence plan and ingress-IP accounting independent of expiry", async () => {
  const logs = capture(), f = await setup();
  const req = await f.join();
  for (let i = 0; i < 64; i++) await f.reads.request(req, f.binding, `status-ip-${i}`);
  await rejection(f.reads.request(req, f.binding, "status-extra"), "quota_exceeded", logs);
  f.advance(600001);
  // Plan creation after original expiry is prohibited even during grace.
  await rejection(f.member({ type: "add_code_plan_register", route: f.plan }), "pair_expired", logs);
  const e = await setup(); await e.member({ type: "add_code_plan_register", route: e.plan });
  for (let minute = 0; minute < 5; minute++) {
    for (const who of [e.a, e.b]) {
      const query = await e.evidence({ device_id: who.device.id }, who);
      for (let i = 0; i < 6; i++) await e.reads.request(query, e.binding, `evidence-ip-${i}`);
    }
    e.advance(61000);
  }
  const last = await e.evidence({ device_id: e.a.device.id }, e.a);
  for (let i = 0; i < 4; i++) await e.reads.request(last, e.binding, `last-ip-${i}`);
  await rejection(e.reads.request(last, e.binding, "last-extra"), "quota_exceeded", logs);
  const misses = await setup();
  for (let i = 0; i < 30; i++) await expect(misses.reads.request({}, misses.binding, "same-ip")).rejects.toMatchObject({ code: "invalid_shape" });
  await rejection(misses.reads.request({}, misses.binding, "same-ip"), "quota_exceeded", logs);
});

it("rechecks deletion/expiry after signature verification and sanitizes unexpected storage failures", async () => {
  const logs = capture(), f = await setup();
  const request = await f.join(), pending = f.reads.request(request, f.binding, "ip");
  f.store.put("deleted", true);
  await rejection(pending, "unavailable", logs);
  expect(f.store.scan("adc-read:job:", 64)).toEqual([]);
  const expired = await setup(), late = expired.reads.request(await expired.join(), expired.binding, "ip");
  expired.advance(1200000);
  await rejection(late, "unavailable", logs);
  const broken = await setup();
  vi.spyOn(broken.store, "put").mockImplementation(() => { throw Error("STORAGE_EXCEPTION_CANARY"); });
  await rejection(broken.reads.request(await broken.join(), broken.binding, "ip"), "temporarily_unavailable", logs);
  expect(JSON.stringify(logs.mock.calls)).not.toContain("STORAGE_EXCEPTION_CANARY");
});

async function hosted(origin = "https://relay.test", ip = "192.0.2.3") {
  const f = await setup(), stub = env.GATEWAY_RELAY.getByName(f.binding);
  await runInDurableObject(stub, instance => Reflect.set(instance, "env", { ...Reflect.get(instance, "env"), TRUSTED_ADD_CODE_ENABLED: "true" }));
  await runInDurableObject(env.GATEWAY_RELAY.getByName(addCodeObjectName(origin)), instance => Reflect.set(instance, "env", { ...Reflect.get(instance, "env"), TRUSTED_ADD_CODE_ENABLED: "true" }));
  await stub.initializeMailbox({ binding: f.binding, connector: f.connector.device, expires: Date.now() + 600000 });
  await setCloudMode(stub, "off");
  f.list.signature = await signature(f.owner.signing, "device-list", { body: f.list.body, signer: "owner" });
  f.plan.predecessor_hash = await digest(C(f.list));
  const sockets: SocketDriver[] = [];
  async function connect(who: Identity) {
    const res = await SELF.fetch(`${origin}/e2e/v1?binding=${f.binding}&endpoint=${who.device.id}`, { headers: { upgrade: "websocket" } });
    expect(res.status).toBe(101); res.webSocket!.accept();
    const socket = new SocketDriver(res.webSocket!); sockets.push(socket);
    const challenge = await socket.next() as { body: AuthChallenge };
    socket.socket.send(canonical({ type: "auth", provider: "device-key", challenge: challenge.body, token: null, signature: await signature(who.signing, "transport-auth", challenge.body) }));
    expect(await socket.next()).toMatchObject({ type: "authenticated" }); return socket;
  }
  const registration = await connect(f.connector);
  registration.socket.send(canonical({ type: "register", list: f.list })); await registration.closed();
  const connector = await connect(f.connector), phone = await connect(f.a);
  const worker = createRelayWorker(), enabled = { ...env, TRUSTED_ADD_CODE_ENABLED: "true" };
  const post = (name: string, value: unknown) => worker.fetch(new Request(`${origin}/e2e/v6/add-code/${name}?binding=${f.binding}`, { method: "POST", body: C(value), headers: { "cf-connecting-ip": ip } }), enabled);
  const send = (s: SocketDriver, frame: unknown) => { s.socket.send(canonical(frame)); return s.next(); };
  async function close() { for (const s of sockets) { if (s.socket.readyState === WebSocket.OPEN) s.close(); await s.closed(); } }
  return { ...f, connectorIdentity: f.connector, stub, worker, enabled, connector, phone, connect, post, send, sockets, close };
}

it("shares the evidence IP quota across six bindings over HTTP before verification", async () => {
  const logs = capture(), origin = `https://${randomHex(8)}.example`, ip = `test-${randomHex(8)}`;
  const fixtures: Awaited<ReturnType<typeof hosted>>[] = [];
  try {
    for (let i = 0; i < 6; i++) {
      const f = await hosted(origin, ip); fixtures.push(f);
      await f.send(f.connector, { type: "add_code_status_register", route: f.route });
      await f.send(f.connector, { type: "add_code_plan_register", route: f.plan });
    }
    const queries = [];
    for (const f of fixtures) {
      const request = await f.evidence();
      const query = async () => (await f.post("terminal", request)).json();
      queries.push(query);
      for (let j = 0; j < 5; j++) expect(await query()).toMatchObject({ type: "add_code_read_pending" });
    }
    const hub = env.GATEWAY_RELAY.getByName(addCodeObjectName(origin));
    await evictDurableObject(hub);
    await runInDurableObject(hub, instance => Reflect.set(instance, "env", { ...Reflect.get(instance, "env"), TRUSTED_ADD_CODE_ENABLED: "true" }));
    for (const query of queries) expect(await query()).toEqual({ error: "quota_exceeded" });
    const denied = await fixtures[0]!.post("terminal", await fixtures[0]!.evidence());
    expect(denied.status).toBe(429); expect(await denied.json()).toEqual({ error: "quota_exceeded" });
    // Every binding must be refused before any further signature verification.
    for (const f of fixtures) {
      await runInDurableObject(f.stub, (_instance, state) => {
        const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
        expect(store.get<number[]>("adc-read:quota:verify-binding")).toHaveLength(5);
      });
    }
    expect(logs.mock.calls.some(([line]) => JSON.parse(String(line)).errorCode === "quota_exceeded")).toBe(true);
  } finally { for (const f of fixtures) await f.close(); }
});

it("shares invalid-signature and unknown-plan verification work with status reads across bindings", async () => {
  const logs = capture(), origin = `https://${randomHex(8)}.example`, ip = `test-${randomHex(8)}`;
  const fixtures: Awaited<ReturnType<typeof hosted>>[] = [];
  try {
    for (let i = 0; i < 2; i++) {
      const f = await hosted(origin, ip); fixtures.push(f);
      await f.send(f.connector, { type: "add_code_status_register", route: f.route });
      await f.send(f.connector, { type: "add_code_plan_register", route: f.plan });
      const query = i === 0 ? await f.evidence() : await f.join();
      query.request.signature = "00".repeat(64);
      for (let j = 0; j < 15; j++) {
        const invalid = i === 0 && j % 2 === 0 ? await f.evidence({ plan_id: randomHex(16) }) : query;
        const denied = await f.post(i === 0 ? "terminal" : "status", invalid);
        expect(denied.status).toBe(404); expect(await denied.json()).toEqual({ error: "unavailable" });
      }
    }
    const f = fixtures[1]!, denied = await f.post("status", await f.join());
    expect(denied.status).toBe(429); expect(await denied.json()).toEqual({ error: "quota_exceeded" });
    expect(logs.mock.calls.some(([line]) => JSON.parse(String(line)).errorCode === "quota_exceeded")).toBe(true);
  } finally { for (const f of fixtures) await f.close(); }
});

it("carries status over real authenticated WSS and HTTP, survives object eviction, and keeps jobs out of App storage", async () => {
  const f = await hosted();
  try {
    expect(await f.send(f.connector, { type: "add_code_status_register", route: f.route })).toMatchObject({ type: "add_code_status_registered" });
    const a = f.aRequest(), b = await f.join();
    expect(await f.send(f.phone, a)).toMatchObject({ type: "add_code_read_pending" });
    const pending = await f.post("status", b); expect(pending.status).toBe(200); expect(pending.headers.get("cache-control")).toBe("no-store");
    expect(await pending.json()).toMatchObject({ type: "add_code_read_pending" });
    expect(await f.send(f.connector, { type: "add_code_read_poll", limit: 8 })).toMatchObject({ requests: expect.arrayContaining([{ kind: "join_status", endpoint: f.joiner.device.id, request: b }]) });
    const result = response(b.request.body.request_id);
    expect(await f.send(f.connector, { type: "add_code_read_result", request_id: b.request.body.request_id, response: result })).toMatchObject({ type: "add_code_read_result_stored" });
    // Close sockets before hibernation; the stored queue and response must survive.
    await f.close(); await evictDurableObject(f.stub);
    await runInDurableObject(f.stub, instance => Reflect.set(instance, "env", { ...Reflect.get(instance, "env"), TRUSTED_ADD_CODE_ENABLED: "true" }));
    expect(await (await f.post("status", b)).json()).toEqual(result);
    await runInDurableObject(f.stub, (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      expect(store.scan("adc-read:job:", 64)).toHaveLength(2);
      expect(store.scan("envelope:", 10)).toEqual([]); expect(store.scan("pair:", 10)).toEqual([]);
    });
  } finally { await f.close(); }
});

it("routes the exact evidence frame over HTTP with no membership or App admission", async () => {
  const logs = capture(), f = await hosted();
  try {
    await f.send(f.connector, { type: "add_code_status_register", route: f.route });
    await f.send(f.connector, { type: "add_code_plan_register", route: f.plan });
    const req = await f.evidence();
    expect(await (await f.post("terminal", req)).json()).toMatchObject({ type: "add_code_read_pending" });
    const result = response(req.request.body.request_id, true);
    await f.send(f.connector, { type: "add_code_read_result", request_id: req.request.body.request_id, response: result });
    expect(await (await f.post("terminal", req)).json()).toEqual(result);
    const denied = await f.post("terminal", await f.evidence({}, f.outsider));
    expect(denied.status).toBe(404); expect(await denied.json()).toEqual({ error: "unavailable" });
    const mutation = await f.post("terminal", { type: "publish", envelope: "CONTENT_CANARY" });
    expect(mutation.status).toBe(400);
    expect(logs.mock.calls.some(([line]) => JSON.parse(String(line)).errorCode === "unavailable")).toBe(true);
    for (const value of ["CONTENT_CANARY", result.ciphertext, result.enc, req.request.signature, f.plan.plan_binding_hash]) expect(JSON.stringify(logs.mock.calls)).not.toContain(value);
  } finally { await f.close(); }
});

it("serves a removed survivor using predecessor authorization after a real head transition", async () => {
  const f = await hosted();
  try {
    await f.send(f.connector, { type: "add_code_status_register", route: f.route });
    await f.send(f.connector, { type: "add_code_plan_register", route: f.plan });
    const successor = structuredClone(f.list);
    successor.body.epoch = 2; successor.body.previous = await digest(C(f.list));
    successor.body.devices = successor.body.devices.filter(d => d.id !== f.b.device.id);
    for (const d of [successor.body.connector, ...successor.body.devices]) { d.key_id = randomHex(16); d.enc_key = randomHex(32); }
    successor.signature = await signature(f.owner.signing, "device-list", { body: successor.body, signer: "owner" });
    f.connector.socket.send(canonical({ type: "register", list: successor })); await f.connector.closed();
    const req = await f.evidence();
    expect(await (await f.post("terminal", req)).json()).toMatchObject({ type: "add_code_read_pending" });
    const connector = await f.connect(f.connectorIdentity);
    expect(await f.send(connector, { type: "add_code_read_poll", limit: 8 })).toMatchObject({ requests: [{ kind: "terminal", endpoint: f.b.device.id, request: req }] });
  } finally { await f.close(); }
});

it("physically expires transport caches on alarms while retaining plan authorization until binding deletion", async () => {
  const f = await hosted();
  try {
    await f.send(f.connector, { type: "add_code_status_register", route: f.route });
    await f.send(f.connector, { type: "add_code_plan_register", route: f.plan });
    const req = await f.join(); await f.post("status", req);
    await runInDurableObject(f.stub, (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      for (const row of [...store.scan("adc-read:job:", 64), ...store.scan("adc-read:status:", 64)]) store.put(row.key, row.value, Date.now() - 1);
    });
    expect(await runDurableObjectAlarm(f.stub)).toBe(true);
    await runInDurableObject(f.stub, (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      expect(store.scan("adc-read:job:", 64)).toEqual([]); expect(store.scan("adc-read:status:", 64)).toEqual([]);
      expect(store.scan("adc-read:plan:", 4096)).toHaveLength(1);
    });
    await f.stub.deleteMailbox();
    const denied = await f.post("terminal", await f.evidence()); expect(denied.status).toBe(404);
  } finally { await f.close(); }
});

it("makes all new HTTP paths and WSS frames inert with the flag off", async () => {
  const getByName = vi.fn(() => { throw Error("NAMESPACE_CANARY"); });
  const worker = createRelayWorker(), off = { ...env, TRUSTED_ADD_CODE_ENABLED: "false", GATEWAY_RELAY: { getByName } } as unknown as Env;
  for (const name of ["status", "terminal", "read"]) {
    const result = await worker.fetch(new Request(`https://relay.test/e2e/v6/add-code/${name}?binding=gw-test`, { method: "POST", body: "BODY_CANARY" }), off);
    expect(result.status).toBe(404);
  }
  expect(getByName).not.toHaveBeenCalled();
  const store = new MemoryMailboxStorage(), get = vi.spyOn(store, "get"), put = vi.spyOn(store, "put"), scan = vi.spyOn(store, "scan"), send = vi.fn();
  const transport = new MailboxTransport(store, { accept() {}, sockets: () => [], async alarm() {}, async sendWake() { return true; } }, off);
  const socket = { deserializeAttachment: () => ({ role: "mailbox", session: null }), send } as unknown as WebSocket;
  for (const type of ["add_code_status_register", "add_code_plan_register", "add_code_status_fetch", "add_code_join_status", "add_code_read_poll", "add_code_read_result", "add_terminal_fetch"]) await transport.message(socket, canonical({ type }));
  expect(send).toHaveBeenCalledTimes(7); expect(send).toHaveBeenCalledWith(canonical({ type: "error", code: "not_found" }));
  expect(get).not.toHaveBeenCalled(); expect(put).not.toHaveBeenCalled(); expect(scan).not.toHaveBeenCalled();
});

it("r6 HTTP status returns immediately and rejects a wait_ms field", async () => {
  const logs = capture(), f = await hosted();
  try {
    await f.send(f.connector, { type: "add_code_status_register", route: f.route });
    const request = await f.join();
    const immediate = await f.post("status", request);
    expect(immediate.status).toBe(200);
    expect(await immediate.json()).toMatchObject({ type: "add_code_read_pending" });
    const denied = await f.post("status", { ...request, wait_ms: 25000 });
    expect(denied.status).toBe(400);
    expect(await denied.json()).toEqual({ error: "invalid_shape" });
    expect(logs.mock.calls.some(([line]) => String(line).includes('"errorCode":"invalid_shape"'))).toBe(true);
  } finally { await f.close(); }
});
