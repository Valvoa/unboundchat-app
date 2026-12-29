// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assertEquals } from "@std/assert";

const DEVICE = "11111111-1111-4111-8111-111111111111";
const CLIENT = "a".repeat(64);
const REQUEST = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const migrationNames = [
  "20260722140000_free_tier_atomic_accounting.sql",
  "20260724150000_free_tier_configurable_global_ceilings.sql",
  "20260727122000_free_tier_request_cap.sql",
  "20260727130000_free_tier_naming_requests.sql",
  "20260908095500_preserve_uncertain_proxy_charges.sql",
];
async function database(): Promise<PGlite> {
  const db = new PGlite();
  await db.waitReady;
  await db.exec(
    await Deno.readTextFile(
      new URL(
        "../../../test/postgres/free_tier_fixture.sql",
        import.meta.url,
      ),
    ),
  );
  for (const name of migrationNames) {
    await db.exec(
      await Deno.readTextFile(
        new URL("../../migrations/" + name, import.meta.url),
      ),
    );
  }
  return db;
}
async function result<T>(db: PGlite, query: string): Promise<T> {
  return (await db.query<{ result: T }>(query)).rows[0].result;
}
async function reserve(db: PGlite, naming = false) {
  const name = naming
    ? "reserve_free_tier_naming_request"
    : "reserve_free_tier_request";
  const value = await result<{ granted: boolean }>(
    db,
    `SELECT public.${name}('${REQUEST}','${DEVICE}','${CLIENT}') AS result`,
  );
  assertEquals(value.granted, true);
  await db.exec(
    `UPDATE public.free_tier_request_reservations SET created_at=now()-interval '16 minutes';`,
  );
}
async function costs(db: PGlite) {
  return (await db.query<
    { messages_used: number; total: number; reserved: number }
  >(`SELECT messages_used, total_cost_usd::float8 AS total,
    reserved_cost_usd::float8 AS reserved FROM public.free_tier_usage;`))
    .rows[0];
}

for (const naming of [false, true]) {
  Deno.test(`uncertain ${naming ? "naming" : "chat"} keeps quota through cleanup and refines late cost once`, async () => {
    const db = await database();
    try {
      await reserve(db, naming);
      assertEquals(
        await result(
          db,
          `SELECT public.mark_free_tier_request_dispatched('${REQUEST}') AS result`,
        ),
        true,
      );
      const before = await costs(db);
      assertEquals(
        await result(
          db,
          "SELECT public.reap_stale_free_tier_reservations() AS result",
        ),
        1,
      );
      assertEquals(await costs(db), {
        messages_used: naming ? 0 : 1,
        total: before.reserved,
        reserved: 0,
      });
      assertEquals(
        await result(
          db,
          "SELECT public.reap_stale_free_tier_reservations() AS result",
        ),
        0,
      );
      assertEquals(
        await result(
          db,
          `SELECT public.mark_free_tier_request_dispatched('${REQUEST}') AS result`,
        ),
        false,
      );
      const settle =
        `SELECT public.settle_free_tier_request('${REQUEST}',true,0.005) AS result`;
      assertEquals(
        (await result<{ code: string }>(db, settle)).code,
        "settled",
      );
      assertEquals(await costs(db), {
        messages_used: naming ? 0 : 1,
        total: 0.005,
        reserved: 0,
      });
      assertEquals(
        (await result<{ code: string }>(db, settle)).code,
        "idempotent_settled",
      );
      assertEquals(await costs(db), {
        messages_used: naming ? 0 : 1,
        total: 0.005,
        reserved: 0,
      });
    } finally {
      await db.close();
    }
  });
}
Deno.test("legacy unmarked pending work remains charged until explicit no-dispatch proof", async () => {
  const db = await database();
  try {
    await reserve(db);
    assertEquals(
      await result(
        db,
        "SELECT public.reap_stale_free_tier_reservations() AS result",
      ),
      1,
    );
    const settle =
      `SELECT public.settle_free_tier_request('${REQUEST}',false,NULL) AS result`;
    assertEquals((await result<{ code: string }>(db, settle)).code, "refunded");
    assertEquals(await costs(db), { messages_used: 0, total: 0, reserved: 0 });
    assertEquals(
      (await result<{ code: string }>(db, settle)).code,
      "idempotent_refunded",
    );
    assertEquals(
      await result(
        db,
        "SELECT request_count AS result FROM public.free_tier_global_usage",
      ),
      0,
    );
    assertEquals(
      await result(
        db,
        "SELECT total_cost_usd::float8 AS result FROM public.free_tier_client_usage",
      ),
      0,
    );
    assertEquals(
      await result(
        db,
        "SELECT has_function_privilege('anon','public.mark_free_tier_request_dispatched(uuid)','EXECUTE') AS result",
      ),
      false,
    );
  } finally {
    await db.close();
  }
});
Deno.test("never-dispatched explicit cleanup refunds without waiting for reaper", async () => {
  const db = await database();
  try {
    await reserve(db);
    assertEquals(
      (await result<{ code: string }>(
        db,
        `SELECT public.settle_free_tier_request('${REQUEST}',false,NULL) AS result`,
      )).code,
      "refunded",
    );
    assertEquals(
      await result(
        db,
        "SELECT public.reap_stale_free_tier_reservations() AS result",
      ),
      0,
    );
    assertEquals(await costs(db), { messages_used: 0, total: 0, reserved: 0 });
  } finally {
    await db.close();
  }
});
