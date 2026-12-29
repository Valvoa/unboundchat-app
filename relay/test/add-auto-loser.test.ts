// SPDX-License-Identifier: MIT
import { env, runInDurableObject, evictDurableObject } from "cloudflare:test";
import { afterEach, beforeEach, expect, it, vi, type MockInstance } from "vitest";
import vectors from "../../protocol/vectors/trusted-add-auto-v1-r7-adapter.json";
import core from "../../protocol/vectors/trusted-add-auto-v1-r7.json";
import { AddAutoRendezvous } from "../src/mailbox/add-auto";
import { AutoTicketTransport } from "../src/mailbox/add-auto-tickets";
import { autoPacket } from "../src/mailbox/add-auto-wire";
import { MemoryMailboxStorage, SqlMailboxStorage } from "../src/mailbox/storage";
import { canonical, C, digest } from "../src/mailbox/wire";
import { SocketDriver } from "./helpers";
const l = vectors.loser_refusal, route = vectors.route, origin = route.r7.header.origin;
const principal = { binding: route.binding, endpoint: core.predecessor.body.connector.id, connector: true, admin: false, ip: "synthetic" };
const owner = { ...principal, endpoint: route.requester.id, connector: false, admin: true };
const frame = (type: string) => structuredClone(vectors.frames.find(f => f.value.type === type)!.value) as any;
let logs: MockInstance<typeof console.log>;
beforeEach(() => { logs = vi.spyOn(console, "log").mockImplementation(() => {}); });
afterEach(() => vi.restoreAllMocks());

it("real Worker SQL/eviction: frozen loser slot survives Close, immutable replay and original expiry", async () => {
  const stub = env.GATEWAY_RELAY.getByName("r8-loser-frozen-slots");
  const apply = async (operation: string, input: any, now = route.issued, asOwner = false): Promise<any> => {
    const result = await runInDurableObject(stub, async (_instance, state) => {
      const box = new AddAutoRendezvous(new SqlMailboxStorage(state.storage.sql, fn => state.storage.transactionSync(fn)), () => now);
      if (operation === "ticket") return box.ticketAuto(input, origin, "reader");
      if (operation === "observe") return box.observation(route.group_id, input);
      if (operation === "dump") return box.store.get(`adc:route:${route.r6.ticket_id}`);
      return box.member(input, asOwner ? owner : principal, origin);
    });
    await evictDurableObject(stub); return result;
  };
  await apply("member", frame("add_auto_group_register")); await apply("member", frame("add_auto_group_put"), route.issued, true);
  for (const entry of l.entries) expect(await apply("ticket", entry.packet)).toEqual({ pending: true });
  const fence = frame("add_auto_ticket_fence");
  expect(await apply("member", fence)).toEqual(l.fence.value);
  const changed = structuredClone(l.entries[1]!.packet); changed.enc = "01".repeat(32);
  await expect(apply("ticket", changed)).rejects.toThrow("idempotency_conflict");
  expect((await apply("dump", null)).group.high).toBe(2);
  await expect(apply("member", l.store.value)).rejects.toThrow("unavailable");
  await apply("member", { type: "add_auto_origin_context", context: { ...vectors.context, packet_hash: l.entries[0]!.packet_hash } });
  const close = { type: "add_auto_group_close", group_id: route.group_id, route_hash: await digest(C(route)), completed: true };
  await apply("member", close);
  expect(await apply("member", fence)).toEqual(l.fence.value);
  const ack = await apply("member", l.store.value);
  expect(ack).toEqual(frame("add_auto_ticket_refusal_stored"));
  expect(await apply("member", l.store.value)).toEqual(ack);
  expect((await apply("observe", l.entries[1]!.packet_hash)).response).toEqual({ packet: l.store.value.packet });
  expect(await apply("ticket", l.entries[1]!.packet)).toEqual({ packet: l.store.value.packet });
  const alternate = structuredClone(l.store.value); alternate.packet.enc = "02".repeat(32);
  await expect(apply("member", alternate)).rejects.toThrow("idempotency_conflict");
  await expect(apply("member", { ...l.store.value, packet_hash: l.entries[0]!.packet_hash })).rejects.toThrow("unavailable");
  await expect(apply("member", l.store.value, route.expires)).rejects.toThrow("pair_expired");
  await expect(apply("observe", l.entries[1]!.packet_hash, route.expires)).rejects.toThrow("unavailable");
});

it.each(["http", "socket"])("loser %s wait wakes only after immutable refusal durability", async mode => {
  let now = route.issued;
  let admitted!: () => void;
  const admission = new Promise<void>(resolve => { admitted = resolve; });
  const store = new MemoryMailboxStorage(), open = () => new AddAutoRendezvous(store, () => now, async () => {
    if (store.get<any>(`adc:route:${route.r6.ticket_id}`)?.group.high === 2) admitted();
  });
  await open().member(frame("add_auto_group_register"), principal, origin); await open().member(frame("add_auto_group_put"), owner, origin);
  await open().ticketAuto(l.entries[0]!.packet, origin, "winner");
  const sockets: WebSocket[] = [];
  const transport = new AutoTicketTransport(open, { sockets: () => sockets, accept(s) { s.accept(); sockets.push(s); }, async alarm() {} }, () => now);
  const upgrade = await transport.upgrade("loser"); upgrade.webSocket!.accept(); const client = new SocketDriver(upgrade.webSocket!);
  try {
    const loser = structuredClone(l.entries[1]!.packet); autoPacket(loser, origin);
    if (mode === "socket") await transport.message(sockets[0]!, canonical({ type: "add_auto_ticket_wait", packet: loser, wait_ms: 25000 }), origin, true);
    const http = mode === "http" ? transport.wait(loser, 25000, origin, "http-loser", true) : null;
    // HTTP admission hashes asynchronously. Fence only after both requests
    // actually reached the inbox; a microtask yield cannot prove admission.
    await admission;
    expect(await open().member(frame("add_auto_ticket_fence"), principal, origin)).toEqual(l.fence.value);
    await open().member({ type: "add_auto_origin_context", context: { ...vectors.context, packet_hash: l.entries[0]!.packet_hash } }, principal, origin);
    expect(open().observation(route.group_id, l.entries[1]!.packet_hash).response).toEqual({ pending: true });
    await open().member(l.store.value, principal, origin); transport.deliver();
    if (mode === "socket") expect(await client.next()).toEqual({ packet: l.store.value.packet });
    else expect(await http).toEqual({ packet: l.store.value.packet });
    expect(store.get<any>(`adc:route:${route.r6.ticket_id}`)).toMatchObject({ attempts: 2, group: { high: 2 } });
    now = route.expires; open().sweep();
    expect(store.scan("adc7:refusal:", 32)).toEqual([]);
  } finally { client.close(); transport.closed(sockets[0]!); await transport.alarm(); }
});

it("freezing and refusal stores use existing work budgets; exact retries share ticket attempts", async () => {
  const store = new MemoryMailboxStorage(), box = new AddAutoRendezvous(store, () => route.issued);
  await box.member(frame("add_auto_group_register"), principal, origin); await box.member(frame("add_auto_group_put"), owner, origin);
  for (const entry of l.entries) await box.ticketAuto(entry.packet, origin, "reader");
  await box.member(frame("add_auto_ticket_fence"), principal, origin);
  await box.member({ type: "add_auto_origin_context", context: { ...vectors.context, packet_hash: l.entries[0]!.packet_hash } }, principal, origin);
  await box.member(l.store.value, principal, origin);
  for (let i = 0; i < 4; i++) await box.ticketAuto(l.entries[1]!.packet, origin, "reader");
  await expect(box.ticketAuto(l.entries[1]!.packet, origin, "rotated")).rejects.toThrow("quota_exceeded");
  expect(store.get<any>(`adc:route:${route.r6.ticket_id}`)).toMatchObject({ attempts: 6, group: { high: 2 } });
  const before = store.get<number[]>(`adc:quota:member-binding:${principal.binding}`)!.length;
  await box.member(l.store.value, principal, origin); expect(store.get<number[]>(`adc:quota:member-binding:${principal.binding}`)).toHaveLength(before + 1);
  expect(logs.mock.calls.map(([line]) => JSON.parse(String(line)))).toContainEqual({ code: "add_code.quota.blocked", scope: "ticket", channel: "mutation_recovery", errorType: "MailboxError", errorCode: "quota_exceeded" });
});
