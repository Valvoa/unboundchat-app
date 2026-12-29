// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assert, assertEquals, assertRejects } from "@std/assert";
import { utcDateWindow } from "../../../admin/lib/api/date-window.ts";

const migrations = new URL("../../migrations/", import.meta.url);
const filename = "20260920000100_admin_analytics_aggregate.sql";
const signature =
  "public.admin_get_analytics(text,integer,timestamp with time zone)";
const anchor = "2026-01-02T12:00:00Z";
const milestones = [
  "install",
  "api_key_added",
  "first_conversation",
  "first_message",
];
type Row = Record<string, string | number>;
type Costs = {
  event_count: number;
  total_cost: number;
  total_tokens: number;
  unique_users: number;
  unique_models: number;
  by_model: Row[];
  daily_cost: Row[];
  by_user: Row[];
};

async function analytics<T>(
  db: PGlite,
  kind: string,
  days = 30,
  now = anchor,
): Promise<T> {
  const result = await db.query<{ value: T }>(
    "SELECT public.admin_get_analytics($1, $2, $3::timestamptz) AS value",
    [kind, days, now],
  );
  return result.rows[0].value;
}
async function clear(db: PGlite) {
  await db.exec(
    "TRUNCATE daily_active_users, feature_usage, user_milestones, sync_cost_events",
  );
}
async function dataSnapshot(db: PGlite) {
  return (await db.query(`
    SELECT
      (SELECT jsonb_agg(to_jsonb(d) ORDER BY id) FROM daily_active_users d) AS dau,
      (SELECT jsonb_agg(to_jsonb(f) ORDER BY id) FROM feature_usage f) AS features,
      (SELECT jsonb_agg(to_jsonb(m) ORDER BY id) FROM user_milestones m) AS milestones,
      (SELECT jsonb_agg(to_jsonb(c) ORDER BY id) FROM sync_cost_events c) AS costs
  `)).rows;
}

Deno.test("admin analytics: real migration, UTC aggregates, volume and service-only access", async (t) => {
  const db = new PGlite();
  try {
    await db.waitReady;
    await db.exec(`
      CREATE ROLE anon;
      CREATE ROLE authenticated;
      CREATE ROLE service_role BYPASSRLS;
      CREATE SCHEMA auth;
      CREATE TABLE auth.users(id uuid PRIMARY KEY);
      CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT NULL::uuid $$;
      GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
    `);
    await db.exec(
      await Deno.readTextFile(
        new URL("20250201_engagement_analytics.sql", migrations),
      ),
    );
    await db.exec(
      await Deno.readTextFile(
        new URL("20250208_sync_cost_events.sql", migrations),
      ),
    );
    const beforeTables = (await db.query(
      "SELECT oid, relname FROM pg_class WHERE relnamespace = 'public'::regnamespace ORDER BY oid",
    )).rows;
    const beforeFunctions = (await db.query<{ oid: number }>(
      "SELECT oid FROM pg_proc WHERE pronamespace = 'public'::regnamespace",
    )).rows;
    const files = [];
    for await (const entry of Deno.readDir(migrations)) files.push(entry.name);
    // On the unimplemented baseline, fail at the contract, not a missing file read.
    if (!files.includes(filename)) {
      const exists = await db.query<{ exists: boolean }>(
        "SELECT to_regprocedure($1) IS NOT NULL AS exists",
        [signature],
      );
      assert(
        exists.rows[0].exists,
        "Missing public.admin_get_analytics(text,integer,timestamptz)",
      );
    }
    await db.exec(await Deno.readTextFile(new URL(filename, migrations)));

    await t.step(
      "adds exactly one stable definer with no PUBLIC execution or schema changes",
      async () => {
        assertEquals(
          (await db.query(
            "SELECT oid, relname FROM pg_class WHERE relnamespace = 'public'::regnamespace ORDER BY oid",
          )).rows,
          beforeTables,
        );
        const functions = (await db.query<{ oid: number; proname: string }>(
          "SELECT oid, proname FROM pg_proc WHERE pronamespace = 'public'::regnamespace",
        )).rows;
        assertEquals(
          functions.filter((f) => !beforeFunctions.some((b) => b.oid === f.oid))
            .map((f) => f.proname),
          ["admin_get_analytics"],
        );
        const proc = (await db.query<
          { prosecdef: boolean; provolatile: string; proconfig: string[] }
        >(
          "SELECT prosecdef, provolatile, proconfig FROM pg_proc WHERE oid = $1::regprocedure",
          [signature],
        )).rows[0];
        assertEquals(proc, {
          prosecdef: true,
          provolatile: "s",
          proconfig: ['search_path=""'],
        });
        const grants = (await db.query<{ grantee: number }>(
          "SELECT a.grantee FROM pg_proc p, LATERAL aclexplode(p.proacl) a WHERE p.oid = $1::regprocedure AND a.grantee = 0",
          [signature],
        )).rows;
        assertEquals(grants, []);
        for (const role of ["anon", "authenticated"]) {
          await db.exec(`SET ROLE ${role}`);
          try {
            await assertRejects(
              () => analytics(db, "dau"),
              Error,
              "permission denied",
            );
          } finally {
            await db.exec("RESET ROLE");
          }
        }
        await db.exec("SET ROLE service_role");
        try {
          assertEquals(await analytics(db, "dau"), []);
        } finally {
          await db.exec("RESET ROLE");
        }
      },
    );

    await t.step(
      "empty datasets retain exact shapes and four ordered milestones",
      async () => {
        assertEquals(await analytics(db, "dau"), []);
        assertEquals(await analytics(db, "feature_usage"), []);
        assertEquals(
          await analytics(db, "milestone_counts"),
          milestones.map((milestone) => ({ milestone, unique_devices: 0 })),
        );
        assertEquals(await analytics(db, "device_stats"), {
          dau_today: 0,
          active_devices_7d: 0,
          active_devices_30d: 0,
          total_devices: 0,
          new_installs_today: 0,
          new_installs_week: 0,
        });
        assertEquals(await analytics(db, "costs"), {
          event_count: 0,
          total_cost: 0,
          total_tokens: 0,
          unique_users: 0,
          unique_models: 0,
          by_model: [],
          daily_cost: [],
          by_user: [],
        });
      },
    );

    await t.step(
      "1/7/30/365 dates are inclusive/exclusive UTC across leap, month and year boundaries",
      async () => {
        await db.exec(
          "INSERT INTO auth.users VALUES ('00000000-0000-4000-8000-000000000001')",
        );
        for (const timezone of ["UTC", "Pacific/Honolulu"]) {
          await db.exec(`SET TIME ZONE '${timezone}'`);
          for (
            const now of [
              anchor,
              "2024-03-01T00:30:00Z",
              "2026-12-31T23:30:00Z",
            ]
          ) {
            for (const days of [1, 7, 30, 365]) {
              await clear(db);
              const { startDate, endDateExclusive } = utcDateWindow(
                days,
                new Date(now),
              );
              await db.exec(`
              INSERT INTO daily_active_users(device_id, active_date)
              VALUES ('start', '${startDate}'), ('before', DATE '${startDate}' - 1),
                ('end', '${endDateExclusive}'), ('future', DATE '${endDateExclusive}' + 1);
              INSERT INTO feature_usage(device_id, feature_name, usage_date)
              SELECT device_id, 'alpha', active_date FROM daily_active_users;
              INSERT INTO sync_cost_events(user_id, sync_id, api_key_hash, model_id, cost, event_created_at)
              VALUES
                ('00000000-0000-4000-8000-000000000001', 'start', 'fixture', 'alpha', 1, '${startDate}T00:00:00Z'),
                ('00000000-0000-4000-8000-000000000001', 'before', 'fixture', 'alpha', 50, TIMESTAMPTZ '${startDate}T00:00:00Z' - INTERVAL '1 microsecond'),
                ('00000000-0000-4000-8000-000000000001', 'end', 'fixture', 'alpha', 50, '${endDateExclusive}T00:00:00Z'),
                ('00000000-0000-4000-8000-000000000001', 'future', 'fixture', 'alpha', 50, TIMESTAMPTZ '${endDateExclusive}T00:00:00Z' + INTERVAL '1 day');
            `);
              assertEquals(await analytics(db, "dau", days, now), [{
                date: startDate,
                dau: 1,
                sessions: 1,
                messages: 0,
                avg_duration_min: 0,
              }]);
              assertEquals(await analytics(db, "feature_usage", days, now), [{
                feature: "alpha",
                unique_users: 1,
                total_usage: 1,
              }]);
              const costs = await analytics<Costs>(db, "costs", days, now);
              assertEquals(costs.event_count, 1);
              assertEquals(costs.total_cost, 1);
              assertEquals(costs.daily_cost, [{
                date: startDate,
                cost: 1,
                events: 1,
              }]);
            }
          }
        }
      },
    );

    await t.step(
      "distinct whole-window devices, null counters, rounding, stable ties and all-time milestones",
      async () => {
        await clear(db);
        await db.exec(`
        INSERT INTO daily_active_users(device_id, active_date, session_count, messages_sent, total_duration_seconds) VALUES
          ('a', '2026-01-02', NULL, NULL, 30),
          ('b', '2026-01-02', 2, 3, 30),
          ('a', '2026-01-01', 1, 1, 29),
          ('a', '2025-12-27', 1, 1, NULL),
          ('c', '2025-12-26', 1, 1, 0),
          ('d', '2025-12-04', 1, 1, 0),
          ('old', '2000-01-01', 1, 1, 0),
          ('future', '2026-01-03', 1, 1, 0);
        INSERT INTO feature_usage(device_id, feature_name, usage_date, usage_count) VALUES
          ('a', 'zeta', '2026-01-01', NULL),
          ('a', 'Zebra', '2026-01-01', 4),
          ('a', 'alpha', '2026-01-01', 2),
          ('a', 'alpha', '2026-01-02', 3);
        INSERT INTO user_milestones(device_id, milestone, reached_at) VALUES
          ('a', 'install', '2026-01-02T00:00:00Z'),
          ('b', 'install', '2025-12-27T00:00:00Z'),
          ('before', 'install', '2025-12-26T23:59:59.999999Z'),
          ('end', 'install', '2026-01-03T00:00:00Z'),
          ('future', 'install', '2026-01-04T00:00:00Z'),
          ('other', 'api_key_added', '2026-01-02T00:00:00Z'),
          ('old', 'first_message', '2000-01-01T00:00:00Z');
      `);
        assertEquals(await analytics(db, "device_stats"), {
          dau_today: 2,
          active_devices_7d: 2,
          active_devices_30d: 4,
          total_devices: 6,
          new_installs_today: 1,
          new_installs_week: 2,
        });
        assertEquals(await analytics(db, "dau", 7), [
          {
            date: "2025-12-27",
            dau: 1,
            sessions: 1,
            messages: 1,
            avg_duration_min: 0,
          },
          {
            date: "2026-01-01",
            dau: 1,
            sessions: 1,
            messages: 1,
            avg_duration_min: 0,
          },
          {
            date: "2026-01-02",
            dau: 2,
            sessions: 2,
            messages: 3,
            avg_duration_min: 1,
          },
        ]);
        const features = [
          { feature: "Zebra", unique_users: 1, total_usage: 4 },
          { feature: "alpha", unique_users: 1, total_usage: 5 },
          { feature: "zeta", unique_users: 1, total_usage: 1 },
        ];
        assertEquals(await analytics(db, "feature_usage", 7), features);
        assertEquals(await analytics(db, "feature_usage", 7), features);
        assertEquals(
          await analytics(db, "milestone_counts", 1),
          milestones.map((milestone, i) => ({
            milestone,
            unique_devices: [5, 1, 0, 1][i],
          })),
        );
        // A DAU request must not touch the cost relation.
        await db.exec(
          "ALTER TABLE sync_cost_events RENAME TO hidden_cost_events",
        );
        try {
          assertEquals((await analytics<Row[]>(db, "dau", 7)).length, 3);
        } finally {
          await db.exec(
            "ALTER TABLE hidden_cost_events RENAME TO sync_cost_events",
          );
        }
      },
    );

    await t.step(
      "more than 50,000 rows aggregate exactly with repeat devices and no page cap",
      async () => {
        await clear(db);
        await db.exec(`
        INSERT INTO daily_active_users(device_id, active_date, session_count, messages_sent, total_duration_seconds)
        SELECT 'd' || (n % 10000), DATE '2026-01-02' - (n / 10000)::integer, 2147483647, 2, 60
        FROM generate_series(0, 59999) n;
        INSERT INTO feature_usage(device_id, feature_name, usage_date, usage_count)
        SELECT device_id, 'alpha', active_date, 2147483647 FROM daily_active_users;
      `);
        const dau = await analytics<Row[]>(db, "dau", 7);
        assertEquals(dau.length, 6);
        assertEquals(dau.map((r) => r.date), [
          "2025-12-28",
          "2025-12-29",
          "2025-12-30",
          "2025-12-31",
          "2026-01-01",
          "2026-01-02",
        ]);
        assertEquals(
          dau.reduce((n, r) => n + Number(r.sessions), 0),
          128849018820000,
        );
        assertEquals(dau.reduce((n, r) => n + Number(r.messages), 0), 120000);
        assertEquals(await analytics(db, "dau", 7), dau);
        const features = [{
          feature: "alpha",
          unique_users: 10000,
          total_usage: 128849018820000,
        }];
        assertEquals(await analytics(db, "feature_usage", 7), features);
        assertEquals(await analytics(db, "feature_usage", 7), features);
        assertEquals(
          (await analytics<Row>(db, "device_stats")).active_devices_7d,
          10000,
        );
      },
    );

    await t.step(
      "cost totals cover all events before top N, null tokens and zero-cost events",
      async () => {
        await clear(db);
        await db.exec(`
        INSERT INTO auth.users(id)
        SELECT ('00000000-0000-4000-8000-' || lpad(n::text, 12, '0'))::uuid FROM generate_series(2, 22) n;
        INSERT INTO sync_cost_events(user_id, sync_id, api_key_hash, model_id, cost, search_cost, prompt_tokens, completion_tokens, event_created_at)
        SELECT ('00000000-0000-4000-8000-' || lpad((n % 20 + 1)::text, 12, '0'))::uuid,
          n::text, 'fixture', 'model-' || lpad((n % 20)::text, 2, '0'), 1, 99,
          CASE WHEN n % 2 = 0 THEN 2147483647 ELSE NULL END,
          CASE WHEN n % 2 = 1 THEN 2147483647 ELSE NULL END,
          CASE WHEN n < 600 THEN TIMESTAMPTZ '2026-01-01T23:59:59.999999Z' ELSE TIMESTAMPTZ '2026-01-02T00:00:00Z' END
        FROM generate_series(0, 1199) n;
        INSERT INTO sync_cost_events(user_id, sync_id, api_key_hash, model_id, cost, event_created_at) VALUES
          ('00000000-0000-4000-8000-000000000021', 'zero', 'fixture', 'zero', 0, '2026-01-02T01:00:00Z'),
          ('00000000-0000-4000-8000-000000000022', 'end', 'fixture', 'excluded', 100, '2026-01-03T00:00:00Z');
      `);
        const costs = await analytics<Costs>(db, "costs", 7);
        assertEquals(costs.event_count, 1201);
        assertEquals(costs.total_cost, 1200);
        assertEquals(costs.total_tokens, 2576980376400);
        assertEquals(costs.unique_users, 21);
        assertEquals(costs.unique_models, 21);
        assertEquals(
          costs.by_model,
          Array.from({ length: 15 }, (_, i) => ({
            model: `model-${String(i).padStart(2, "0")}`,
            cost: 60,
            count: 60,
          })),
        );
        assertEquals(
          costs.by_user,
          Array.from({ length: 10 }, (_, i) => ({
            user_id: `00000000-0000-4000-8000-${
              String(i + 1).padStart(12, "0")
            }`,
            cost: 60,
          })),
        );
        assertEquals(costs.daily_cost, [
          { date: "2026-01-01", cost: 600, events: 600 },
          { date: "2026-01-02", cost: 600, events: 601 },
        ]);
        assertEquals(await analytics(db, "costs", 7), costs);
        await db.exec("DELETE FROM sync_cost_events WHERE sync_id <> 'zero'");
        const zero = await analytics<Costs>(db, "costs");
        assertEquals(zero.event_count, 1);
        assertEquals(zero.total_cost, 0);
        assertEquals(zero.unique_users, 1);
        assertEquals(zero.unique_models, 1);
      },
    );

    await t.step(
      "all branches work READ ONLY, reject invalid arguments, and leave data unchanged",
      async () => {
        const before = await dataSnapshot(db);
        await db.exec("SET ROLE service_role");
        await db.exec("BEGIN READ ONLY");
        try {
          for (
            const kind of [
              "dau",
              "feature_usage",
              "device_stats",
              "milestone_counts",
              "costs",
            ]
          ) {
            await analytics(db, kind);
          }
        } finally {
          await db.exec("ROLLBACK");
          await db.exec("RESET ROLE");
        }
        assertEquals(await dataSnapshot(db), before);
        for (
          const [kind, days, now] of [
            [null, 30, anchor],
            ["unknown", 30, anchor],
            ["dau", null, anchor],
            ["dau", 0, anchor],
            ["dau", 366, anchor],
            ["dau", 1, null],
            ["dau", 1, "infinity"],
            ["dau", 1, "-infinity"],
          ]
        ) {
          await assertRejects(() =>
            db.query(
              "SELECT public.admin_get_analytics($1, $2, $3::timestamptz)",
              [kind, days, now],
            )
          );
        }
        assertEquals(await dataSnapshot(db), before);
      },
    );
  } finally {
    await db.close();
  }
});
