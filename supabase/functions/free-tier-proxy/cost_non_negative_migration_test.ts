// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assertEquals, assertRejects } from "@std/assert";

const migrationUrl = new URL(
  "../../migrations/20261020160000_free_tier_cost_non_negative.sql",
  import.meta.url,
);

async function legacyDatabase(): Promise<PGlite> {
  const db = new PGlite();
  await db.waitReady;
  await db.exec(`
    CREATE TABLE public.free_tier_usage (
      device_id TEXT PRIMARY KEY,
      total_cost_usd NUMERIC NOT NULL DEFAULT 0
    );
    CREATE TABLE public.free_tier_client_usage (
      client_hash TEXT PRIMARY KEY,
      total_cost_usd NUMERIC NOT NULL DEFAULT 0
    );
    INSERT INTO public.free_tier_usage VALUES
      ('router-and-priced', -9891.999653),
      ('router-only', -27.000000),
      ('normal', 0.238576);
    INSERT INTO public.free_tier_client_usage VALUES
      ('client-router', -8290.993258),
      ('client-normal', 0.5);
  `);
  return db;
}

async function costs(db: PGlite, table: string, key: string) {
  const result = await db.query<{ k: string; c: string }>(
    `SELECT ${key} AS k, total_cost_usd::TEXT AS c FROM public.${table}
     ORDER BY 1`,
  );
  return Object.fromEntries(result.rows.map((row) => [row.k, Number(row.c)]));
}

Deno.test("sentinel-priced charges are removed and priced spend is kept", async () => {
  const db = await legacyDatabase();
  await db.exec(await Deno.readTextFile(migrationUrl));

  assertEquals(await costs(db, "free_tier_usage", "device_id"), {
    "normal": 0.238576,
    "router-and-priced": 0.000347,
    "router-only": 0,
  });
  assertEquals(await costs(db, "free_tier_client_usage", "client_hash"), {
    "client-normal": 0.5,
    "client-router": 0.006742,
  });
  await db.close();
});

Deno.test("a negative total cost can no longer be stored", async () => {
  const db = await legacyDatabase();
  const migration = await Deno.readTextFile(migrationUrl);
  await db.exec(migration);
  await db.exec(migration);

  await assertRejects(() =>
    db.exec(
      "UPDATE public.free_tier_usage SET total_cost_usd = -1 WHERE device_id = 'normal'",
    )
  );
  await assertRejects(() =>
    db.exec(
      "INSERT INTO public.free_tier_client_usage VALUES ('bad', -0.01)",
    )
  );
  await db.close();
});
