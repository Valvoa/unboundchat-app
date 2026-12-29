// SPDX-License-Identifier: MIT
import { assertEquals, assertRejects } from "@std/assert";
import { listAllKeys, type ListPage, type ListPageResult } from "./listing.ts";

const MAX_KEYS = 10;

function pagedListPage(pages: ListPageResult[]): ListPage {
  let call = 0;
  return (_token, _keysSoFar) => {
    const page = pages[call] ?? pages[pages.length - 1];
    call++;
    return Promise.resolve(page);
  };
}

Deno.test("single non-truncated page returns its keys", async () => {
  const listPage = pagedListPage([
    { Contents: [{ Key: "a" }, { Key: "b" }], IsTruncated: false },
  ]);
  const result = await listAllKeys(listPage, MAX_KEYS);
  assertEquals(result, { keys: ["a", "b"], truncated: false });
});

Deno.test("multi-page happy path accumulates all keys in order", async () => {
  const listPage = pagedListPage([
    {
      Contents: [{ Key: "a" }, { Key: "b" }],
      IsTruncated: true,
      NextContinuationToken: "token-1",
    },
    {
      Contents: [{ Key: "c" }],
      IsTruncated: true,
      NextContinuationToken: "token-2",
    },
    { Contents: [{ Key: "d" }], IsTruncated: false },
  ]);
  const result = await listAllKeys(listPage, MAX_KEYS);
  assertEquals(result, { keys: ["a", "b", "c", "d"], truncated: false });
});

Deno.test("a repeated continuation token throws", async () => {
  const listPage = pagedListPage([
    {
      Contents: [{ Key: "a" }],
      IsTruncated: true,
      NextContinuationToken: "same-token",
    },
    {
      Contents: [{ Key: "b" }],
      IsTruncated: true,
      NextContinuationToken: "same-token",
    },
  ]);
  await assertRejects(
    () => listAllKeys(listPage, MAX_KEYS),
    Error,
    "invalid S3 list continuation",
  );
});

Deno.test("IsTruncated true with a missing token throws instead of reporting completion", async () => {
  const listPage = pagedListPage([
    { Contents: [{ Key: "a" }], IsTruncated: true },
  ]);
  await assertRejects(
    () => listAllKeys(listPage, MAX_KEYS),
    Error,
    "invalid S3 list continuation",
  );
});

Deno.test("IsTruncated true with an empty-string token throws instead of reporting completion", async () => {
  const listPage = pagedListPage([
    {
      Contents: [{ Key: "a" }],
      IsTruncated: true,
      NextContinuationToken: "",
    },
  ]);
  await assertRejects(
    () => listAllKeys(listPage, MAX_KEYS),
    Error,
    "invalid S3 list continuation",
  );
});

Deno.test("more pages than the page cap throws", async () => {
  let call = 0;
  const listPage: ListPage = () => {
    call++;
    return Promise.resolve({
      Contents: [{ Key: `key-${call}` }],
      IsTruncated: true,
      NextContinuationToken: `token-${call}`,
    });
  };
  await assertRejects(
    () => listAllKeys(listPage, 1000),
    Error,
    "invalid S3 list continuation",
  );
  assertEquals(call, 17);
});

Deno.test("keys exceeding maxKeys return the empty truncated result", async () => {
  const listPage = pagedListPage([
    {
      Contents: Array.from({ length: MAX_KEYS + 2 }, (_, index) => ({
        Key: `key-${index}`,
      })),
      IsTruncated: false,
    },
  ]);
  const result = await listAllKeys(listPage, MAX_KEYS);
  assertEquals(result, { keys: [], truncated: true });
});
