// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assertEquals, assertRejects } from "@std/assert";
import { createRefreshAdmission } from "./admission.ts";
import { createSyncSubscriptionHandler } from "./handler.ts";
import { parseRevenueCatCustomerInfo } from "../_shared/revenuecat_billing.ts";

const USER = "11111111-1111-4111-8111-111111111111";
const OTHER = "22222222-2222-4222-8222-222222222222";
const migration = new URL(
  "../../migrations/20260919230000_sync_subscription_refresh_admission.sql",
  import.meta.url,
);

async function database() {
  const db = new PGlite();
  await db.waitReady;
  await db.exec(`
    CREATE ROLE anon;
    CREATE ROLE authenticated;
    CREATE ROLE service_role BYPASSRLS;
    CREATE ROLE public_probe;
    CREATE SCHEMA auth;
    CREATE TABLE auth.users(id UUID PRIMARY KEY);
    INSERT INTO auth.users VALUES ('${USER}'), ('${OTHER}');
    GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role, public_probe;
  `);
  await db.exec(await Deno.readTextFile(migration));
  return db;
}

function sqlAdapter(db: PGlite) {
  return createRefreshAdmission({
    rpc: async (name, parameters) => {
      assertEquals(name, "admit_sync_subscription_refresh");
      assertEquals(Object.keys(parameters), ["p_user_id"]);
      const result = await db.query<{ result: unknown }>(
        "SELECT public.admit_sync_subscription_refresh($1::UUID) AS result",
        [parameters.p_user_id],
      );
      return { data: result.rows[0].result, error: null };
    },
  });
}

Deno.test("adapter uses only the exact RPC and account UUID", async () => {
  for (
    const result of [
      { admitted: true, retryAfterSeconds: 0 },
      { admitted: false, retryAfterSeconds: 60 },
      { admitted: false, retryAfterSeconds: 1 },
    ]
  ) {
    const calls: unknown[] = [];
    const admit = createRefreshAdmission({
      rpc: (name, parameters) => {
        calls.push([name, parameters]);
        return Promise.resolve({ data: result, error: null });
      },
    });
    assertEquals(await admit(USER), result);
    assertEquals(calls, [["admit_sync_subscription_refresh", {
      p_user_id: USER,
    }]]);
  }
});

Deno.test("RPC errors, missing RPC, malformed data and transport errors are unavailable", async () => {
  const invalid = [
    null,
    undefined,
    [],
    {},
    true,
    "allowed",
    { admitted: true },
    { admitted: "true", retryAfterSeconds: 0 },
    { admitted: true, retryAfterSeconds: 1 },
    { admitted: false, retryAfterSeconds: 0 },
    { admitted: false, retryAfterSeconds: -1 },
    { admitted: false, retryAfterSeconds: 61 },
    { admitted: false, retryAfterSeconds: 1.5 },
    { admitted: false, retryAfterSeconds: "1" },
    { admitted: false, retryAfterSeconds: NaN },
    { admitted: false, retryAfterSeconds: Infinity },
    { admitted: true, retryAfterSeconds: 0, extra: true },
  ];
  for (const data of invalid) {
    const admit = createRefreshAdmission({
      rpc: () => Promise.resolve({ data, error: null }),
    });
    assertEquals(await admit(USER), null);
  }
  for (const error of [{ code: "PGRST202" }, new Error("private")]) {
    const admit = createRefreshAdmission({
      rpc: () =>
        Promise.resolve({
          data: { admitted: true, retryAfterSeconds: 0 },
          error,
        }),
    });
    assertEquals(await admit(USER), null);
  }
  const admit = createRefreshAdmission({
    rpc: () => {
      throw new Error("private transport");
    },
  });
  assertEquals(await admit(USER), null);
});

Deno.test("two handlers share six SQL attempts per account, including provider failures", async () => {
  const db = await database();
  try {
    await db.exec("SET ROLE service_role");
    let fetches = 0;
    const handler = () =>
      createSyncSubscriptionHandler({
        configured: true,
        authenticate: (header) => Promise.resolve(header.slice(7)),
        admitRefresh: sqlAdapter(db),
        fetchCustomerInfo: () => {
          fetches++;
          return Promise.reject(new Error("provider failed"));
        },
        parseCustomerInfo: () => {
          throw new Error("must not parse");
        },
        applySnapshot: () => {
          throw new Error("must not apply");
        },
        readSubscription: () => {
          throw new Error("must not read");
        },
      });
    const handlers = [handler(), handler()];
    const burst = (user: string) =>
      Promise.all(
        Array.from({ length: 7 }, (_, i) =>
          handlers[i % 2](
            new Request("https://example.test", {
              method: "POST",
              headers: { authorization: `Bearer ${user}` },
            }),
          )),
      );
    // PGlite serializes its connection. This proves shared SQL state, not
    // live multi-connection load behavior.
    for (const user of [USER, OTHER]) {
      const before = fetches;
      const responses = await burst(user);
      assertEquals(responses.filter((r) => r.status === 502).length, 6);
      assertEquals(responses.filter((r) => r.status === 429).length, 1);
      assertEquals(fetches - before, 6);
      assertEquals(
        (await burst(user)).map((r) => r.status),
        Array(7).fill(429),
      );
      assertEquals(fetches - before, 6);
    }
    assertEquals(
      (await db.query(
        "SELECT attempt_count FROM public.sync_subscription_refresh_allowances",
      )).rows,
      [{ attempt_count: 6 }, { attempt_count: 6 }],
    );
  } finally {
    await db.close();
  }
});

Deno.test("expiry resets from database time and denial does not slide the window", async () => {
  const db = await database();
  try {
    const admit = sqlAdapter(db);
    for (let i = 0; i < 6; i++) {
      assertEquals(await admit(USER), { admitted: true, retryAfterSeconds: 0 });
    }
    await db.exec(`UPDATE public.sync_subscription_refresh_allowances
      SET window_started_at = pg_catalog.clock_timestamp() - INTERVAL '30 seconds'`);
    const state = () =>
      db.query(
        "SELECT window_started_at::TEXT, attempt_count FROM public.sync_subscription_refresh_allowances",
      );
    const before = await state();
    const denied = await admit(USER);
    assertEquals(denied?.admitted, false);
    assertEquals(Number.isInteger(denied?.retryAfterSeconds), true);
    assertEquals(
      denied!.retryAfterSeconds > 0 && denied!.retryAfterSeconds <= 30,
      true,
    );
    assertEquals((await state()).rows, before.rows);
    await db.exec(`UPDATE public.sync_subscription_refresh_allowances
      SET window_started_at = pg_catalog.clock_timestamp() - INTERVAL '61 seconds'`);
    assertEquals(await admit(USER), { admitted: true, retryAfterSeconds: 0 });
    assertEquals(
      (await db.query(`SELECT attempt_count,
      window_started_at <= pg_catalog.clock_timestamp() AND
      window_started_at > pg_catalog.clock_timestamp() - INTERVAL '5 seconds' AS fresh
      FROM public.sync_subscription_refresh_allowances`)).rows,
      [{ attempt_count: 1, fresh: true }],
    );
  } finally {
    await db.close();
  }
});

Deno.test("SQL restricts roles and parameters, rejects invalid users and cascades deletion", async () => {
  const db = await database();
  try {
    for (const role of ["public_probe", "anon", "authenticated"]) {
      await db.exec(`SET ROLE ${role}`);
      for (
        const sql of [
          `SELECT public.admit_sync_subscription_refresh('${USER}')`,
          "SELECT * FROM public.sync_subscription_refresh_allowances",
          `INSERT INTO public.sync_subscription_refresh_allowances VALUES ('${USER}', now(), 0)`,
          "UPDATE public.sync_subscription_refresh_allowances SET attempt_count = 0",
          "DELETE FROM public.sync_subscription_refresh_allowances",
        ]
      ) {
        await assertRejects(() => db.exec(sql), Error, "permission denied");
      }
      await db.exec("RESET ROLE");
    }
    assertEquals(
      (await db.query(`SELECT relrowsecurity FROM pg_catalog.pg_class
      WHERE oid = 'public.sync_subscription_refresh_allowances'::regclass`))
        .rows,
      [{ relrowsecurity: true }],
    );
    assertEquals(
      (await db.query(`SELECT pronargs, proargnames, prosecdef, proconfig
      FROM pg_catalog.pg_proc
      WHERE oid = 'public.admit_sync_subscription_refresh(uuid)'::regprocedure`))
        .rows,
      [{
        pronargs: 1,
        proargnames: ["p_user_id"],
        prosecdef: true,
        proconfig: ['search_path=""'],
      }],
    );
    await db.exec("SET ROLE service_role");
    for (
      const user of [null, "bad-uuid", "33333333-3333-4333-8333-333333333333"]
    ) {
      await assertRejects(() =>
        db.query(
          "SELECT public.admit_sync_subscription_refresh($1::UUID)",
          [user],
        )
      );
    }
    assertEquals(
      (await db.query(
        "SELECT count(*)::INTEGER AS count FROM public.sync_subscription_refresh_allowances",
      )).rows,
      [{ count: 0 }],
    );
    assertEquals(await sqlAdapter(db)(USER), {
      admitted: true,
      retryAfterSeconds: 0,
    });
    await db.exec("RESET ROLE");
    await db.query("DELETE FROM auth.users WHERE id = $1::UUID", [USER]);
    assertEquals(
      (await db.query(
        "SELECT count(*)::INTEGER AS count FROM public.sync_subscription_refresh_allowances",
      )).rows,
      [{ count: 0 }],
    );
  } finally {
    await db.close();
  }
});

Deno.test("missing SQL RPC reaches handler as unavailable before provider work", async () => {
  const db = new PGlite();
  try {
    let fetches = 0;
    const handler = createSyncSubscriptionHandler({
      configured: true,
      authenticate: () => Promise.resolve(USER),
      admitRefresh: sqlAdapter(db),
      fetchCustomerInfo: () => {
        fetches++;
        return Promise.resolve({});
      },
      parseCustomerInfo: parseRevenueCatCustomerInfo,
      applySnapshot: () => Promise.resolve("applied"),
      readSubscription: () => Promise.resolve({}),
    });
    const response = await handler(
      new Request("https://example.test", {
        method: "POST",
        headers: { authorization: "Bearer token" },
      }),
    );
    assertEquals(response.status, 503);
    assertEquals(await response.json(), {
      error: "subscription_refresh_unavailable",
    });
    assertEquals(fetches, 0);
  } finally {
    await db.close();
  }
});
