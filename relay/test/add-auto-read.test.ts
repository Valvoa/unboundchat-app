// SPDX-License-Identifier: MIT
import type { SignedList } from "../src/mailbox/wire";
import { env } from "cloudflare:test";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import vectors from "../../protocol/vectors/trusted-add-auto-v1-r7-adapter.json";
import core from "../../protocol/vectors/trusted-add-auto-v1-r7.json";
import { AddAutoBinding } from "../src/mailbox/add-auto-binding";
import { AUTO_GROUP } from "../src/mailbox/add-auto-capacity";
import { MemoryMailboxStorage } from "../src/mailbox/storage";
import { MailboxTransport } from "../src/mailbox/transport";
import { C, digest, unhex, hex, utf8 } from "../src/mailbox/wire";

const predecessor = core.predecessor as SignedList;

beforeEach(() => { vi.spyOn(console, "log").mockImplementation(() => {}); });
afterEach(() => vi.restoreAllMocks());
async function setup() {
  const store = new MemoryMailboxStorage(), sockets: WebSocket[] = [];
  const h = vectors.historical[0]!;
  store.put(AUTO_GROUP + vectors.route.group_id, { route: vectors.route, hash: await digest(C(vectors.route)), phase: "registered", connector: predecessor.body.connector });
  const supplied = { ...env, TRUSTED_ADD_AUTO_ENABLED: "false", TRUSTED_ADD_CODE_ENABLED: "false" };
  const host = { accept(s: WebSocket) { s.accept(); sockets.push(s); }, sockets: () => sockets, async alarm() {}, async sendWake() { return true; } };
  const open = () => new MailboxTransport(store, host, supplied);
  const frame = { type: "add_auto_evidence_fetch", request: h.request, wait_ms: 0 };
  const url = `${vectors.route.r7.header.origin}/e2e/v7/add-auto/status?binding=${vectors.route.binding}`;
  const post = (body = frame) => new Request(url, { method: "POST", body: C(body) });
  const response = { type: "add_auto_evidence_result", request_id: h.request.body.request_id, enc: "aa".repeat(32), ciphertext: "ab".repeat(1040) };
  const save = () => new AddAutoBinding(store).result({ type: "add_auto_read_result", group_id: vectors.route.group_id, request_id: h.request.body.request_id, response }, () => ({ list: predecessor, head: vectors.route.predecessor_hash }));
  return { store, sockets, open, frame, post, response, save, url };
}
it("serves signed historical HTTP reads and cached seals after both creation flags turn off", async () => {
  const f = await setup();
  const pending = await f.open().fetch(f.post()); expect(pending.status).toBe(200); expect(pending.headers.get("cache-control")).toBe("no-store");
  expect(await pending.json()).toEqual({ type: "add_auto_read_pending", request_id: f.frame.request.body.request_id });
  f.save(); const cached = await f.open().fetch(f.post()); expect(await cached.json()).toEqual(f.response);
  const changed = { ...f.response, enc: "bb".repeat(32) };
  expect(() => new AddAutoBinding(f.store).result({ type: "add_auto_read_result", group_id: vectors.route.group_id, request_id: f.response.request_id, response: changed }, () => ({ list: predecessor, head: vectors.route.predecessor_hash }))).toThrow("idempotency_conflict");
});
it("wakes for durable read admission once, without rescanning on exact pending or cached retrieval", async () => {
  const f = await setup(), transport = f.open();
  const wake = vi.spyOn(transport, "wakeAddAutoWork");
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  await transport.fetch(f.post());
  expect(wake).toHaveBeenCalledTimes(1);
  const original = f.store.scan("adc7-bind:job:", 64);
  for (let i = 0; i < 3; i++) {
    expect(await (await transport.fetch(f.post())).json()).toEqual({ type: "add_auto_read_pending", request_id: f.frame.request.body.request_id });
  }
  expect(wake).toHaveBeenCalledTimes(1);
  expect(f.store.scan("adc7-bind:job:", 64)).toEqual(original);
  f.save();
  expect(await (await transport.fetch(f.post())).json()).toEqual(f.response);
  expect(wake).toHaveBeenCalledTimes(1);
  expect(logs.mock.calls.some(([line]) => String(line).includes('"phase":"pending_retrieval"'))).toBe(true);
});
it("attaches an HTTP wait to durable admission and pushes a result stored during the wait", async () => {
  const f = await setup(), transport = f.open();
  const pending = transport.fetch(f.post({ ...f.frame, wait_ms: 25000 }));
  await vi.waitFor(() => expect(f.store.scan("adc7-bind:job:", 64)).toHaveLength(1));
  f.save(); await transport.alarm();
  expect(await (await pending).json()).toEqual(f.response);
});
it("preserves cached evidence after an HTTP wait and transport reconstruction", async () => {
  const f = await setup(), first = f.open();
  const pending = first.fetch(f.post({ ...f.frame, wait_ms: 25000 }));
  await vi.waitFor(() => expect(f.store.scan("adc7-bind:job:", 64)).toHaveLength(1));
  f.save(); await first.alarm(); expect(await (await pending).json()).toEqual(f.response);
  expect(await (await f.open().fetch(f.post())).json()).toEqual(f.response);
});
it("rejects invalid historical proofs generically with a content-free diagnostic", async () => {
  const capture = vi.spyOn(console, "log").mockImplementation(() => {});
  const f = await setup();
  const response = await f.open().fetch(f.post({ ...f.frame, request: { ...f.frame.request, signature: "00".repeat(64) } }));
  expect(response.status).toBe(404); expect(await response.json()).toEqual({ error: "unavailable" });
  const logs = capture.mock.calls.map(([line]) => String(line));
  expect(logs.some(line => line.includes('"errorCode":"unavailable"'))).toBe(true);
  expect(logs.join(" ")).not.toContain(f.frame.request.signature);
});
it("releases an aborted HTTP evidence wait while leaving the durable request available", async () => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const f = await setup(), transport = f.open(), controller = new AbortController();
  const pending = transport.fetch(new Request(f.post({ ...f.frame, wait_ms: 25000 }), { signal: controller.signal }));
  await vi.waitFor(() => expect(f.store.scan("adc7-bind:job:", 64)).toHaveLength(1));
  controller.abort();
  try {
    const finished = await Promise.race([pending, new Promise<null>(resolve => setTimeout(() => resolve(null), 100))]);
    expect(finished).not.toBeNull();
    expect(logs.mock.calls.some(([line]) => String(line).includes("add_auto.read.cancelled"))).toBe(true);
    expect(await finished!.json()).toEqual({ type: "add_auto_read_pending", request_id: f.frame.request.body.request_id });
    f.save(); expect(await (await f.open().fetch(f.post())).json()).toEqual(f.response);
  } finally { f.save(); await transport.alarm(); await pending; }
});
it("charges member evidence observations against the shared binding work reserve", async () => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const f = await setup(), transport = f.open(), reads = new AddAutoBinding(f.store);
  const session = { id: "aa".repeat(32), connection: "bb".repeat(16), subject: "device", binding: vectors.route.binding, endpoint: vectors.route.requester.id, expires: Date.now() + 60000, origin: vectors.route.r7.header.origin, epoch: 1, listHash: vectors.route.predecessor_hash, provider: "device-key" as const };
  vi.spyOn(transport.box, "session").mockReturnValue(session); vi.spyOn(transport.box, "currentList").mockReturnValue(predecessor);
  const principal = { binding: session.binding, endpoint: session.endpoint, connector: false, admin: true, ip: "member" };
  for (let i = 0; i < 80; i++) reads.work(principal, true);
  const invoke = Reflect.get(transport, "autoReadRequest").bind(transport);
  await expect(invoke({ ...f.frame, type: "add_auto_member_fetch" }, session.binding, session.origin, principal.ip, session)).rejects.toThrow("quota_exceeded");
  expect(logs.mock.calls.some(([line]) => String(line).includes('"scope":"member_binding"'))).toBe(true);
});
it("fails closed when a cached read push observes clock rollback", async () => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {}), f = await setup(), transport = f.open();
  await transport.fetch(f.post()); f.save();
  const now = Date.now(), finish = vi.fn();
  Reflect.get(transport, "autoHttp").add({ id: f.frame.request.body.request_id, deadline: now + 10000, finish });
  vi.spyOn(Date, "now").mockReturnValue(now - 1000);
  Reflect.get(transport, "deliverAutoReads").call(transport);
  expect(finish).toHaveBeenCalledWith({ type: "error", code: "unavailable" });
  expect(logs.mock.calls.some(([line]) => String(line).includes('"errorCode":"unavailable"'))).toBe(true);
});
it.each(["rotate", "remove"] as const)("denies and diagnoses cached member delivery after %s", async change => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {}), f = await setup(), transport = f.open();
  const reads = new AddAutoBinding(f.store), device = predecessor.body.devices.find(d => d.id === vectors.route.requester.id)!;
  await reads.request({ ...f.frame, type: "add_auto_member_fetch" }, vectors.route.binding, "synthetic", () => ({ device, head: vectors.route.predecessor_hash }));
  f.save();
  const next = structuredClone(predecessor); next.body.epoch++; next.body.previous = vectors.route.predecessor_hash;
  if (change === "remove") next.body.devices = next.body.devices.filter(d => d.id !== device.id);
  for (const d of next.body.devices) { d.key_id = "ee".repeat(16); d.enc_key = "ef".repeat(32); }
  const { unhex, hex, signingBytes } = await import("../src/mailbox/wire");
  const key = await crypto.subtle.importKey("pkcs8", unhex("302e020100300506032b657004220420" + core.seeds.owner), "Ed25519", false, ["sign"]);
  next.signature = hex(new Uint8Array(await crypto.subtle.sign("Ed25519", key, signingBytes("device-list", { body: next.body, signer: "owner" }))));
  f.store.put("registry", { provisional: { binding: vectors.route.binding, connector: predecessor.body.connector, expires: Date.now() + 60000 }, list: next, hash: await digest(C(next)) });
  const finish = vi.fn(); Reflect.get(transport, "autoHttp").add({ id: f.frame.request.body.request_id, deadline: Date.now() + 10000, finish });
  Reflect.get(transport, "deliverAutoReads").call(transport);
  expect(finish).toHaveBeenCalledWith({ type: "error", code: "unavailable" });
  expect(logs.mock.calls.some(([line]) => String(line).includes('"errorCode":"unavailable"'))).toBe(true);
});

it("caps distinct HTTP waits at 16 and releases capacity on abort", async () => {
  const f = await setup(), transport = f.open();
  const key = await crypto.subtle.importKey("pkcs8", unhex("302e020100300506032b657004220420" + core.seeds.survivor), "Ed25519", false, ["sign"]);
  const controllers: AbortController[] = [], pending: Promise<Response>[] = [];
  const start = async (index: number) => {
    const id = index.toString(16).padStart(32, "0"), route = structuredClone(vectors.route);
    route.group_id = id; route.requester.id = id;
    f.store.put(AUTO_GROUP + id, { route, hash: await digest(C(route)), phase: "registered", connector: predecessor.body.connector });
    const body = { ...f.frame.request.body, group_id: id, device_id: id, request_id: id };
    const prefix = utf8("UnboundChat/trusted_add_auto_v1/r7/evidence-request\0"), bytes = new Uint8Array(prefix.length + C(body).length);
    bytes.set(prefix); bytes.set(C(body), prefix.length);
    const signature = hex(new Uint8Array(await crypto.subtle.sign("Ed25519", key, bytes)));
    const controller = new AbortController(); controllers.push(controller);
    const response = transport.fetch(new Request(f.url, { method: "POST", headers: { "cf-connecting-ip": `boundary-${index}` }, body: C({ ...f.frame, request: { body, signature }, wait_ms: 25000 }), signal: controller.signal }));
    pending.push(response);
    return { response };
  };
  try {
    for (let i = 1; i <= 16; i++) {
      await start(i);
      await vi.waitFor(() => expect(Reflect.get(transport, "autoHttp").size).toBe(i));
    }
    const refused = await start(17), denied = await refused.response;
    expect(denied.status).toBe(429); expect(await denied.json()).toEqual({ error: "quota_exceeded" });
    expect(Reflect.get(transport, "autoHttp").size).toBe(16);
    controllers[0]!.abort();
    expect(await (await pending[0]!).json()).toMatchObject({ type: "add_auto_read_pending" });
    expect(Reflect.get(transport, "autoHttp").size).toBe(15);
    const replacement = await start(18);
    await vi.waitFor(() => expect(Reflect.get(transport, "autoHttp").size).toBe(16));
    controllers.at(-1)!.abort();
    expect((await replacement.response).status).toBe(200);
  } finally {
    for (const controller of controllers) controller.abort();
    await Promise.all(pending);
  }
  expect(Reflect.get(transport, "autoHttp").size).toBe(0);
});
