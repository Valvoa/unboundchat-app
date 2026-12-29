// SPDX-License-Identifier: MIT
import { expect, spyOn, test } from "bun:test";
import { HostedE2ERuntime } from "../../src/e2e/hosted-runtime";

async function stepsUntil(check: () => boolean) {
  for (let step = 0; step < 128 && !check(); step++) await Promise.resolve();
  expect(check()).toBe(true);
}

test.each(["subscription", "read", "erase"])("shutdown has only the bounded drain before cancelling pending %s", async phase => {
  const trace: string[] = [], delays: number[] = [];
  let expire!: () => void, drained!: () => void, done = false;
  const chain = new Promise<void>(resolve => { drained = resolve; });
  const lifetime = new AbortController();
  lifetime.signal.addEventListener("abort", () => { trace.push("abort"); drained(); });
  const signing = new Uint8Array([1]), encryption = new Uint8Array([2]);
  // Exercise the production shutdown method with held owners. No reply is
  // released by the test: cancellation alone must unblock the pump chain.
  const runtime = Object.assign(Object.create(HostedE2ERuntime.prototype), {
    core: { log: (code: string) => trace.push(code) }, chain, lifetime,
    mailboxPump: { close() { trace.push("pump.close"); } },
    transport: {
      cancelMaintenance() { trace.push("maintenance.cancel"); if (phase === "erase") drained(); },
      async close() { trace.push("transport.close"); },
    },
    mailbox: { async close() { expect(lifetime.signal.aborted).toBe(true); trace.push("mailbox.close"); } },
    credentials: { async close() { expect(lifetime.signal.aborted).toBe(true); trace.push("credentials.close"); } },
    control: async () => { trace.push("control.close"); },
    self: { signing, encryption }, store: { destroy() { trace.push("store.destroy"); } },
  });
  // A manual timer is the only scheduled wait; it never follows host time.
  const timer = spyOn(globalThis, "setTimeout").mockImplementation(((callback: () => void, ms: number) => {
    delays.push(ms); expire = callback; return 123;
  }) as unknown as typeof setTimeout);
  const clear = spyOn(globalThis, "clearTimeout").mockImplementation(() => {});
  try {
    const closing = runtime.close().then(() => { done = true; });
    expect(runtime.close()).toBe(runtime.closing);
    expect(delays).toEqual([250]);
    if (phase !== "erase") {
      await stepsUntil(() => trace.includes("maintenance.cancel"));
      expect(done).toBe(false);
      expect(trace).not.toContain("abort");
      expire();
    }
    await stepsUntil(() => done);
    await closing;
    expect(delays).toEqual([250]);
    expect(trace).toEqual([
      "hosted_shutdown_started", "pump.close", "maintenance.cancel",
      ...(phase === "erase" ? [] : ["hosted_shutdown_drain_timed_out"]),
      "abort", "mailbox.close", "credentials.close", "control.close",
      "transport.close", "store.destroy", "hosted_shutdown_ok",
    ]);
    expect(signing).toEqual(new Uint8Array([0]));
    expect(encryption).toEqual(new Uint8Array([0]));
  } finally { timer.mockRestore(); clear.mockRestore(); }
});
