// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { fixture } from "../hardening/fixtures";
import { E2EAppTransport } from "../../src/e2e/transport";
import type { Envelope } from "../../src/e2e/wire";

for (const fault of ["none", "wrong_hash", "duplicate", "error", "timeout"] as const) {
  test(`publication window correlates reordered receipts and retains uncertainty: ${fault}`, async () => {
    const f = await fixture(), sent: Envelope[] = [], replies: any[] = [];
    let mode: string = fault, closed = false, reader = false, page = 0, time = 0;
    const make = () => new E2EAppTransport(f.store, f.binding, f.self, {
      publishReceipts: true,
      async send(frame) {
        expect(frame.type).toBe("publish");
        sent.push(frame.envelope as Envelope);
      },
      async receive() {
        expect(reader).toBe(false);
        reader = true;
        try {
          if (!replies.length) {
            // This is a causal assertion, not a stopwatch: publication must
            // queue a bounded window before waiting on its first receipt.
            expect(sent.length - page).toBe(Math.min(8, original.length - page));
            replies.push(...sent.slice(page).reverse().map(envelope => ({
              type: "stored", id: envelope.header.id,
              hash: f.store.fingerprint(envelope), expires: Date.now() + 600000,
            })));
            page = sent.length;
            if (mode === "wrong_hash") replies[0].hash = "00".repeat(32);
            if (mode === "duplicate") replies[1] = replies[0];
            if (mode === "error") replies[0] = { type: "error", code: "storage_overflow" };
          }
          if (mode === "timeout") return await new Promise(() => {});
          return replies.shift();
        } finally { reader = false; }
      },
      async close() { closed = true; },
    }, code => f.codes.push(code), { receiptTimeoutMs: 40, clock: { id: "window-test", now: () => time } });
    let actor = make();
    for (let n = 0; n < 9; n++) actor.transient(f.binding, { type: "fixture" });
    const original = f.store.outgoing(f.binding, f.self.device.id);
    try {
      if (fault === "none") {
        await actor.flushBootstrapSnapshot();
        expect(sent).toEqual(original);
        expect(closed).toBe(false);
        expect(f.codes).toContain("mailbox_publish_window_ok");
      } else {
        const outcome = actor.flushBootstrapSnapshot();
        if (fault === "error") await outcome;
        else await expect(outcome).rejects.toThrow(fault === "timeout" ? "mailbox_receipt_timeout" : "mailbox_receipt_mismatch");
        expect(closed).toBe(true);
        expect(f.codes).toContain("mailbox_publish_window_unknown");
        expect(f.store.outgoing(f.binding, f.self.device.id)).toEqual(original);
        await actor.close();
        mode = "none"; replies.length = 0; sent.length = 0; page = 0; reader = false;
        actor = make();
        time += 15000;
        await actor.flushBootstrapSnapshot();
        expect(sent).toEqual(original);
      }
    } finally { await actor.close(); await f.close(); }
  });
}
