// SPDX-License-Identifier: MIT
import core from "../../protocol/vectors/trusted-add-auto-v1-r7.json";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import vectors from "../../protocol/vectors/trusted-add-auto-v1-r7-adapter.json";
import { AddAutoRendezvous } from "../src/mailbox/add-auto";
import { MemoryMailboxStorage } from "../src/mailbox/storage";
import { C, digest } from "../src/mailbox/wire";

beforeEach(() => vi.spyOn(console, "log").mockImplementation(() => {}));
afterEach(() => vi.restoreAllMocks());
function fixture() {
  let now = vectors.route.issued;
  const store = new MemoryMailboxStorage();
  const principal = { binding: vectors.route.binding, endpoint: core.predecessor.body.connector.id, connector: true, admin: false, ip: "publisher" };
  const owner = { ...principal, endpoint: vectors.route.requester.id, connector: false, admin: true };
  const open = () => new AddAutoRendezvous(store, () => now);
  open().control(principal.binding, { generation: 1, connection: "synthetic", mode: "creation", terminal: true });
  const frame = (type: string) => structuredClone(vectors.frames.find(f => f.value.type === type)!.value);
  const register = () => open().member(frame("add_auto_group_register"), principal, vectors.route.r7.header.origin);
  const put = () => open().member(frame("add_auto_group_put"), owner, vectors.route.r7.header.origin);
  return { store, open, principal, owner, register, put, frame, advance(ms: number) { now += ms; }, origin: vectors.route.r7.header.origin };
}
describe("r7 shared origin coordinator", () => {
  it("wakes only for new ticket work while exact pending retries retain every attempt charge", async () => {
    const logs = vi.spyOn(console, "log").mockImplementation(() => {});
    const f = fixture(); await f.register(); await f.put();
    const wake = vi.fn(async () => {});
    const box = new AddAutoRendezvous(f.store, () => vectors.route.issued, wake);
    const packet = (f.frame("add_auto_ticket_wait") as any).packet;
    expect(await box.ticketAuto(packet, f.origin, "reader")).toEqual({ pending: true });
    expect(await box.ticketAuto(packet, f.origin, "reader")).toEqual({ pending: true });
    expect(wake).toHaveBeenCalledTimes(1);
    expect(f.store.get<any>(`adc:route:${vectors.route.r6.ticket_id}`)).toMatchObject({ attempts: 2, group: { high: 1 } });
    expect(logs).toHaveBeenCalledWith(expect.stringContaining('"phase":"pending_retrieval"'));
    const changed = structuredClone(packet); changed.header.request_id = "ee".repeat(16);
    await box.ticketAuto(changed, f.origin, "reader");
    expect(wake).toHaveBeenCalledTimes(2);
  });
  it("retries a failed ticket wake after reconstruction without allocating another admission", async () => {
    const logs = vi.spyOn(console, "log").mockImplementation(() => {});
    const f = fixture(); await f.register(); await f.put();
    const wake = vi.fn(async () => { throw Error("synthetic_delivery_failure"); });
    const packet = (f.frame("add_auto_ticket_wait") as any).packet;
    await new AddAutoRendezvous(f.store, () => vectors.route.issued, wake).ticketAuto(packet, f.origin, "reader");
    expect(logs).toHaveBeenCalledWith(expect.stringContaining('"errorCode":"delivery_unknown"'));
    const recovered = vi.fn(async () => {});
    const box = new AddAutoRendezvous(f.store, () => vectors.route.issued, recovered);
    expect(await box.ticketAuto(packet, f.origin, "reader")).toEqual({ pending: true });
    expect(recovered).toHaveBeenCalledTimes(1);
    await box.ticketAuto(packet, f.origin, "reader");
    expect(recovered).toHaveBeenCalledTimes(1);
    expect(f.store.get<any>(`adc:route:${vectors.route.r6.ticket_id}`)).toMatchObject({ attempts: 3, group: { high: 1 } });
    const page: any = await box.member({ type: "add_auto_ticket_poll", group_id: vectors.route.group_id, after: 0, limit: 8 }, f.principal, f.origin);
    expect(Object.keys(page.packets[0]).sort()).toEqual(["admission", "packet", "packet_hash", "revision"]);
  });
  it("publishes both records atomically and replays across reconstruction", async () => {
    const f = fixture(); const registered = await f.register();
    expect(registered).toEqual(f.frame("add_auto_group_registered"));
    await expect(f.open().fetchAuto({ locator: vectors.route.r7.header.locator }, "reader")).rejects.toThrow("unavailable");
    const stored = await f.put();
    expect(stored).toEqual(f.frame("add_auto_group_stored"));
    expect(await f.register()).toEqual(registered); expect(await f.put()).toEqual(stored);
    const put = f.frame("add_auto_group_put") as any;
    expect(await f.open().fetchAuto({ locator: vectors.route.r7.header.locator }, "reader")).toEqual({ records: [put.r7_record] });
    expect(await f.open().fetch({ locator: vectors.route.r6.header.locator }, "reader")).toEqual({ records: [put.r6_record] });
    const changed = structuredClone(put); changed.r7_record.nonce = changed.r7_record.nonce === "dd".repeat(12) ? "ee".repeat(12) : "dd".repeat(12);
    await expect(f.open().member(changed, f.owner, f.origin)).rejects.toThrow("idempotency_conflict");
  });
  it("keeps stable cursor positions through eight invalid packets to the ninth", async () => {
    const f = fixture(); await f.register(); await f.put();
    const packet = f.frame("add_auto_ticket_wait") as any;
    for (let i = 1; i <= 9; i++) {
      if (i === 7) f.advance(60001);
      const next = structuredClone(i === 9 ? core.hpke.find(p => p.id === "ticket_request")!.packet : packet.packet); if (i !== 9) next.header.request_id = i.toString(16).padStart(2, "0").repeat(16);
      if (i % 2 === 0) {
        const legacy = { ...next, header: { extension: "trusted_add_code_v1", revision: 6, origin: f.origin, ticket_id: vectors.route.r6.ticket_id, request_id: next.header.request_id } };
        await f.open().ticket(legacy, f.origin, "reader");
      } else await f.open().ticketAuto(next, f.origin, "reader");
    }
    const poll = { type: "add_auto_ticket_poll", group_id: vectors.route.group_id, after: 0, limit: 8 };
    const first = await f.open().member(poll, f.principal, f.origin) as any;
    expect(first).toMatchObject({ after: 0, next: 8, more: true }); expect(first.packets).toHaveLength(8);
    const second = await f.open().member({ ...poll, after: 8 }, f.principal, f.origin) as any;
    expect(second).toMatchObject({ after: 8, next: 9, more: false }); expect(second.packets).toHaveLength(1);
    expect(await f.open().member(poll, f.principal, f.origin)).toEqual(first);
    const honest = core.hpke.find(p => p.id === "ticket_request")!.packet!;
    expect(second.packets[0].packet).toEqual(honest);
    const packet_hash = await digest(C(honest)), result = core.hpke.find(p => p.id === "ticket_result")!.packet!;
    await f.open().member(f.frame("add_auto_ticket_fence"), f.principal, f.origin);
    await f.open().member({ type: "add_auto_origin_context", context: { ...vectors.context, packet_hash } }, f.principal, f.origin);
    await f.open().member({ type: "add_auto_ticket_result", group_id: vectors.route.group_id, packet_hash, packet: result }, f.principal, f.origin);
    expect(await f.open().ticketAuto(honest, f.origin, "reader")).toEqual({ packet: result });
  });
  it("hashes the frozen group route exactly", async () => {
    const f = fixture(); expect(await f.register()).toMatchObject({ route_hash: await digest(C(vectors.route)) });
  });
  it("does not allocate any quota or admission row for an unseen packet when disabled", async () => {
    const f = fixture(); await f.register(); await f.put();
    const packet = (f.frame("add_auto_ticket_wait") as any).packet;
    const before = f.store.scan("", 20000);
    await expect(f.open().ticketAuto(packet, f.origin, "unseen", false)).rejects.toThrow("not_found");
    expect(f.store.scan("", 20000)).toEqual(before);
  });
  it("shares origin observation work with legacy polls", async () => {
    const f = fixture(); await f.register(); await f.put();
    const p = { ...f.principal, push: true };
    for (let i = 0; i < 78; i++) await f.open().member({ type: "add_auto_group_inspect", group_id: vectors.route.group_id, route_hash: await digest(C(vectors.route)) }, p, f.origin);
    await expect(f.open().member({ type: "add_code_ticket_poll", ticket_id: vectors.route.r6.ticket_id }, p, f.origin)).rejects.toThrow("quota_exceeded");
  });
  it("charges refused post-selection packets without renumbering the original fingerprint", async () => {
    const f = fixture(); await f.register(); await f.put();
    const packet = (f.frame("add_auto_ticket_wait") as any).packet;
    await f.open().ticketAuto(packet, f.origin, "reader");
    await f.open().member(f.frame("add_auto_ticket_fence"), f.principal, f.origin);
    await f.open().member({ type: "add_auto_origin_context", context: { ...vectors.context, packet_hash: await digest(C(packet)) } }, f.principal, f.origin);
    const changed = structuredClone(packet); changed.header.request_id = "ff".repeat(16);
    await expect(f.open().ticketAuto(changed, f.origin, "reader")).rejects.toThrow("pair_used");
    expect(f.store.get(`adc:route:${vectors.route.r6.ticket_id}`)).toMatchObject({ attempts: 2, group: { high: 1 } });
  });
});
it("bounds expiry cleanup to 256 row mutations and drains across reconstruction", async () => {
  const f = fixture(); await f.register(); await f.put();
  for (let i = 0; i < 600; i++) f.store.put(`adc7:packet:expired:${i}`, {}, vectors.route.expires);
  f.advance(vectors.route.expires - vectors.route.issued);
  const del = vi.spyOn(f.store, "delete");
  f.open().sweep(); expect(del.mock.calls.length).toBeLessThanOrEqual(256);
  expect(f.store.expired(vectors.route.expires, 1000).length).toBeGreaterThan(0);
  for (let i = 0; i < 4; i++) f.open().sweep();
  expect(f.store.expired(vectors.route.expires, 1000)).toEqual([]);
  f.advance(-1);
  await expect(f.open().fetchAuto({ locator: vectors.route.r7.header.locator }, "reader")).rejects.toThrow("unavailable");
});
it("enforces metadata grace logically before delayed physical cleanup", async () => {
  const f = fixture(); await f.register();
  f.advance(vectors.route.expires - vectors.route.issued + 600000);
  await expect(f.open().member({ type: "add_auto_group_inspect", group_id: vectors.route.group_id, route_hash: await digest(C(vectors.route)) }, f.principal, f.origin)).rejects.toThrow("unavailable");
});
it("shares fetch budgets across both revisions", async () => {
  const f = fixture(); await f.register(); await f.put();
  for (let i = 0; i < 15; i++) {
    await f.open().fetch({ locator: vectors.route.r6.header.locator }, "same-reader");
    await f.open().fetchAuto({ locator: vectors.route.r7.header.locator }, "same-reader");
  }
  await expect(f.open().fetchAuto({ locator: vectors.route.r7.header.locator }, "same-reader")).rejects.toThrow("quota_exceeded");
});
it("serializes concurrent legacy and grouped live-slot reservations", async () => {
  const f = fixture();
  const legacy = { type: "add_code_ticket_register", ticket_id: "01".repeat(16), header: { ...vectors.route.r6.header, record_id: "02".repeat(16) } };
  const outcomes = await Promise.allSettled([f.register(), f.open().member(legacy, f.principal, f.origin)]);
  expect(outcomes.filter(r => r.status === "fulfilled")).toHaveLength(1);
  expect(f.store.scan("adc:route:", 8192).length + f.store.scan("adc7:route:", 8192).length).toBeLessThanOrEqual(2);
});
it("reserves unpublished locator positions atomically and keeps first cleanup available at full work quota", async () => {
  const f = fixture(); await f.register();
  const other = structuredClone(vectors.route); other.binding = "gw-other"; other.group_id = "ff".repeat(16); other.r7.header.group_id = other.group_id;
  for (const [i, slot] of [other.r6, other.r7].entries()) { slot.ticket_id = String(i + 1).repeat(32); slot.pair_id = String(i + 3).repeat(32); slot.header.record_id = String(i + 5).repeat(32); }
  await f.open().member({ type: "add_auto_group_register", route: other }, { ...f.principal, binding: other.binding }, f.origin);
  const third = structuredClone(other); third.binding = "gw-third"; third.group_id = "ee".repeat(16); third.r7.header.group_id = third.group_id;
  await expect(f.open().member({ type: "add_auto_group_register", route: third }, { ...f.principal, binding: third.binding }, f.origin)).rejects.toThrow("locator_capacity");
  f.store.put(`adc:quota:member-binding:${f.principal.binding}`, Array(120).fill(vectors.route.issued), vectors.route.issued + 3600000);
  f.store.put(`adc:cleanup-quota:binding:${f.principal.binding}`, Array(120).fill(vectors.route.issued), vectors.route.issued + 3600000);
  expect(await f.open().member({ type: "add_auto_group_close", group_id: vectors.route.group_id, route_hash: await digest(C(vectors.route)), completed: true }, f.principal, f.origin)).toMatchObject({ type: "add_auto_group_closed" });
});
it("charges an exact admitted retry once after C switches to recovery while relay flags stay on", async () => {
  const f = fixture(); await f.register(); await f.put();
  const packet = (f.frame("add_auto_ticket_wait") as any).packet;
  await f.open().ticketAuto(packet, f.origin, "same-ip");
  f.open().control(f.principal.binding, { generation: 2, connection: "recovery", mode: "recovery" });
  await f.open().ticketAuto(packet, f.origin, "same-ip");
  expect(f.store.get<number[]>("adc:quota:ticket-ip:same-ip")).toHaveLength(2);
  const before = f.store.scan("", 20000), changed = structuredClone(packet); changed.header.request_id = "ee".repeat(16);
  await expect(f.open().ticketAuto(changed, f.origin, "new-ip")).rejects.toThrow("not_found");
  expect(f.store.scan("", 20000)).toEqual(before);
});

it.each(["register", "put", "context"])("rechecks live creation flags after the origin %s digest yields", async operation => {
  const f = fixture(); let enabled = true;
  if (operation !== "register") await f.register();
  if (operation === "context") { await f.put(); await f.open().ticketAuto((f.frame("add_auto_ticket_wait") as any).packet, f.origin, "synthetic"); await f.open().member(f.frame("add_auto_ticket_fence"), f.principal, f.origin); }
  const box = new AddAutoRendezvous(f.store, () => vectors.route.issued, undefined, () => enabled);
  const request = operation === "context" ? { type: "add_auto_origin_context", context: { ...vectors.context, packet_hash: await digest(C((f.frame("add_auto_ticket_wait") as any).packet)) } } : f.frame(operation === "register" ? "add_auto_group_register" : "add_auto_group_put");
  const pending = box.member(request, operation === "put" ? f.owner : f.principal, f.origin);
  enabled = false;
  await expect(pending).rejects.toThrow("not_found");
  if (operation === "register") expect(f.store.scan("adc:route:", 8)).toEqual([]);
  if (operation === "put") expect(f.store.scan("adc:record:", 8)).toEqual([]);
  if (operation === "context") expect(f.store.get<any>("adc:route:" + vectors.route.r6.ticket_id).group.context).toBeUndefined();
});
