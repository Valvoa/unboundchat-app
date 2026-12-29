// SPDX-License-Identifier: MIT
// Timing seams for the streamed upstream completion request. A whole-request
// timeout would cut legitimate long generations, so the wait for response
// headers and the tolerance for a stalled body are bounded separately.

/** Raised when a streamed upstream body delivers no bytes for the idle bound. */
export class UpstreamIdleTimeoutError extends Error {
  constructor() {
    super("upstream_stream_idle_timeout");
    this.name = "UpstreamIdleTimeoutError";
  }
}

/**
 * Fetch with a bound on the wait for response headers only. The timer is
 * cleared once headers arrive, so the streamed body is never cut by it.
 *
 * `outerSignal` (a client disconnect) stays wired for the life of the request
 * so an abort after headers still stops the upstream generation.
 */
export async function fetchWithHeaderTimeout(
  fetchImpl: typeof fetch,
  url: string,
  init: RequestInit,
  headerTimeoutMs: number,
  outerSignal?: AbortSignal | null,
): Promise<Response> {
  const controller = new AbortController();
  const abortUpstream = (reason: unknown) => {
    if (!controller.signal.aborted) controller.abort(reason);
  };

  if (outerSignal) {
    if (outerSignal.aborted) {
      abortUpstream(outerSignal.reason);
    } else {
      outerSignal.addEventListener(
        "abort",
        () => abortUpstream(outerSignal.reason),
        { once: true },
      );
    }
  }

  let timer: ReturnType<typeof setTimeout> | undefined;
  const headerDeadline = new Promise<never>((_resolve, reject) => {
    timer = setTimeout(() => {
      const error = new DOMException(
        "Upstream response headers timed out",
        "TimeoutError",
      );
      abortUpstream(error);
      reject(error);
    }, headerTimeoutMs);
  });

  const request = fetchImpl(url, { ...init, signal: controller.signal });
  // The deadline may win the race; the aborted request settles afterwards and
  // must not surface as an unhandled rejection.
  request.catch(() => {});

  try {
    return await Promise.race([request, headerDeadline]);
  } finally {
    if (timer !== undefined) clearTimeout(timer);
  }
}

/**
 * Wrap a stream so a gap of `idleMs` between chunks cancels the upstream and
 * errors the wrapped stream with {@link UpstreamIdleTimeoutError}, which the
 * caller handles exactly like any other mid-stream upstream failure.
 */
export function withIdleTimeout<T>(
  stream: ReadableStream<T>,
  idleMs: number,
  onIdle?: () => void,
): ReadableStream<T> {
  const reader = stream.getReader();
  let timer: ReturnType<typeof setTimeout> | undefined;
  let idled = false;
  const clearIdleTimer = () => {
    if (timer !== undefined) {
      clearTimeout(timer);
      timer = undefined;
    }
  };

  return new ReadableStream<T>({
    async pull(controller) {
      const idle = new Promise<never>((_resolve, reject) => {
        timer = setTimeout(() => {
          idled = true;
          onIdle?.();
          // Reject before cancelling: cancelling settles the pending read with
          // done, which would otherwise close the stream as a clean finish.
          reject(new UpstreamIdleTimeoutError());
          reader.cancel(new UpstreamIdleTimeoutError()).catch(() => {});
        }, idleMs);
      });

      try {
        const { done, value } = await Promise.race([reader.read(), idle]);
        if (idled) throw new UpstreamIdleTimeoutError();
        if (done) {
          controller.close();
          return;
        }
        controller.enqueue(value);
      } catch (error) {
        controller.error(error);
      } finally {
        clearIdleTimer();
      }
    },
    cancel(reason) {
      clearIdleTimer();
      return reader.cancel(reason);
    },
  });
}
