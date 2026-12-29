// SPDX-License-Identifier: MIT
import { assert, assertEquals } from "@std/assert";
import {
  fetchWithHeaderTimeout,
  withIdleTimeout,
} from "./upstream_timeouts.ts";

const HEADER_TIMEOUT_MS = 60;
const IDLE_TIMEOUT_MS = 80;
const GUARD_MS = 1000;

function delay(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

type GuardedOutcome<T> =
  | { settled: true; result: T }
  | { settled: true; error: unknown }
  | { settled: false };

/** Resolve the race or report the hang instead of stalling the test run. */
async function withinGuard<T>(
  work: Promise<T>,
): Promise<GuardedOutcome<T>> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const guard = new Promise<{ settled: false }>((resolve) => {
    timer = setTimeout(() => resolve({ settled: false }), GUARD_MS);
  });
  try {
    return await Promise.race([
      work.then(
        (result) => ({ settled: true as const, result }),
        (error) => ({ settled: true as const, error }),
      ),
      guard,
    ]);
  } finally {
    if (timer !== undefined) clearTimeout(timer);
  }
}

/** A fetch that only ever settles when its caller aborts it. */
function hangingFetch(seen: { signal: AbortSignal | null }): typeof fetch {
  return ((_url: string | URL | Request, init?: RequestInit) => {
    const signal = init?.signal ?? null;
    seen.signal = signal;
    return new Promise<Response>((_resolve, reject) => {
      if (!signal) return;
      if (signal.aborted) {
        reject(signal.reason);
        return;
      }
      signal.addEventListener("abort", () => reject(signal.reason), {
        once: true,
      });
    });
  }) as typeof fetch;
}

function streamOf(
  chunks: readonly string[],
  gapMs: number,
  onCancel?: () => void,
): ReadableStream<Uint8Array> {
  let index = 0;
  return new ReadableStream<Uint8Array>({
    async pull(controller) {
      if (index >= chunks.length) {
        controller.close();
        return;
      }
      await delay(gapMs);
      controller.enqueue(new TextEncoder().encode(chunks[index++]));
    },
    cancel() {
      onCancel?.();
    },
  });
}

Deno.test("header timeout aborts an upstream that never sends headers", async () => {
  const seen: { signal: AbortSignal | null } = { signal: null };
  const started = Date.now();
  const outcome = await withinGuard(
    fetchWithHeaderTimeout(
      hangingFetch(seen),
      "https://upstream.test/chat",
      { method: "POST" },
      HEADER_TIMEOUT_MS,
    ),
  );

  assert(outcome.settled, "fetchWithHeaderTimeout never settled");
  assert("error" in outcome, "expected a rejection, not a response");
  assert(
    Date.now() - started < GUARD_MS,
    "rejection did not happen within the header bound",
  );
  assert(seen.signal !== null, "no abort signal was handed to the fetch");
  assertEquals(seen.signal?.aborted, true);
});

Deno.test("header timer is cleared once headers arrive", async () => {
  const seen: { signal: AbortSignal | null } = { signal: null };
  const bodyChunks = ["first", "second"];
  const fetchImpl = ((_url: string | URL | Request, init?: RequestInit) => {
    seen.signal = init?.signal ?? null;
    return Promise.resolve(
      new Response(streamOf(bodyChunks, HEADER_TIMEOUT_MS * 2)),
    );
  }) as typeof fetch;

  const response = await fetchWithHeaderTimeout(
    fetchImpl,
    "https://upstream.test/chat",
    { method: "POST" },
    HEADER_TIMEOUT_MS,
  );
  const body = await new Response(response.body).text();

  assertEquals(body, bodyChunks.join(""));
  assertEquals(seen.signal?.aborted, false);
});

Deno.test("idle timeout ends a stalled stream and cancels the upstream", async () => {
  let cancelled = false;
  let idleCount = 0;
  const source = new ReadableStream<Uint8Array>({
    pull() {
      // Never enqueues: the upstream has stalled mid-stream.
      return new Promise<void>(() => {});
    },
    cancel() {
      cancelled = true;
    },
  });

  const wrapped = withIdleTimeout(source, IDLE_TIMEOUT_MS, () => {
    idleCount++;
  });
  const reader = wrapped.getReader();
  const outcome = await withinGuard(reader.read());

  assert(outcome.settled, "the stalled read never settled");
  assert("error" in outcome, "expected the stalled read to reject");
  assertEquals(idleCount, 1);
  await delay(IDLE_TIMEOUT_MS * 2);
  assertEquals(idleCount, 1);
  assertEquals(cancelled, true);
});

Deno.test("a slow trickle under the idle bound is never aborted", async () => {
  let idleCount = 0;
  const chunks = ["a", "b", "c", "d", "e"];
  const wrapped = withIdleTimeout(
    streamOf(chunks, IDLE_TIMEOUT_MS / 2),
    IDLE_TIMEOUT_MS,
    () => {
      idleCount++;
    },
  );

  const received = await new Response(wrapped).text();

  assertEquals(received, chunks.join(""));
  assertEquals(idleCount, 0);
});

Deno.test("an aborted outer signal aborts the upstream fetch", async () => {
  const seen: { signal: AbortSignal | null } = { signal: null };
  const outer = new AbortController();
  const pending = withinGuard(
    fetchWithHeaderTimeout(
      hangingFetch(seen),
      "https://upstream.test/chat",
      { method: "POST" },
      HEADER_TIMEOUT_MS * 20,
      outer.signal,
    ),
  );
  await delay(10);
  outer.abort(new DOMException("client disconnected", "AbortError"));
  const outcome = await pending;

  assert(outcome.settled, "the upstream fetch never settled after the abort");
  assert("error" in outcome, "expected the upstream fetch to reject");
  assert(seen.signal !== null, "no abort signal was handed to the fetch");
  assertEquals(seen.signal?.aborted, true);
});
