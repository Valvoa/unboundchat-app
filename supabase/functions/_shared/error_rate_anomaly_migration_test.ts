// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assertEquals } from "@std/assert";

const migrations = new URL("../../migrations/", import.meta.url);

Deno.test("error-rate alarms need enough events and affected devices", async (t) => {
  const db = new PGlite();
  try {
    await db.exec(`
      CREATE ROLE anon;
      CREATE ROLE authenticated;
      CREATE ROLE service_role;
      CREATE TABLE public.developer_contacts (id bigint);
      CREATE TABLE public.app_logs (
        app_version text, device_id text, level text,
        created_at timestamptz DEFAULT now()
      );
      CREATE TABLE public.telemetry_runtime_state (
        key text PRIMARY KEY, value jsonb, updated_at timestamptz
      );
      CREATE SCHEMA cron;
      CREATE TABLE cron.job (jobname text);
      CREATE FUNCTION cron.unschedule(text) RETURNS boolean
        LANGUAGE sql AS $$ SELECT true $$;
      CREATE FUNCTION cron.schedule(text, text, text) RETURNS bigint
        LANGUAGE sql AS $$ SELECT 1::bigint $$;
      CREATE SCHEMA net;
      CREATE TABLE net.posts (body jsonb);
      CREATE FUNCTION net.http_post(
        url text, headers jsonb, body jsonb, timeout_milliseconds integer
      ) RETURNS bigint LANGUAGE plpgsql AS $$ BEGIN
        INSERT INTO net.posts VALUES (body); RETURN 1;
      END $$;
      INSERT INTO public.telemetry_runtime_state VALUES (
        'sentry_ingest', '{"store_url":"test","client_key":"test"}', now()
      );
    `);
    await db.exec(
      await Deno.readTextFile(
        new URL(
          "20260802130000_app_logs_error_rate_by_version.sql",
          migrations,
        ),
      ),
    );
    const names: string[] = [];
    for await (const entry of Deno.readDir(migrations)) {
      if (
        entry.name.endsWith(".sql") && entry.name.includes("error_rate_anomaly")
      ) {
        names.push(entry.name);
      }
    }
    for (const name of names.sort()) {
      const sql = await Deno.readTextFile(new URL(name, migrations));
      await db.exec(sql.replace(
        "CREATE EXTENSION IF NOT EXISTS pg_net;",
        "-- pg_net is replaced by the recording test transport",
      ));
    }

    async function check(errors: number, affected: number, expected: string) {
      await db.exec("TRUNCATE public.app_logs, net.posts");
      // Baseline: 9 errors / 1,000 active devices.
      await db.exec(`
        INSERT INTO public.app_logs (app_version, device_id, level)
          SELECT '1.5.156', 'old-' || n, 'info' FROM generate_series(1, 1000) n;
        INSERT INTO public.app_logs (app_version, device_id, level)
          SELECT '1.5.156', 'old-' || n, 'error' FROM generate_series(1, 9) n;
        INSERT INTO public.app_logs (app_version, device_id, level)
          SELECT '1.5.157', 'new-' || n, 'info' FROM generate_series(1, 35) n;
      `);
      await db.query(
        `
        INSERT INTO public.app_logs (app_version, device_id, level)
          SELECT '1.5.157', 'new-' || (1 + (n - 1) % $2),
            CASE WHEN n % 2 = 0 THEN 'fatal' ELSE 'error' END
          FROM generate_series(1, $1::integer) n
      `,
        [errors, affected],
      );
      // Neither old events nor missing device IDs belong to this population.
      await db.exec(`
        INSERT INTO public.app_logs (app_version, device_id, level, created_at)
          SELECT '1.5.157', 'stale-third-device', 'error', now() - interval '31 days'
          FROM generate_series(1, 100);
        INSERT INTO public.app_logs (app_version, device_id, level)
          SELECT '1.5.157', '', 'error' FROM generate_series(1, 100);
        INSERT INTO public.app_logs (app_version, device_id, level)
          SELECT '1.5.157', NULL, 'fatal' FROM generate_series(1, 100);
      `);
      const result = await db.query<{ verdict: { state: string } }>(
        "SELECT public.check_app_logs_error_rate_anomaly() AS verdict",
      );
      assertEquals(result.rows[0].verdict.state, expected);
      const posts = await db.query<{ count: number }>(
        "SELECT count(*)::integer AS count FROM net.posts",
      );
      assertEquals(posts.rows[0].count, expected === "anomalous" ? 1 : 0);
      const saved = await db.query<{ state: string }>(`
        SELECT value->>'state' AS state FROM public.telemetry_runtime_state
          WHERE key = 'error_rate_anomaly'
      `);
      assertEquals(saved.rows[0].state, expected);
    }

    const privileges = await db.query<{ role: string; allowed: boolean }>(`
      SELECT role, has_function_privilege(role,
        'public.check_app_logs_error_rate_anomaly()', 'EXECUTE') AS allowed
      FROM (VALUES ('anon'), ('authenticated'), ('service_role')) r(role)
      ORDER BY role
    `);
    assertEquals(privileges.rows, [
      { role: "anon", allowed: false },
      { role: "authenticated", allowed: false },
      { role: "service_role", allowed: true },
    ]);

    await t.step("2 errors on 35 devices stay ok", () => check(2, 2, "ok"));
    await t.step("9 errors across 3 devices stay ok", () => check(9, 3, "ok"));
    await t.step(
      "10 errors on only 2 devices stay ok",
      () => check(10, 2, "ok"),
    );
    await t.step(
      "10 errors across 3 devices alert",
      () => check(10, 3, "anomalous"),
    );
  } finally {
    await db.close();
  }
});
