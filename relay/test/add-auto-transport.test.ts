// SPDX-License-Identifier: MIT
import type { SignedList } from "../src/mailbox/wire";
import core from "../../protocol/vectors/trusted-add-auto-v1-r7.json";
import { env, SELF, runInDurableObject, evictDurableObject, runDurableObjectAlarm } from "cloudflare:test";
import { beforeEach, afterEach, expect, it, vi } from "vitest";
import { createRelayWorker } from "../src/index";
import { addCodeObjectName } from "../src/mailbox/add-code";
import { C, canonical, digest, randomHex, type AuthChallenge, unhex, hex, signingBytes } from "../src/mailbox/wire";
import { fixture, signature, type Identity } from "./mailbox-fixture";
import { SocketDriver } from "./helpers";
import { setCloudMode } from "./cloud-mode-fixture";
import vectors from "../../protocol/vectors/trusted-add-auto-v1-r7-adapter.json";
import { AddAutoRendezvous } from "../src/mailbox/add-auto";
import { AddAutoControl } from "../src/mailbox/add-auto-control";
import { AddAutoBinding } from "../src/mailbox/add-auto-binding";
import { MailboxTransport } from "../src/mailbox/transport";
import { MemoryMailboxStorage, SqlMailboxStorage } from "../src/mailbox/storage";

const predecessor = core.predecessor as SignedList;

beforeEach(() => { vi.spyOn(console, "log").mockImplementation(() => {}); });
afterEach(() => vi.restoreAllMocks());
it("keeps discovery off in deployments and validates exact methods/queries without storage", async () => {
  const worker = createRelayWorker(async () => { throw Error("account_auth_is_not_admission"); });
  for (const enabled of ["false", "true"]) {
    const supplied = new Proxy({ ...env, TRUSTED_ADD_AUTO_ENABLED: enabled }, { get(target, key, receiver) { if (["GATEWAY_RELAY", "ABUSE_GUARD"].includes(String(key))) throw Error("storage_touched"); return Reflect.get(target, key, receiver); } });
    const r = await worker.fetch(new Request("https://relay.test/e2e/v7/add-auto/availability"), supplied); expect(r.status).toBe(enabled === "true" ? 200 : 404); expect(r.headers.get("cache-control")).toBe("no-store");
    if (enabled === "true") for (const suffix of ["?extra=1", "?binding=gw-x"]) expect((await worker.fetch(new Request("https://relay.test/e2e/v7/add-auto/availability" + suffix), supplied)).status).toBe(400);
  }
});
it("negotiates on the admitted connector socket, correlates RPC, publishes both siblings and drains after eviction", async () => {
  const f = await fixture(), binding = env.GATEWAY_RELAY.getByName(f.binding), origin = `https://${randomHex(8)}.example`;
  const hub = env.GATEWAY_RELAY.getByName(addCodeObjectName(origin)), sockets: SocketDriver[] = [];
  f.a.device.admin = true; f.list.signature = await signature(f.owner.signing, "device-list", { body: f.list.body, signer: "owner" });
  for (const stub of [binding, hub]) await runInDurableObject(stub, instance => { Reflect.set(instance, "env", { ...Reflect.get(instance, "env"), TRUSTED_ADD_CODE_ENABLED: "true", TRUSTED_ADD_AUTO_ENABLED: "true" }); });
  await binding.initializeMailbox({ binding: f.binding, connector: f.connector.device, expires: Date.now() + 600000 }); await setCloudMode(binding, "off");
  async function connect(who: Identity) {
    const response = await SELF.fetch(`${origin}/e2e/v1?binding=${f.binding}&endpoint=${who.device.id}`, { headers: { upgrade: "websocket" } }); expect(response.status).toBe(101); response.webSocket!.accept();
    const driver = new SocketDriver(response.webSocket!); sockets.push(driver); const challenge = await driver.next() as { body: AuthChallenge };
    driver.socket.send(canonical({ type: "auth", provider: "device-key", challenge: challenge.body, token: null, signature: await signature(who.signing, "transport-auth", challenge.body) })); expect(await driver.next()).toMatchObject({ type: "authenticated" }); return driver;
  }
  const send = async (s: SocketDriver, frame: unknown) => { s.socket.send(canonical(frame)); return s.next(); };
  try {
    const registration = await connect(f.connector); registration.socket.send(canonical({ type: "register", list: f.list })); await registration.closed();
    let connector = await connect(f.connector); let owner = await connect(f.a);
    const subscribe = { type: "add_auto_subscribe", revision: 7, confirmation: "bearer_v1", capability: "trusted_add_auto_v1_r7" };
    expect(await send(connector, subscribe)).toMatchObject({ type: "add_auto_ready", grouped: true, channels: ["ticket", "status", "survivor_evidence"] });
    const work = randomHex(16); expect(await send(connector, { type: "add_auto_work_subscribe", request_id: work })).toEqual({ type: "add_auto_work_ready", request_id: work }); expect(await connector.next()).toEqual({ type: "add_auto_work_available", request_id: work });
    const route = structuredClone(vectors.route); route.binding = f.binding; route.requester = f.a.device; route.survivors = f.list.body.devices; route.predecessor_hash = await digest(C(f.list)); route.issued = Date.now(); route.expires = route.issued + 120000;
    route.group_id = randomHex(16);
    for (const slot of [route.r6, route.r7]) { slot.ticket_id = randomHex(16); slot.pair_id = randomHex(16); slot.header = { ...slot.header, origin, issued: route.issued, expires: route.expires, record_id: randomHex(16), record_salt: randomHex(16) }; }
    route.r7.header.group_id = route.group_id;
    const rpc = async (frame: unknown) => { const request_id = randomHex(16); const reply = await send(connector, { type: "add_auto_rpc", request_id, frame }); expect(reply).toMatchObject({ type: "add_auto_rpc_result", request_id }); return (reply as { response: unknown }).response; };
    const registrationFrame = {type:'add_auto_group_register',route};
    expect(await rpc(registrationFrame)).toEqual({type:'error',code:'not_found'});
    const quotaBefore = await runInDurableObject(binding,(_instance,state)=>new SqlMailboxStorage(state.storage.sql,f=>state.storage.transactionSync(f)).scan('adc:quota:',4096));
    for (let repeated=0;repeated<2;repeated++) expect(await rpc({type:'add_auto_terminal_probe',revision:7,disposition:'no_admissions'})).toEqual({type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'});
    expect(await runInDurableObject(binding,(_instance,state)=>new SqlMailboxStorage(state.storage.sql,f=>state.storage.transactionSync(f)).scan('adc:quota:',4096))).toEqual(quotaBefore);
    const route_hash = await digest(C(route)); expect(await rpc({ type: "add_auto_group_register", route })).toEqual({ type: "add_auto_group_registered", group_id: route.group_id, route_hash });
    const body = { type: "add_auto_group_put", group_id: route.group_id, route_hash, r6_record: { header: route.r6.header, nonce: randomHex(12), ciphertext: "ac".repeat(16400) }, r7_record: { header: route.r7.header, nonce: randomHex(12), ciphertext: "ad".repeat(16400) } };
    expect(await send(owner, body)).toMatchObject({ type: "add_auto_group_stored", r6_record_hash: await digest(C(body.r6_record)), r7_record_hash: await digest(C(body.r7_record)) }); expect(await connector.next()).toEqual({ type: "add_auto_work_available", request_id: work });
    const worker = createRelayWorker(async () => { throw Error("account_auth_is_not_admission"); });
    const result = await worker.fetch(new Request(origin + "/e2e/v7/add-auto/fetch", { method: "POST", body: C({ locator: route.r7.header.locator }) }), { ...env, TRUSTED_ADD_AUTO_ENABLED: "true" }); expect(await result.json()).toEqual({ records: [body.r7_record] });
    await evictDurableObject(hub);
    expect(await rpc({ type: "add_auto_group_inspect", group_id: route.group_id, route_hash })).toMatchObject({ state: "published" });
    expect(await rpc({ ...body })).toEqual({ type: "error", code: "unknown_operation" });
    // Storage ACK while A is disconnected must not strand group-ready. This
    // is an opaque signed bootstrap envelope at R; only the app opens its body.
    owner.close(); await owner.closed();
    const envelope = await f.envelope(f.connector, 1, "silent", { ...f.list, body: { ...f.list.body, devices: [f.a.device] } });
    const notice = { type: "add_auto_notice", group_id: route.group_id, envelope };
    expect(await rpc(notice)).toEqual({ type: "add_auto_notice_stored", group_id: route.group_id, id: envelope.header.id });
    await evictDurableObject(binding);
    owner = await connect(f.a);
    expect(await send(owner, { type: "lists", after_epoch: 0, limit: 8 })).toMatchObject({ type: "list_batch" });
    const fetch = { type: "fetch", epoch: 1, sender: f.connector.device.id, after: 0, limit: 8 };
    expect(await send(owner, fetch)).toMatchObject({ type: "batch" });
    expect(await owner.next()).toEqual(notice);
    // Further fetches on the same socket do not replay the same outbox again.
    expect(await send(owner, fetch)).toMatchObject({ type: "batch" });
    expect(await send(owner, { type: "lists", after_epoch: 0, limit: 8 })).toMatchObject({ type: "list_batch" });
  } finally { for (const s of sockets) { if (s.socket.readyState === WebSocket.OPEN) s.close(); await s.closed(); } }
});
it("survives actual DO eviction after every durable origin transition", async () => {
  const stub = env.GATEWAY_RELAY.getByName("r7-origin-transition-test");
  const p = { binding: vectors.route.binding, endpoint: predecessor.body.connector.id, connector: true, admin: false, ip: "synthetic" };
  const frame = (type: string) => structuredClone(vectors.frames.find(f => f.value.type === type)!.value);
  const apply = async (value: unknown, owner = false) => {
    const result = await runInDurableObject(stub, (_instance, state) => new AddAutoRendezvous(new SqlMailboxStorage(state.storage.sql, fn => state.storage.transactionSync(fn)), () => vectors.route.issued).member(value, owner ? { ...p, connector: false, admin: true, endpoint: vectors.route.requester.id } : p, vectors.route.r7.header.origin));
    await evictDurableObject(stub); return result;
  };
  const register = frame("add_auto_group_register"), put = frame("add_auto_group_put");
  const ack = await apply(register); expect(await apply(register)).toEqual(ack); const stored = await apply(put, true); expect(await apply(put, true)).toEqual(stored);
  const packet = (frame("add_auto_ticket_wait") as any).packet, hash = await digest(C(packet));
  await runInDurableObject(stub, (_instance, state) => new AddAutoRendezvous(new SqlMailboxStorage(state.storage.sql, fn => state.storage.transactionSync(fn)), () => vectors.route.issued).ticketAuto(packet, vectors.route.r7.header.origin, "reader")); await evictDurableObject(stub);
  await apply(frame("add_auto_ticket_fence"));
  const context = { ...vectors.context, packet_hash: hash }; await apply({ type: "add_auto_origin_context", context });
  const result = frame("add_auto_ticket_result") as any; result.packet_hash = hash; result.packet.header.request_id = packet.header.request_id;
  const resultAck = await apply(result); expect(await apply(result)).toEqual(resultAck);
  const close = { type: "add_auto_group_close", group_id: vectors.route.group_id, route_hash: await digest(C(vectors.route)), completed: false }; await apply(close);
  expect(await runInDurableObject(stub, (_instance, state) => new AddAutoRendezvous(new SqlMailboxStorage(state.storage.sql, fn => state.storage.transactionSync(fn)), () => vectors.route.issued).ticketAuto(packet, vectors.route.r7.header.origin, "reader", false))).toEqual({ packet: result.packet }); await evictDurableObject(stub);
  await apply({ ...close, completed: true });
  await expect(apply(close)).rejects.toThrow("idempotency_conflict");
});
it("reconstructs public ticket socket accounting and enforces the saved first-frame deadline after eviction", async () => {
  const origin = `https://${randomHex(8)}.example`, hub = env.GATEWAY_RELAY.getByName(addCodeObjectName(origin));
  const response = await SELF.fetch(origin + "/e2e/v7/add-auto/ticket/read", { headers: { upgrade: "websocket" } }); expect(response.status).toBe(101); response.webSocket!.accept(); const client = new SocketDriver(response.webSocket!);
  try {
    await runInDurableObject(hub, (_instance, state) => { expect(state.getWebSockets()).toHaveLength(1); const socket = state.getWebSockets()[0]!, a = socket.deserializeAttachment(); socket.serializeAttachment({ ...a, deadline: Date.now() }); });
    await evictDurableObject(hub); await runDurableObjectAlarm(hub); expect(await client.closed()).toMatchObject({ code: 4408, reason: "idle_timeout" });
  } finally { if (client.socket.readyState === WebSocket.OPEN) client.close(); }
});

it("correlates authentication errors before r7 dispatch without entering the App reply stream", async () => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const store = new MemoryMailboxStorage(), pair = new WebSocketPair(); pair[0].accept(); pair[1].accept();
  const client = new SocketDriver(pair[0]);
  pair[1].serializeAttachment({ role: "mailbox", connection: randomHex(16), session: randomHex(32), origin: "https://relay.test" });
  const transport = new MailboxTransport(store, { accept() {}, sockets: () => [pair[1]], async alarm() {}, async sendWake() { return true; } }, env);
  const request_id = randomHex(16);
  await transport.message(pair[1], canonical({ type: "add_auto_rpc", request_id, frame: { type: "add_auto_read_poll", channel: "status", limit: 8 } }));
  expect(await client.next()).toEqual({ type: "add_auto_rpc_result", request_id, response: { type: "error", code: "unauthenticated" } });
  expect(logs.mock.calls.some(([line]) => String(line).includes('"errorCode":"unauthenticated"'))).toBe(true);
  if (client.socket.readyState === WebSocket.OPEN) client.close();
});
it("refuses disabled creation and unseen ticket retries before allocating extension storage", async () => {
  const origin = `https://${randomHex(8)}.example`, hub = env.GATEWAY_RELAY.getByName(addCodeObjectName(origin));
  await runInDurableObject(hub, instance => { Reflect.set(instance, "env", { ...Reflect.get(instance, "env"), TRUSTED_ADD_AUTO_ENABLED: "false" }); });
  const route = structuredClone(vectors.route); route.r6.header.origin = origin; route.r7.header.origin = origin;
  const p = { binding: route.binding, endpoint: predecessor.body.connector.id, connector: true, admin: false, ip: "synthetic" };
  expect(await hub.addAutoMember({ type: "add_auto_group_register", route }, p, origin)).toEqual({ ok: false, code: "not_found", status: 404 });
  const packet = structuredClone((vectors.frames.find(f => f.value.type === "add_auto_ticket_wait")!.value as any).packet); packet.header.origin = origin;
  const response = await hub.addAutoPublic(new Request(origin + "/e2e/v7/add-auto/ticket", { method: "POST", body: C(packet) }));
  expect(response.status).toBe(404);
  await runInDurableObject(hub, (_instance, state) => {
    expect(state.storage.sql.exec("SELECT name FROM sqlite_master WHERE name='e2e_mailbox'").toArray()).toEqual([]);
    expect(state.storage.kv.get("add-code-origin")).toBeUndefined();
  });
});

it("retains binding snapshots and read seals across actual eviction at every persisted transition", async () => {
  const stub = env.GATEWAY_RELAY.getByName("r7-binding-transition-test");
  const apply = async (operation: "register" | "context" | "plan_empty" | "plan" | "request" | "result" | "notice" | "close") => {
    const response = await runInDurableObject(stub, async (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, fn => state.storage.transactionSync(fn)), control = new AddAutoControl(store);
      const lease = control.begin("transition", "add_auto_subscribe", true), recheck = () => { control.check(lease); };
      const box = new AddAutoBinding(store, () => vectors.route.issued);
      const remote = async (frame: any) => frame.type === "add_auto_group_register"
        ? { type: "add_auto_group_registered", group_id: vectors.route.group_id, route_hash: await digest(C(vectors.route)) }
        : frame.type === "add_auto_origin_context"
        ? { type: "add_auto_context_registered", group_id: vectors.route.group_id, context_hash: await digest(C(frame.context)) }
        : { type: "add_auto_group_closed", group_id: vectors.route.group_id, route_hash: await digest(C(vectors.route)) };
      const p = { binding: vectors.route.binding, endpoint: predecessor.body.connector.id, connector: true, admin: false, ip: "synthetic", auto: lease };
      if (operation === "register") return box.register(vectors.route, p, predecessor, vectors.route.predecessor_hash, remote, recheck);
      expect(box.group(vectors.route.group_id).generation).toBe(1);
      if (operation === "context") return box.context(vectors.context, predecessor, recheck, remote);
      expect(box.group(vectors.route.group_id).contextGeneration).toBe(1);
      expect(box.group(vectors.route.group_id).transcriptGeneration).toBe(1);
      if (operation === "plan_empty") return box.plan({ ...vectors.plan, survivors: vectors.plan.survivors.map(s => ({ ...s, proposal_key: null })) }, predecessor, vectors.route.predecessor_hash, recheck);
      if (operation === "plan") return box.plan(vectors.plan, predecessor, vectors.route.predecessor_hash, recheck);
      expect(box.group(vectors.route.group_id).planGeneration).toBe(1);
      expect(box.group(vectors.route.group_id).proposalGenerations).toEqual(vectors.plan.survivors.map(s => s.proposal_key === null ? null : 1));
      const h = vectors.historical[0]!;
      if (operation === "request") return box.request({ type: "add_auto_evidence_fetch", request: h.request, wait_ms: 0 }, vectors.route.binding, "synthetic");
      if (operation === "result") return box.result({ type: "add_auto_read_result", group_id: vectors.route.group_id, request_id: h.request.body.request_id, response: { type: "add_auto_evidence_result", request_id: h.request.body.request_id, enc: "aa".repeat(32), ciphertext: "ab".repeat(1040) } }, () => ({ list: predecessor, head: vectors.route.predecessor_hash }));
      if (operation === "notice") {
        const notice = structuredClone(vectors.frames.find(f => f.value.type === "add_auto_notice")!.value) as any;
        const key = await crypto.subtle.importKey("pkcs8", unhex("302e020100300506032b657004220420" + core.seeds.connector), "Ed25519", false, ["sign"]);
        notice.envelope.signature = hex(new Uint8Array(await crypto.subtle.sign("Ed25519", key, signingBytes("envelope", { header: notice.envelope.header, wraps: notice.envelope.wraps, ciphertext: notice.envelope.ciphertext }))));
        return box.notice(notice, predecessor, () => {});
      }
      return box.close(vectors.route.group_id, await digest(C(vectors.route)), true, remote, () => {});
    });
    await evictDurableObject(stub); return response;
  };
  for (const operation of ["register", "context", "plan_empty", "plan", "request", "result", "notice", "close"] as const) {
    const ack = await apply(operation); expect(await apply(operation)).toEqual(ack);
  }
  expect(await apply("request")).toMatchObject({ type: "add_auto_evidence_result" });
});
it("diagnoses rejected v7 ingress without including the requested URL or body", async () => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {}), worker = createRelayWorker();
  const response = await worker.fetch(new Request("https://relay.test/e2e/v7/add-auto/availability?SECRET_CANARY=value"), { ...env, TRUSTED_ADD_AUTO_ENABLED: "true" });
  expect(response.status).toBe(400);
  expect(logs.mock.calls.some(([line]) => String(line).includes('"errorCode":"invalid_shape"'))).toBe(true);
  expect(JSON.stringify(logs.mock.calls)).not.toContain("SECRET_CANARY");
});

// #3239: a member socket saved before the abuse-key configuration changed. Only
// its first request that charges address history may refuse; setup, probes,
// notification and chat on the same socket continue.
async function savedConnector(change: Record<string, string>) {
  const f = await fixture(), binding = env.GATEWAY_RELAY.getByName(f.binding), origin = `https://${randomHex(8)}.example`;
  const hub = env.GATEWAY_RELAY.getByName(addCodeObjectName(origin)), sockets: SocketDriver[] = [];
  f.a.device.admin = true; f.list.signature = await signature(f.owner.signing, "device-list", { body: f.list.body, signer: "owner" });
  const configure = (values: Record<string, string>) => Promise.all([binding, hub].map(stub => runInDurableObject(stub, instance => {
    Reflect.set(instance, "env", { ...Reflect.get(instance, "env"), ...values }); Reflect.set(instance, "mailboxPersonalityValue", undefined);
  })));
  await configure({ TRUSTED_ADD_CODE_ENABLED: "true", TRUSTED_ADD_AUTO_ENABLED: "true" });
  await binding.initializeMailbox({ binding: f.binding, connector: f.connector.device, expires: Date.now() + 600000 }); await setCloudMode(binding, "off");
  async function connect(who: Identity = f.connector) {
    const response = await SELF.fetch(`${origin}/e2e/v1?binding=${f.binding}&endpoint=${who.device.id}`, { headers: { upgrade: "websocket", "cf-connecting-ip": "192.0.2.42" } }); expect(response.status).toBe(101); response.webSocket!.accept();
    const driver = new SocketDriver(response.webSocket!); sockets.push(driver); const challenge = await driver.next() as { body: AuthChallenge };
    driver.socket.send(canonical({ type: "auth", provider: "device-key", challenge: challenge.body, token: null, signature: await signature(who.signing, "transport-auth", challenge.body) })); expect(await driver.next()).toMatchObject({ type: "authenticated" }); return driver;
  }
  const send = async (s: SocketDriver, frame: unknown) => { s.socket.send(canonical(frame)); return s.next(); };
  const registration = await connect(); registration.socket.send(canonical({ type: "register", list: f.list })); await registration.closed();
  const connector = await connect();
  // The configuration changes under the open socket, as after a wake.
  await configure(change);
  const sql = <T>(stub: typeof binding, read: (store: SqlMailboxStorage) => T) => runInDurableObject(stub, (_instance, state) => read(new SqlMailboxStorage(state.storage.sql, fn => state.storage.transactionSync(fn))));
  return {
    f, origin, send, connector, connect, configure,
    chat: async (s: SocketDriver) => expect(await send(s, { type: "fetch", epoch: 1, sender: f.a.device.id, after: 0, limit: 8 })).toMatchObject({ type: "batch" }),
    subscribe: (s: SocketDriver, type = "add_auto_subscribe") => send(s, { type, revision: 7, confirmation: "bearer_v1", capability: "trusted_add_auto_v1_r7" }),
    work: async (s: SocketDriver) => { const request_id = randomHex(16); expect(await send(s, { type: "add_auto_work_subscribe", request_id })).toEqual({ type: "add_auto_work_ready", request_id }); expect(await s.next()).toEqual({ type: "add_auto_work_available", request_id }); },
    rpc: async (s: SocketDriver, frame: unknown) => { const request_id = randomHex(16); return { request_id, reply: await send(s, { type: "add_auto_rpc", request_id, frame }) }; },
    counters: async () => [await sql(binding, store => store.scan("adc-read:quota:", 4096)), await sql(hub, store => store.scan("adc:", 4096))],
    operation: () => sql(binding, store => new AddAutoControl(store).current()?.operation),
    close: async () => { for (const s of sockets) { if (s.socket.readyState === WebSocket.OPEN) s.close(); await s.closed(); } },
  };
}
const poll = { type: "add_auto_read_poll", channel: "status", limit: 8 };
const refused = (request_id: string) => ({ type: "add_auto_rpc_result", request_id, response: { type: "error", code: "temporarily_unavailable" } });

it("keeps setup, probes and chat on a socket saved before a key change, then interrupts its first address-charging request once (#3239)", async () => {
  const s = await savedConnector({ RELAY_ABUSE_PREVIOUS_KEY: String(env.RELAY_ABUSE_KEY), RELAY_ABUSE_KEY: "synthetic-next-abuse-key-that-is-at-least-32-bytes", RELAY_ABUSE_CUTOVER_AT: String(Math.floor(Date.now() / 1000) - 300) });
  try {
    const c = s.connector, before = await s.counters();
    await s.chat(c); expect(await s.subscribe(c)).toMatchObject({ type: "add_auto_ready" });
    await s.chat(c); await s.work(c);
    await s.chat(c); expect((await s.rpc(c, { type: "add_auto_terminal_probe", revision: 7, disposition: "no_admissions" })).reply).toMatchObject({ response: { type: "add_auto_terminal_ready" } });
    await s.chat(c); expect((await s.rpc(c, { type: "add_auto_packet_probe", revision: 7 })).reply).toMatchObject({ response: { type: "add_auto_packet_ready", revision: 7 } });
    await s.chat(c);
    expect(await s.counters()).toEqual(before);
    // A background poll charges the socket's address: refused before admission or any charge, then the existing 4401 close.
    const stale = await s.rpc(c, poll);
    expect(stale.reply).toEqual(refused(stale.request_id));
    expect(await c.closed()).toEqual({ code: 4401, reason: "temporarily_unavailable" });
    expect(await s.counters()).toEqual(before);
    expect((await s.operation())?.request).not.toBe(stale.request_id);
    // The replacement connection reads chat, sets up and polls without interruption.
    const again = await s.connect();
    await s.chat(again); expect(await s.subscribe(again)).toMatchObject({ type: "add_auto_ready" }); await s.work(again);
    const fresh = await s.rpc(again, poll);
    expect(fresh.reply).toMatchObject({ type: "add_auto_rpc_result", request_id: fresh.request_id, response: { type: "add_auto_read_requests" } });
    await s.chat(again); expect(again.socket.readyState).toBe(WebSocket.OPEN);
  } finally { await s.close(); }
});

it("keeps recovery setup, a probe and chat on a socket saved before a key change (#3239)", async () => {
  const s = await savedConnector({ RELAY_ABUSE_PREVIOUS_KEY: String(env.RELAY_ABUSE_KEY), RELAY_ABUSE_KEY: "synthetic-next-abuse-key-that-is-at-least-32-bytes", RELAY_ABUSE_CUTOVER_AT: String(Math.floor(Date.now() / 1000) - 300) });
  try {
    const c = s.connector, before = await s.counters();
    await s.chat(c); expect(await s.subscribe(c, "add_auto_recovery_subscribe")).toMatchObject({ type: "add_auto_recovery_ready" });
    await s.chat(c); await s.work(c);
    await s.chat(c); expect((await s.rpc(c, { type: "add_auto_packet_probe", revision: 7 })).reply).toMatchObject({ response: { type: "add_auto_packet_ready", revision: 7 } });
    await s.chat(c);
    expect(await s.counters()).toEqual(before);
    expect(c.socket.readyState).toBe(WebSocket.OPEN);
  } finally { await s.close(); }
});

it("completes the first group close on a socket saved before a key change, then interrupts a repeated close once (#3239)", async () => {
  const s = await savedConnector({});
  try {
    const { f, origin } = s, c = s.connector, owner = await s.connect(f.a);
    expect(await s.subscribe(c)).toMatchObject({ type: "add_auto_ready" }); await s.work(c);
    expect((await s.rpc(c, { type: "add_auto_terminal_probe", revision: 7, disposition: "no_admissions" })).reply).toMatchObject({ response: { type: "add_auto_terminal_ready" } });
    const route = structuredClone(vectors.route); route.binding = f.binding; route.requester = f.a.device; route.survivors = f.list.body.devices; route.predecessor_hash = await digest(C(f.list)); route.issued = Date.now(); route.expires = route.issued + 120000;
    route.group_id = randomHex(16);
    for (const slot of [route.r6, route.r7]) { slot.ticket_id = randomHex(16); slot.pair_id = randomHex(16); slot.header = { ...slot.header, origin, issued: route.issued, expires: route.expires, record_id: randomHex(16), record_salt: randomHex(16) }; }
    route.r7.header.group_id = route.group_id;
    const route_hash = await digest(C(route));
    expect((await s.rpc(c, { type: "add_auto_group_register", route })).reply).toMatchObject({ response: { type: "add_auto_group_registered", group_id: route.group_id, route_hash } });
    const put = { type: "add_auto_group_put", group_id: route.group_id, route_hash, r6_record: { header: route.r6.header, nonce: randomHex(12), ciphertext: "ac".repeat(16400) }, r7_record: { header: route.r7.header, nonce: randomHex(12), ciphertext: "ad".repeat(16400) } };
    expect(await s.send(owner, put)).toMatchObject({ type: "add_auto_group_stored" }); expect(await c.next()).toMatchObject({ type: "add_auto_work_available" });
    await s.chat(c);
    await s.configure({ RELAY_ABUSE_PREVIOUS_KEY: String(env.RELAY_ABUSE_KEY), RELAY_ABUSE_KEY: "synthetic-next-abuse-key-that-is-at-least-32-bytes", RELAY_ABUSE_CUTOVER_AT: String(Math.floor(Date.now() / 1000) - 300) });
    const quotas = async () => (await s.counters()).map(rows => rows.filter(row => row.key.includes("quota"))), before = await quotas();
    // The route reserved its first close: no address charge, no interruption.
    const close = { type: "add_auto_group_close", group_id: route.group_id, route_hash, completed: false }, first = await s.rpc(c, close);
    expect(first.reply).toEqual({ type: "add_auto_rpc_result", request_id: first.request_id, response: { type: "add_auto_group_closed", group_id: route.group_id, route_hash } });
    await s.chat(c);
    expect(await quotas()).toEqual(before); expect(c.socket.readyState).toBe(WebSocket.OPEN);
    // A repeated close charges the address: the one interruption, before it spends.
    const repeat = await s.rpc(c, close);
    expect(repeat.reply).toEqual(refused(repeat.request_id));
    expect(await c.closed()).toEqual({ code: 4401, reason: "temporarily_unavailable" });
    expect(await quotas()).toEqual(before);
  } finally { await s.close(); }
});

it("does not charge the missing-address bucket for a socket that connected while the key configuration was invalid (#3239)", async () => {
  const s = await savedConnector({ RELAY_ABUSE_KEY: "short" });
  try {
    s.connector.close(); await s.connector.closed();
    const c = await s.connect(), before = await s.counters();
    await s.chat(c); expect(await s.subscribe(c)).toMatchObject({ type: "add_auto_ready" }); await s.work(c);
    // Still invalid: a configuration failure, the socket stays open.
    const outage = await s.rpc(c, poll); expect(outage.reply).toEqual(refused(outage.request_id)); await s.chat(c);
    // Fixed: the socket has no address of its own, so its first charging request is the one interruption.
    await s.configure({ RELAY_ABUSE_KEY: String(env.RELAY_ABUSE_KEY) });
    const stale = await s.rpc(c, poll);
    expect(stale.reply).toEqual(refused(stale.request_id));
    expect(await c.closed()).toEqual({ code: 4401, reason: "temporarily_unavailable" });
    expect(await s.counters()).toEqual(before);
    const again = await s.connect();
    await s.chat(again); expect(await s.subscribe(again)).toMatchObject({ type: "add_auto_ready" }); await s.work(again);
    const fresh = await s.rpc(again, poll);
    expect(fresh.reply).toMatchObject({ type: "add_auto_rpc_result", request_id: fresh.request_id, response: { type: "add_auto_read_requests" } });
  } finally { await s.close(); }
});

it("refuses a qualifying request content-free on invalid key configuration and keeps the shared socket open (#3239)", async () => {
  const s = await savedConnector({ RELAY_ABUSE_KEY: "short" });
  try {
    const c = s.connector, before = await s.counters();
    expect(await s.subscribe(c)).toMatchObject({ type: "add_auto_ready" }); await s.work(c);
    for (let i = 0; i < 2; i++) { const r = await s.rpc(c, poll); expect(r.reply).toEqual(refused(r.request_id)); await s.chat(c); }
    expect(c.socket.readyState).toBe(WebSocket.OPEN);
    expect(await s.counters()).toEqual(before);
  } finally { await s.close(); }
});
