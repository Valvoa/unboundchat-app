// SPDX-License-Identifier: MIT
import { assertEquals, assertRejects, assertStringIncludes } from "@std/assert";
import { liveSessionUser } from "./live_session.ts";

Deno.test("Edge authentication denies revoked or unknown sessions despite a valid user", async () => {
  for (const live of [false, null, "true", {}]) {
    assertEquals(
      await liveSessionUser({
        auth: {
          getUser: () =>
            Promise.resolve({ data: { user: { id: "owner" } }, error: null }),
        },
        rpc: () => Promise.resolve({ data: live, error: null }),
      }),
      null,
    );
  }
  assertEquals(
    await liveSessionUser({
      auth: {
        getUser: () =>
          Promise.resolve({ data: { user: { id: "owner" } }, error: null }),
      },
      rpc: () => Promise.resolve({ data: true, error: null }),
    }),
    "owner",
  );
  assertEquals(
    await liveSessionUser({
      auth: {
        getUser: () =>
          Promise.resolve({ data: { user: null }, error: "invalid" }),
      },
      rpc: () => {
        throw new Error("must not be called");
      },
    }),
    null,
  );
});

Deno.test("production blob and subscription APIs use live-session authentication", async () => {
  for (const name of ["sync-blob-storage", "sync-subscription"]) {
    const source = await Deno.readTextFile(
      new URL(`../${name}/index.ts`, import.meta.url),
    );
    assertStringIncludes(source, "return liveSessionUser(");
  }
  const deletion = await Deno.readTextFile(
    new URL("../delete-user/index.ts", import.meta.url),
  );
  assertStringIncludes(
    deletion,
    'callerClient.rpc("is_own_auth_session_live")',
  );
  assertStringIncludes(
    deletion,
    "if (live.error) throw live.error",
  );
  const blob = await Deno.readTextFile(
    new URL("../sync-blob-storage/index.ts", import.meta.url),
  );
  const ttl = Number(blob.match(/const SIGNED_URL_TTL_SECONDS = (\d+);/)?.[1]);
  assertEquals(ttl > 0 && ttl <= 60, true);
  assertEquals(
    (blob.match(/expiresIn: SIGNED_URL_TTL_SECONDS/g) ?? []).length,
    3,
  );
});
Deno.test("Edge session probe errors remain unavailable", async () => {
  await assertRejects(
    () =>
      liveSessionUser({
        auth: {
          getUser: () =>
            Promise.resolve({ data: { user: { id: "owner" } }, error: null }),
        },
        rpc: () => Promise.reject(new Error("offline")),
      }),
    Error,
    "offline",
  );
});

Deno.test("a returned RPC error is unavailable, not invalid credentials", async () => {
  await assertRejects(
    () =>
      liveSessionUser({
        auth: {
          getUser: () =>
            Promise.resolve({ data: { user: { id: "owner" } }, error: null }),
        },
        rpc: () =>
          Promise.resolve({
            data: null,
            error: new Error("probe unavailable"),
          }),
      }),
    Error,
    "probe unavailable",
  );
});
