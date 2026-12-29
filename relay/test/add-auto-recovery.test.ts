// SPDX-License-Identifier: MIT
import { env } from "cloudflare:test";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import vectors from "../../protocol/vectors/trusted-add-auto-v1-r7-adapter.json";
import { DeviceKeyAuthProvider } from "../src/mailbox/auth";
import { MailboxTransport } from "../src/mailbox/transport";
import { MemoryMailboxStorage } from "../src/mailbox/storage";
import { canonical, randomHex } from "../src/mailbox/wire";
import { fixture, signature } from "./mailbox-fixture";

beforeEach(() => { vi.spyOn(console, "log").mockImplementation(() => {}); });
afterEach(() => vi.restoreAllMocks());
async function admitted(enabled = true, compatibility = true) {
  const f = await fixture(), store = new MemoryMailboxStorage(), sockets: WebSocket[] = [];
  f.a.device.admin = true; f.list.signature = await signature(f.owner.signing, "device-list", { body: f.list.body, signer: "owner" });
  const supplied = { ...env, TRUSTED_ADD_AUTO_ENABLED: String(enabled), TRUSTED_ADD_CODE_ENABLED: String(compatibility) };
  const transport = new MailboxTransport(store, { accept() {}, sockets: () => sockets, async alarm() {}, async sendWake() { return true; } }, supplied);
  transport.box.provision({ binding: f.binding, connector: f.connector.device, expires: Date.now() + 600000 });
  const provider = new DeviceKeyAuthProvider(store);
  async function connect() {
    const connection = randomHex(16), challenge = await provider.challenge("https://relay.test", f.binding, f.connector.device.id);
    const session = await transport.box.authenticate({ type: "auth", provider: "device-key", challenge, token: null, signature: await signature(f.connector.signing, "transport-auth", challenge) }, connection, "https://relay.test", provider);
    let attachment = { role: "mailbox", connection, origin: "https://relay.test", session: session.id };
    const replies: unknown[] = [];
    const socket = { readyState: WebSocket.OPEN, deserializeAttachment: () => structuredClone(attachment), serializeAttachment(a: typeof attachment) { attachment = structuredClone(a); }, send(s: string) { replies.push(JSON.parse(s)); }, close: vi.fn() } as unknown as WebSocket;
    sockets.push(socket);
    return { session, socket, replies, async send(frame: unknown) { replies.length = 0; await transport.message(socket, canonical(frame)); return replies[0]; } };
  }
  const registration = await connect(); await transport.box.register(registration.session.id, f.list);
  return { f, store, supplied, transport, connect, peer: await connect() };
}
for (const [i, sample] of vectors.recovery.negotiation.entries()) it(`negotiates exact recovery vector ${i} without group allocation`, async () => {
  const x = await admitted(sample.relay_enabled, !("compatibility_enabled" in sample) || sample.compatibility_enabled);
  expect(await x.peer.send(sample.request)).toEqual(sample.response);
  expect(await x.peer.send(sample.request)).toEqual(sample.response);
  const request_id = randomHex(16);
  expect(await x.peer.send({ type: "add_auto_work_subscribe", request_id })).toEqual({ type: "add_auto_work_ready", request_id });
  expect(x.store.scan("adc7-bind:group:", 1)).toEqual([]);
  expect(x.store.scan("pair:", 1)).toEqual([]);
  expect(await x.peer.send({ type: sample.request.type === "add_auto_subscribe" ? "add_auto_recovery_subscribe" : "add_auto_subscribe", revision: 7, confirmation: "bearer_v1", capability: "trusted_add_auto_v1_r7" })).toEqual({ type: "error", code: "forbidden" });
});
it("recovery WorkReady permits correlated reads, refuses new registration without rows and diagnoses refusal", async () => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const x = await admitted(false);
  await x.peer.send(vectors.recovery.negotiation[1]!.request);
  await x.peer.send({ type: "add_auto_work_subscribe", request_id: randomHex(16) });
  const request_id = randomHex(16);
  expect(await x.peer.send({ type: "add_auto_rpc", request_id, frame: { type: "add_auto_read_poll", channel: "status", limit: 8 } })).toEqual({ type: "add_auto_rpc_result", request_id, response: { type: "add_auto_read_requests", channel: "status", requests: [] } });
  expect(await x.peer.send({ type: "add_auto_rpc", request_id, frame: { type: "add_auto_group_register", route: { ...vectors.route, binding: x.f.binding } } })).toEqual({ type: "add_auto_rpc_result", request_id, response: { type: "error", code: "not_found" } });
  expect(x.store.scan("adc7-bind:group:", 1)).toEqual([]);
  expect(JSON.stringify(logs.mock.calls)).toContain('not_found');
  expect(JSON.stringify(logs.mock.calls)).not.toContain(vectors.route.group_id);
});
it("fences stale socket RPCs after a newer recovery generation and never promotes a recovery socket", async () => {
  const x = await admitted(true), first = x.peer;
  await first.send(vectors.recovery.negotiation[0]!.request);
  await first.send({ type: "add_auto_work_subscribe", request_id: randomHex(16) });
  const second = await x.connect();
  await second.send(vectors.recovery.negotiation[3]!.request);
  await second.send({ type: "add_auto_work_subscribe", request_id: randomHex(16) });
  const request_id = randomHex(16);
  expect(await first.send({ type: "add_auto_rpc", request_id, frame: { type: "add_auto_read_poll", channel: "status", limit: 8 } })).toEqual({ type: "add_auto_rpc_result", request_id, response: { type: "error", code: "not_found" } });
  x.supplied.TRUSTED_ADD_AUTO_ENABLED = "true";
  expect(await second.send(vectors.recovery.negotiation[3]!.request)).toEqual(vectors.recovery.negotiation[3]!.response);
  expect(x.store.get<any>("adc7-bind:control")).toMatchObject({ mode: "recovery", generation: 2 });
});
it("fences live flag loss before correlated creation admission and closes without new rows", async () => {
  const x = await admitted(true);
  await x.peer.send(vectors.recovery.negotiation[0]!.request);
  await x.peer.send({ type: "add_auto_work_subscribe", request_id: randomHex(16) });
  x.supplied.TRUSTED_ADD_CODE_ENABLED = "false";
  const request_id = randomHex(16);
  expect(await x.peer.send({ type: "add_auto_rpc", request_id, frame: { type: "add_auto_group_register", route: vectors.route } })).toEqual({ type: "add_auto_rpc_result", request_id, response: { type: "error", code: "not_found" } });
  expect(x.peer.socket.close).toHaveBeenCalledWith(4400, "not_found");
  expect(x.store.scan("adc7-bind:group:", 1)).toEqual([]);
});
it("recovery handshake cannot ACK before origin restriction succeeds, and retries its durable journal", async () => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const x = await admitted(true), origin = "https://relay.test";
  x.store.put("add-code-origin:synthetic", { origin, binding: x.f.binding });
  let fail = true, calls = 0;
  x.supplied.GATEWAY_RELAY = { getByName() { return { async addAutoControl() { calls++; if (fail) throw Error("SECRET_PROPAGATION_SENTINEL"); return { ok: true }; } }; } } as unknown as DurableObjectNamespace<import("../src/gateway-relay").GatewayRelay>;
  const request = vectors.recovery.negotiation[3]!.request;
  expect(await x.peer.send(request)).toEqual({ type: "error", code: "temporarily_unavailable" });
  expect(x.store.get<any>("adc7-bind:control")).toMatchObject({ mode: "recovery", pending: [origin] });
  expect((x.peer.socket.deserializeAttachment() as any).autoReady).toBeUndefined();
  fail = false;
  expect(await x.peer.send(request)).toEqual(vectors.recovery.negotiation[3]!.response);
  expect(calls).toBe(2);
  expect(x.store.get<any>("adc7-bind:control")).toMatchObject({ generation: 1, pending: [] });
  expect(JSON.stringify(logs.mock.calls)).not.toContain("SECRET_PROPAGATION_SENTINEL");
});
it("retires creation permission as soon as the active C socket closes", async () => {
  const x = await admitted(true);
  await x.peer.send(vectors.recovery.negotiation[0]!.request);
  x.transport.close(x.peer.socket);
  expect(x.store.get<any>("adc7-bind:control")).toMatchObject({ mode: "recovery", generation: 2 });
});

it("fences flag loss during creation readiness propagation before ACK and closes", async () => {
  const x = await admitted(true), origin = "https://relay.test";
  x.store.put("add-code-origin:synthetic", { origin, binding: x.f.binding });
  x.supplied.GATEWAY_RELAY = { getByName() { return { async addAutoControl() { x.supplied.TRUSTED_ADD_AUTO_ENABLED = "false"; return { ok: true }; } }; } } as unknown as DurableObjectNamespace<import("../src/gateway-relay").GatewayRelay>;
  expect(await x.peer.send(vectors.recovery.negotiation[0]!.request)).toEqual({ type: "error", code: "not_found" });
  expect(x.peer.socket.close).toHaveBeenCalledWith(4400, "not_found");
  expect(x.store.get<any>("adc7-bind:control")).toMatchObject({ generation: 2, mode: "recovery", pending: [origin] });
  expect((x.peer.socket.deserializeAttachment() as any).autoReady).toBeUndefined();
});
