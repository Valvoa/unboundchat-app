// SPDX-License-Identifier: MIT
import { expect, it, vi } from "vitest";
import vectors from "../../protocol/vectors/trusted-add-auto-v1-r7-adapter.json";
import { AUTO_GROUP, authorizationCount, groups } from "../src/mailbox/add-auto-capacity";
import { MemoryMailboxStorage } from "../src/mailbox/storage";

it("counts shared reservations using bounded snapshot pages rather than materializing lifetime payloads", () => {
  const store = new MemoryMailboxStorage();
  for (let i = 0; i < 17; i++) {
    const route = structuredClone(vectors.route); route.group_id = i.toString(16).padStart(32, "0");
    route.r6.pair_id = (i + 256).toString(16).padStart(32, "0"); route.r7.pair_id = (i + 512).toString(16).padStart(32, "0");
    store.put(AUTO_GROUP + route.group_id, { route, context: vectors.context, plan: vectors.plan });
  }
  store.put("adc-read:plan:legacy", { pair_id: "aa".repeat(16) });
  store.put("adc-read:plan:promoted", { pair_id: (256).toString(16).padStart(32, "0") });
  const scan = vi.spyOn(store, "scan");
  expect(authorizationCount(store)).toBe(18);
  expect(groups(store)).toHaveLength(17);
  expect(scan.mock.calls.every(([, limit]) => limit <= 8)).toBe(true);
});
it("promotes the last reserved legacy plan slot without charging its status reservation twice", async () => {
  const { AddCodeReadMailbox } = await import("../src/mailbox/add-code-read");
  const { default: core } = await import("../../protocol/vectors/trusted-add-auto-v1-r7.json");
  const store = new MemoryMailboxStorage(), box = new AddCodeReadMailbox(store, () => vectors.route.issued);
  for (let i = 0; i < 4095; i++) store.put("adc-read:plan:" + i.toString().padStart(4, "0"), { pair_id: i.toString(16).padStart(32, "0") });
  const pair_id = "ff".repeat(16), route = { pair_id, offer_hash: vectors.context.offer_hash, issued: vectors.route.issued, expires: vectors.route.expires, requester: vectors.route.requester, joiner: vectors.context.joiner, transcript_hash: vectors.context.transcript_hash };
  const principal = { binding: vectors.route.binding, endpoint: core.predecessor.body.connector.id, listHash: vectors.route.predecessor_hash } as any;
  const member = (frame: unknown) => box.member(frame, principal, core.predecessor as any, () => {}, "synthetic");
  await member({ type: "add_code_status_register", route });
  const plan = { plan_id: "fe".repeat(16), pair_id, offer_hash: route.offer_hash, plan_binding_hash: "fd".repeat(32), predecessor_epoch: vectors.route.predecessor_epoch, predecessor_hash: vectors.route.predecessor_hash, survivors: core.predecessor.body.devices.map(device => ({ device, proposal_key: null })) };
  await expect(member({ type: "add_code_plan_register", route: plan })).resolves.toMatchObject({ type: "add_code_plan_registered" });
  expect(authorizationCount(store)).toBe(4096);
  await expect(member({ type: "add_code_status_register", route: { ...route, pair_id: "fc".repeat(16) } })).rejects.toThrow("quota_exceeded");
});
it("uses a group's existing bootstrap and lifetime reservations for its legacy status route", async () => {
  const { AddCodeReadMailbox } = await import("../src/mailbox/add-code-read");
  const { default: core } = await import("../../protocol/vectors/trusted-add-auto-v1-r7.json");
  const store = new MemoryMailboxStorage();
  for (let i = 0; i < 4095; i++) store.put(AUTO_GROUP + i.toString().padStart(32, "0"), { route: { expires: vectors.route.issued - 600001, r6: { pair_id: i.toString(16).padStart(32, "0") }, r7: { pair_id: (i + 4096).toString(16).padStart(32, "0") } } });
  store.put(AUTO_GROUP + vectors.route.group_id, { route: vectors.route, context: { ...vectors.context, selected_revision: 6, pair_id: vectors.route.r6.pair_id } });
  store.put(`adc7-bind:pair:${vectors.route.r6.pair_id}`, vectors.route.group_id);
  const box = new AddCodeReadMailbox(store, () => vectors.route.issued), principal = { binding: vectors.route.binding, endpoint: core.predecessor.body.connector.id } as any;
  const route = { pair_id: vectors.route.r6.pair_id, offer_hash: vectors.context.offer_hash, issued: vectors.route.issued, expires: vectors.route.expires, requester: vectors.route.requester, joiner: vectors.context.joiner, transcript_hash: vectors.context.transcript_hash };
  await expect(box.member({ type: "add_code_status_register", route }, principal, core.predecessor as any, () => {}, "synthetic")).resolves.toMatchObject({ type: "add_code_status_registered" });
  expect(authorizationCount(store)).toBe(4096);
});
it.each(["r7_selected", "r7_pair", "wrong_joiner", "missing_context"] as const)("fences legacy status registration against the saved selection: %s", async scenario => {
  const { AddCodeReadMailbox } = await import("../src/mailbox/add-code-read");
  const { default: core } = await import("../../protocol/vectors/trusted-add-auto-v1-r7.json");
  const store = new MemoryMailboxStorage(), context = { ...vectors.context, selected_revision: scenario === "r7_selected" ? 7 : 6, pair_id: scenario === "r7_selected" ? vectors.route.r7.pair_id : vectors.route.r6.pair_id };
  store.put(AUTO_GROUP + vectors.route.group_id, { route: vectors.route, ...(scenario === "missing_context" ? {} : { context }) });
  for (const slot of [vectors.route.r6, vectors.route.r7]) store.put(`adc7-bind:pair:${slot.pair_id}`, vectors.route.group_id);
  const box = new AddCodeReadMailbox(store, () => vectors.route.issued), principal = { binding: vectors.route.binding, endpoint: core.predecessor.body.connector.id } as any;
  const route = { pair_id: scenario === "r7_pair" ? vectors.route.r7.pair_id : vectors.route.r6.pair_id, offer_hash: vectors.context.offer_hash, issued: vectors.route.issued, expires: vectors.route.expires, requester: vectors.route.requester, joiner: { ...vectors.context.joiner, ...(scenario === "wrong_joiner" ? { id: "aa".repeat(16) } : {}) }, transcript_hash: vectors.context.transcript_hash };
  await expect(box.member({ type: "add_code_status_register", route }, principal, core.predecessor as any, () => {}, "synthetic")).rejects.toThrow(scenario === "wrong_joiner" ? "idempotency_conflict" : "pair_used");
});
