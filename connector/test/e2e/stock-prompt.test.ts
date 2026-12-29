// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { resolve, join } from "node:path";
import { HermesActions } from "../../src/core/hermes-actions";
import { DeliveryStore } from "../../src/core/store";
import { MediaService } from "../../src/core/media";
import { LoopbackDevTransport } from "../../src/core/dev-transport";
import { isV3Contract } from "../../../relay/src/conversation-protocol";

function fixture() {
  const scratch = resolve(import.meta.dir, "../../build/e2e");
  mkdirSync(scratch, { recursive: true, mode: 0o700 });
  const dir = mkdtempSync(join(scratch, "prompt-unit-")), store = new DeliveryStore(dir);
  const binding = store.createBinding("default").binding;
  const hermes = new HermesActions(store, new MediaService(store), new LoopbackDevTransport("unused"));
  const action = { op: "prompt", chat_id: store.binding(binding.id).root_id,
    prompt_id: "abcdef.12345678", prompt_kind: "clarify", content: "Choose", metadata: {} };
  return { store, binding, hermes, action, close() { store.close(); rmSync(dir, { recursive: true, force: true }); } };
}

test("stock clarify labels map to the frozen app prompt without changing choices or retry identity", () => {
  const h = fixture();
  try {
    for (const label of ["✏️ Other (type answer)", "✏️ Інше (ввести відповідь)", "✏️ Other (type your answer)"]) {
      const requestId = crypto.randomUUID();
      const action = { ...h.action, options: [{ id: "c0", label: "自分の選択" }, { id: "c1", label: "No" }, { id: "other", label }] };
      const result = h.hermes.handle(h.binding.id, requestId, action);
      expect(result.result.success).toBe(true);
      const event = result.delivery!.event;
      expect(isV3Contract("DurableEvent", event)).toBe(true);
      expect(event.metadata).toMatchObject({ contentKind: "prompt", prompt: {
        options: [{ id: "c0", label: "自分の選択" }, { id: "c1", label: "No" }, { id: "other", label: "✏️ Other (type your answer)" }], state: "open"
      } });
      expect(h.hermes.handle(h.binding.id, requestId, action)).toEqual({ result: result.result, deliveries: [] });
    }
    expect(h.store.count("events", h.binding.id)).toBe(3);
  } finally { h.close(); }
});

test("stock prompt normalization still rejects wrong IDs, styles, fields, bounds and malformed options", () => {
  const h = fixture();
  try {
    const choice = { id: "c0", label: "Yes" }, other = { id: "other", label: "Other" };
    for (const options of [
      null, {}, [], [other], [choice, { ...other, id: "unknown" }],
      [{ ...choice, id: "c1" }, other], [other, choice],
      [choice, { ...other, style: "primary" }], [choice, { ...other, extra: true }],
      [choice, { ...other, label: "" }], [choice, { ...other, label: "x".repeat(76) }],
      [choice, { ...other, label: null }], [choice, choice, other],
      [choice, { id: "c1", label: "2" }, { id: "c2", label: "3" }, { id: "c3", label: "4" }, { id: "c4", label: "5" }, other],
    ]) {
      expect(() => h.hermes.handle(h.binding.id, crypto.randomUUID(), { ...h.action, options })).toThrow("invalid_prompt");
    }
    expect(h.store.count("events", h.binding.id)).toBe(0);
  } finally { h.close(); }
});
