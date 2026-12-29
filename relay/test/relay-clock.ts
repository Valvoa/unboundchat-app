// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import { vi, type TestContext } from "vitest";

type ClockStub = DurableObjectStub<import("../src/abuse-guard").AbuseGuard> |
  DurableObjectStub<import("../src/gateway-relay").GatewayRelay>;
type VisitClock = (stub: ClockStub, work: (instance: object) => void) => Promise<void>;

type ClockTestContext = Pick<TestContext, "signal" | "onTestFinished">;

export function captureRelayClockOwner(ctx: ClockTestContext) {
  const { signal, onTestFinished } = ctx;
  let finished = false;
  onTestFinished(() => { finished = true; });
  return {
    assertActive() {
      signal.throwIfAborted();
      if (finished) throw new Error("relay_clock_owner_finished");
    },
    registerRestore(restore: () => void) {
      let abortFailure: { error: unknown } | undefined;
      const onAbort = () => {
        // afterEach can join native work before Vitest runs finish hooks.
        try { restore(); }
        catch (error) { abortFailure = { error }; }
      };
      onTestFinished(() => {
        finished = true;
        if (abortFailure) throw abortFailure.error;
        restore();
      });
      signal.addEventListener("abort", onAbort, { once: true });
      return () => signal.removeEventListener("abort", onAbort);
    },
  };
}

type RelayClockOwner = ReturnType<typeof captureRelayClockOwner>;

async function restoreAfterFailure(restore: () => void | Promise<void>, primary: unknown): Promise<never> {
  try { await restore(); }
  catch (cleanup) {
    throw new AggregateError([primary, cleanup], "relay_clock_operation_and_restore_failed", { cause: primary });
  }
  throw primary;
}

/** Pin the Worker and the real DO isolates to one fixed-minute test clock. */
export async function pinRelayClock(owner: RelayClockOwner, at: number, stubs: ClockStub[], visit: VisitClock = runInDurableObject) {
  owner.assertActive();
  const restorers = new Map<DateConstructor, () => void>();
  let now = at;
  let active = true;
  function pin(target: DateConstructor) {
    if (!active || restorers.has(target)) return;
    const original = target.now;
    const read = () => active ? now : original();
    const workerClock = target === Date ? vi.spyOn(target, "now") : undefined;
    restorers.set(target, () => {
      try { target.now = original; }
      finally { workerClock?.mockRestore(); }
    });
    if (workerClock) workerClock.mockImplementation(read);
    else target.now = read;
  }
  function restore() {
    // Code may have captured Date.now while pinned. Disable those references
    // even if putting back a property fails.
    active = false;
    unregisterAbort();
    const errors: unknown[] = [];
    for (const restoreTarget of [...restorers.values()].reverse()) {
      try { restoreTarget(); }
      catch (error) { errors.push(error); }
    }
    restorers.clear();
    if (errors.length === 1) throw errors[0];
    if (errors.length > 1) throw new AggregateError(errors, "relay_clock_restore_failed");
  }
  // Vitest runs finish hooks in reverse registration order. Register after the
  // owning join and before pinning so a stalled visit or body cannot hold the
  // clock through that join. Late callbacks see the inactive pin.
  const unregisterAbort = owner.registerRestore(restore);
  try {
    pin(Date);
    // Cloudflare test callbacks run in the same isolate. Capture each Date
    // there so restoration needs no RPC, even if a pin RPC rejects.
    for (const stub of stubs) {
      await visit(stub, () => pin(Date));
      owner.assertActive();
    }
  } catch (error) {
    return restoreAfterFailure(restore, error);
  }
  return {
    async set(next: number) { now = next; },
    restore,
  };
}

type RelayClock = Awaited<ReturnType<typeof pinRelayClock>>;

export async function withRelayClock<T>(ctx: ClockTestContext,
  pin: () => Promise<RelayClock>, work: () => Promise<T>): Promise<T> {
  const run = async () => {
    ctx.signal.throwIfAborted();
    const clock = await pin();
    let result: T;
    try {
      ctx.signal.throwIfAborted();
      result = await work();
    } catch (error) {
      return restoreAfterFailure(clock.restore, error);
    }
    await clock.restore();
    return result;
  };
  // Vitest may finish the test body on abort while its native work is still
  // running. The finish hook joins the original work and restoration.
  const pending = Promise.resolve().then(run);
  ctx.onTestFinished(async () => {
    try { await pending; }
    catch (error) {
      if (ctx.signal.aborted && error !== ctx.signal.reason) throw error;
    }
  });
  return pending;
}
