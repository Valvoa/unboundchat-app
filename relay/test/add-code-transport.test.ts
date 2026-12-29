// SPDX-License-Identifier: MIT
import { env, SELF, runInDurableObject, evictDurableObject, runDurableObjectAlarm } from "cloudflare:test";
import { afterEach, expect, it, vi } from "vitest";
import { createRelayWorker } from "../src/index";
import { deviceAddressKeys } from "../src/mailbox/add-code-address";
import { PRE_AUTH_RATE_LIMIT } from "../src/limits";
import { addCodeObjectName, type RendezvousRecord, type TicketPacket } from "../src/mailbox/add-code";
import { SqlMailboxStorage, MemoryMailboxStorage } from "../src/mailbox/storage";
import { MailboxTransport } from "../src/mailbox/transport";
import { C, canonical, digest, randomHex, utf8, type AuthChallenge } from "../src/mailbox/wire";
import { fixture, signature, type Identity } from "./mailbox-fixture";
import { SocketDriver } from "./helpers";
import { setCloudMode } from "./cloud-mode-fixture";

const worker = createRelayWorker(async () => ({ ok: true, account: { accountId: "synthetic-account" } }));
const enabledEnv = () => ({ ...env, TRUSTED_ADD_CODE_ENABLED: "true" });
afterEach(() => vi.restoreAllMocks());

it('batches durable route registration before forwarding the original offer seal', async () => {
  const f = await hosted();
  try {
    const request_id = randomHex(16), pair_id = randomHex(16);
    await f.send(f.connector, { type: 'add_code_work_subscribe', request_id });
    const header = { v: 1, mode: 'e2e_v1', binding: f.binding, epoch: 1, sender: f.connectorIdentity.device.id, seq: 1, id: randomHex(16), time: Date.now(), notify_class: 'silent', bucket: 1024, nonce: randomHex(12), recipients: [{ id: f.a.device.id, key_id: f.a.device.key_id }] };
    const unsigned = { header, wraps: [{ id: f.a.device.id, enc: randomHex(32), ct: randomHex(48) }], ciphertext: randomHex(1040) };
    const envelope = { ...unsigned, signature: await signature(f.connectorIdentity.signing, 'envelope', unsigned) };
    const rpc = randomHex(16), frame = { type: 'add_code_offer_publish', ticket_id: f.ticket, header: f.record.header, pair_id, envelope };
    const response = f.send(f.connector, { type: 'add_code_rpc', request_id: rpc, frame });
    expect(await f.phone.next()).toEqual({ type: 'pair', pair_id, envelope });
    expect(await response).toEqual({ type: 'add_code_rpc_result', request_id: rpc, response: { type: 'add_code_offer_published', ticket_id: f.ticket, pair_id, id: header.id } });
    expect(await f.send(f.phone, { type: 'add_code_put', record: f.record })).toMatchObject({ type: 'add_code_stored' });
  } finally { await f.close(); }
});

it('negotiates correlated work wakes, preserves r6 packets, and replays queued work on reconnect', async () => {
  const logs = vi.spyOn(console, 'log').mockImplementation(() => {}), f = await hosted();
  try {
    await f.publish();
    const request_id = randomHex(16);
    expect(await f.send(f.connector, { type: 'add_code_work_subscribe', request_id })).toEqual({ type: 'add_code_work_ready', request_id });
    const packet: TicketPacket = { header: { extension: 'trusted_add_code_v1', revision: 6, origin: f.origin, ticket_id: f.ticket, request_id: randomHex(16) }, enc: randomHex(32), ciphertext: 'ac'.repeat(4112) };
    expect(await (await f.post('ticket', packet)).json()).toEqual({ pending: true });
    expect(await f.connector.next()).toEqual({ type: 'add_code_work_available', request_id });
    const rpc = randomHex(16), frame = { type: 'add_code_ticket_poll', ticket_id: f.ticket };
    expect(await f.send(f.connector, { type: 'add_code_rpc', request_id: rpc, frame })).toEqual({ type: 'add_code_rpc_result', request_id: rpc, response: { type: 'add_code_ticket_packets', ticket_id: f.ticket, packets: [{ packet_hash: await digest(C(packet)), packet }] } });
    f.connector.close(); await f.connector.closed();
    const replacement = await f.connect(f.connectorIdentity), replay = randomHex(16);
    expect(await f.send(replacement, { type: 'add_code_work_subscribe', request_id: replay })).toEqual({ type: 'add_code_work_ready', request_id: replay });
    expect(await f.send(replacement, frame)).toMatchObject({ packets: [{ packet }] });
    const bad = randomHex(16);
    expect(await f.send(replacement, { type: 'add_code_rpc', request_id: bad, frame: { type: 'add_code_ticket_poll', ticket_id: randomHex(16) } })).toEqual({ type: 'add_code_rpc_result', request_id: bad, response: { type: 'error', code: 'unavailable' } });
    expect(logs.mock.calls.some(([line]) => JSON.parse(String(line)).code === 'add_code.work.sent')).toBe(true);
    expect(JSON.stringify(logs.mock.calls)).not.toContain(packet.ciphertext);
  } finally { await f.close(); }
});
it('carries the owning quota scope across the origin object without changing the r6 error', async () => {
  const logs = vi.spyOn(console, 'log').mockImplementation(() => {}), f = await hosted();
  try {
    await f.publish();
    await f.send(f.connector, { type: 'add_code_work_subscribe', request_id: randomHex(16) });
    const poll = () => ({ type: 'add_code_rpc', request_id: randomHex(16), frame: { type: 'add_code_ticket_poll', ticket_id: f.ticket } });
    for (let i = 0; i < 60; i++) expect(await f.send(f.connector, poll())).toMatchObject({ response: { type: 'add_code_ticket_packets' } });
    const refused = poll();
    expect(await f.send(f.connector, refused)).toEqual({ type: 'add_code_rpc_result', request_id: refused.request_id, quota_scope: 'poll_binding', response: { type: 'error', code: 'quota_exceeded' } });
    expect(logs.mock.calls.map(([line]) => JSON.parse(String(line))).filter(row => row.code === 'add_code.quota.blocked')).toEqual([
      { code: 'add_code.quota.blocked', scope: 'poll_binding', channel: 'observation', errorType: 'MailboxError', errorCode: 'quota_exceeded' },
    ]);
    expect(await f.send(f.connector, { type: 'add_code_ticket_close', ticket_id: f.ticket })).toEqual({ type: 'add_code_ticket_closed', ticket_id: f.ticket });
  } finally { await f.close(); }
});
async function enable(stub: ReturnType<typeof env.GATEWAY_RELAY.getByName>) {
  await runInDurableObject(stub, instance => {
    Reflect.set(instance, "env", { ...Reflect.get(instance, "env"), TRUSTED_ADD_CODE_ENABLED: "true" });
  });
}
async function hosted() {
  const f = await fixture(), stub = env.GATEWAY_RELAY.getByName(f.binding), origin = `https://${randomHex(8)}.example`;
  f.a.device.admin = true;
  f.list.signature = await signature(f.owner.signing, "device-list", { body: f.list.body, signer: "owner" });
  await enable(stub);
  await stub.initializeMailbox({ binding: f.binding, connector: f.connector.device, expires: Date.now() + 600000 });
  await setCloudMode(stub, "off");
  const hub = env.GATEWAY_RELAY.getByName(addCodeObjectName(origin)); await enable(hub);
  const sockets: SocketDriver[] = [];
  async function connect(who: Identity) {
    const response = await SELF.fetch(`${origin}/e2e/v1?binding=${f.binding}&endpoint=${who.device.id}`, { headers: { upgrade: "websocket", "cf-connecting-ip": "192.0.2.42" } });
    expect(response.status).toBe(101); response.webSocket!.accept();
    const socket = new SocketDriver(response.webSocket!); sockets.push(socket);
    const challenge = await socket.next() as { body: AuthChallenge };
    socket.socket.send(canonical({ type: "auth", provider: "device-key", challenge: challenge.body, token: null, signature: await signature(who.signing, "transport-auth", challenge.body) }));
    expect(await socket.next()).toMatchObject({ type: "authenticated" }); return socket;
  }
  const registration = await connect(f.connector);
  registration.socket.send(canonical({ type: "register", list: f.list })); await registration.closed();
  const connector = await connect(f.connector), phone = await connect(f.a), ticket = randomHex(16);
  const record: RendezvousRecord = { header: { extension: "trusted_add_code_v1", revision: 6, origin, locator: "H4", record_id: randomHex(16), record_salt: randomHex(16), issued: Date.now(), expires: Date.now() + 590000 }, nonce: randomHex(12), ciphertext: "ba".repeat(16400) };
  const send = async (socket: SocketDriver, frame: unknown) => { socket.socket.send(canonical(frame)); return socket.next(); };
  const post = async (operation: string, value: unknown, headers?: HeadersInit) => worker.fetch(new Request(`${origin}/e2e/v6/add-code/${operation}`, { method: "POST", headers: { "cf-connecting-ip": "192.0.2.77", ...headers }, body: C(value) }), enabledEnv());
  async function publish() {
    expect(await send(connector, { type: "add_code_ticket_register", ticket_id: ticket, header: record.header })).toEqual({ type: "add_code_ticket_registered", ticket_id: ticket });
    expect(await send(phone, { type: "add_code_put", record })).toEqual({ type: "add_code_stored", locator: "H4", record_hash: await digest(C(record)) });
  }
  async function close() { for (const socket of sockets) { if (socket.socket.readyState === WebSocket.OPEN) socket.close(); await socket.closed(); } }
  return { ...f, connectorIdentity: f.connector, stub, hub, origin, record, ticket, connector, phone, connect, send, post, publish, close };
}

it("rejects disabled HTTP before any namespace access", async () => {
  for (const flag of [undefined, "false", "TRUE", "invalid"]) {
    const trap = new Proxy(env, { get(target, key, receiver) {
      if (key === "TRUSTED_ADD_CODE_ENABLED") return flag;
      if (["GATEWAY_RELAY", "ABUSE_GUARD", "RELAY_ACCOUNT"].includes(String(key))) throw Error("storage_touched");
      return Reflect.get(target, key, receiver);
    } });
    for (const operation of ["fetch", "ticket"]) {
      const response = await worker.fetch(new Request(`https://relay.test/e2e/v6/add-code/${operation}`, { method: "POST", body: "BODY_CANARY" }), trap);
      expect(response.status).toBe(404); expect(await response.json()).toEqual({ error: "not_found" });
      expect(response.headers.get("cache-control")).toBe("no-store");
    }
  }
});
it("serves exact add-code availability in the Worker without authentication or namespace access", async () => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const verifier = vi.fn(async () => ({ ok: false as const, code: "unauthorized" as const, status: 401 as const }));
  const trap = new Proxy(enabledEnv(), { get(target, key, receiver) {
    if (["GATEWAY_RELAY", "ABUSE_GUARD", "RELAY_ACCOUNT"].includes(String(key))) throw Error("storage_touched");
    return Reflect.get(target, key, receiver);
  } });
  const response = await createRelayWorker(verifier).fetch(new Request("https://relay.test/e2e/v6/add-code/availability", { headers: { authorization: "Bearer synthetic" } }), trap);
  expect(response.status).toBe(200);
  expect(await response.text()).toBe('{"enabled":true}');
  expect(response.headers.get("content-type")).toBe("application/json");
  expect(response.headers.get("cache-control")).toBe("no-store");
  expect(verifier).not.toHaveBeenCalled();
  expect(logs).toHaveBeenCalledWith(JSON.stringify({ code: "add_code.mode.observed", enabled: true }));
});
it("keeps add-code availability hidden when disabled in every deployment mode", async () => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  for (const mode of ["serving", "paused", "quarantine"]) {
    for (const flag of [undefined, "false", "TRUE", "invalid"]) {
      const trap = new Proxy({ ...env, RELAY_OPERATIONS_MODE: mode }, { get(target, key, receiver) {
        if (key === "TRUSTED_ADD_CODE_ENABLED") return flag;
        if (["GATEWAY_RELAY", "ABUSE_GUARD", "RELAY_ACCOUNT"].includes(String(key))) throw Error("storage_touched");
        return Reflect.get(target, key, receiver);
      } });
      const response = await worker.fetch(new Request("https://relay.test/e2e/v6/add-code/availability"), trap);
      expect(response.status).toBe(404); expect(await response.json()).toEqual({ error: "not_found" });
      expect(response.headers.get("cache-control")).toBe("no-store");
    }
  }
  expect(logs).toHaveBeenCalledWith(JSON.stringify({ code: "add_code.mode.observed", enabled: false }));
});
it("returns not found for non-GET add-code availability regardless of deployment mode", async () => {
  vi.spyOn(console, "log").mockImplementation(() => {});
  for (const mode of ["serving", "paused", "quarantine"]) {
    for (const method of ["POST", "HEAD", "PUT", "PATCH", "DELETE", "OPTIONS"]) {
      const response = await worker.fetch(new Request("https://relay.test/e2e/v6/add-code/availability", { method }), { ...enabledEnv(), RELAY_OPERATIONS_MODE: mode });
      expect(response.status).toBe(404); expect(await response.json()).toEqual({ error: "not_found" });
    }
  }
});
it.each(["paused", "quarantine", "invalid"])("makes add-code availability unavailable like fetch and ticket in %s mode", async mode => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const unavailableEnv = { ...enabledEnv(), RELAY_OPERATIONS_MODE: mode };
  const response = await worker.fetch(new Request("https://relay.test/e2e/v6/add-code/availability"), unavailableEnv);
  expect(response.status).toBe(503);
  const body = await response.text();
  expect(body).toBe('{"error":"temporarily_unavailable"}');
  expect(response.headers.get("cache-control")).toBe("no-store");
  expect(response.headers.get("retry-after")).toBe("1");
  expect(logs).toHaveBeenCalledWith(JSON.stringify({ code: "add_code.ingress.blocked", errorType: "DeploymentMode", errorCode: "temporarily_unavailable" }));
  for (const operation of ["fetch", "ticket"]) {
    const other = await worker.fetch(new Request(`https://relay.test/e2e/v6/add-code/${operation}`, { method: "POST" }), unavailableEnv);
    expect(response.status).toBe(other.status); expect(body).toBe(await other.text());
    expect([...response.headers]).toEqual([...other.headers]);
  }
});
it("does not spend the fetch pre-auth budget on repeated add-code availability probes", async () => {
  vi.spyOn(console, "log").mockImplementation(() => {});
  const f = await hosted();
  try {
    await f.publish();
    for (let i = 0; i <= PRE_AUTH_RATE_LIMIT; i++) {
      const response = await worker.fetch(new Request(`${f.origin}/e2e/v6/add-code/availability`, { headers: { "cf-connecting-ip": "192.0.2.77" } }), enabledEnv());
      expect(response.status).toBe(200); expect(await response.text()).toBe('{"enabled":true}');
    }
    const response = await f.post("fetch", { locator: "H4" });
    expect(response.status).toBe(200); expect(await response.json()).toEqual({ records: [f.record] });
  } finally { await f.close(); }
});
it("makes disabled WSS frames inert before session, quota, or storage access", async () => {
  const store = new MemoryMailboxStorage(), get = vi.spyOn(store, "get"), put = vi.spyOn(store, "put"), scan = vi.spyOn(store, "scan"), send = vi.fn();
  const transport = new MailboxTransport(store, { accept() {}, sockets: () => [], async alarm() {}, async sendWake() { return true; } }, { ...env, TRUSTED_ADD_CODE_ENABLED: "false" });
  const socket = { deserializeAttachment: () => ({ role: "mailbox", session: "not-a-real-session" }), send } as unknown as WebSocket;
  for (const type of ["add_code_put", "add_code_delete", "add_code_ticket_register", "add_code_ticket_poll", "add_code_ticket_result", "add_code_ticket_close", "add_code_subscribe", "add_code_notice"]) await transport.message(socket, canonical({ type }));
  expect(send).toHaveBeenCalledTimes(8);
  expect(send).toHaveBeenCalledWith(canonical({ type: "error", code: "not_found" }));
  expect(get).not.toHaveBeenCalled(); expect(put).not.toHaveBeenCalled(); expect(scan).not.toHaveBeenCalled();
});
it("routes authenticated publication, repeatable public fetch and cancel through real SQLite objects", async () => {
  const f = await hosted();
  try {
    await f.publish();
    for (let i = 0; i < 2; i++) {
      const response = await f.post("fetch", { locator: "H4" });
      expect(response.status).toBe(200); expect(response.headers.get("cache-control")).toBe("no-store");
      expect(await response.json()).toEqual({ records: [f.record] });
    }
    expect(await f.send(f.phone, { type: "add_code_put", record: { ...f.record, nonce: randomHex(12) } })).toEqual({ type: "error", code: "idempotency_conflict" });
    expect(await f.send(f.phone, { type: "add_code_delete", locator: "H4", record_hash: await digest(C(f.record)) })).toEqual({ type: "add_code_deleted", locator: "H4", record_hash: await digest(C(f.record)) });
    const response = await f.post("fetch", { locator: "H4" }); expect(response.status).toBe(404); expect(await response.json()).toEqual({ error: "unavailable" });
    await runInDurableObject(f.hub, (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      expect(store.scan("adc:record:", 10)).toEqual([]); expect(store.scan("pair:", 10)).toEqual([]);
    });
  } finally { await f.close(); }
});
it("enforces WSS role authorization and never puts canaries in diagnostics", async () => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {}), f = await hosted();
  try {
    await f.publish();
    const ordinary = await f.connect(f.b);
    expect(await f.send(ordinary, { type: "add_code_put", record: f.record })).toEqual({ type: "error", code: "forbidden" });
    await ordinary.closed();
    expect(await f.send(f.phone, { type: "add_code_ticket_poll", ticket_id: f.ticket })).toEqual({ type: "error", code: "forbidden" });
    await f.phone.closed();
    const bad = await f.post("fetch", { locator: "H4", code: "CODE_SECRET_CANARY", sas: "SAS_CANARY" });
    expect(bad.status).toBe(400);
    const output = JSON.stringify(logs.mock.calls);
    for (const canary of ["CODE_SECRET_CANARY", "SAS_CANARY", f.record.ciphertext, f.record.header.record_salt, f.record.header.record_id]) expect(output).not.toContain(canary);
    expect(logs.mock.calls.some(([line]) => JSON.parse(String(line)).errorCode === "forbidden")).toBe(true);
    expect(logs.mock.calls.some(([line]) => JSON.parse(String(line)).errorCode === "invalid_shape")).toBe(true);
  } finally { await f.close(); }
});
it.each([false, true])("replays the exact sealed ticket across close and object eviction until completion (closed=%s)", async closed => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {}), f = await hosted();
  try {
    await f.publish();
    const packet: TicketPacket = { header: { extension: "trusted_add_code_v1", revision: 6, origin: f.origin, ticket_id: f.ticket, request_id: randomHex(16) }, enc: randomHex(32), ciphertext: "ac".repeat(4112) };
    expect(await (await f.post("ticket", packet)).json()).toEqual({ pending: true });
    const hash = await digest(C(packet));
    expect(await f.send(f.connector, { type: "add_code_ticket_poll", ticket_id: f.ticket })).toEqual({ type: "add_code_ticket_packets", ticket_id: f.ticket, packets: [{ packet_hash: hash, packet }] });
    const response = { ...packet, enc: randomHex(32), ciphertext: "cd".repeat(32784) };
    expect(await f.send(f.connector, { type: "add_code_ticket_result", packet_hash: hash, packet: response })).toEqual({ type: "add_code_ticket_result_stored", ticket_id: f.ticket });
    if (closed) expect(await f.send(f.connector, { type: "add_code_ticket_close", ticket_id: f.ticket })).toEqual({ type: "add_code_ticket_closed", ticket_id: f.ticket });
    await evictDurableObject(f.hub); await enable(f.hub);
    expect(await (await f.post("ticket", packet)).json()).toEqual({ packet: response });
    await runInDurableObject(f.hub, (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      expect(store.scan("adc:result:", 10)).toHaveLength(1);
    });
    expect(await f.send(f.connector, { type: "add_code_ticket_close", ticket_id: f.ticket })).toEqual({ type: "add_code_ticket_closed", ticket_id: f.ticket });
    await evictDurableObject(f.hub); await enable(f.hub);
    expect(await (await f.post("ticket", packet)).json()).toEqual({ packet: response });
    const wrong = await f.post("ticket", { ...packet, enc: randomHex(32) });
    expect(wrong.status).toBe(404); expect(await wrong.json()).toEqual({ error: "unavailable" });
    expect(await f.send(f.connector, { type: "add_code_ticket_close", ticket_id: f.ticket, completed: true })).toEqual({ type: "add_code_ticket_closed", ticket_id: f.ticket });
    await evictDurableObject(f.hub); await enable(f.hub);
    await runInDurableObject(f.hub, (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      expect(store.scan("adc:result:", 10)).toEqual([]);
      expect(store.get(`adc:route:${f.ticket}`)).toMatchObject({ accepted: hash });
    });
    for (const replay of [packet, { ...packet, enc: randomHex(32) }]) {
      const result = await f.post("ticket", replay);
      expect(result.status).toBe(404); expect(await result.json()).toEqual({ error: "unavailable" });
    }
    expect(logs.mock.calls.some(([line]) => {
      const event = JSON.parse(String(line));
      return event.code === "add_code.failed" && event.operation === "ticket" && event.errorCode === "unavailable";
    })).toBe(true);
  } finally { await f.close(); }
});
it("physically deletes expired ciphertext from an alarm without any fetch", async () => {
  const f = await hosted();
  try {
    f.record.header.expires = Date.now() + 60000;
    await f.publish();
    await runInDurableObject(f.hub, (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      const route = store.get<{ header: { expires: number } }>(`adc:route:${f.ticket}`)!;
      route.header.expires = Date.now() - 1; store.put(`adc:route:${f.ticket}`, route);
    });
    expect(await runDurableObjectAlarm(f.hub)).toBe(true);
    await runInDurableObject(f.hub, (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      expect(store.scan("adc:record:", 10)).toEqual([]);
    });
  } finally { await f.close(); }
});
it("deletes all remote rendezvous material with its binding", async () => {
  const f = await hosted();
  try {
    await f.publish(); await f.stub.deleteMailbox();
    const response = await f.post("fetch", { locator: "H4" }); expect(response.status).toBe(404);
    await runInDurableObject(f.hub, (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      expect(store.scan("adc:record:", 10)).toEqual([]);
    });
  } finally { await f.close(); }
});

it("bounds cleanup over WSS without rescheduling the shared origin alarm on retries or refusals", async () => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {}), f = await hosted();
  try {
    await f.publish();
    const before = await runInDurableObject(f.hub, (_instance, state) => state.storage.getAlarm());
    const frame = { type: "add_code_ticket_close", ticket_id: f.ticket }, ack = { type: "add_code_ticket_closed", ticket_id: f.ticket };
    expect(await f.send(f.connector, frame)).toEqual(ack);
    for (let i = 0; i < 120; i++) expect(await f.send(f.connector, frame)).toEqual(ack);
    expect(await f.send(f.connector, frame)).toEqual({ type: "error", code: "quota_exceeded" });
    const after = await runInDurableObject(f.hub, (_instance, state) => state.storage.getAlarm());
    expect(after).toBe(before);
    expect(logs.mock.calls.some(([line]) => JSON.parse(String(line)).errorCode === "quota_exceeded")).toBe(true);
  } finally { await f.close(); }
});

it("applies authenticated-account fetch quotas across source IPs at ingress", async () => {
  const f = await hosted();
  try {
    await f.publish();
    for (let i = 0; i < 30; i++) {
      const response = await f.post("fetch", { locator: "H4" }, { authorization: "Bearer synthetic", "cf-connecting-ip": `192.0.2.${i + 1}` });
      expect(response.status).toBe(200);
    }
    const response = await f.post("fetch", { locator: "H4" }, { authorization: "Bearer synthetic", "cf-connecting-ip": "192.0.2.99" });
    expect(response.status).toBe(429); expect(await response.json()).toEqual({ error: "quota_exceeded" });
    expect(response.headers.get("cache-control")).toBe("no-store");
  } finally { await f.close(); }
});

it("rejects direct dormant RPCs without creating the rendezvous table", async () => {
  const origin = `https://${randomHex(8)}.example`, hub = env.GATEWAY_RELAY.getByName(addCodeObjectName(origin));
  expect(await hub.addCodeMember({ type: "add_code_put" }, { binding: "gw-synthetic", endpoint: randomHex(16), connector: false, admin: true, ip: "unknown" }, origin)).toEqual({ ok: false, code: "not_found", status: 404 });
  expect(await hub.addCodeReadAdmission(origin, "unknown")).toEqual({ ok: false, code: "not_found", status: 404 });
  const response = await hub.addCodePublic(new Request(`${origin}/e2e/v6/add-code/fetch`, { method: "POST", body: C({ locator: "H4" }) }));
  expect(response.status).toBe(404);
  await runInDurableObject(hub, (_instance, state) => {
    expect(state.storage.sql.exec("SELECT name FROM sqlite_master WHERE name='e2e_mailbox'").toArray()).toEqual([]);
    expect(state.storage.kv.get("add-code-origin")).toBeUndefined();
  });
});
it("continues original-expiry cleanup after the deployment flag is disabled", async () => {
  const f = await hosted();
  try {
    await f.publish();
    await runInDurableObject(f.hub, (instance, state) => {
      Reflect.set(instance, "env", { ...Reflect.get(instance, "env"), TRUSTED_ADD_CODE_ENABLED: "false" });
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      const route = store.get<{ header: { expires: number } }>(`adc:route:${f.ticket}`)!;
      route.header.expires = Date.now() - 1; store.put(`adc:route:${f.ticket}`, route);
    });
    expect(await runDurableObjectAlarm(f.hub)).toBe(true);
    await runInDurableObject(f.hub, (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      expect(store.scan("adc:record:", 10)).toEqual([]);
    });
  } finally { await f.close(); }
});
it("diagnoses ingress refusal without exposing bearer or body material", async () => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const request = () => new Request("https://relay.test/e2e/v6/add-code/fetch", { method: "POST", headers: { authorization: "Bearer AUTH_CANARY" }, body: "BODY_CANARY" });
  const paused = await worker.fetch(request(), { ...enabledEnv(), RELAY_OPERATIONS_MODE: "paused" });
  expect(paused.status).toBe(503);
  const deniedWorker = createRelayWorker(async () => ({ ok: false, code: "unauthorized", status: 401 }));
  const denied = await deniedWorker.fetch(request(), enabledEnv()); expect(denied.status).toBe(401);
  for (const code of ["temporarily_unavailable", "unauthorized"]) expect(logs.mock.calls.some(([line]) => JSON.parse(String(line)).errorCode === code)).toBe(true);
  for (const canary of ["AUTH_CANARY", "BODY_CANARY"]) expect(JSON.stringify(logs.mock.calls)).not.toContain(canary);
});

it("journals interrupted binding cleanup and completes it from the alarm after authority revocation", async () => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {}), f = await hosted();
  try {
    await f.publish();
    await runInDurableObject(f.stub, instance => {
      const current = Reflect.get(instance, "env");
      Reflect.set(instance, "env", { ...current, GATEWAY_RELAY: { getByName() { return { async addCodeDeleteBinding() { throw Error("CLEANUP_EXCEPTION_CANARY"); } }; } } });
    });
    await runInDurableObject(f.stub, async instance => { await expect(instance.deleteMailbox()).rejects.toThrow("temporarily_unavailable"); });
    await runInDurableObject(f.stub, (instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      expect(store.get("deleted")).toBeTruthy();
      expect(state.storage.kv.get("add-code-cleanup")).toEqual([{ origin: f.origin, binding: f.binding }]);
      Reflect.set(instance, "env", { ...Reflect.get(instance, "env"), GATEWAY_RELAY: env.GATEWAY_RELAY });
    });
    expect(logs.mock.calls.some(([line]) => JSON.parse(String(line)).errorCode === "add_code_cleanup_pending")).toBe(true);
    expect(JSON.stringify(logs.mock.calls)).not.toContain("CLEANUP_EXCEPTION_CANARY");
    expect(await runDurableObjectAlarm(f.stub)).toBe(true);
    const response = await f.post("fetch", { locator: "H4" }); expect(response.status).toBe(404);
    await runInDurableObject(f.stub, (_instance, state) => { expect(state.storage.kv.get("add-code-cleanup")).toBeUndefined(); });
  } finally { await f.close(); }
});

it("persists a revocation fence when cleanup reaches the origin before registration", async () => {
  const origin = `https://${randomHex(8)}.example`, binding = `gw-${randomHex(8)}`, hub = env.GATEWAY_RELAY.getByName(addCodeObjectName(origin));
  await enable(hub); await hub.addCodeDeleteBinding(origin, binding);
  const header = { extension: "trusted_add_code_v1", revision: 6, origin, locator: "H4", record_id: randomHex(16), record_salt: randomHex(16), issued: Date.now(), expires: Date.now() + 600_000 };
  // The established missing-address label; callers never send a raw string.
  expect(await hub.addCodeMember({ type: "add_code_ticket_register", ticket_id: randomHex(16), header }, { binding, endpoint: randomHex(16), connector: true, admin: false, ip: await digest(utf8("unknown")) }, origin)).toEqual({ ok: false, code: "pair_used", status: 409 });
});

it("negotiates r6 only on an enabled ordinary connector socket and diagnoses refusals", async () => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {}), f = await hosted();
  try {
    const subscribe = { type: "add_code_subscribe", revision: 6 };
    const ready = { type: "add_code_ready", revision: 6, channels: ["ticket", "status", "survivor_evidence"] };
    expect(await f.send(f.connector, subscribe)).toEqual(ready);
    expect(await f.send(f.connector, subscribe)).toEqual(ready);
    expect(await f.send(f.connector, { ...subscribe, revision: 5 })).toEqual({ type: "error", code: "unsupported_version" });
    expect(await f.send(f.phone, subscribe)).toEqual({ type: "error", code: "forbidden" });
    await f.phone.closed();
    for (const errorCode of ["unsupported_version", "forbidden"]) expect(logs.mock.calls.some(([line]) => JSON.parse(String(line)).errorCode === errorCode)).toBe(true);
  } finally { await f.close(); }
});

it("stores and acknowledges separate notices without spending Pair slots, preserving exact retries", async () => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {}), f = await hosted();
  try {
    const pair_id = randomHex(16), target = f.a.device;
    const header = { v: 1, mode: "e2e_v1", binding: f.binding, epoch: 1, sender: f.connectorIdentity.device.id, seq: 1, id: randomHex(16), time: Date.now(), notify_class: "silent", bucket: 1024, nonce: randomHex(12), recipients: [{ id: target.id, key_id: target.key_id }] };
    const unsigned = { header, wraps: [{ id: target.id, enc: randomHex(32), ct: randomHex(48) }], ciphertext: randomHex(1040) };
    const envelope = { ...unsigned, signature: await signature(f.connectorIdentity.signing, "envelope", unsigned) };
    // An A-only cancellation before ticket redemption uses its original Pair route.
    f.connector.socket.send(canonical({ type: "pair", pair_id, envelope }));
    expect(await f.phone.next()).toMatchObject({ type: "pair" });
    const replyUnsigned = {
      ...unsigned,
      header: { ...header, id: randomHex(16), sender: f.b.device.id,
        recipients: [{ id: f.connectorIdentity.device.id, key_id: f.connectorIdentity.device.key_id }] },
      wraps: [{ id: f.connectorIdentity.device.id, enc: randomHex(32), ct: randomHex(48) }],
    };
    const reply = { type: "pair", pair_id, envelope: {
      ...replyUnsigned, signature: await signature(f.b.signing, "envelope", replyUnsigned),
    } };
    const joining = await SELF.fetch(`${f.origin}/e2e/v1?binding=${f.binding}&endpoint=${f.b.device.id}&pair_id=${pair_id}`, { headers: { upgrade: "websocket" } });
    expect(joining.status).toBe(101); joining.webSocket!.accept();
    const provisional = new SocketDriver(joining.webSocket!);
    provisional.socket.send(canonical(reply));
    expect(await f.connector.next()).toEqual(reply);
    provisional.close(); await provisional.closed();
    const frame = { type: "add_code_notice", pair_id, envelope }, receipt = { type: "add_code_notice_stored", pair_id, id: header.id };
    // Legacy readers synchronize lists before their actor owns notices.
    // Durable admission succeeds, but cannot inject a notice into that reply.
    expect(await f.send(f.connector, frame)).toEqual(receipt);
    expect(await f.send(f.phone, { type: "lists", after_epoch: 0, limit: 32 })).toMatchObject({ type: "list_batch" });
    expect(logs.mock.calls.some(([line]) => JSON.parse(String(line)).errorCode === "notice_recipient_not_ready")).toBe(true);
    expect(await f.send(f.phone, { type: "fetch", epoch: 1, sender: f.connectorIdentity.device.id, after: 0, limit: 32 })).toMatchObject({ type: "batch" });
    expect(await f.send(f.connector, frame)).toEqual(receipt); expect(await f.phone.next()).toEqual(frame);
    expect(await f.send(f.connector, frame)).toEqual(receipt); expect(await f.phone.next()).toEqual(frame);
    await runInDurableObject(f.stub, (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      expect(store.get<{ packets: unknown[] }>(`pair:${pair_id}`)!.packets).toHaveLength(2);
      expect(store.scan("adc-read:notice:", 65)).toHaveLength(1);
    });
    const changedUnsigned = { ...unsigned, ciphertext: randomHex(1040) }, changed = { ...frame, envelope: { ...changedUnsigned, signature: await signature(f.connectorIdentity.signing, "envelope", changedUnsigned) } };
    expect(await f.send(f.connector, changed)).toEqual({ type: "error", code: "idempotency_conflict" });
    expect(await f.send(f.connector, { ...frame, pair_id: randomHex(16) })).toEqual({ type: "error", code: "unavailable" });
    expect(await f.send(f.connector, { ...frame, envelope: { ...envelope, signature: "00".repeat(64) } })).toEqual({ type: "error", code: "invalid_envelope" });
    for (const errorCode of ["idempotency_conflict", "unavailable", "invalid_envelope"]) expect(logs.mock.calls.some(([line]) => JSON.parse(String(line)).errorCode === errorCode)).toBe(true);
    expect(JSON.stringify(logs.mock.calls)).not.toContain(envelope.ciphertext);
    const rotate = (device: typeof target) => ({ ...device, key_id: randomHex(16), enc_key: randomHex(32) });
    const body = { ...f.list.body, epoch: 2, previous: await digest(C(f.list)),
      connector: rotate(f.list.body.connector), devices: f.list.body.devices.map(rotate) };
    const successor = { body, signer: "owner", signature: await signature(f.owner.signing, "device-list", { body, signer: "owner" }) };
    f.connector.socket.send(canonical({ type: "register", list: successor }));
    await f.connector.closed(); await f.phone.closed();
    const connector = await f.connect(f.connectorIdentity), phone = await f.connect(f.a);
    expect(await f.send(phone, { type: "fetch", epoch: 2, sender: f.connectorIdentity.device.id, after: 0, limit: 32 })).toMatchObject({ type: "batch" });
    // The independent evidence remains admissible to its historical route,
    // but a new socket cannot decrypt a predecessor-key delivery.
    expect(await f.send(connector, frame)).toEqual(receipt);
    expect(await f.send(phone, { type: "lists", after_epoch: 1, limit: 32 })).toMatchObject({ type: "list_batch" });
    expect(logs.mock.calls.some(([line]) => JSON.parse(String(line)).errorCode === "notice_recipient_key_changed")).toBe(true);
    // Frozen Pair replies have the same historical-key constraint. Their
    // exact replay remains admitted, without interrupting a rotated reader.
    connector.socket.send(canonical({ type: "pair", pair_id, envelope }));
    expect(await f.send(phone, { type: "lists", after_epoch: 1, limit: 32 })).toMatchObject({ type: "list_batch" });
    expect(logs.mock.calls.some(([line]) => JSON.parse(String(line)).errorCode === "pair_recipient_key_changed")).toBe(true);
  } finally { await f.close(); }
});

// #3239: device-code address counters use keyed names at the real call sites.
const KEYED = /^k[0-9a-f]{16}\.[0-9a-f]{64}$/, MEMBER_IP = "192.0.2.42", PUBLIC_IP = "192.0.2.77";
const sqlRows = (stub: ReturnType<typeof env.GATEWAY_RELAY.getByName>, prefix: string) => runInDurableObject(stub, (_instance, state) =>
  new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work)).scan<unknown>(prefix, 4096));
const keyedNames = async (ip: string, config: Parameters<typeof deviceAddressKeys>[0] = env) => deviceAddressKeys(config).names(await digest(utf8(ip)));

it("charges, saves and compares only keyed address names on member sockets and the public fetch", async () => {
  const f = await hosted();
  try {
    await f.publish();
    const response = await f.post("fetch", { locator: "H4" });
    expect(response.headers.get("cache-control")).toBe("no-store");
    const member = await keyedNames(MEMBER_IP), visitor = await keyedNames(PUBLIC_IP);
    const hub = await sqlRows(f.hub, "adc:");
    const quota = hub.filter(row => /^adc:(quota:(member|verify|create|ticket|fetch)-ip|cleanup-quota:ip):/.test(row.key));
    expect(quota.map(row => row.key).sort()).toEqual([`adc:quota:create-ip:${member[0]}`, `adc:quota:fetch-ip:${visitor[0]}`, `adc:quota:member-ip:${member[0]}`].sort());
    for (const row of quota) expect(row.key.split(":").at(-1)).toMatch(KEYED);
    // The route keeps the creator's keyed names; publishing by the same address charged one creation.
    expect(hub.find(row => row.key === `adc:route:${f.ticket}`)?.value).toMatchObject({ creationIp: { ids: member } });
    expect((hub.find(row => row.key === `adc:quota:create-ip:${member[0]}`)?.value as number[]).length).toBe(1);
    const attachments = await runInDurableObject(f.stub, (_instance, state) => state.getWebSockets().map(socket => (socket.deserializeAttachment() as { ip?: unknown }).ip));
    expect(attachments.length).toBeGreaterThan(0);
    for (const ip of attachments) expect(ip).toEqual({ ids: member });
    const saved = JSON.stringify([hub, attachments, await sqlRows(f.stub, "adc-read:")]);
    for (const hidden of [MEMBER_IP, PUBLIC_IP, await digest(utf8(MEMBER_IP)), await digest(utf8(PUBLIC_IP)), String(env.RELAY_ABUSE_KEY)]) expect(saved).not.toContain(hidden);
  } finally { await f.close(); }
});

it("hands a legacy fetch history to the keyed name once, so only the remaining attempt is admitted", async () => {
  const f = await hosted();
  try {
    const label = await digest(utf8(PUBLIC_IP)), now = Date.now();
    await runInDurableObject(f.hub, (_instance, state) => new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work))
      .put(`adc:quota:fetch-ip:${label}`, Array(29).fill(now), now + 3_600_000));
    expect(await (await f.post("fetch", { locator: "H4" })).json()).not.toEqual({ error: "quota_exceeded" });
    expect(await (await f.post("fetch", { locator: "H4" })).json()).toEqual({ error: "quota_exceeded" });
    const [name] = await keyedNames(PUBLIC_IP), rows = await sqlRows(f.hub, "adc:quota:fetch-ip:");
    expect(rows.map(row => row.key)).toEqual([`adc:quota:fetch-ip:${name}`]);
    expect((rows[0]!.value as number[]).length).toBe(30);
  } finally { await f.close(); }
});

it("interrupts an old member connection once, before charging, when its saved names miss the new key", async () => {
  const f = await hosted();
  try {
    const rotation = { RELAY_ABUSE_PREVIOUS_KEY: env.RELAY_ABUSE_KEY, RELAY_ABUSE_KEY: "synthetic-next-abuse-key-that-is-at-least-32-bytes", RELAY_ABUSE_CUTOVER_AT: String(Math.floor(Date.now() / 1000) - 300) };
    // Both objects see the new configuration, as after a wake from hibernation.
    for (const stub of [f.stub, f.hub]) await runInDurableObject(stub, instance => {
      Reflect.set(instance, "env", { ...Reflect.get(instance, "env"), ...rotation }); Reflect.set(instance, "mailboxPersonalityValue", undefined);
    });
    const before = [await sqlRows(f.hub, "adc:"), await sqlRows(f.stub, "adc-read:")];
    const register = { type: "add_code_ticket_register", ticket_id: f.ticket, header: f.record.header };
    expect(await f.send(f.connector, register)).toEqual({ type: "error", code: "temporarily_unavailable" });
    expect(await f.connector.closed()).toEqual({ code: 4401, reason: "temporarily_unavailable" });
    // Nothing was charged, saved or replayed for the interrupted operation.
    expect([await sqlRows(f.hub, "adc:"), await sqlRows(f.stub, "adc-read:")]).toEqual(before);
    const again = await f.connect(f.connectorIdentity);
    expect(await f.send(again, register)).toEqual({ type: "add_code_ticket_registered", ticket_id: f.ticket });
    const names = await keyedNames(MEMBER_IP, { ...env, ...rotation });
    expect(names).toHaveLength(2);
    for (const name of names) expect((await sqlRows(f.hub, `adc:quota:member-ip:${name}`)).length).toBe(1);
    // A connection with every active name continues without interruption.
    expect(await f.send(again, { type: "add_code_ticket_close", ticket_id: f.ticket })).toEqual({ type: "add_code_ticket_closed", ticket_id: f.ticket });
  } finally { await f.close(); }
});

it("refuses a member device-code frame content-free when the abuse key configuration is invalid", async () => {
  const f = await hosted();
  try {
    await runInDurableObject(f.stub, instance => { Reflect.set(instance, "env", { ...Reflect.get(instance, "env"), RELAY_ABUSE_KEY: "short" }); Reflect.set(instance, "mailboxPersonalityValue", undefined); });
    const before = [await sqlRows(f.hub, "adc:"), await sqlRows(f.stub, "adc-read:")];
    expect(await f.send(f.connector, { type: "add_code_ticket_register", ticket_id: f.ticket, header: f.record.header })).toEqual({ type: "error", code: "temporarily_unavailable" });
    expect([await sqlRows(f.hub, "adc:"), await sqlRows(f.stub, "adc-read:")]).toEqual(before);
    expect(await f.send(f.connector, { type: "fetch", epoch: 1, sender: f.a.device.id, after: 0, limit: 8 })).toMatchObject({ type: "batch" });
    expect(f.connector.socket.readyState).toBe(WebSocket.OPEN);
  } finally { await f.close(); }
});

// Cleanup reserved at route admission charges no address on its first owned
// completion, so a socket saved before a key change completes it and keeps chat.
it("completes the first ticket close, direct or wrapped, and the phone's delete on sockets saved before a key change (#3239)", async () => {
  const rotation = { RELAY_ABUSE_PREVIOUS_KEY: String(env.RELAY_ABUSE_KEY), RELAY_ABUSE_KEY: "synthetic-next-abuse-key-that-is-at-least-32-bytes", RELAY_ABUSE_CUTOVER_AT: String(Math.floor(Date.now() / 1000) - 300) };
  for (const wrapped of [false, true]) {
    const f = await hosted();
    try {
      await f.publish();
      const work = randomHex(16);
      if (wrapped) expect(await f.send(f.connector, { type: "add_code_work_subscribe", request_id: work })).toEqual({ type: "add_code_work_ready", request_id: work });
      const chat = async (socket: SocketDriver, sender: string) => expect(await f.send(socket, { type: "fetch", epoch: 1, sender, after: 0, limit: 8 })).toMatchObject({ type: "batch" });
      await chat(f.connector, f.a.device.id); await chat(f.phone, f.connectorIdentity.device.id);
      for (const stub of [f.stub, f.hub]) await runInDurableObject(stub, instance => {
        Reflect.set(instance, "env", { ...Reflect.get(instance, "env"), ...rotation }); Reflect.set(instance, "mailboxPersonalityValue", undefined);
      });
      const quotas = async () => [(await sqlRows(f.hub, "adc:")).filter(row => row.key.includes("quota")), await sqlRows(f.stub, "adc-read:")], before = await quotas();
      const record_hash = await digest(C(f.record));
      expect(await f.send(f.phone, { type: "add_code_delete", locator: "H4", record_hash })).toEqual({ type: "add_code_deleted", locator: "H4", record_hash });
      await chat(f.phone, f.connectorIdentity.device.id);
      const close = { type: "add_code_ticket_close", ticket_id: f.ticket, completed: true }, closed = { type: "add_code_ticket_closed", ticket_id: f.ticket };
      const send = async (frame: unknown) => {
        if (!wrapped) return f.send(f.connector, frame);
        const request_id = randomHex(16), reply = await f.send(f.connector, { type: "add_code_rpc", request_id, frame });
        expect(reply).toMatchObject({ type: "add_code_rpc_result", request_id }); return (reply as { response: unknown }).response;
      };
      expect(await send(close)).toEqual(closed);
      await chat(f.connector, f.a.device.id);
      expect(await quotas()).toEqual(before);
      expect([f.connector, f.phone].map(socket => socket.socket.readyState)).toEqual([WebSocket.OPEN, WebSocket.OPEN]);
      // A repeated close charges the address: the one interruption, before it spends.
      expect(await send(close)).toEqual({ type: "error", code: "temporarily_unavailable" });
      expect(await f.connector.closed()).toEqual({ code: 4401, reason: "temporarily_unavailable" });
      expect(await quotas()).toEqual(before);
    } finally { await f.close(); }
  }
});

// The r6 wrapper owns the refusal: correlated and content-free, after setup that needs no address.
async function wrappedR6(change: Record<string, string>) {
  const f = await hosted();
  for (const stub of [f.stub, f.hub]) await runInDurableObject(stub, instance => {
    Reflect.set(instance, "env", { ...Reflect.get(instance, "env"), ...change }); Reflect.set(instance, "mailboxPersonalityValue", undefined);
  });
  const work = randomHex(16);
  expect(await f.send(f.connector, { type: "add_code_work_subscribe", request_id: work })).toEqual({ type: "add_code_work_ready", request_id: work });
  const counters = async () => [await sqlRows(f.hub, "adc:"), await sqlRows(f.stub, "adc-read:")], before = await counters();
  const frames = [{ type: "add_code_ticket_register", ticket_id: f.ticket, header: f.record.header }, { type: "add_code_read_poll", limit: 8 }];
  const refuse = async (frame: unknown) => {
    const request_id = randomHex(16);
    expect(await f.send(f.connector, { type: "add_code_rpc", request_id, frame })).toEqual({ type: "add_code_rpc_result", request_id, response: { type: "error", code: "temporarily_unavailable" } });
  };
  return { f, frames, refuse, unchanged: async () => expect(await counters()).toEqual(before) };
}

it("answers wrapped r6 work on an old connection with the correlated refusal and the one 4401 close", async () => {
  const rotation = { RELAY_ABUSE_PREVIOUS_KEY: String(env.RELAY_ABUSE_KEY), RELAY_ABUSE_KEY: "synthetic-next-abuse-key-that-is-at-least-32-bytes", RELAY_ABUSE_CUTOVER_AT: String(Math.floor(Date.now() / 1000) - 300) };
  for (const index of [0, 1]) {
    const { f, frames, refuse, unchanged } = await wrappedR6(rotation);
    try {
      await refuse(frames[index]);
      expect(await f.connector.closed()).toEqual({ code: 4401, reason: "temporarily_unavailable" });
      await unchanged();
      // The replacement connection reads chat.
      const again = await f.connect(f.connectorIdentity);
      expect(await f.send(again, { type: "fetch", epoch: 1, sender: f.a.device.id, after: 0, limit: 8 })).toMatchObject({ type: "batch" });
    } finally { await f.close(); }
  }
});

it("answers wrapped r6 work on invalid key configuration with the correlated refusal and keeps the socket open", async () => {
  const { f, frames, refuse, unchanged } = await wrappedR6({ RELAY_ABUSE_KEY: "short" });
  try {
    for (const frame of frames) await refuse(frame);
    await unchanged();
    expect(await f.send(f.connector, { type: "fetch", epoch: 1, sender: f.a.device.id, after: 0, limit: 8 })).toMatchObject({ type: "batch" });
    expect(f.connector.socket.readyState).toBe(WebSocket.OPEN);
  } finally { await f.close(); }
});
