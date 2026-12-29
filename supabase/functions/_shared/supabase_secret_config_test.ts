// SPDX-License-Identifier: MIT
import { assert, assertEquals } from "@std/assert";

type Handler = (request: Request) => Promise<Response>;
const PUBLIC = "sb_publishable_FAKE_PUBLIC";
const SECRET = "sb_secret_FAKE_SECRET";
const LEGACY = "FAKE_LEGACY_ANON";
const ROLE = `FAKE_HEADER.${
  btoa(JSON.stringify({ role: "service_role" }))
}.FAKE_SIGNATURE`;

for (
  const name of [
    "free-tier-proxy",
    "sync-subscription",
    "delete-user",
    "sync-blob-storage",
  ]
) {
  Deno.test(`${name} startup and authorization with either generation; invalid maps fail closed`, async () => {
    const originalGet = Deno.env.get;
    const originalServe = Deno.serve;
    const originalError = console.error;
    const originalFetch = globalThis.fetch;
    const originalEdgeRuntime = Reflect.get(globalThis, "EdgeRuntime");
    const background: Promise<unknown>[] = [];
    Reflect.set(globalThis, "EdgeRuntime", {
      waitUntil: (task: Promise<unknown>) => background.push(task),
    });
    const logs: unknown[][] = [];
    const requests: Request[] = [];
    let handler: Handler | undefined;
    let generationUnderTest = "legacy";
    const values: Record<string, string> = {
      AWS_DEFAULTS_MODE: "legacy",
      HOME: new URL("../../../build/fake-aws-home", import.meta.url).pathname,
      SUPABASE_URL: "https://supabase.test",
      FREE_TIER_CLIENT_HASH_SECRET: "FAKE_HASH_SALT",
      OPENROUTER_FREE_TIER_KEY: "FAKE_OPENROUTER",
      REVENUECAT_SECRET_API_KEY: "FAKE_REVENUECAT",
      SYNC_BLOB_S3_ENDPOINT: "https://s3.test",
      SYNC_BLOB_S3_BUCKET: "fake-bucket",
      SYNC_BLOB_S3_ACCESS_KEY_ID: "FAKE_ACCESS",
      SYNC_BLOB_S3_SECRET_ACCESS_KEY: "FAKE_S3_SECRET",
      FREE_TIER_ACCEPTED_KEYS: `${SECRET},${ROLE}`,
    };
    Deno.env.get = (key) => values[key];
    const registered = new Error("server_registered");
    Deno.serve = ((callback: Handler) => {
      handler = callback;
      throw registered;
    }) as unknown as typeof Deno.serve;
    console.error = (...args) => {
      logs.push(args);
    };
    globalThis.fetch = (input, init) => {
      const request = new Request(input, init);
      requests.push(request);
      if (request.url.endsWith("/rpc/record_failure_proxy_outcome")) {
        return Promise.resolve(Response.json(null));
      }
      if (request.url.endsWith("/rpc/claim_sync_blob_cleanup_jobs")) {
        const expected = generationUnderTest === "legacy" ? ROLE : SECRET;
        assertEquals(request.headers.get("apikey"), expected);
        assertEquals(
          request.headers.get("authorization"),
          generationUnderTest === "legacy" ? `Bearer ${ROLE}` : null,
        );
        return Promise.resolve(Response.json([]));
      }
      if (
        request.url.includes("account_deletion_") ||
        request.url.includes("purge_expired_")
      ) {
        return Promise.resolve(Response.json(null));
      }
      assertEquals(
        request.headers.get("authorization"),
        "Bearer FAKE_USER_JWT",
      );
      if (request.url.endsWith("/auth/v1/user")) {
        return Promise.resolve(
          Response.json({ id: "11111111-1111-4111-8111-111111111111" }),
        );
      }
      assert(request.url.endsWith("/rpc/is_own_auth_session_live"));
      return Promise.resolve(Response.json(false));
    };
    const load = async () => {
      handler = undefined;
      try {
        await import(
          new URL(
            `../${name}/index.ts?test=${crypto.randomUUID()}`,
            import.meta.url,
          ).href
        );
        throw new Error("serve_expected");
      } catch (error) {
        return error;
      }
    };
    const request = (headers: Record<string, string> = {}) =>
      new Request(`https://edge.test/${name}`, {
        method: "POST",
        headers: { "content-type": "application/json", ...headers },
        body: name === "delete-user"
          ? JSON.stringify({
            user_id: "11111111-1111-4111-8111-111111111111",
            deletion_capability: btoa("x".repeat(32)),
          })
          : name === "sync-subscription"
          ? ""
          : "{}",
      });
    try {
      for (const generation of ["legacy", "new", "coexistence"]) {
        generationUnderTest = generation;
        for (
          const key of [
            "SUPABASE_ANON_KEY",
            "SUPABASE_SERVICE_ROLE_KEY",
            "SUPABASE_PUBLISHABLE_KEYS",
            "SUPABASE_SECRET_KEYS",
          ]
        ) delete values[key];
        if (generation !== "new") {
          values.SUPABASE_ANON_KEY = LEGACY;
          values.SUPABASE_SERVICE_ROLE_KEY = ROLE;
        }
        if (generation !== "legacy") {
          values.SUPABASE_PUBLISHABLE_KEYS = JSON.stringify({
            default: PUBLIC,
            rotated: "sb_publishable_FAKE_ROTATED",
          });
          values.SUPABASE_SECRET_KEYS = JSON.stringify({ default: SECRET });
        }
        assertEquals(await load(), registered);
        assert(handler);
        if (name === "free-tier-proxy") {
          for (const key of [SECRET, ROLE, "FAKE_WRONG"]) {
            for (
              const headers of [{ apikey: key }, {
                Authorization: `Bearer ${key}`,
              }] as Record<string, string>[]
            ) assertEquals((await handler(request(headers))).status, 401);
          }
          const publics = generation === "legacy"
            ? [LEGACY]
            : generation === "new"
            ? [PUBLIC, "sb_publishable_FAKE_ROTATED"]
            : [LEGACY, PUBLIC, "sb_publishable_FAKE_ROTATED"];
          for (const key of publics) {
            // Admission input is deliberately invalid; 400 proves public auth passed.
            const response = await handler(
              new Request(`https://edge.test/${name}/admission`, {
                method: "POST",
                headers: { apikey: key },
                body: "{}",
              }),
            );
            assertEquals(response.status, 400);
          }
          if (generation !== "new") {
            assertEquals(
              (await handler(
                new Request(`https://edge.test/${name}/admission`, {
                  method: "POST",
                  headers: { Authorization: `Bearer ${LEGACY}` },
                  body: "{}",
                }),
              )).status,
              400,
            );
          }
        } else {
          const before = requests.length;
          const response = await handler(
            request({ Authorization: "Bearer FAKE_USER_JWT" }),
          );
          assertEquals(response.status, 401); // Auth user exists, but its session is revoked.
          assertEquals(
            requests.slice(before).filter((r) =>
              r.url.endsWith("/auth/v1/user") ||
              r.url.endsWith("/rpc/is_own_auth_session_live")
            ).length,
            2,
          );
          assertEquals(
            requests.at(-1)?.headers.get("apikey"),
            generation === "legacy" ? LEGACY : PUBLIC,
          );
          assertEquals((await handler(request())).status, 401);
          if (name === "sync-blob-storage") {
            const maintenance = (headers: Record<string, string>) =>
              new Request("https://edge.test/sync-blob-storage/maintenance", {
                method: "POST",
                headers,
                body: "{}",
              });
            const before = requests.length;
            for (
              const headers of [{}, { apikey: PUBLIC }, {
                Authorization: "Bearer FAKE_USER_JWT",
              }, { apikey: "sb_secret_FAKE_WRONG" }]
            ) {
              assertEquals(
                (await handler(maintenance(headers as Record<string, string>)))
                  .status,
                401,
              );
            }
            assertEquals(requests.length, before);
            assertEquals(
              (await handler(maintenance(
                generation === "legacy"
                  ? { Authorization: `Bearer ${ROLE}` }
                  : { apikey: SECRET },
              ))).status,
              200,
            );
            assertEquals(requests.length, before + 1);
            if (generation === "coexistence") {
              generationUnderTest = "legacy";
              assertEquals(
                (await handler(maintenance({
                  Authorization: `Bearer ${ROLE}`,
                }))).status,
                200,
              );
              assertEquals(requests.length, before + 2);
            }
          }
        }
      }
      for (const map of ["SUPABASE_PUBLISHABLE_KEYS", "SUPABASE_SECRET_KEYS"]) {
        for (
          const raw of [
            "",
            " ",
            "FAKE_BAD_JSON",
            "null",
            "[]",
            "{}",
            JSON.stringify({
              a: map.includes("PUBLISHABLE") ? PUBLIC : SECRET,
              b: map.includes("PUBLISHABLE") ? PUBLIC : SECRET,
            }),
          ]
        ) {
          values.SUPABASE_ANON_KEY = LEGACY;
          values.SUPABASE_SERVICE_ROLE_KEY = ROLE;
          values.SUPABASE_PUBLISHABLE_KEYS = JSON.stringify({
            default: PUBLIC,
          });
          values.SUPABASE_SECRET_KEYS = JSON.stringify({ default: SECRET });
          values[map] = raw;
          const failure = await load();
          assert(failure instanceof Error);
          assertEquals(failure.name, "SupabaseConfigurationError");
          assertEquals(handler, undefined);
          assertEquals(logs.at(-1), [JSON.stringify({
            code: "supabase.configuration.blocked",
            errorType: "SupabaseConfigurationError",
            errorCode: map.includes("PUBLISHABLE")
              ? "supabase_publishable_keys_invalid"
              : "supabase_secret_keys_invalid",
          })]);
        }
        delete values[map];
        delete values[
          map.includes("PUBLISHABLE")
            ? "SUPABASE_ANON_KEY"
            : "SUPABASE_SERVICE_ROLE_KEY"
        ];
        const failure = await load();
        assert(failure instanceof Error);
        assertEquals(
          failure.message,
          map.includes("PUBLISHABLE")
            ? "supabase_publishable_key_missing"
            : "supabase_secret_key_missing",
        );
      }
      assert(!JSON.stringify(logs).includes("FAKE_"));
    } finally {
      await Promise.all(background);
      Reflect.set(globalThis, "EdgeRuntime", originalEdgeRuntime);
      Deno.env.get = originalGet;
      Deno.serve = originalServe;
      console.error = originalError;
      globalThis.fetch = originalFetch;
    }
  });
}

Deno.test("free-tier proxy refuses a missing dedicated hash secret before serving or I/O", async () => {
  const originalGet = Deno.env.get;
  const originalServe = Deno.serve;
  const originalError = console.error;
  const originalFetch = globalThis.fetch;
  const logs: unknown[][] = [];
  let serves = 0;
  let fetches = 0;
  const values: Record<string, string> = {
    SUPABASE_URL: "https://supabase.test",
    SUPABASE_ANON_KEY: "synthetic-anon",
    SUPABASE_SECRET_KEYS: JSON.stringify({
      default: "sb_secret_SYNTHETIC_SENTINEL",
    }),
    SUPABASE_SERVICE_ROLE_KEY: "LEGACY_SECRET_SENTINEL",
    OPENROUTER_FREE_TIER_KEY: "OPENROUTER_SENTINEL",
  };
  Deno.env.get = (name) => values[name];
  Deno.serve = (() => {
    serves++;
    throw new Error("unexpected_serve");
  }) as typeof Deno.serve;
  globalThis.fetch = () => {
    fetches++;
    throw new Error("unexpected_fetch");
  };
  console.error = (...args) => {
    logs.push(args);
  };
  try {
    for (const missing of [undefined, "", "   "]) {
      if (missing === undefined) delete values.FREE_TIER_CLIENT_HASH_SECRET;
      else values.FREE_TIER_CLIENT_HASH_SECRET = missing;
      let failure: unknown;
      try {
        await import(
          new URL(
            `../free-tier-proxy/index.ts?test=${crypto.randomUUID()}`,
            import.meta.url,
          ).href
        );
      } catch (error) {
        failure = error;
      }
      assert(failure instanceof Error);
      assertEquals(failure.name, "FreeTierConfigurationError");
      assertEquals(failure.message, "free_tier_client_hash_secret_missing");
      assertEquals(
        Reflect.get(failure, "code"),
        "free_tier_client_hash_secret_missing",
      );
    }
    assertEquals(serves, 0);
    assertEquals(fetches, 0);
    assertEquals(
      logs,
      Array.from({ length: 3 }, () => [JSON.stringify({
        code: "free_tier.configuration.blocked",
        errorType: "FreeTierConfigurationError",
        errorCode: "free_tier_client_hash_secret_missing",
      })]),
    );
  } finally {
    Deno.env.get = originalGet;
    Deno.serve = originalServe;
    console.error = originalError;
    globalThis.fetch = originalFetch;
  }
});
