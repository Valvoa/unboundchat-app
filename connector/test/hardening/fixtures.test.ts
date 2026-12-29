// SPDX-License-Identifier: MIT
import { expect, setDefaultTimeout, spyOn, test } from "bun:test";
import * as wire from "../../src/e2e/wire";
import { fixture } from "./fixtures";

// This bound is not the property under test because schema isolation and retained rows are checked after durable reopen, without a latency contract.
setDefaultTimeout(120_000);

test("fixture requests decrypt only fresh responses and retain historical lookup across restart", async () => {
  // Keep the required one-second delivery ACK outside this count, even when
  // gate contention makes the real request loop take longer than a second.
  const f = await fixture({ clock: { id: "fresh-responses", now: () => 0 } });
  const open = spyOn(wire, "openEnvelope");
  try {
    const receipts = [];
    for (let i = 0; i < 8; i++) {
      open.mockClear();
      const result = await f.send("protocol", { maxVersion: 3, accept: [] });
      expect(result.operation).toBe("protocol_result");
      // One input inspection, one production receive, one result inspection.
      // Decrypting retained responses here made repeated requests quadratic.
      expect(open.mock.calls.length).toBe(3);
      receipts.push(result);
    }
    expect(f.result(receipts[0]!.request_id)).toEqual(receipts[0]);
    await f.reopen();
    expect(f.result(receipts[0]!.request_id)).toEqual(receipts[0]);
    expect((await f.send("protocol", { maxVersion: 3, accept: [] })).operation).toBe("protocol_result");
    expect(f.result("missing-request")).toBeUndefined();
    f.rotate();
    expect(f.result(receipts[0]!.request_id)).toBeUndefined();
    expect((await f.send("protocol", { maxVersion: 3, accept: [] })).operation).toBe("protocol_result");
    f.privacy();
  } finally { open.mockRestore(); await f.close(); }
});

test("fixture requests decrypt one fresh delivery ACK at each elapsed deadline without rescanning history", async () => {
  let tick = 0;
  const f = await fixture({ clock: { id: "fresh-responses-ack", now: () => tick } });
  const open = spyOn(wire, "openEnvelope");
  try {
    for (let i = 0; i < 8; i++) {
      tick = i * 1000;
      open.mockClear();
      expect((await f.send("protocol", { maxVersion: 3, accept: [] })).operation).toBe("protocol_result");
      // Once the ACK deadline elapses, result lookup must also decrypt that
      // fresh encrypted ACK. This fourth call is required and stays constant
      // as retained responses accumulate; no historical envelope is reopened.
      // Emission clears the pending ACK; the next request starts a new wait.
      const ackDue = i % 2 === 1;
      expect(open.mock.calls.length).toBe(ackDue ? 4 : 3);
      expect(open.mock.results.map(call => call.value.kind)).toEqual(ackDue
        ? ["app_v3", "app_v3", "delivery_ack", "app_v3"]
        : ["app_v3", "app_v3", "app_v3"]);
    }
    f.privacy();
  } finally { open.mockRestore(); await f.close(); }
});

test("schema reuse keeps endpoint identities, rows and durable restarts independent", async () => {
  const first = await fixture();
  let second: Awaited<ReturnType<typeof fixture>> | undefined;
  try {
    await first.send("protocol", { maxVersion: 3, accept: [] });
    first.store.put(first.binding, "fixture_probe", "private", { value: "first-only" });
    second = await fixture();
    expect(second.binding).not.toBe(first.binding);
    expect(second.self.device.id).not.toBe(first.self.device.id);
    expect(second.phone.device.id).not.toBe(first.phone.device.id);
    const assertIsolated = () => {
      expect(second!.core.bindings().map(b => b.id)).toEqual([second!.binding]);
      expect(second!.store.entries(first.binding, "fixture_probe")).toEqual([]);
      expect(second!.store.entries(first.binding, "list")).toEqual([]);
      expect(second!.mailbox.list(first.binding)).toBeNull();
      expect(second!.mailbox.list(second!.binding)).toEqual(second!.list);
      expect(first.store.get(first.binding, "fixture_probe", "private")).toEqual({ value: "first-only" });
    };
    assertIsolated();
    await second.reopen();
    assertIsolated();
    first.privacy(); second.privacy();
  } finally { await second?.close(); await first.close(); }
});
