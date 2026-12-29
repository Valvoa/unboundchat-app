// SPDX-License-Identifier: MIT
import type { SignedList } from "../src/mailbox/wire";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import vectors from "../../protocol/vectors/trusted-add-auto-v1-r7-adapter.json";
import { AddAutoBinding } from "../src/mailbox/add-auto-binding";
import { AddAutoRendezvous } from "../src/mailbox/add-auto";
import { MemoryMailboxStorage } from "../src/mailbox/storage";
import { AUTO_GROUP } from "../src/mailbox/add-auto-capacity";
import { AddCodeReadMailbox } from "../src/mailbox/add-code-read";
import { C, digest, randomHex } from "../src/mailbox/wire";
import { hex, unhex, utf8 } from "../src/mailbox/wire";
import core from "../../protocol/vectors/trusted-add-auto-v1-r7.json";

const predecessor = core.predecessor as SignedList;

beforeEach(() => vi.spyOn(console, "log").mockImplementation(() => {}));
afterEach(() => vi.restoreAllMocks());
it("retains lifetime group admission before a plan through every register crash boundary", async () => {
  for (const boundary of ["before_origin", "after_origin", "after_binding"] as const) {
    const binding = new MemoryMailboxStorage(), origin = new MemoryMailboxStorage();
    let crashed = false;
    const principal = { binding: vectors.route.binding, endpoint: predecessor.body.connector.id, connector: true, admin: false, ip: "synthetic" };
    const remote = async (frame: unknown) => {
      if (!crashed && boundary === "before_origin") { crashed = true; throw Error("synthetic crash"); }
      const response = await new AddAutoRendezvous(origin, () => vectors.route.issued).member(frame, principal, vectors.route.r7.header.origin);
      if (!crashed && boundary === "after_origin") { crashed = true; throw Error("synthetic crash"); }
      return response;
    };
    const list = predecessor;
    const open = () => new AddAutoBinding(binding, () => vectors.route.issued);
    const register = () => open().register(vectors.route, principal, list, vectors.route.predecessor_hash, remote, () => {});
    if (boundary !== "after_binding") await expect(register()).rejects.toThrow("synthetic crash");
    const ack = await register(); expect(await register()).toEqual(ack);
    expect(binding.scan("adc7-bind:group:", 4096)).toHaveLength(1);
    expect(origin.scan("adc:route:", 8192)).toHaveLength(1); expect(origin.scan("adc7:route:", 8192)).toHaveLength(1);
  }
});
it.each(vectors.historical)("authorizes saved public identities: $id", async h => {
  const store = new MemoryMailboxStorage();
  store.put(AUTO_GROUP + vectors.route.group_id, { route: vectors.route, hash: await digest(C(vectors.route)), connector: vectors.route.requester, phase: "registered", context: h.context, plan: h.plan });
  const box = new AddAutoBinding(store, () => h.now);
  const current = h.id === "b_current_member_after_grace" ? () => ({ device: { ...h.context!.joiner, enc_key: h.key }, head: "synthetic-head" }) : undefined;
  const frame = { type: current ? "add_auto_member_fetch" : "add_auto_evidence_fetch", request: h.request, wait_ms: 0 };
  expect(await box.request(frame, vectors.route.binding, "synthetic", current)).toEqual({ type: "add_auto_read_pending", request_id: h.request.body.request_id });
  const response = { type: "add_auto_evidence_result", request_id: h.request.body.request_id, enc: "aa".repeat(32), ciphertext: "ab".repeat(1040) };
  box.result({ type: "add_auto_read_result", group_id: vectors.route.group_id, request_id: h.request.body.request_id, response }, () => ({ list: { body: { devices: current ? [current().device] : [] } } as any, head: "synthetic-head" }));
  expect(await new AddAutoBinding(store, () => h.now).request(frame, vectors.route.binding, "synthetic", current)).toEqual(response);
});
it("charges r6 and r7 status against the same group allowance", async () => {
  const store = new MemoryMailboxStorage(), h = vectors.historical[0]!;
  store.put(AUTO_GROUP + vectors.route.group_id, { route: vectors.route, hash: await digest(C(vectors.route)), connector: vectors.route.requester, phase: "registered" });
  store.put(`adc7-bind:pair:${vectors.route.r6.pair_id}`, vectors.route.group_id);
  store.put("adc-read:status:" + vectors.route.r6.pair_id, { ...vectors.route, pair_id: vectors.route.r6.pair_id, requester: vectors.route.requester, joiner: vectors.context.joiner, offer_hash: vectors.context.offer_hash });
  const legacy = new AddCodeReadMailbox(store, () => vectors.route.issued);
  const request_id = randomHex(16);
  for (let i = 0; i < 32; i++) await legacy.member({ type: "add_code_status_fetch", pair_id: vectors.route.r6.pair_id, offer_hash: vectors.context.offer_hash, request_id }, { endpoint: vectors.route.requester.id } as any, { body: { devices: vectors.route.survivors } } as any, () => {}, "synthetic");
  const next = new AddAutoBinding(store, () => vectors.route.issued);
  const frame = { type: "add_auto_evidence_fetch", request: h.request, wait_ms: 0 };
  // The r6 observation occupies this endpoint until it has a sealed response.
  const job = store.get<any>("adc-read:job:" + request_id); store.put("adc-read:job:" + request_id, { ...job, response: {} }, job.expires);
  for (let i = 0; i < 32; i++) await next.request(frame, vectors.route.binding, "synthetic");
  await expect(next.request(frame, vectors.route.binding, "synthetic")).rejects.toThrow("quota_exceeded");
});
it("rejects invalid signatures generically without copying synthetic sentinels to diagnostics", async () => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {}), store = new MemoryMailboxStorage(), h = vectors.historical[0]!;
  store.put(AUTO_GROUP + vectors.route.group_id, { route: vectors.route, hash: "hash", phase: "registered" });
  await expect(new AddAutoBinding(store, () => vectors.route.issued).request({ type: "add_auto_evidence_fetch", wait_ms: 0, request: { ...h.request, signature: "00".repeat(64) } }, vectors.route.binding, "IP_SENTINEL")).rejects.toThrow("unavailable");
  expect(logs.mock.calls.some(([line]) => String(line).includes('"errorCode":"unavailable"'))).toBe(true);
  const output = JSON.stringify(logs.mock.calls); for (const secret of ["IP_SENTINEL", h.request.signature, vectors.route.requester.sign_key, vectors.route.group_id]) expect(output).not.toContain(secret);
});
it("retires an old member observation on head change so a fresh signed observation can proceed", async () => {
  const store = new MemoryMailboxStorage(), h = vectors.historical.find(h => h.id === "b_current_member_after_grace")!;
  store.put(AUTO_GROUP + vectors.route.group_id, { route: vectors.route, context: h.context, plan: h.plan, phase: "registered" });
  const box = new AddAutoBinding(store, () => h.now); let head = "head1";
  const current = () => ({ device: { ...h.context!.joiner, enc_key: h.key }, head });
  await box.request({ type: "add_auto_member_fetch", request: h.request, wait_ms: 0 }, vectors.route.binding, "synthetic", current);
  head = "head2";
  const body = { ...h.request.body, request_id: randomHex(16) }, prefix = utf8("UnboundChat/trusted_add_auto_v1/r7/evidence-request\0"), encoded = C(body), bytes = new Uint8Array(prefix.length + encoded.length); bytes.set(prefix); bytes.set(encoded, prefix.length);
  const key = await crypto.subtle.importKey("pkcs8", unhex("302e020100300506032b657004220420" + core.seeds.device), "Ed25519", false, ["sign"]);
  const request = { body, signature: hex(new Uint8Array(await crypto.subtle.sign("Ed25519", key, bytes))) };
  await expect(box.request({ type: "add_auto_member_fetch", request: h.request, wait_ms: 0 }, vectors.route.binding, "synthetic", current)).rejects.toThrow("unavailable");
  expect(await box.request({ type: "add_auto_member_fetch", request, wait_ms: 0 }, vectors.route.binding, "synthetic", current)).toMatchObject({ type: "add_auto_read_pending", request_id: body.request_id });
});
it("serializes concurrent proposal-key promotion after digest yields", async () => {
  const store = new MemoryMailboxStorage();
  const initial = { ...structuredClone(vectors.plan), survivors: vectors.plan.survivors.map(s => ({ ...s, proposal_key: null })) };
  store.put(AUTO_GROUP + vectors.route.group_id, { route: vectors.route, context: vectors.context, plan: initial, connector: predecessor.body.connector, phase: "registered" });
  const changed = structuredClone(vectors.plan); changed.survivors[0]!.proposal_key = "ff".repeat(32);
  const list = predecessor as any, box = new AddAutoBinding(store, () => vectors.route.issued);
  const results = await Promise.allSettled([box.plan(vectors.plan, list, vectors.route.predecessor_hash, () => {}), box.plan(changed, list, vectors.route.predecessor_hash, () => {})]);
  expect(results.filter(r => r.status === "fulfilled")).toHaveLength(1);
  expect(results.filter(r => r.status === "rejected")).toHaveLength(1);
});
it("does not let a retired member observation block a grouped legacy read", async () => {
  const store = new MemoryMailboxStorage();
  store.put(AUTO_GROUP + vectors.route.group_id, { route: vectors.route });
  store.put(`adc7-bind:pair:${vectors.route.r6.pair_id}`, vectors.route.group_id);
  store.put("adc-read:status:" + vectors.route.r6.pair_id, { ...vectors.route, pair_id: vectors.route.r6.pair_id, requester: vectors.route.requester, joiner: vectors.context.joiner, offer_hash: vectors.context.offer_hash });
  store.put("adc7-bind:job:retired", { endpoint: vectors.route.requester.id, expires: vectors.route.expires, retired: true });
  const box = new AddCodeReadMailbox(store, () => vectors.route.issued);
  await expect(box.member({ type: "add_code_status_fetch", pair_id: vectors.route.r6.pair_id, offer_hash: vectors.context.offer_hash, request_id: randomHex(16) }, { endpoint: vectors.route.requester.id } as any, { body: { devices: vectors.route.survivors } } as any, () => {}, "synthetic")).resolves.toMatchObject({ type: "add_code_read_pending" });
});
it("keeps binding Context, Plan and monotonic Close snapshots through reconstruction and lost ACKs", async () => {
  const store = new MemoryMailboxStorage(), now = () => vectors.route.issued;
  const p = { binding: vectors.route.binding, endpoint: predecessor.body.connector.id, connector: true, admin: false, ip: "synthetic" };
  const open = () => new AddAutoBinding(store, now);
  const remote = async (frame: any) => {
    if (frame.type === "add_auto_group_register") return { type: "add_auto_group_registered", group_id: vectors.route.group_id, route_hash: await digest(C(vectors.route)) };
    if (frame.type === "add_auto_origin_context") return { type: "add_auto_context_registered", group_id: vectors.route.group_id, context_hash: await digest(C(frame.context)) };
    return { type: "add_auto_group_closed", group_id: vectors.route.group_id, route_hash: await digest(C(vectors.route)) };
  };
  await open().register(vectors.route, p, predecessor, vectors.route.predecessor_hash, remote, () => {});
  const lost = async () => { throw Error("synthetic_lost_ack"); };
  await expect(open().context(vectors.context, predecessor, () => {}, lost)).rejects.toThrow("synthetic_lost_ack");
  expect(open().group(vectors.route.group_id).contextIntent).toEqual(vectors.context);
  const contextAck = await open().context(vectors.context, predecessor, () => {}, remote);
  expect(await open().context(vectors.context, predecessor, () => {}, remote)).toEqual(contextAck);
  const planAck = await open().plan(vectors.plan, predecessor, vectors.route.predecessor_hash, () => {});
  expect(await open().plan(vectors.plan, predecessor, vectors.route.predecessor_hash, () => {})).toEqual(planAck);
  await expect(open().close(vectors.route.group_id, await digest(C(vectors.route)), false, lost, () => {})).rejects.toThrow("synthetic_lost_ack");
  expect(open().group(vectors.route.group_id)).toMatchObject({ closed: true, completed: false });
  await open().close(vectors.route.group_id, await digest(C(vectors.route)), true, remote, () => {});
  await expect(open().close(vectors.route.group_id, await digest(C(vectors.route)), false, remote, () => {})).rejects.toThrow("idempotency_conflict");
});
it("rejects the unsigned wire fixture and shares authenticated Notice cache capacity with r6", async () => {
  const store = new MemoryMailboxStorage(), now = () => vectors.route.issued;
  const box = new AddAutoBinding(store, now), route_hash = await digest(C(vectors.route));
  const principal = { binding: vectors.route.binding, endpoint: predecessor.body.connector.id, connector: true, admin: false, ip: "synthetic" };
  await box.register(vectors.route, principal, predecessor, vectors.route.predecessor_hash, async () => ({ type: "add_auto_group_registered", group_id: vectors.route.group_id, route_hash }), () => {});
  const notice = structuredClone(vectors.frames.find(f => f.value.type === "add_auto_notice")!.value) as any;
  await expect(box.notice(notice, predecessor, () => {})).rejects.toThrow("invalid_envelope");
  const privateKey = await crypto.subtle.importKey("pkcs8", unhex("302e020100300506032b657004220420" + core.seeds.connector), "Ed25519", false, ["sign"]);
  const { signingBytes } = await import("../src/mailbox/wire");
  notice.envelope.signature = hex(new Uint8Array(await crypto.subtle.sign("Ed25519", privateKey, signingBytes("envelope", { header: notice.envelope.header, wraps: notice.envelope.wraps, ciphertext: notice.envelope.ciphertext }))));
  const ack = await box.notice(notice, predecessor, () => {}); expect(await new AddAutoBinding(store, now).notice(notice, predecessor, () => {})).toEqual(ack);
  expect(store.get(`adc7-bind:notice:${vectors.route.group_id}:${notice.envelope.header.id}`)).toEqual(notice);
  const legacy = new AddCodeReadMailbox(store, now);
  for (let i = 0; i < 63; i++) {
    const envelope = structuredClone(notice.envelope); envelope.header.id = (i + 256).toString(16).padStart(32, "0");
    const body = { header: envelope.header, wraps: envelope.wraps, ciphertext: envelope.ciphertext };
    const { signingBytes } = await import("../src/mailbox/wire");
    envelope.signature = hex(new Uint8Array(await crypto.subtle.sign("Ed25519", privateKey, signingBytes("envelope", body))));
    if (i % 2) await box.notice({ ...notice, envelope }, predecessor, () => {});
    else await legacy.notice({ type: "add_code_notice", pair_id: vectors.route.r6.pair_id, envelope }, { binding: vectors.route.binding, endpoint: predecessor.body.connector.id } as any, predecessor, () => {});
  }
  const extra = structuredClone(notice); extra.envelope.header.id = "ee".repeat(16);
  extra.envelope.signature = hex(new Uint8Array(await crypto.subtle.sign("Ed25519", privateKey, signingBytes("envelope", { header: extra.envelope.header, wraps: extra.envelope.wraps, ciphertext: extra.envelope.ciphertext }))));
  await expect(box.notice(extra, predecessor, () => {})).rejects.toThrow("quota_exceeded");
  expect(store.scan(`adc7-bind:notice:${vectors.route.group_id}:`, 65)).toHaveLength(64);
  expect(await box.notice(notice, predecessor, () => {})).toEqual(ack);
});
