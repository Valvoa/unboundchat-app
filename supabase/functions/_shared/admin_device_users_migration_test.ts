// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assertEquals, assertRejects } from "@std/assert";

const migrations = new URL("../../migrations/", import.meta.url);
const signature = "public.admin_get_device_users(text,integer)";
type Device = {
  device_id: string;
  last_active: string;
  first_seen: string;
  total_sessions: number;
  total_messages: number;
  total_duration_seconds: number;
  active_days: number;
  latest_version: string;
  platform: string;
  installed_at: string;
  install_version: string;
};

async function devices(db: PGlite, after: string | null = null, limit = 1000) {
  const result = await db.query<{ value: Device[] }>(
    "SELECT public.admin_get_device_users($1, $2) AS value",
    [after, limit],
  );
  return result.rows[0].value;
}

Deno.test("admin device users: bounded aggregate, stable ties, service-only access", async (t) => {
  const db = new PGlite();
  try {
    await db.waitReady;
    await db.exec("SET TIME ZONE 'UTC'");
    await db.exec(`
      CREATE ROLE anon;
      CREATE ROLE authenticated;
      CREATE ROLE service_role BYPASSRLS;
      CREATE SCHEMA auth;
      CREATE TABLE auth.users(id uuid PRIMARY KEY);
      CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT NULL::uuid $$;
      GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
    `);
    await db.exec(await Deno.readTextFile(
      new URL("20250201_engagement_analytics.sql", migrations),
    ));
    await db.exec(await Deno.readTextFile(
      new URL("20260923120000_admin_device_users_aggregate.sql", migrations),
    ));

    await t.step("one stable definer, pinned path, no public or user execution", async () => {
      const proc = (await db.query<{
        prosecdef: boolean; provolatile: string; proconfig: string[];
      }>(
        "SELECT prosecdef, provolatile, proconfig FROM pg_proc WHERE oid = $1::regprocedure",
        [signature],
      )).rows[0];
      assertEquals(proc, {
        prosecdef: true, provolatile: "s", proconfig: ['search_path=""'],
      });
      assertEquals((await db.query(
        "SELECT a.grantee FROM pg_proc p, LATERAL aclexplode(p.proacl) a WHERE p.oid = $1::regprocedure AND a.grantee = 0",
        [signature],
      )).rows, []);
      for (const role of ["anon", "authenticated"]) {
        await db.exec(`SET ROLE ${role}`);
        try {
          await assertRejects(() => devices(db), Error, "permission denied");
        } finally {
          await db.exec("RESET ROLE");
        }
      }
      await db.exec("SET ROLE service_role");
      try {
        assertEquals(await devices(db), []);
      } finally {
        await db.exec("RESET ROLE");
      }
    });

    await t.step("equal timestamps use the smallest UUID and retain the UI shape", async () => {
      await db.exec(`
        INSERT INTO daily_active_users(id, device_id, active_date, updated_at,
          session_count, messages_sent, total_duration_seconds, app_version) VALUES
          ('00000000-0000-4000-8000-000000000002', 'tie', '2026-01-01', '2026-01-02T00:00:00Z', 2, 3, 4, 'second'),
          ('00000000-0000-4000-8000-000000000001', 'tie', '2026-01-02', '2026-01-02T00:00:00Z', 5, 6, 7, 'first');
        INSERT INTO user_milestones(id, device_id, milestone, reached_at, platform, app_version) VALUES
          ('00000000-0000-4000-8000-000000000004', 'tie', 'first_message', '2026-01-01T00:00:00Z', 'android', 'fourth'),
          ('00000000-0000-4000-8000-000000000003', 'tie', 'api_key_added', '2026-01-01T00:00:00Z', 'windows', 'third'),
          ('00000000-0000-4000-8000-000000000005', 'tie', 'install', '2026-01-02T00:00:00Z', NULL, NULL);
      `);
      const expected = [{
        device_id: "tie", last_active: "2026-01-02T00:00:00+00:00",
        first_seen: "2026-01-01", total_sessions: 7, total_messages: 9,
        total_duration_seconds: 11, active_days: 2, latest_version: "first",
        platform: "windows", installed_at: "2026-01-02T00:00:00+00:00",
        install_version: "third",
      }];
      assertEquals(await devices(db), expected);
      assertEquals(await devices(db), expected);
      for (const limit of [null, 0, 1001]) {
        await assertRejects(() => db.query(
          "SELECT public.admin_get_device_users(NULL, $1)", [limit],
        ));
      }
    });

    await t.step("60,000 daily rows return exact totals in bounded device pages", async () => {
      await db.exec("TRUNCATE daily_active_users, user_milestones");
      await db.exec(`
        INSERT INTO daily_active_users(device_id, active_date, session_count,
          messages_sent, total_duration_seconds)
        SELECT 'd' || lpad((n % 1200)::text, 4, '0'),
          DATE '2026-01-01' + (n / 1200)::integer,
          2147483647, 2, 60
        FROM generate_series(0, 59999) n;
      `);
      const first = await devices(db);
      const second = await devices(db, first.at(-1)!.device_id);
      assertEquals(first.length, 1000);
      assertEquals(second.length, 200);
      assertEquals(first[0].device_id, "d0000");
      assertEquals(second[0].device_id, "d1000");
      assertEquals(first[0].active_days, 50);
      assertEquals(first[0].total_sessions, 107374182350);
      assertEquals(first[0].total_messages, 100);
      assertEquals(first[0].total_duration_seconds, 3000);
      assertEquals(await devices(db, second.at(-1)!.device_id), []);
    });
  } finally {
    await db.close();
  }
});
