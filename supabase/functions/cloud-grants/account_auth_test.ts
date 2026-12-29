// SPDX-License-Identifier: MIT
import { assert, assertEquals } from "@std/assert";
import { createOperatorClient } from "../_shared/operator_client.ts";
import { authenticateAccount } from "./account_auth.ts";

Deno.test("missing/new-key configuration fails closed with content-free diagnostic", () => {
  const logs: string[] = [];
  for (const key of ["", "legacy-jwt-canary", "sb_publishable_canary"]) {
    assertEquals(
      createOperatorClient(
        "https://local.test",
        key,
        () => logs.push("cloud_database_key_missing"),
      ),
      null,
    );
  }
  assertEquals(logs, Array(3).fill("cloud_database_key_missing"));
  assert(!logs.join().includes("canary"));
});

Deno.test("account JWT is remotely validated; user proof never replaces database API key", async () => {
  const calls: Array<
    { url: string; authorization: string | null; apikey: string | null }
  > = [];
  const db = createOperatorClient(
    "https://local.test",
    "sb_secret_test_fixture",
    () => {
      throw new Error("unexpected");
    },
    (input, init) => {
      const req = new Request(input, init);
      calls.push({
        url: req.url,
        authorization: req.headers.get("authorization"),
        apikey: req.headers.get("apikey"),
      });
      if (req.url.endsWith("/auth/v1/user")) {
        return Promise.resolve(
          req.headers.get("authorization") === "Bearer validated-user-jwt"
            ? Response.json({
              id: "11111111-1111-4111-8111-111111111111",
              aud: "authenticated",
              email: "",
              created_at: "2026-01-01T00:00:00Z",
            })
            : Response.json({ msg: "invalid JWT" }, { status: 401 }),
        );
      }
      if (req.url.endsWith("/rpc/is_own_auth_session_live")) {
        return Promise.resolve(Response.json(true));
      }
      return Promise.resolve(Response.json(null));
    },
  );
  assert(db);
  assertEquals(
    await authenticateAccount(db, new Request("https://local.test")),
    null,
  );
  assertEquals(calls.length, 0);
  assertEquals(
    await authenticateAccount(
      db,
      new Request("https://local.test", {
        headers: { authorization: "Bearer forged-jwt" },
      }),
    ),
    null,
  );
  assertEquals(
    await authenticateAccount(
      db,
      new Request("https://local.test", {
        headers: { authorization: "Bearer validated-user-jwt" },
      }),
    ),
    "11111111-1111-4111-8111-111111111111",
  );
  assertEquals(calls.length, 3);
  assertEquals(
    calls[2].url,
    "https://local.test/rest/v1/rpc/is_own_auth_session_live",
  );
  assertEquals(calls[2].authorization, "Bearer validated-user-jwt");
  assertEquals(calls[2].apikey, "sb_secret_test_fixture");
  await db.rpc("cloud_read_challenge", {
    p_id: "11111111-1111-4111-8111-111111111111",
  });
  assertEquals(calls.at(-1)?.apikey, "sb_secret_test_fixture");
  assertEquals(calls.at(-1)?.authorization, null);
});
