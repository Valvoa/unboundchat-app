// SPDX-License-Identifier: MIT
import core from "../../protocol/vectors/trusted-add-auto-v1-r7.json";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { AutoTicketTransport } from "../src/mailbox/add-auto-tickets";
import { AddAutoRendezvous } from "../src/mailbox/add-auto";
import { deviceAddressKeys, preparedDeviceAddress, savedDeviceAddress } from "../src/mailbox/add-code-address";
import { chargeAddCodeQuota, type AddressIds } from "../src/mailbox/add-code-quota";
import { MemoryMailboxStorage } from "../src/mailbox/storage";
import { canonical } from "../src/mailbox/wire";
import { C, digest, utf8 } from "../src/mailbox/wire";
import vectors from "../../protocol/vectors/trusted-add-auto-v1-r7-adapter.json";
import { SocketDriver } from "./helpers";
beforeEach(() => { vi.spyOn(console, "log").mockImplementation(() => {}); });
afterEach(() => vi.restoreAllMocks());
it("counts all idle sockets at upgrade, independent of IP and waiters", async () => {
  const sockets: WebSocket[] = [];
  const transport = new AutoTicketTransport(() => new AddAutoRendezvous(new MemoryMailboxStorage()), { sockets: () => sockets, accept: s => { s.accept(); sockets.push(s); }, alarm: async () => {} });
  const clients: WebSocket[] = [];
  try {
    for (let i = 0; i < 64; i++) {
      const response = await transport.upgrade("synthetic-" + i); expect(response.status).toBe(101); response.webSocket!.accept(); clients.push(response.webSocket!);
    }
    await expect(transport.upgrade("rotated")).rejects.toThrow("quota_exceeded");
  } finally { for (const c of clients) c.close(); for (const s of sockets) transport.closed(s); await transport.alarm(); }
});
it("enforces the per-IP cap before a first frame", async () => {
  const sockets: WebSocket[] = [], clients: WebSocket[] = [];
  const t = new AutoTicketTransport(() => new AddAutoRendezvous(new MemoryMailboxStorage()), { sockets: () => sockets, accept: s => { s.accept(); sockets.push(s); }, alarm: async () => {} });
  try { for (let i = 0; i < 16; i++) { const r = await t.upgrade("one-ip"); r.webSocket!.accept(); clients.push(r.webSocket!); } await expect(t.upgrade("one-ip")).rejects.toThrow("quota_exceeded"); }
  finally { clients.forEach(c => c.close()); sockets.forEach(s => t.closed(s)); await t.alarm(); }
});
it("counts a socket once per address while identifiers overlap, and a handed-off legacy socket as its active address", async () => {
  const sockets: WebSocket[] = [], clients: WebSocket[] = [];
  const t = new AutoTicketTransport(() => new AddAutoRendezvous(new MemoryMailboxStorage()), { sockets: () => sockets, accept: s => { s.accept(); sockets.push(s); }, alarm: async () => {} });
  const retired = { from: "synthetic-old", to: "synthetic-new" }, pair = { ids: ["synthetic-next", "synthetic-new", "synthetic-new"] };
  try {
    for (let i = 0; i < 10; i++) { const r = await t.upgrade("synthetic-old"); r.webSocket!.accept(); clients.push(r.webSocket!); }
    // Each new socket matches both aliases of the request but is one socket.
    for (let i = 0; i < 6; i++) { const r = await t.upgrade(pair, retired); r.webSocket!.accept(); clients.push(r.webSocket!); }
    expect(sockets.map(s => (s.deserializeAttachment() as { ip: unknown }).ip)).toEqual([...Array(10).fill("synthetic-old"), ...Array(6).fill({ ids: ["synthetic-new", "synthetic-next"] })]);
    await expect(t.upgrade(pair, retired)).rejects.toThrow("quota_exceeded");
    await expect(t.upgrade({ ids: ["synthetic-new"] }, retired)).rejects.toThrow("quota_exceeded");
    // Untranslated, legacy and new sockets are different addresses; so is another one.
    for (const ip of ["synthetic-old", { ids: ["synthetic-new"] }, "synthetic-other"]) { const r = await t.upgrade(ip); r.webSocket!.accept(); clients.push(r.webSocket!); }
  } finally { clients.forEach(c => c.close()); sockets.forEach(s => t.closed(s)); await t.alarm(); }
});
it.each([
  ["with only the active id", { ids: ["synthetic-new"] }, undefined],
  ["saved under the retired name before the handoff, translated", "synthetic-old", { from: "synthetic-old", to: "synthetic-new" }],
] as const)("a hibernated ticket socket %s spends the handed-off 29/30 balance on its next action", async (_, saved, retired) => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const now = vectors.route.issued, store = new MemoryMailboxStorage(), sockets: WebSocket[] = [];
  const open = () => new AddAutoRendezvous(store, () => now), origin = vectors.route.r7.header.origin;
  const frame = (type: string) => structuredClone(vectors.frames.find(f => f.value.type === type)!.value) as any;
  const host = { sockets: () => sockets, accept: (s: WebSocket) => { s.accept(); sockets.push(s); }, alarm: async () => {} };
  const r = await new AutoTicketTransport(open, host, () => now).upgrade(saved); r.webSocket!.accept();
  for (let i = 0; i < 29; i++) chargeAddCodeQuota(store, now, "adc:quota:ticket-ip:synthetic-old", "adc:quota:", [[30, 60000], [300, 3600000]], "ticket_ip");
  open().handOffAddress({ from: "synthetic-old", to: "synthetic-new" });
  const restored = new AutoTicketTransport(open, host, () => now), wait = canonical({ type: "add_auto_ticket_wait", packet: frame("add_auto_ticket_wait").packet, wait_ms: 0 });
  expect(sockets[0]!.deserializeAttachment()).toMatchObject({ ip: saved });
  await restored.message(sockets[0]!, wait, origin, true, retired);
  expect(store.get("adc:quota:ticket-ip:synthetic-new")).toEqual(Array(30).fill(now));
  expect(logs.mock.calls.some(([s]) => String(s).includes('"scope":"ticket_ip"'))).toBe(false);
  const next = await new AutoTicketTransport(open, host, () => now).upgrade({ ids: ["synthetic-new"] }); next.webSocket!.accept();
  await restored.message(sockets[1]!, wait, origin, true, retired);
  expect(logs.mock.calls.some(([s]) => String(s).includes('"scope":"ticket_ip"'))).toBe(true);
  expect(store.get("adc:quota:ticket-ip:synthetic-old")).toBeUndefined();
  r.webSocket!.close(); next.webSocket!.close(); sockets.forEach(s => restored.closed(s)); await restored.alarm();
});
it("resolves a saved ticket socket at the origin before its next action charges (#3239)", async () => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const now = vectors.route.issued, store = new MemoryMailboxStorage(), sockets: WebSocket[] = [];
  const open = () => new AddAutoRendezvous(store, () => now), origin = vectors.route.r7.header.origin;
  const steady = { RELAY_ABUSE_KEY: "synthetic-current-abuse-key-at-least-32" };
  const rotated = { RELAY_ABUSE_KEY: "synthetic-next-abuse-key-that-is-at-least-32", RELAY_ABUSE_PREVIOUS_KEY: steady.RELAY_ABUSE_KEY, RELAY_ABUSE_CUTOVER_AT: String(Math.floor(now / 1000) - 300) };
  // The gateway's resolver: the origin store is readied before any charge.
  const address = (config: Record<string, string>) => async (saved: AddressIds) => {
    const keys = deviceAddressKeys(config, () => now); return preparedDeviceAddress(open(), keys, await savedDeviceAddress(keys, saved));
  };
  const host = { sockets: () => sockets, accept: (s: WebSocket) => { s.accept(); sockets.push(s); }, alarm: async () => {}, address: address(steady) };
  const frame = (type: string) => structuredClone(vectors.frames.find(f => f.value.type === type)!.value) as any;
  const wait = canonical({ type: "add_auto_ticket_wait", packet: frame("add_auto_ticket_wait").packet, wait_ms: 0 });
  const label = await digest(utf8("192.0.2.9")), [name] = await deviceAddressKeys(steady, () => now).names(label);
  // A socket saved before the switch holds the legacy label; 29 of 30 attempts are spent under it.
  const old = await new AutoTicketTransport(open, host, () => now).upgrade(label); old.webSocket!.accept();
  for (let i = 0; i < 29; i++) chargeAddCodeQuota(store, now, `adc:quota:ticket-ip:${label}`, "adc:quota:", [[30, 60000], [300, 3600000]], "ticket_ip");
  const restored = new AutoTicketTransport(open, host, () => now);
  await restored.message(sockets[0]!, wait, origin, true);
  expect(store.get(`adc:quota:ticket-ip:${name}`)).toEqual(Array(30).fill(now));
  expect(store.get(`adc:quota:ticket-ip:${label}`)).toBeUndefined();
  expect(logs.mock.calls.some(([s]) => String(s).includes('"scope":"ticket_ip"'))).toBe(false);
  // A new socket of the same address has exactly no attempt left.
  const next = await new AutoTicketTransport(open, host, () => now).upgrade({ ids: [name!] }); next.webSocket!.accept();
  await restored.message(sockets[1]!, wait, origin, true);
  expect(logs.mock.calls.some(([s]) => String(s).includes('"scope":"ticket_ip"'))).toBe(true);
  // After a key change, a socket holding only the earlier name is closed before charging.
  const other = await new AutoTicketTransport(open, host, () => now).upgrade((await savedDeviceAddress(deviceAddressKeys(steady, () => now), await digest(utf8("192.0.2.10"))))!.ip);
  other.webSocket!.accept(); const closed = new Promise<CloseEvent>(resolve => other.webSocket!.addEventListener("close", resolve));
  const before = store.scan("adc:", 4096);
  await new AutoTicketTransport(open, { ...host, address: address(rotated) }, () => now).message(sockets[2]!, wait, origin, true);
  expect((await closed).code).toBe(4400);
  expect(store.scan("adc:", 4096)).toEqual(before);
  old.webSocket!.close(); next.webSocket!.close(); sockets.forEach(s => restored.closed(s)); await restored.alarm();
});
it.each([5000, 15000])("closes first-frame sockets at the original deadline (%s ms) after reconstruction", async elapsed => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  let now = 100000; const sockets: WebSocket[] = [];
  const host = { sockets: () => sockets, accept: (s: WebSocket) => { s.accept(); sockets.push(s); }, alarm: async () => {} };
  const first = new AutoTicketTransport(() => new AddAutoRendezvous(new MemoryMailboxStorage()), host, () => now);
  const r = await first.upgrade("synthetic"); r.webSocket!.accept(); const closed = new Promise<CloseEvent>(resolve => r.webSocket!.addEventListener("close", resolve));
  now += elapsed; const restored = new AutoTicketTransport(() => new AddAutoRendezvous(new MemoryMailboxStorage()), host, () => now);
  await restored.message(sockets[0]!, canonical({ type: "add_auto_ticket_wait" }), "https://example.test", true);
  expect((await closed).reason).toBe("idle_timeout"); expect(logs.mock.calls.some(([s]) => String(s).includes('"errorCode":"idle_timeout"'))).toBe(true);
  first.closed(sockets[0]!); await first.alarm();
});
it("does not mask a failed upgrade while releasing its reservation", async () => {
  const t = new AutoTicketTransport(() => new AddAutoRendezvous(new MemoryMailboxStorage()), { sockets: () => [], accept: () => { throw Error("synthetic_accept_failure"); }, alarm: async () => {} });
  await expect(t.upgrade("synthetic")).rejects.toThrow("synthetic_accept_failure");
});
async function waitingFixture(wait_ms = 100) {
  let now = vectors.route.issued;
  const store = new MemoryMailboxStorage(), sockets: WebSocket[] = [];
  const open = () => new AddAutoRendezvous(store, () => now);
  const principal = { binding: vectors.route.binding, endpoint: core.predecessor.body.connector.id, connector: true, admin: false, ip: "synthetic" };
  const frame = (type: string) => structuredClone(vectors.frames.find(f => f.value.type === type)!.value) as any;
  const origin = vectors.route.r7.header.origin;
  await open().member(frame("add_auto_group_register"), principal, origin);
  await open().member(frame("add_auto_group_put"), { ...principal, endpoint: vectors.route.requester.id, admin: true, connector: false }, origin);
  const host = { sockets: () => sockets, accept: (s: WebSocket) => { s.accept(); sockets.push(s); }, alarm: async () => {} };
  const t = new AutoTicketTransport(open, host, () => now), response = await t.upgrade("synthetic"); response.webSocket!.accept(); const client = new SocketDriver(response.webSocket!);
  const packet = frame("add_auto_ticket_wait").packet;
  await t.message(sockets[0]!, canonical({ type: "add_auto_ticket_wait", packet, wait_ms }), origin, true);
  const result = frame("add_auto_ticket_result"); result.packet_hash = await digest(C(packet)); result.packet.header.request_id = packet.header.request_id;
  const save = async () => { await open().member(frame("add_auto_ticket_fence"), principal, origin); await open().member({ type: "add_auto_origin_context", context: { ...vectors.context, packet_hash: result.packet_hash } }, principal, origin); await open().member(result, principal, origin); };
  const close = async () => { client.close(); t.closed(sockets[0]!); await t.alarm(); };
  return { t, client, packet, result, save, close, sockets, open, origin, now: () => now, advance(ms: number) { now += ms; } };
}
it("pushes the durable exact result and starts the inter-wait deadline", async () => {
  const f = await waitingFixture(25000);
  try {
    await f.save(); f.t.deliver(); expect(await f.client.next()).toEqual({ packet: f.result.packet });
    f.advance(5000); await f.t.alarm(); expect((await f.client.closed()).reason).toBe("idle_timeout");
  } finally { await f.close(); }
});
it("does not renew an expired wait when a delayed timer or result arrives after its idle deadline", async () => {
  const f = await waitingFixture(100);
  try {
    f.advance(5100); await f.save(); await f.t.alarm(); expect((await f.client.closed()).reason).toBe("idle_timeout");
    expect(await f.open().ticketAuto(f.packet, f.origin, "retry", false)).toEqual({ packet: f.result.packet });
  } finally { await f.close(); }
});
it("refuses a concurrent wait without charging a second admission or deleting the fingerprint", async () => {
  const f = await waitingFixture(25000);
  try {
    await f.t.message(f.sockets[0]!, canonical({ type: "add_auto_ticket_wait", packet: f.packet, wait_ms: 1 }), f.origin, true);
    expect(await f.client.next()).toEqual({ type: "error", code: "request_in_flight" }); expect((await f.client.closed()).reason).toBe("request_in_flight");
    expect(f.open().store.get(`adc:route:${vectors.route.r6.ticket_id}`)).toMatchObject({ attempts: 1, group: { high: 1 } });
  } finally { await f.close(); }
});
it("releases an accepted but failed upgrade exactly once", async () => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const sockets: WebSocket[] = [], clients: WebSocket[] = []; let fail = true;
  const host = { sockets: () => sockets, accept(s: WebSocket) { s.accept(); sockets.push(s); }, async alarm() { if (fail) throw Error("synthetic_alarm_failure"); } };
  const t = new AutoTicketTransport(() => new AddAutoRendezvous(new MemoryMailboxStorage()), host);
  await expect(t.upgrade("failed")).rejects.toThrow("synthetic_alarm_failure");
  expect(logs.mock.calls.some(([line]) => String(line).includes('"errorCode":"temporarily_unavailable"'))).toBe(true); fail = false;
  try {
    for (let i = 0; i < 64; i++) { const r = await t.upgrade("synthetic-" + i); r.webSocket!.accept(); clients.push(r.webSocket!); }
    await expect(t.upgrade("rotated")).rejects.toThrow("quota_exceeded");
  } finally { clients.forEach(c => c.close()); sockets.forEach(s => t.closed(s)); }
});
it.each(["not-json", canonical({ type: "unrelated" }), new ArrayBuffer(1)])("closes malformed ticket frames with the required fixed transport error", async input => {
  const sockets: WebSocket[] = [];
  const t = new AutoTicketTransport(() => { throw Error("must_not_admit"); }, { sockets: () => sockets, accept(s) { s.accept(); sockets.push(s); }, async alarm() {} });
  const response = await t.upgrade("synthetic"); response.webSocket!.accept(); const client = new SocketDriver(response.webSocket!);
  try {
    await t.message(sockets[0]!, input, "https://relay.test", true);
    expect(await client.next()).toEqual({ type: "error", code: "invalid_shape" });
    expect(await client.closed()).toMatchObject({ code: 4400, reason: "invalid_shape" });
  } finally { if (client.socket.readyState === WebSocket.OPEN) client.close(); }
});
it.each([false, true])("keeps expired closing reservations until actual close (same IP: %s), including reconstruction", async sameIp => {
  let now = 100000;
  const sockets: WebSocket[] = [], closes: ReturnType<typeof vi.fn>[] = [];
  // A close request deliberately has no callback. This models transport closure
  // lag independently of the deadline sweeper and persisted attachments.
  const host = { sockets: () => sockets, accept(s: WebSocket) { s.accept(); sockets.push(s); }, async alarm() {} };
  const open = () => new AutoTicketTransport(() => new AddAutoRendezvous(new MemoryMailboxStorage()), host, () => now);
  const clients: WebSocket[] = [], cap = sameIp ? 16 : 64;
  const held: WebSocket[] = [];
  try {
    for (let i = 0; i < cap; i++) {
      const r = await open().upgrade(sameIp ? "one-ip" : "ip-" + i); r.webSocket!.accept(); clients.push(r.webSocket!);
      const real = sockets.at(-1)!, close = vi.fn(); closes.push(close); held.push(real);
      sockets[sockets.length - 1] = { deserializeAttachment: () => real.deserializeAttachment(), serializeAttachment: (a: unknown) => real.serializeAttachment(a), close, send: vi.fn() } as unknown as WebSocket;
    }
    now += 5000;
    await open().alarm(); await open().alarm();
    expect(closes.every(c => c.mock.calls.length === 1)).toBe(true);
    await expect(open().upgrade(sameIp ? "one-ip" : "rotated")).rejects.toThrow("quota_exceeded");
    await open().message(sockets[0]!, canonical({ type: "add_auto_ticket_wait" }), "https://relay.test", true);
    await expect(open().upgrade(sameIp ? "one-ip" : "rotated")).rejects.toThrow("quota_exceeded");
    open().closed(sockets[0]!); open().closed(sockets[0]!);
    const replacement = await open().upgrade(sameIp ? "one-ip" : "replacement"); replacement.webSocket!.accept(); clients.push(replacement.webSocket!);
    await expect(open().upgrade(sameIp ? "one-ip" : "rotated")).rejects.toThrow("quota_exceeded");
  } finally { clients.forEach(c => c.close()); held.forEach(s => s.close()); sockets.forEach(s => open().closed(s)); }
});

it("cannot allocate a fingerprint when an in-flight admission crosses the socket idle deadline", async () => {
  const f = await waitingFixture(0), box = f.open(), original = box.ticketAuto.bind(box);
  vi.spyOn(box, "ticketAuto").mockImplementation(async (...args) => { f.advance(5000); return original(...args); });
  const restored = new AutoTicketTransport(() => box, { sockets: () => f.sockets, accept() {}, async alarm() {} }, f.now);
  const packet = structuredClone(f.packet); packet.header.request_id = "ee".repeat(16);
  try {
    await restored.message(f.sockets[0]!, canonical({ type: "add_auto_ticket_wait", packet, wait_ms: 100 }), f.origin, true);
    expect(await f.client.closed()).toMatchObject({ code: 4408, reason: "idle_timeout" });
    expect(box.store.get(`adc:route:${vectors.route.r6.ticket_id}`)).toMatchObject({ attempts: 1, group: { high: 1 } });
  } finally { await f.close(); }
});
