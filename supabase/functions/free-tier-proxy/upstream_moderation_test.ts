// SPDX-License-Identifier: MIT
import { assertEquals } from "@std/assert";
import { isUpstreamModerationRefusal } from "./upstream_moderation.ts";

const marker = JSON.stringify({
  error: { code: 403, metadata: { reasons: ["hate"], flagged_input: "x" } },
});

function trackedBody(chunks: string[], close: boolean) {
  const state = { cancelled: false };
  const body = new ReadableStream<Uint8Array>({
    start(controller) {
      for (const chunk of chunks) {
        controller.enqueue(new TextEncoder().encode(chunk));
      }
      if (close) controller.close();
    },
    cancel() {
      state.cancelled = true;
    },
  });
  return { body, state };
}

Deno.test("moderation marker split across chunks is recognised", async () => {
  const { body } = trackedBody([marker.slice(0, 9), marker.slice(9)], true);
  assertEquals(
    await isUpstreamModerationRefusal(new Response(body, { status: 403 })),
    true,
  );
});

Deno.test("a stalled 403 body is not waited for and is cancelled", async () => {
  const { body, state } = trackedBody([marker.slice(0, 9)], false);
  assertEquals(
    await isUpstreamModerationRefusal(new Response(body, { status: 403 }), 10),
    false,
  );
  assertEquals(state.cancelled, true);
});

Deno.test("a non-403 body is cancelled unread, even with the marker", async () => {
  for (const status of [400, 401, 402, 404, 429, 500]) {
    const { body, state } = trackedBody([marker], false);
    assertEquals(
      await isUpstreamModerationRefusal(new Response(body, { status })),
      false,
    );
    assertEquals(state.cancelled, true);
  }
});
