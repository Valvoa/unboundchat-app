// SPDX-License-Identifier: MIT
import { test, expect } from "bun:test";
import { Database } from "bun:sqlite";
import { C, hex, publicKey, random, sha } from "../../src/e2e/crypto";
import { createIdentity } from "../../src/e2e/pairing";
import { E2EStore } from "../../src/e2e/store";
import { signList } from "../../src/e2e/wire";

test("quota pressure reclaims only fully acknowledged wires and preserves exact repeat ACKs", () => {
  const db = new Database(":memory:"), key = random(32), store = new E2EStore(db, key, 100000);
  const self = createIdentity(), a = createIdentity(), b = createIdentity(), owner = random(32), binding = "gw-pressure";
  const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: hex(publicKey("Ed25519", owner)), connector: self.device,
    devices: [a.device, b.device].sort((a, b) => a.id.localeCompare(b.id)) }, "owner", owner);
  try {
    store.install(list, list.body.owner_key);
    const first = store.enqueue(binding, self, { text: "owed" });
    const ack = (e: typeof first) => ({ kind: "delivery_ack" as const, epoch: 1, sender: self.device.id,
      through: e.header.seq, envelope_id: e.header.id, envelope_hash: hex(sha(C(e))) });
    store.applyAck(binding, a.device.id, ack(first));
    store.put(binding, "pressure", "current", "x".repeat(60000));
    expect(() => store.enqueue(binding, self, { text: "x".repeat(20000) })).toThrow("storage_overflow");
    expect(store.pendingOutgoing(binding, self.device.id)).toEqual([first]);
    store.remove(binding, "pressure", "current");
    store.applyAck(binding, b.device.id, ack(first));
    expect(store.outgoing(binding, self.device.id)).toEqual([]);
    let last = first;
    for (let index = 0; index < 20; index++) {
      const envelope = store.enqueue(binding, self, { text: "x".repeat(10000) });
      last = envelope;
      for (const device of [a, b]) store.applyAck(binding, device.device.id, ack(envelope));
      expect(store.pendingOutgoing(binding, self.device.id)).toEqual([]);
    }
    expect(store.outgoing(binding, self.device.id).some(e => e.header.id === first.header.id)).toBe(false);
    // Settled wires are already released; pressure must preserve exact proofs.
    store.put(binding, "pressure", "current", "x".repeat(60000));
    expect(store.outgoing(binding, self.device.id)).toEqual([]);
    store.applyAck(binding, b.device.id, ack(last));
    expect(() => store.applyAck(binding, b.device.id, { ...ack(last), envelope_hash: "00".repeat(32) })).toThrow("invalid_ack");
    expect(store.through(binding, 1, self.device.id)).toBe(21);
  } finally { store.destroy(); key.fill(0); db.close(); }
});
