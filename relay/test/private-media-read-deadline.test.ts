// SPDX-License-Identifier: MIT
import { afterEach, expect, it, vi } from "vitest";
import { acquireMediaStream, hashExactMediaBody } from "../src/private-media";

afterEach(() => { vi.useRealTimers(); vi.restoreAllMocks(); });

it("settles two stalled replay sources before releasing shared admission", async () => {
  vi.useFakeTimers();
  const logs = vi.spyOn(console, "log");
  const finish: Array<() => void> = [];
  const sources: ReadableStreamDefaultController<Uint8Array>[] = [];
  const cancels = [vi.fn(), vi.fn()];
  const releases: Array<() => void> = [];
  const pending = cancels.map((cancel, index) => {
    const release = acquireMediaStream("stalled-replay")!;
    expect(release).not.toBeNull();
    releases.push(release);
    const source = new ReadableStream<Uint8Array>({
      start(controller) { sources.push(controller); controller.enqueue(Uint8Array.of(1)); },
      cancel(reason) {
        cancel(reason);
        return new Promise<void>((resolve) => { finish[index] = resolve; });
      },
    });
    return hashExactMediaBody(source, 2).finally(release);
  });
  const outcomes = Promise.allSettled(pending);
  try {
    expect(acquireMediaStream("another-gateway")).toBeNull();
    await vi.advanceTimersByTimeAsync(30_001);
    expect(cancels[0]).toHaveBeenCalledOnce();
    expect(cancels[1]).toHaveBeenCalledOnce();
    expect(acquireMediaStream("another-gateway")).toBeNull();
    finish.forEach((resolve) => resolve());
    const settled = await outcomes;
    expect(settled).toEqual([0, 1].map(() => ({ status: "rejected", reason: new Error("media_body_read_timeout") })));
    const next = acquireMediaStream("another-gateway");
    expect(next).not.toBeNull();
    next?.();
    expect(logs).toHaveBeenCalledWith(expect.stringContaining('"code":"media.replay_read.timedOut"'));
  } finally {
    // The old implementation has no deadline: settle it so red runs leave no I/O.
    sources.forEach((source, index) => { if (!cancels[index]!.mock.calls.length) source.close(); });
    finish.forEach((resolve) => resolve());
    await outcomes;
    releases.forEach((release) => release());
  }
});

it("bounds a trickling replay by total time even when reads never idle", async () => {
  vi.useFakeTimers();
  const cancel = vi.fn();
  let controller!: ReadableStreamDefaultController<Uint8Array>;
  const source = new ReadableStream<Uint8Array>({ start(value) { controller = value; }, cancel });
  const result = hashExactMediaBody(source, 100);
  const outcome = Promise.allSettled([result]);
  try {
    for (let i = 0; i < 15; i++) {
      controller.enqueue(Uint8Array.of(1));
      await vi.advanceTimersByTimeAsync(20_000);
    }
    expect(cancel).toHaveBeenCalledOnce();
    expect(await outcome).toEqual([{ status: "rejected", reason: new Error("media_body_read_timeout") }]);
  } finally {
    if (!cancel.mock.calls.length) controller.close();
    await outcome;
  }
});

it("preserves exact length and SHA validation on successful reads", async () => {
  const logs = vi.spyOn(console, "log");
  const source = new ReadableStream<Uint8Array>({
    start(controller) { controller.enqueue(Uint8Array.of(1, 2)); controller.close(); },
  });
  expect(await hashExactMediaBody(source, 2)).toEqual({ size: 2, sha256: "a12871fee210fb8619291eaea194581cbd2531e4b23759d225f6806923f63222" });
  expect(logs).toHaveBeenCalledWith(expect.stringContaining('"code":"media.replay_read.ok"'));
});

it.each([
  new Error("media_stream_cancelled"),
  new DOMException("synthetic_private_content", "AbortError"),
])("propagates incoming stream cancellation with a distinct diagnostic outcome (%s)", async (cancelled) => {
  const logs = vi.spyOn(console, "log");
  let controller!: ReadableStreamDefaultController<Uint8Array>;
  const source = new ReadableStream<Uint8Array>({ start(value) { controller = value; } });
  const result = hashExactMediaBody(source, 2);
  controller.error(cancelled);
  await expect(result).rejects.toBe(cancelled);
  expect(logs).toHaveBeenCalledWith(expect.stringContaining('"code":"media.replay_read.cancelled"'));
  expect(JSON.stringify(logs.mock.calls)).not.toContain("synthetic_private_content");
});

it("reports failed cancellation without replacing the original validation error", async () => {
  const logs = vi.spyOn(console, "log");
  const source = new ReadableStream<Uint8Array>({
    start(controller) { controller.enqueue(Uint8Array.of(1, 2)); },
    cancel() { throw new Error("synthetic_cancel_failure"); },
  });
  await expect(hashExactMediaBody(source, 1)).rejects.toThrow("media_body_length_mismatch");
  expect(logs).toHaveBeenCalledWith(expect.stringContaining('"code":"media.replay_cancel.failed"'));
});
