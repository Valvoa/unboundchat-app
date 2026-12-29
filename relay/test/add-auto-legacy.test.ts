// SPDX-License-Identifier: MIT
import { env } from "cloudflare:test";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import core from "../../protocol/vectors/trusted-add-auto-v1-r7.json";
import vectors from "../../protocol/vectors/trusted-add-auto-v1-r7-adapter.json";
import { PairingMailbox } from "../src/mailbox/pairing";
import { DeviceKeyAuthProvider } from "../src/mailbox/auth";
import { AddAutoRendezvous } from "../src/mailbox/add-auto";
import { AddCodeReadMailbox } from "../src/mailbox/add-code-read";
import { MailboxTransport } from "../src/mailbox/transport";
import { MemoryMailboxStorage } from "../src/mailbox/storage";
import { deviceAddressKeys } from "../src/mailbox/add-code-address";
import { C, canonical, digest, hex, randomHex, signingBytes, unhex, utf8, type SignedList } from "../src/mailbox/wire";
const l = vectors.grouped_r6_lifecycle, list = core.predecessor as SignedList;
beforeEach(() => { vi.spyOn(console, "log").mockImplementation(() => {}); vi.spyOn(Date, "now").mockReturnValue(l.now); });
afterEach(() => vi.restoreAllMocks());
async function setup() {
  const store = new MemoryMailboxStorage(), os = new MemoryMailboxStorage();
  const origin = () => new AddAutoRendezvous(os, () => l.now);
  const sign = async (body: unknown) => {
    const key = await crypto.subtle.importKey("pkcs8", unhex("302e020100300506032b657004220420" + core.seeds.connector), "Ed25519", false, ["sign"]);
    return hex(new Uint8Array(await crypto.subtle.sign("Ed25519", key, signingBytes("transport-auth", body))));
  };
  const supplied = { ...env, TRUSTED_ADD_AUTO_ENABLED: "true", TRUSTED_ADD_CODE_ENABLED: "true", GATEWAY_RELAY: { getByName() { return {
    async addAutoControl(_origin: string, binding: string, lease: any) { origin().control(binding, lease); return { ok: true }; },
    async addAutoMember(frame: unknown, p: any, url: string) { try { return { ok: true, value: await origin().member(frame, p, url) }; } catch (e) { return { ok: false, code: (e as any).code, status: (e as any).status }; } },
  }; } } } as unknown as Env;
  const transport = () => new MailboxTransport(store, { accept() {}, sockets: () => [], async alarm() {}, async sendWake() { return true; } }, supplied);
  transport().box.provision({ binding: l.route.binding, connector: list.body.connector, expires: l.now + 600000 });
  const provider = new DeviceKeyAuthProvider(store);
  async function connect() {
    const t = transport(), connection = randomHex(16), challenge = await provider.challenge(l.route.r7.header.origin, l.route.binding, list.body.connector.id);
    const session = await t.box.authenticate({ type: "auth", provider: "device-key", challenge, token: null, signature: await sign(challenge) }, connection, l.route.r7.header.origin, provider);
    let a = { role: "mailbox", session: session.id, connection, origin: session.origin };
    const replies: unknown[] = [], socket = { deserializeAttachment: () => structuredClone(a), serializeAttachment(v: typeof a) { a = structuredClone(v); }, send(s: string) { replies.push(JSON.parse(s)); }, close() {} } as unknown as WebSocket;
    const send = async (f: unknown) => { replies.length = 0; await transport().message(socket, canonical(f)); return replies[0] as any; };
    return { session, send, async ready(recovery: boolean) { await send(vectors.recovery.negotiation[recovery ? 3 : 0]!.request); await send({ type: "add_auto_work_subscribe", request_id: randomHex(16) }); await send({type:"add_auto_rpc",request_id:randomHex(16),frame:{type:"add_auto_terminal_probe",revision:7,disposition:"no_admissions"}}); }, async rpc(f: unknown) { const request_id = randomHex(16), r = await send({ type: "add_auto_rpc", request_id, frame: f }); expect(r).toMatchObject({ type: "add_auto_rpc_result", request_id }); return r.response; } };
  }
  const registration = await connect(); await transport().box.register(registration.session.id, list);
  const peer = await connect(); await peer.ready(false);
  return { store, os, supplied, origin, connect, peer };
}
it.each([[true, true], [false, true], [true, false], [false, false]])("runs exact grouped-r6 lifecycle then recovers with r7/r6 flags %s/%s", async (r7, r6) => {
  const f = await setup(); let peer = f.peer;
  for (const step of l.steps) {
    if (step.id === "ticket_poll") await f.origin().ticket(l.ticket_request.packet, l.route.r6.header.origin, "synthetic");
    if (step.id === "reconnected_plan_replay") { f.supplied.TRUSTED_ADD_AUTO_ENABLED = String(r7); f.supplied.TRUSTED_ADD_CODE_ENABLED = String(r6); peer = await f.connect(); await peer.ready(true); }
    if (step.id === "historical_read_poll") await new AddCodeReadMailbox(f.store, () => l.now).request({ type: "add_terminal_fetch", request: l.evidence_request }, l.route.binding, "synthetic");
    if (step.request.value.type === "add_auto_context_register") expect(await peer.rpc({ type: "add_auto_ticket_fence", group_id: l.route.group_id, route_hash: await digest(C(l.route)) })).toMatchObject({ type: "add_auto_ticket_fenced" });
    const request = step.request.value;
    let response: unknown;
    if (step.id === "publish") {
      const lease = f.store.get<any>("adc7-bind:control");
      response = await f.origin().member(request, { binding: l.route.binding, endpoint: l.route.requester.id, connector: false, admin: true, ip: "synthetic", auto: lease }, l.route.r7.header.origin);
    } else response = await peer.rpc(request);
    expect(hex(C(request))).toBe(step.request.canonical);
    expect(hex(C(response)), step.id).toBe(step.reply.canonical);
  }
  expect(f.store.scan("adc-read:plan:", 4096)).toHaveLength(1);
  expect(f.store.scan("adc7-bind:group:", 4096)).toHaveLength(1);
});
it("refuses recovery initial legacy plan without new plan capacity and rejects nested/unknown legacy operations", async () => {
  const f = await setup();
  for (const step of l.steps.slice(0, 8)) {
    if (step.id === "publish") await f.origin().member(step.request.value, { binding: l.route.binding, endpoint: l.route.requester.id, connector: false, admin: true, ip: "synthetic" }, l.route.r7.header.origin);
    else { if (step.request.value.type === "add_auto_context_register") await f.peer.rpc({ type: "add_auto_ticket_fence", group_id: l.route.group_id, route_hash: await digest(C(l.route)) }); if (step.id === "ticket_poll") await f.origin().ticket(l.ticket_request.packet, l.route.r6.header.origin, "synthetic"); await f.peer.rpc(step.request.value); }
  }
  const peer = await f.connect(); await peer.ready(true);
  const initial = l.steps.find(s => s.id === "initial_plan")!.request.value;
  expect(await peer.rpc(initial)).toEqual({ type: "error", code: "not_found" });
  expect(f.store.scan("adc-read:plan:", 4096)).toEqual([]);
  for (const type of ["add_code_plan_register_extra", "add_code_ticket_register", "add_auto_rpc", "add_auto_legacy_recover"]) expect(await peer.rpc({ type: "add_auto_legacy_recover", group_id: l.route.group_id, frame: { type } })).toEqual({ type: "error", code: "unknown_operation" });
});
it("dispatches the exact relay RPC inventory and rejects response/public frames and prefix/suffix lookalikes", async () => {
  const allowed = new Set(["add_auto_terminal_probe", "add_auto_terminal_fence", "add_auto_group_terminal", "add_auto_group_register", "add_auto_group_inspect", "add_auto_group_close", "add_auto_context_register", "add_auto_plan_register", "add_auto_ticket_poll", "add_auto_ticket_fence", "add_auto_ticket_refusal", "add_auto_ticket_result", "add_auto_read_poll", "add_auto_read_result", "add_auto_notice", "add_auto_legacy_recover"]);
  const samples = vectors.frames.filter(s => typeof s.value.type === "string");
  expect(new Set(samples.filter(s => allowed.has(s.value.type)).map(s => s.value.type))).toEqual(allowed);
  for (const sample of samples) {
    const f = await setup();
    const peer = await f.connect(); await peer.ready(false);
    const response = await peer.rpc(sample.value);
    if (allowed.has(sample.value.type)) expect(response.code, sample.value.type).not.toBe("unknown_operation");
    else expect(response).toEqual({ type: "error", code: "unknown_operation" });
    for (const type of ["x_" + sample.value.type, sample.value.type + "_extra"]) expect(await peer.rpc({ ...sample.value, type })).toEqual({ type: "error", code: "unknown_operation" });
  }
});

it("records the captured socket generation atomically with the initial binding reservation", async () => {
  const f = await setup(), namespace = f.supplied.GATEWAY_RELAY;
  f.supplied.GATEWAY_RELAY = { getByName(name: string) {
    const origin = namespace.getByName(name);
    return { addAutoControl: origin.addAutoControl.bind(origin), async addAutoMember(frame: unknown, p: any, url: string) {
      expect(f.store.get<any>("adc7-bind:group:" + l.route.group_id)).toMatchObject({ phase: "reserved", generation: p.auto.generation });
      return origin.addAutoMember(frame, p, url);
    } };
  } } as unknown as typeof namespace;
  const step = l.steps[0]!;
  expect(await f.peer.rpc(step.request.value)).toEqual(step.reply.value);
  expect(f.store.get<any>("adc7-bind:group:" + l.route.group_id)).toMatchObject({ phase: "registered", generation: 1 });
});

it("refuses new reservations while an earlier origin propagation is unknown", async () => {
  const f = await setup(), origin = l.route.r7.header.origin;
  f.store.put("add-code-origin:synthetic", { origin, binding: l.route.binding });
  const control = f.store.get<any>("adc7-bind:control"); f.store.put("adc7-bind:control", { ...control, pending: [origin] });
  f.supplied.GATEWAY_RELAY = { getByName() { return { async addAutoControl() { throw Error("SECRET_UNKNOWN_MODE"); } }; } } as unknown as typeof f.supplied.GATEWAY_RELAY;
  expect(await f.peer.rpc(l.steps[0]!.request.value)).toEqual({ type: "error", code: "temporarily_unavailable" });
  expect(f.store.scan("adc7-bind:group:", 8)).toEqual([]);
  expect(f.store.scan("pair:", 8)).toEqual([]);
});

it("refuses a superseded C socket publishing a new grouped Pair ciphertext", async () => {
  const f = await setup(), pair = new PairingMailbox(f.store, () => l.now);
  pair.reserve(vectors.route.r7.pair_id, vectors.route.group_id, vectors.route.binding, list.body.connector, vectors.route.requester, vectors.route.expires);
  pair.select(vectors.route.r7.pair_id, vectors.context.joiner.id, vectors.context.joiner);
  const newer = await f.connect(); await newer.ready(false);
  expect(await f.peer.send(vectors.chain_transport.result.value)).toEqual({ type: "error", code: "not_found" });
  expect(pair.route(vectors.route.r7.pair_id, vectors.route.binding).packets).toEqual([]);
});

it("charges bridged r6 and r7 observations once against the same reserve and retains mutation capacity", async () => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const f = await setup();
  for (const step of l.steps.slice(0, 8)) {
    if (step.id === "publish") await f.origin().member(step.request.value, { binding: l.route.binding, endpoint: l.route.requester.id, connector: false, admin: true, ip: "synthetic" }, l.route.r7.header.origin);
    else {
      if (step.id === "ticket_poll") await f.origin().ticket(l.ticket_request.packet, l.route.r6.header.origin, "synthetic");
      if (step.request.value.type === "add_auto_context_register") expect(await f.peer.rpc({ type: "add_auto_ticket_fence", group_id: l.route.group_id, route_hash: await digest(C(l.route)) })).toMatchObject({ type: "add_auto_ticket_fenced" });
      expect(await f.peer.rpc(step.request.value)).toEqual(step.reply.value);
    }
  }
  // A socket without a saved address charges the keyed missing-address name (#3239).
  const [unknown] = await deviceAddressKeys(env).names(await digest(utf8("unknown")));
  const key = "adc-read:quota:member-binding", ipKey = `adc-read:quota:member-ip:${unknown}`;
  const before = f.store.get<number[]>(key)!.length;
  const bridge = { type: "add_auto_legacy_recover", group_id: l.route.group_id, frame: { type: "add_code_read_poll", limit: 8 } };
  expect(await f.peer.rpc(bridge)).toMatchObject({ type: "add_auto_legacy_recovered", response: { type: "add_code_read_requests", requests: [] } });
  expect(f.store.get<number[]>(key)).toHaveLength(before + 1);
  for (let i = before + 1; i < 80; i++) {
    const frame = i % 2 ? bridge : { type: "add_auto_read_poll", channel: "status", limit: 8 };
    expect((await f.peer.rpc(frame)).type).not.toBe("error");
  }
  expect(await f.peer.rpc(bridge)).toEqual({ type: "error", code: "quota_exceeded" });
  expect(await f.peer.rpc({ type: "add_auto_read_poll", channel: "survivor_evidence", limit: 8 })).toEqual({ type: "error", code: "quota_exceeded" });
  expect(f.store.get<number[]>(key)).toHaveLength(80);
  expect(f.store.get<number[]>(ipKey)).toHaveLength(80);
  const plan = l.steps.find(s => s.id === "initial_plan")!;
  expect(await f.peer.rpc(plan.request.value)).toEqual(plan.reply.value);
  expect(f.store.get<number[]>(key)).toHaveLength(81);
  const quota = logs.mock.calls.map(([line]) => JSON.parse(String(line))).filter(v => v.code === "add_code.quota.blocked");
  expect(quota).toContainEqual({ code: "add_code.quota.blocked", scope: "member_binding", channel: "observation", errorType: "MailboxError", errorCode: "quota_exceeded" });
  expect(f.store.get<any>("adc7-bind:control").mode).toBe("creation");
});
