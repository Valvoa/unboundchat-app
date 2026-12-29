// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assertEquals } from "@std/assert";

const originalMigrationUrl = new URL(
  "../../migrations/20260722140000_free_tier_atomic_accounting.sql",
  import.meta.url,
);
const ceilingsMigrationUrl = new URL(
  "../../migrations/20260724150000_free_tier_configurable_global_ceilings.sql",
  import.meta.url,
);
const DEVICE = "11111111-1111-4111-8111-111111111111";
const CLIENT = "a".repeat(64);
const REQUESTS = [
  "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
  "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
  "cccccccc-cccc-4ccc-8ccc-cccccccccccc",
];

async function migratedDatabase(): Promise<PGlite> {
  const db = new PGlite();
  await db.waitReady;
  await db.exec(`
    CREATE ROLE anon;
    CREATE ROLE authenticated;
    CREATE ROLE service_role BYPASSRLS;
    CREATE TABLE public.free_tier_usage (
      id UUID DEFAULT gen_random_uuid() PRIMARY KEY,
      device_id TEXT NOT NULL UNIQUE,
      messages_used INTEGER NOT NULL DEFAULT 0,
      total_cost_usd NUMERIC NOT NULL DEFAULT 0,
      is_exhausted BOOLEAN NOT NULL DEFAULT FALSE,
      first_used_at TIMESTAMPTZ DEFAULT now(),
      last_used_at TIMESTAMPTZ DEFAULT now()
    );
    CREATE TABLE public.free_tier_client_usage (
      client_hash TEXT PRIMARY KEY,
      messages_used INTEGER NOT NULL DEFAULT 0,
      total_cost_usd NUMERIC NOT NULL DEFAULT 0,
      is_exhausted BOOLEAN NOT NULL DEFAULT FALSE,
      first_used_at TIMESTAMPTZ DEFAULT now(),
      last_used_at TIMESTAMPTZ DEFAULT now()
    );
    CREATE TABLE public.free_tier_global_usage (
      usage_day DATE PRIMARY KEY,
      request_count INTEGER NOT NULL DEFAULT 0 CHECK (request_count >= 0),
      estimated_cost_usd NUMERIC NOT NULL DEFAULT 0
        CHECK (estimated_cost_usd >= 0),
      updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
    );
    ALTER TABLE public.free_tier_usage ENABLE ROW LEVEL SECURITY;
    ALTER TABLE public.free_tier_client_usage ENABLE ROW LEVEL SECURITY;
    ALTER TABLE public.free_tier_global_usage ENABLE ROW LEVEL SECURITY;
    GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
    GRANT ALL ON public.free_tier_usage TO service_role;
    GRANT ALL ON public.free_tier_client_usage TO service_role;
    GRANT ALL ON public.free_tier_global_usage TO service_role;
  `);
  await db.exec(await Deno.readTextFile(originalMigrationUrl));
  await db.exec(await Deno.readTextFile(ceilingsMigrationUrl));
  return db;
}

async function queryAsService<T>(db: PGlite, sql: string): Promise<T> {
  await db.exec("SET ROLE service_role");
  try {
    const result = await db.query<{ result: T }>(sql);
    return result.rows[0].result;
  } finally {
    await db.exec("RESET ROLE");
  }
}

Deno.test("legacy three-argument calls retain the 2000 request default", async () => {
  const db = await migratedDatabase();
  try {
    await db.exec(`
      INSERT INTO public.free_tier_global_usage(
        usage_day, request_count, estimated_cost_usd
      ) VALUES (
        (statement_timestamp() AT TIME ZONE 'UTC')::DATE, 1999, 0
      )
    `);

    const lastAllowed = await queryAsService<Record<string, unknown>>(
      db,
      `SELECT public.reserve_free_tier_request(
        '${REQUESTS[0]}', '${DEVICE}', '${CLIENT}'
      ) AS result`,
    );
    assertEquals(lastAllowed.granted, true);

    const denied = await queryAsService<Record<string, unknown>>(
      db,
      `SELECT public.reserve_free_tier_request(
        '${REQUESTS[1]}', '${DEVICE}', '${CLIENT}'
      ) AS result`,
    );
    assertEquals(denied, { granted: false, code: "global_limit" });
  } finally {
    await db.close();
  }
});

Deno.test("legacy three-argument calls retain the ten-dollar default", async () => {
  const db = await migratedDatabase();
  try {
    await db.exec(`
      INSERT INTO public.free_tier_global_usage(
        usage_day, request_count, estimated_cost_usd
      ) VALUES (
        (statement_timestamp() AT TIME ZONE 'UTC')::DATE, 0, 9.75
      )
    `);

    const lastAllowed = await queryAsService<Record<string, unknown>>(
      db,
      `SELECT public.reserve_free_tier_request(
        '${REQUESTS[0]}', '${DEVICE}', '${CLIENT}'
      ) AS result`,
    );
    assertEquals(lastAllowed.granted, true);
    assertEquals(Number(lastAllowed.reserved_cost_usd), 0.25);

    const denied = await queryAsService<Record<string, unknown>>(
      db,
      `SELECT public.reserve_free_tier_request(
        '${REQUESTS[1]}', '${DEVICE}', '${CLIENT}'
      ) AS result`,
    );
    assertEquals(denied, { granted: false, code: "global_limit" });
  } finally {
    await db.close();
  }
});

Deno.test("explicit lower request ceiling blocks further admission", async () => {
  const db = await migratedDatabase();
  try {
    for (const requestId of REQUESTS.slice(0, 2)) {
      const reserved = await queryAsService<Record<string, unknown>>(
        db,
        `SELECT public.reserve_free_tier_request(
          '${requestId}', '${DEVICE}', '${CLIENT}', 2, 10
        ) AS result`,
      );
      assertEquals(reserved.granted, true);
      await queryAsService(
        db,
        `SELECT public.settle_free_tier_request(
          '${requestId}', TRUE, 0
        ) AS result`,
      );
    }

    const denied = await queryAsService<Record<string, unknown>>(
      db,
      `SELECT public.reserve_free_tier_request(
        '${REQUESTS[2]}', '${DEVICE}', '${CLIENT}', 2, 10
      ) AS result`,
    );
    assertEquals(denied, { granted: false, code: "global_limit" });
  } finally {
    await db.close();
  }
});

Deno.test("explicit lower cost ceiling constrains reservation", async () => {
  const db = await migratedDatabase();
  try {
    const reserved = await queryAsService<Record<string, unknown>>(
      db,
      `SELECT public.reserve_free_tier_request(
        '${REQUESTS[0]}', '${DEVICE}', '${CLIENT}', 2000, 0.20
      ) AS result`,
    );
    assertEquals(reserved.granted, true);
    assertEquals(Number(reserved.reserved_cost_usd), 0.2);

    const denied = await queryAsService<Record<string, unknown>>(
      db,
      `SELECT public.reserve_free_tier_request(
        '${REQUESTS[1]}', '${DEVICE}', '${CLIENT}', 2000, 0.20
      ) AS result`,
    );
    assertEquals(denied, { granted: false, code: "global_limit" });
  } finally {
    await db.close();
  }
});
