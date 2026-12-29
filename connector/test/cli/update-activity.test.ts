// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { Database } from "bun:sqlite";
import { harness } from "../core/helpers";
import { E2EStore } from "../../src/e2e/store";
import { createIdentity, PairingSessions } from "../../src/e2e/pairing";

test("live status stays busy for an open Hermes stream through pauses, then clears on completion", async () => {
  const h = await harness("auto-update-activity");
  try {
    await h.register();
    const route = await h.root(), hermes = await h.connect();
    expect(h.running.status().updateBusy).toBe(false);
    const reply = await hermes.action({ op: "send", chat_id: route.channelId, content: "private-turn-canary", metadata: { streaming: true } });
    expect(reply.success).toBe(true);
    expect(h.running.status().updateBusy).toBe(true);
    const done = await hermes.action({ op: "edit", chat_id: route.channelId, message_id: reply.message_id, content: "private-turn-canary", metadata: { streaming: false } });
    expect(done.success).toBe(true);
    expect(h.running.status().updateBusy).toBe(false);
    expect((await h.core.readLog(h.config.dataDir, 100)).join()).toContain("auto_update_enabled");
    expect((await h.core.readLog(h.config.dataDir, 100)).join()).not.toContain("private-turn-canary");
  } finally { await h.cleanup(); }
});

test("active pairing includes an add-device offer on a paired binding and excludes expired/cancelled offers", () => {
  const db = new Database(":memory:"), store = new E2EStore(db, new Uint8Array(32).fill(1));
  let now = Date.now();
  const pairing = new PairingSessions(store, "binding", createIdentity(), () => now);
  try {
    expect(pairing.active()).toBe(false);
    const first = pairing.offer("wss://mailbox.example/e2e/v1", true);
    expect(pairing.active()).toBe(true);
    pairing.cancel(first.pair_id);
    expect(pairing.active()).toBe(false);
    const second = pairing.offer("wss://mailbox.example/e2e/v1", true);
    now = second.expires + 1;
    expect(pairing.active()).toBe(false);
  } finally { store.destroy(); db.close(); }
});
