// SPDX-License-Identifier: MIT
import { env } from "cloudflare:test";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import vectors from "../../protocol/vectors/trusted-add-auto-v1-r7-adapter.json";
import core from "../../protocol/vectors/trusted-add-auto-v1-r7.json";
import { createRelayWorker } from "../src/index";
import { MemoryMailboxStorage } from "../src/mailbox/storage";
import { MailboxTransport } from "../src/mailbox/transport";
import { canonical, unhex } from "../src/mailbox/wire";
import { SocketDriver } from "./helpers";
import { signature } from "./mailbox-fixture";

beforeEach(() => { vi.spyOn(console, "log").mockImplementation(() => {}); });
afterEach(() => vi.restoreAllMocks());
function setup() {
  const store = new MemoryMailboxStorage(), sockets: WebSocket[] = [], clients: WebSocket[] = [];
  store.put("registry", { provisional: { binding: vectors.route.binding, connector: core.predecessor.body.connector, expires: Date.now() + 60000 } });
  const supplied = { ...env, TRUSTED_ADD_AUTO_ENABLED: "true", TRUSTED_ADD_CODE_ENABLED: "true" };
  const host = { accept(s: WebSocket) { s.accept(); sockets.push(s); }, sockets: () => sockets, async alarm() {}, async sendWake() { return true; } };
  const open = () => new MailboxTransport(store, host, supplied);
  const request = (path: string) => new Request(`${vectors.route.r7.header.origin}${path}?binding=${vectors.route.binding}`, { headers: { upgrade: "websocket", "cf-connecting-ip": "synthetic-reader" } });
  const track = (r: Response) => { if (r.webSocket) { r.webSocket.accept(); clients.push(r.webSocket); } return r; };
  const close = () => { for (const c of clients) if (c.readyState === WebSocket.OPEN) c.close(); };
  return { store, sockets, supplied, open, request, track, close, host, clients };
}
async function expectPairAndMember(f: ReturnType<typeof setup>, t: MailboxTransport) {
  const pair = vectors.route.r7.pair_id, endpoint = vectors.route.requester.id;
  f.store.put(`pair:${pair}`, { binding: vectors.route.binding, expires: Date.now() + 60000, admin: vectors.route.requester, connector: core.predecessor.body.connector, packets: [] });
  const paired = f.track(await t.fetch(new Request(`${vectors.route.r7.header.origin}/e2e/v1?binding=${vectors.route.binding}&endpoint=${endpoint}&pair_id=${pair}`, { headers: { upgrade: "websocket" } })));
  expect(paired.status).toBe(101);
  const member = f.track(await t.fetch(new Request(`${vectors.route.r7.header.origin}/e2e/v1?binding=${vectors.route.binding}&endpoint=${core.predecessor.body.connector.id}`, { headers: { upgrade: "websocket" } })));
  expect(member.status).toBe(101);
  const driver = new SocketDriver(member.webSocket!), challengeFrame = await driver.next();
  expect(challengeFrame).toHaveProperty("type", "challenge");
  const challenge = (challengeFrame as { body: import("../src/mailbox/wire").AuthChallenge }).body;
  const key = await crypto.subtle.importKey("pkcs8", unhex("302e020100300506032b657004220420" + core.seeds.connector), "Ed25519", false, ["sign"]);
  await t.message(f.sockets.at(-1)!, canonical({ type: "auth", provider: "device-key", challenge, signature: await signature(key, "transport-auth", challenge), token: null }));
  expect(await driver.next()).toHaveProperty("type", "authenticated");
}
it.each([6, 7])("r%s binding read upgrades match unknown routes and accept no sockets", async revision => {
  const f = setup(), worker = createRelayWorker(), prefix = `/e2e/v${revision}/${revision === 6 ? "add-code" : "add-auto"}`;
  const transport = f.open();
  const supplied = { ...f.supplied, GATEWAY_RELAY: { getByName: () => ({ fetch: (r: Request) => transport.fetch(r) }) } } as unknown as Env;
  try {
    const unknown = await worker.fetch(f.request(`${prefix}/unknown`), supplied);
    const removed = f.track(await worker.fetch(f.request(`${prefix}/read`), supplied));
    expect(removed.status).toBe(unknown.status);
    expect(await removed.text()).toBe(await unknown.text());
    expect(removed.webSocket).toBeNull();
    const direct = f.track(await f.open().fetch(f.request(`${prefix}/read`)));
    expect(direct.status).toBe(404);
    expect(f.sockets).toHaveLength(0);
  } finally { f.close(); }
});
it("64 silent removed-route upgrades leave pair and member admission available", async () => {
  const f = setup(), t = f.open();
  try {
    for (let i = 0; i < 64; i++) f.track(await t.fetch(f.request(`/e2e/v${i % 2 ? 6 : 7}/${i % 2 ? "add-code" : "add-auto"}/read`)));
    expect(f.sockets).toHaveLength(0);
    await expectPairAndMember(f, t);
    expect(f.sockets).toHaveLength(2);
  } finally { f.close(); }
});
it.each([["read", false], ["read", true], ["autoRead", false], ["autoRead", true]] as const)("retires hibernated %s attachments (authenticated=%s) on wake or sweep", async (kind, authenticated) => {
  const f = setup(), logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const legacy = () => {
    const pair = new WebSocketPair(); pair[0].accept(); f.clients.push(pair[0]); f.host.accept(pair[1]);
    pair[1].serializeAttachment({ role: "mailbox", connection: "aa".repeat(16), origin: vectors.route.r7.header.origin, session: null, ip: "synthetic-reader", [kind]: { binding: vectors.route.binding },
      ...(authenticated ? { readAuthenticated: true, ...(kind === "autoRead" ? { autoReadWait: { id: "bb".repeat(16), deadline: Date.now() + 25000 } } : {}) } : { readProofDeadline: Date.now() + 10000 }) });
    return { socket: pair[1], driver: new SocketDriver(pair[0]) };
  };
  try {
    const waking = legacy(), t = f.open();
    await t.message(waking.socket, canonical({ type: "auth" }));
    expect(await waking.driver.closed()).toMatchObject({ code: 1000, reason: "transport_removed" });
    const sleeping = Array.from({ length: 64 }, () => legacy());
    await t.alarm();
    expect(sleeping.every(s => s.socket.readyState !== WebSocket.OPEN)).toBe(true);
    expect(f.sockets.filter(s => s.readyState === WebSocket.OPEN)).toHaveLength(0);
    expect(logs).not.toHaveBeenCalledWith(expect.stringContaining("mailbox.auth.rejected"));
    await expectPairAndMember(f, t);
  } finally { f.close(); }
});

it.each([[6, true], [6, false], [7, true], [7, false]] as const)("charges removed and unknown r%s paths to the pre-auth guard (enabled=%s)", async (revision, enabled) => {
  const f = setup(), consume = vi.fn(async () => ({ allowed: true, retryAfter: 0 }));
  const supplied = { ...f.supplied, TRUSTED_ADD_CODE_ENABLED: String(enabled), TRUSTED_ADD_AUTO_ENABLED: String(enabled), ABUSE_GUARD: { getByName: () => ({ consume }) } } as unknown as Env;
  const worker = createRelayWorker(), prefix = `/e2e/v${revision}/${revision === 6 ? "add-code" : "add-auto"}`;
  for (const [i, path] of ["read", "unknown", "delete", "unrecognized"].entries()) {
    expect((await worker.fetch(f.request(`${prefix}/${path}`), supplied)).status).toBe(404);
    expect(consume).toHaveBeenCalledTimes(i + 1);
  }
  consume.mockResolvedValue({ allowed: false, retryAfter: 1 });
  expect((await worker.fetch(f.request(`${prefix}/read`), supplied)).status).toBe(429);
  expect(f.sockets).toHaveLength(0);
});

it.each(["read", "autoRead"])("isolates throwing %s retirement in constructor, sweep, message and admission", async kind => {
  const f = setup(), logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const legacy = () => {
    const pair = new WebSocketPair(); pair[0].accept(); f.clients.push(pair[0]); f.host.accept(pair[1]);
    pair[1].serializeAttachment({ [kind]: {}, session: null });
    return pair[1];
  };
  const failures: ReturnType<typeof vi.spyOn>[] = [];
  const throwing = () => {
    const socket = legacy(); failures.push(vi.spyOn(socket, "close").mockImplementation(() => { throw Error("CONTENT_SECRET_CANARY"); }));
    return socket;
  };
  try {
    const first = throwing(), later = legacy(), t = f.open();
    expect(later.readyState).not.toBe(WebSocket.OPEN);
    const sweepFirst = throwing(), sweepLater = legacy();
    await t.alarm(); expect(sweepLater.readyState).not.toBe(WebSocket.OPEN);
    await t.message(first, canonical({ type: "auth" }));
    await t.message(sweepFirst, canonical({ type: "auth" }));
    throwing(); legacy();
    // Even 64 still-open retired sockets cannot consume admission capacity.
    for (let i = 0; i < 64; i++) throwing();
    await expectPairAndMember(f, t);
    await t.alarm();
    expect(failures.every(close => close.mock.calls.length === 1)).toBe(true);
    const diagnostics = logs.mock.calls.map(([line]) => String(line)).filter(line => line.includes('"code":"mailbox.read.retire_failed"'));
    expect(diagnostics).toHaveLength(failures.length);
    expect(diagnostics.every(line => JSON.parse(line).reason === "transport_removed" && JSON.parse(line).errorCode === "socket_close_failed")).toBe(true);
    expect(JSON.stringify(logs.mock.calls)).not.toContain("CONTENT_SECRET_CANARY");
  } finally {
    for (const close of failures) close.mockRestore();
    for (const socket of f.sockets) if (socket.readyState === WebSocket.OPEN) socket.close();
    f.close();
  }
});
