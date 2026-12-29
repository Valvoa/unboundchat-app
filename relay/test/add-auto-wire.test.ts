// SPDX-License-Identifier: MIT
import { expect, it } from "vitest";
import vectors from "../../protocol/vectors/trusted-add-auto-v1-r7-adapter.json";
import { autoPacket, autoRecord, contextShape, groupRoute, planShape } from "../src/mailbox/add-auto-wire";
import { C, digest, hex } from "../src/mailbox/wire";

it.each(vectors.frames)("reproduces frozen adapter bytes: $value.type", async frame => {
  expect(hex(C(frame.value))).toBe(frame.canonical);
  expect(await digest(C(frame.value))).toBe(frame.hash);
});
it("validates frozen public r7 shapes without treating wire-only signatures as authority", () => {
  const origin = vectors.route.r7.header.origin;
  groupRoute(vectors.route, origin); contextShape(vectors.context); planShape(vectors.plan);
  const put = vectors.frames.find(f => f.value.type === "add_auto_group_put")!.value as any;
  autoRecord(put.r7_record, origin);
  const wait = vectors.frames.find(f => f.value.type === "add_auto_ticket_wait")!.value as any;
  autoPacket(wait.packet, origin);
  const result = vectors.frames.find(f => f.value.type === "add_auto_ticket_result")!.value as any;
  autoPacket(result.packet, origin, true);
});
