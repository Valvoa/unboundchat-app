// SPDX-License-Identifier: MIT
import { afterEach, expect, test } from "bun:test";
import { DeliveryStore } from "../../src/core/store";
import { SafeUpdateEngine } from "../../src/ops/update";
import { cleanup, updateFixture } from "./fixtures";
afterEach(cleanup);

test("real core receipts, queued deliveries and device ACKs survive a failed update", async () => {
  const f = await updateFixture();
  let store = new DeliveryStore(f.connector);
  const binding = store.createBinding("main").binding.id, root = store.binding(binding).root_id;
  f.plan.scope.bindingId = binding; f.plan.affectedBindings = [binding];
  f.runtime.authorizeMaintenance = async bindings => bindings.length === 1 && bindings[0] === binding;
  store.transaction(() => {
    store.saveReceipt(binding, "app", "before", "body-hash", { accepted: true }, 201);
    store.db.query("INSERT INTO devices(binding_id,id,generation,created_at,ack) VALUES(?,?,?,?,?)").run(binding, "device", "gen", 1, 1);
    store.next(binding, "inbound"); store.enqueue(binding, root, "buffer-before", { type: "inbound" });
    store.addEvent({ eventId: "before", sequence: 1, createdAt: 1, type: "message_created", gatewayId: binding,
      channelId: root, conversationId: root, messageId: "before", direction: "hermes_to_app", content: "PRIVATE_CANARY",
      metadata: { version: 1, contentKind: "text", textFormat: "plain" }, conversation: store.conversation(binding, root) });
  });
  store.db.exec("PRAGMA wal_checkpoint(TRUNCATE)"); store.close();
  const start = f.runtime.start;
  f.runtime.start = async slot => {
    await start(slot);
    if (slot.pair.id === "tested-old") return;
    store = new DeliveryStore(f.connector);
    try {
      store.transaction(() => {
        store.saveReceipt(binding, "app", "during", "body-hash", { accepted: true }, 201);
        store.db.query("UPDATE devices SET ack=9 WHERE binding_id=?").run(binding);
        store.next(binding, "inbound"); store.enqueue(binding, root, "buffer-during", { type: "inbound" });
        store.addEvent({ eventId: "during", sequence: 2, createdAt: 2, type: "message_created", gatewayId: binding,
          channelId: root, conversationId: root, messageId: "during", direction: "hermes_to_app", content: "PRIVATE_CANARY",
          metadata: { version: 1, contentKind: "text", textFormat: "plain" }, conversation: store.conversation(binding, root) });
      });
    } finally { store.db.exec("PRAGMA wal_checkpoint(TRUNCATE)"); store.close(); }
  };
  expect((await new SafeUpdateEngine(f.options).apply(f.request)).outcome).toBe("rolled_back");
  store = new DeliveryStore(f.connector);
  try {
    expect(store.receipt(binding, "app", "before", "body-hash")?.status).toBe(201);
    expect(store.receipt(binding, "app", "during", "body-hash")?.status).toBe(201);
    expect(store.count("queue", binding)).toBe(2);
    expect(store.count("events", binding)).toBe(2);
    expect(store.db.query("SELECT ack FROM devices WHERE binding_id=?").get(binding)).toEqual({ ack: 9 });
    expect(() => store.receipt(binding, "app", "during", "changed-body")).toThrow("idempotency_conflict");
  } finally { store.close(); }
});
