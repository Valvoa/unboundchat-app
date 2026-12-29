// SPDX-License-Identifier: MIT
// deno-lint-ignore-file require-await
import { assert, assertEquals, assertRejects, assertThrows } from "@std/assert";
import {
  assertDeleteObjectsSucceeded,
  assertRevenueCatDeletionConfirmed,
  collectFirstStorageObjectKeys,
  DeletionStepError,
  hashDeletionCapability,
  sanitizedErrorCode,
} from "./cleanup.ts";
import { readBoundedJson, RequestBodyError } from "../_shared/request_body.ts";

Deno.test("rejects per-key S3 errors without retaining provider content", () => {
  const error = assertThrows(
    () =>
      assertDeleteObjectsSucceeded({
        Errors: [{ Key: "secret", Message: "detail" }],
      }),
    DeletionStepError,
  );
  assertEquals(error.code, "BLOB_PARTIAL_DELETE");
  assert(!JSON.stringify(error).includes("secret"));
  assert(!JSON.stringify(error).includes("detail"));
});

Deno.test("RevenueCat deletion accepts any 2xx response or prior absence", () => {
  assertRevenueCatDeletionConfirmed(new Response(null, { status: 200 }));
  assertRevenueCatDeletionConfirmed(new Response(null, { status: 204 }));
  assertRevenueCatDeletionConfirmed(new Response(null, { status: 404 }));
});

Deno.test("RevenueCat deletion rejects every non-2xx status except 404", () => {
  assertThrows(
    () =>
      assertRevenueCatDeletionConfirmed(new Response(null, { status: 500 })),
    DeletionStepError,
    "REVENUECAT_DELETE_FAILED",
  );
});

Deno.test("mutating legacy cleanup always lists offset zero", async () => {
  const offsets: number[] = [];
  const objects = new Set(["user/a", "user/b", "user/c"]);
  for (let round = 0; round < 4; round++) {
    const batch = await collectFirstStorageObjectKeys(
      "user",
      async (path, limit) => {
        offsets.push(0);
        return [...objects]
          .filter((key) => key.startsWith(`${path}/`))
          .slice(0, limit)
          .map((key) => ({
            name: key.split("/").at(-1)!,
            id: key,
            metadata: {},
          }));
      },
      { pageSize: 1, maxKeys: 1 },
    );
    for (const key of batch.keys) objects.delete(key);
  }
  assertEquals([...objects], []);
  assertEquals(offsets, [0, 0, 0, 0]);
});

Deno.test("deep legacy traversal resumes without repeating bounded prefixes", async () => {
  const depth = 40;
  const listed: string[] = [];
  let cursor: readonly string[] | undefined;
  let result;
  do {
    result = await collectFirstStorageObjectKeys(
      "user",
      async (path) => {
        listed.push(path);
        const level = path.split("/").length - 1;
        if (level < depth) {
          return [{ name: `level-${level}`, id: null, metadata: null }];
        }
        return [{ name: "payload", id: "payload", metadata: {} }];
      },
      { maxListCalls: 4, resumePaths: cursor },
    );
    cursor = result.resumePaths;
  } while (result.keys.length === 0);

  assertEquals(result.keys.length, 1);
  assertEquals(new Set(listed).size, listed.length);
  assertEquals(listed.length, depth + 1);
});

Deno.test("bounded JSON rejects declared and streamed overflow before parse", async () => {
  await assertRejects(
    () =>
      readBoundedJson(
        new Request("https://example.test", {
          method: "POST",
          headers: { "content-length": "20" },
          body: "{}",
        }),
        10,
      ),
    RequestBodyError,
    "REQUEST_TOO_LARGE",
  );
  await assertRejects(
    () =>
      readBoundedJson(
        new Request("https://example.test", {
          method: "POST",
          body: JSON.stringify({ value: "too-large" }),
        }),
        8,
      ),
    RequestBodyError,
    "REQUEST_TOO_LARGE",
  );
});

Deno.test("capability hashing requires exactly 256 random bits", async () => {
  const capability = btoa(String.fromCharCode(...new Uint8Array(32).fill(7)));
  assertEquals((await hashDeletionCapability(capability)).length, 64);
  await assertRejects(
    () => hashDeletionCapability(btoa("short")),
    DeletionStepError,
    "INVALID_DELETION_CAPABILITY",
  );
});

Deno.test("error codes are bounded and provider details are discarded", () => {
  assertEquals(
    sanitizedErrorCode({ code: "missing config" }),
    "MISSING_CONFIG",
  );
  assertEquals(
    sanitizedErrorCode({ code: `x${"y".repeat(100)}` }),
    "UNEXPECTED_STEP_FAILURE",
  );
});
