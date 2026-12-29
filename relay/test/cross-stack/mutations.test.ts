// SPDX-License-Identifier: MIT
import { expect, it } from "vitest";
import { mutate } from "./mutations";

it("mutates copies, keeps replay bytes exact, and never invents a signature", () => {
  const input = { type: "batch", envelopes: [1, 2].map(seq => ({ header: { seq, mode: "e2e_v1", notify_class: "silent" }, signature: "unchanged" })), more: true };
  expect(mutate(input, "replay").envelopes).toEqual([input.envelopes[0], ...input.envelopes]);
  expect(mutate(input, "reorder").envelopes.map((e: any) => e.header.seq)).toEqual([2, 1]);
  expect(mutate(input, "drop")).toEqual({ type: "batch", envelopes: [], more: false });
  expect(mutate(input, "metadata").envelopes[0].signature).toBe("unchanged");
  expect(mutate(input, "metadata").envelopes[0].header.notify_class).toBe("answer");
  expect(mutate(input, "downgrade").envelopes[0].header.mode).toBe("legacy");
  expect(input.envelopes[0]!.header.mode).toBe("e2e_v1");
});
