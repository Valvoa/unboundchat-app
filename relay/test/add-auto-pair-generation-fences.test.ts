// SPDX-License-Identifier: MIT
import { env, evictDurableObject, runInDurableObject } from "cloudflare:test";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import core from "../../protocol/vectors/trusted-add-auto-v1-r7.json";
import vectors from "../../protocol/vectors/trusted-add-auto-v1-r7-adapter.json";
import { AddAutoBinding } from "../src/mailbox/add-auto-binding";
import { AddAutoControl, type AutoLease } from "../src/mailbox/add-auto-control";
import { AddAutoRendezvous } from "../src/mailbox/add-auto";
import { PairingMailbox } from "../src/mailbox/pairing";
import { MemoryMailboxStorage, SqlMailboxStorage } from "../src/mailbox/storage";
import { C, canonical, digest, hex, randomHex, type SignedList } from "../src/mailbox/wire";
const predecessor = core.predecessor as SignedList;
beforeEach(() => { vi.spyOn(console, "log").mockImplementation(() => {}); });
afterEach(() => vi.restoreAllMocks());
it("forwards genuine pre-hello chain vector bytes only to saved recipients across every persisted Pair transition", async () => {
  const stub = env.GATEWAY_RELAY.getByName(randomHex(16));
  const apply = async (which: "reserve" | "select" | "request" | "result") => {
    const value = await runInDurableObject(stub, async (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, f => state.storage.transactionSync(f)), box = new PairingMailbox(store, () => vectors.route.issued);
      if (which === "reserve") { new AddAutoControl(store).begin("chain", "add_auto_subscribe", true); box.reserve(vectors.route.r7.pair_id, vectors.route.group_id, vectors.route.binding, predecessor.body.connector, vectors.route.requester, vectors.route.expires); return; }
      if (which === "select") { box.select(vectors.route.r7.pair_id, vectors.context.joiner.id, vectors.context.joiner); return; }
      const sample = vectors.chain_transport[which];
      const sender = which === "request" ? vectors.context.joiner.id : predecessor.body.connector.id;
      const result = await box.publish(sample.value, vectors.route.binding, sender, predecessor, which === "result");
      expect(hex(C(result))).toBe(sample.canonical); expect(await digest(C(result))).toBe(sample.hash);
      return box.route(vectors.route.r7.pair_id, vectors.route.binding).packets.length;
    }); await evictDurableObject(stub); return value;
  };
  await apply("reserve"); await apply("select");
  expect(await apply("request")).toBe(1); expect(await apply("request")).toBe(1);
  expect(await apply("result")).toBe(2); expect(await apply("result")).toBe(2);
});
it.each(["before", "after"])("retains generation fence and propagation journal through real eviction (%s origin ACK)", async boundary => {
  const binding = env.GATEWAY_RELAY.getByName(randomHex(16)), origin = env.GATEWAY_RELAY.getByName(randomHex(16));
  const creation: AutoLease = { generation: 1, connection: "old", mode: "creation" };
  await runInDurableObject(binding, (_instance, state) => {
    const store = new SqlMailboxStorage(state.storage.sql, f => state.storage.transactionSync(f));
    store.put("add-code-origin:synthetic", { origin: vectors.route.r7.header.origin });
    const c = new AddAutoControl(store); c.begin("old", "add_auto_subscribe", true);
  }); await evictDurableObject(binding);
  await runInDurableObject(origin, (_instance, state) => new AddAutoRendezvous(new SqlMailboxStorage(state.storage.sql, f => state.storage.transactionSync(f)), () => vectors.route.issued).control(vectors.route.binding, creation)); await evictDurableObject(origin);
  const restricted = await runInDurableObject(binding, (_instance, state) => new AddAutoControl(new SqlMailboxStorage(state.storage.sql, f => state.storage.transactionSync(f))).begin("new", "add_auto_recovery_subscribe", false)); await evictDurableObject(binding);
  if (boundary === "after") { await runInDurableObject(origin, (_instance, state) => new AddAutoRendezvous(new SqlMailboxStorage(state.storage.sql, f => state.storage.transactionSync(f)), () => vectors.route.issued).control(vectors.route.binding, restricted)); await evictDurableObject(origin); }
  // Replay the recorded propagation after process loss, before recording its ACK.
  await runInDurableObject(origin, (_instance, state) => new AddAutoRendezvous(new SqlMailboxStorage(state.storage.sql, f => state.storage.transactionSync(f)), () => vectors.route.issued).control(vectors.route.binding, restricted)); await evictDurableObject(origin);
  await runInDurableObject(binding, async (_instance, state) => {
    const c = new AddAutoControl(new SqlMailboxStorage(state.storage.sql, f => state.storage.transactionSync(f)));
    expect(() => c.check(creation, true)).toThrow("not_found");
    await c.propagate(restricted, async () => {});
    expect(c.current()!.pending).toEqual([]);
  }); await evictDurableObject(binding);
  await runInDurableObject(origin, async (_instance, state) => {
    const store = new SqlMailboxStorage(state.storage.sql, f => state.storage.transactionSync(f)), box = new AddAutoRendezvous(store, () => vectors.route.issued);
    expect(() => box.control(vectors.route.binding, creation)).toThrow("not_found");
    await expect(box.member({ type: "add_auto_group_register", route: vectors.route }, { binding: vectors.route.binding, endpoint: predecessor.body.connector.id, connector: true, admin: false, ip: "synthetic", auto: creation }, vectors.route.r7.header.origin)).rejects.toThrow("not_found");
    expect(store.scan("adc:route:", 8)).toEqual([]);
  });
});
it("completed:false preserves the selected pre-hello Pair until original expiry, completed:true erases it", async () => {
  const store = new MemoryMailboxStorage(), origin = new MemoryMailboxStorage();
  new AddAutoControl(store).begin("chain", "add_auto_subscribe", true);
  const b = new AddAutoBinding(store, () => vectors.route.issued), p = { binding: vectors.route.binding, endpoint: predecessor.body.connector.id, connector: true, admin: false, ip: "synthetic" };
  const remote = (frame: unknown) => new AddAutoRendezvous(origin, () => vectors.route.issued).member(frame, p, vectors.route.r7.header.origin);
  await b.register(vectors.route, p, predecessor, vectors.route.predecessor_hash, remote, () => {});
  const put = vectors.frames.find(f => f.value.type === "add_auto_group_put")!.value;
  await new AddAutoRendezvous(origin, () => vectors.route.issued).member(put, { ...p, endpoint: vectors.route.requester.id, connector: false, admin: true }, vectors.route.r7.header.origin);
  const request = vectors.chain_transport.request.value;
  const packet = vectors.frames.find(f => f.value.type === "add_auto_ticket_wait")!.value as any;
  await new AddAutoRendezvous(origin, () => vectors.route.issued).ticketAuto(packet.packet, vectors.route.r7.header.origin, "synthetic");
  await remote({ type: "add_auto_ticket_fence", group_id: vectors.route.group_id, route_hash: await digest(C(vectors.route)) });
  await b.context({ ...vectors.context, packet_hash: await digest(C(packet.packet)) }, predecessor, () => {}, remote);
  const hash = await digest(C(vectors.route)); await b.close(vectors.route.group_id, hash, false, remote, () => {});
  const pair = new PairingMailbox(store, () => vectors.route.issued);
  expect(await pair.publish(request, vectors.route.binding, vectors.context.joiner.id, predecessor, false)).toEqual(request);
  await b.close(vectors.route.group_id, hash, true, remote, () => {});
  expect(store.get("pair:" + vectors.route.r7.pair_id)).toBeUndefined();
});
it("old Register/Put and snapshot callbacks cannot complete after restriction at their cross-store await", async () => {
  for (const operation of ["register", "context", "plan"] as const) {
    const store = new MemoryMailboxStorage(), origin = new MemoryMailboxStorage(), control = new AddAutoControl(store);
    const lease = control.probe(control.begin("old", "add_auto_subscribe", true)), now = () => vectors.route.issued;
    const box = new AddAutoBinding(store, now), o = new AddAutoRendezvous(origin, now);
    o.control(vectors.route.binding, lease);
    const p = { binding: vectors.route.binding, endpoint: predecessor.body.connector.id, connector: true, admin: false, ip: "synthetic", auto: lease };
    const recheck = () => { control.check(lease); };
    const remote = (f: unknown) => o.member(f, p, vectors.route.r7.header.origin);
    const restrict = () => { const restricted = control.begin("new", "add_auto_recovery_subscribe", false); o.control(vectors.route.binding, restricted); };
    if (operation === "register") {
      await expect(box.register(vectors.route, p, predecessor, vectors.route.predecessor_hash, async frame => { const ack = await remote(frame); restrict(); return ack; }, recheck)).rejects.toThrow("not_found");
      expect(box.group(vectors.route.group_id).phase).toBe("reserved");
    } else {
      await box.register(vectors.route, p, predecessor, vectors.route.predecessor_hash, remote, recheck);
      await o.member(vectors.frames.find(f => f.value.type === "add_auto_group_put")!.value, { ...p, connector: false, admin: true, endpoint: vectors.route.requester.id }, vectors.route.r7.header.origin);
      const packet = (vectors.frames.find(f => f.value.type === "add_auto_ticket_wait")!.value as any).packet;
      await o.ticketAuto(packet, vectors.route.r7.header.origin, "synthetic");
      await remote({ type: "add_auto_ticket_fence", group_id: vectors.route.group_id, route_hash: await digest(C(vectors.route)) });
      const context = { ...vectors.context, packet_hash: await digest(C(packet)) };
      if (operation === "context") {
        await expect(box.context(context, predecessor, recheck, async frame => { const ack = await remote(frame); restrict(); return ack; })).rejects.toThrow("not_found");
        expect(box.group(vectors.route.group_id).context).toBeUndefined();
        expect(() => new PairingMailbox(store, now).admit(context.pair_id, vectors.route.binding, context.joiner.id)).toThrow("forbidden");
      } else {
        await box.context(context, predecessor, recheck, remote);
        // Digest is a real await; fence while the plan is being hashed.
        const pending = box.plan(vectors.plan, predecessor, vectors.route.predecessor_hash, recheck);
        restrict(); await expect(pending).rejects.toThrow("not_found");
        expect(box.group(vectors.route.group_id).plan).toBeUndefined();
      }
    }
    const before = origin.scan("adc:record:", 8);
    await expect(o.member(vectors.frames.find(f => f.value.type === "add_auto_group_put")!.value, { ...p, connector: false, admin: true, endpoint: vectors.route.requester.id }, vectors.route.r7.header.origin)).rejects.toThrow("not_found");
    expect(origin.scan("adc:record:", 8)).toEqual(before);
  }
});

it("rejects a Pair callback captured before a newer creation generation", async () => {
  const store = new MemoryMailboxStorage(), now = () => vectors.route.issued, control = new AddAutoControl(store);
  control.begin("old", "add_auto_subscribe", true);
  const pair = new PairingMailbox(store, now);
  pair.reserve(vectors.route.r7.pair_id, vectors.route.group_id, vectors.route.binding, predecessor.body.connector, vectors.route.requester, vectors.route.expires);
  pair.select(vectors.route.r7.pair_id, vectors.context.joiner.id, vectors.context.joiner);
  const pending = pair.publish(vectors.chain_transport.request.value, vectors.route.binding, vectors.context.joiner.id, predecessor, false);
  control.begin("new", "add_auto_subscribe", true);
  await expect(pending).rejects.toThrow("not_found");
  expect(pair.route(vectors.route.r7.pair_id, vectors.route.binding).packets).toEqual([]);
});
