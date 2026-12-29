// SPDX-License-Identifier: MIT
import { assertEquals, assertRejects } from "@std/assert";
import {
  readBoundedBytes,
  readBoundedJson,
  readBoundedText,
  RequestBodyError,
} from "./request_body.ts";

function streamedRequest(chunks: readonly Uint8Array[]): Request {
  let index = 0;
  return new Request("https://example.test", {
    method: "POST",
    body: new ReadableStream<Uint8Array>({
      pull(controller) {
        const chunk = chunks[index++];
        if (chunk === undefined) {
          controller.close();
        } else {
          controller.enqueue(chunk);
        }
      },
    }),
  });
}

Deno.test("bounded bytes accepts a body exactly at the limit", async () => {
  const body = await readBoundedBytes(
    streamedRequest([new Uint8Array([1, 2]), new Uint8Array([3, 4])]),
    4,
  );
  assertEquals([...body], [1, 2, 3, 4]);
});

Deno.test("bounded bytes rejects declared overflow before reading", async () => {
  await assertRejects(
    () =>
      readBoundedBytes(
        new Request("https://example.test", {
          method: "POST",
          headers: { "content-length": "5" },
          body: "{}",
        }),
        4,
      ),
    RequestBodyError,
    "REQUEST_TOO_LARGE",
  );
});

Deno.test("bounded bytes rejects streamed overflow without a length header", async () => {
  await assertRejects(
    () =>
      readBoundedBytes(
        streamedRequest([new Uint8Array(3), new Uint8Array(2)]),
        4,
      ),
    RequestBodyError,
    "REQUEST_TOO_LARGE",
  );
});

Deno.test("bounded bytes rejects malformed content lengths", async () => {
  for (const value of ["-1", "1.5", "1e3", "not-a-number"]) {
    await assertRejects(
      () =>
        readBoundedBytes(
          new Request("https://example.test", {
            method: "POST",
            headers: { "content-length": value },
            body: "{}",
          }),
          10,
        ),
      RequestBodyError,
      "INVALID_CONTENT_LENGTH",
    );
  }
});

Deno.test("bounded text rejects invalid UTF-8", async () => {
  await assertRejects(
    () => readBoundedText(streamedRequest([new Uint8Array([0xff])]), 1),
    RequestBodyError,
    "INVALID_UTF8",
  );
});

Deno.test("bounded JSON parses valid input and normalizes parse failures", async () => {
  const parsed = await readBoundedJson(
    new Request("https://example.test", {
      method: "POST",
      body: JSON.stringify({ ok: true }),
    }),
  );
  assertEquals(parsed, { ok: true });

  await assertRejects(
    () =>
      readBoundedJson(
        new Request("https://example.test", { method: "POST", body: "{" }),
      ),
    RequestBodyError,
    "INVALID_JSON",
  );
  await assertRejects(
    () => readBoundedJson(streamedRequest([new Uint8Array([0xff])]), 1),
    RequestBodyError,
    "INVALID_JSON",
  );
});
