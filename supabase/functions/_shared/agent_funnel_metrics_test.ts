// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assertEquals, assertRejects } from "@std/assert";

const migration = new URL(
  "../../migrations/20261020170000_agent_funnel_metrics.sql",
  import.meta.url,
);

async function database(): Promise<PGlite> {
  const db = new PGlite();
  await db.waitReady;
  await db.exec(`
    CREATE ROLE anon;
    CREATE ROLE authenticated;
    CREATE ROLE service_role;
    CREATE TABLE public.user_milestones (
      device_id text NOT NULL, milestone text NOT NULL,
      reached_at timestamptz NOT NULL, app_version text, platform text,
      os_version text, locale text, extra_data jsonb,
      UNIQUE(device_id, milestone)
    );
    CREATE TABLE public.feature_usage (
      device_id text NOT NULL, feature_name text NOT NULL,
      usage_date date NOT NULL, usage_count integer NOT NULL,
      UNIQUE(device_id, feature_name, usage_date)
    );
  `);
  await db.exec(await Deno.readTextFile(migration));
  return db;
}

async function milestone(db: PGlite, name: string, extra: unknown = null) {
  return await db.query(
    `SELECT public.record_user_milestone($1, $2, p_extra_data => $3::jsonb)`,
    ["device", name, extra === null ? null : JSON.stringify(extra)],
  );
}

async function invalid(action: () => Promise<unknown>) {
  const error = await assertRejects(action);
  assertEquals((error as { code: string }).code, "22023");
}

Deno.test("RPC bodies keep all prior checks and only expand the allowlists", async () => {
  const previous = await Deno.readTextFile(
    new URL(
      "../../migrations/20260722120000_telemetry_rpc_expansion.sql",
      import.meta.url,
    ),
  );
  const current = await Deno.readTextFile(migration);
  for (const name of ["record_user_milestone", "upsert_feature_usage"]) {
    const body = (sql: string) => {
      const start = sql.indexOf(`CREATE OR REPLACE FUNCTION public.${name}(`);
      return sql.slice(start, sql.indexOf("\n$$;", start) + 4);
    };
    assertEquals(
      body(current)
        .replace(
          "'first_conversation',\n    'hermes_pair_started', 'hermes_paired', 'hermes_first_message'",
          "'first_conversation'",
        )
        .replace("    'hermes_message',\n", ""),
      body(previous),
    );
  }
});

Deno.test("agent funnel RPCs accept fixed names and reject all milestone metadata", async () => {
  const db = await database();
  try {
    await db.exec("SET ROLE anon");
    for (
      const name of [
        "hermes_pair_started",
        "hermes_paired",
        "hermes_first_message",
      ]
    ) {
      await milestone(db, name);
      for (
        const extra of [
          {},
          { content: "forbidden" },
          { provider: "openAi" },
          [],
          "text",
          1,
        ]
      ) {
        await invalid(() => milestone(db, name, extra));
      }
    }
    await invalid(() => milestone(db, "unknown"));
    await invalid(() =>
      milestone(db, "api_key_added", { content: "forbidden" })
    );
    await milestone(db, "api_key_added", { provider: "openAi" });
    for (const name of ["hermes_message", "agent_mode", "web_search"]) {
      await db.query("SELECT public.upsert_feature_usage('device', $1)", [
        name,
      ]);
    }
    await invalid(() =>
      db.exec("SELECT public.upsert_feature_usage('device', 'unknown')")
    );
  } finally {
    await db.close();
  }
});

Deno.test("funnel counts exact UTC paired-day visits and only mature denominators", async () => {
  const db = await database();
  try {
    await db.exec("SET TIME ZONE 'Pacific/Honolulu'");
    // Issuance and pairing have different dates, to pin the retention anchor.
    for (
      const [device, age, visit] of [
        ["day6", 40, 6],
        ["day7", 40, 7],
        ["day8", 40, 8],
        ["day30", 40, 30],
        ["young7", 6, 7],
        ["young30", 29, 30],
      ] as const
    ) {
      await db.query(
        `
        INSERT INTO public.user_milestones(device_id, milestone, reached_at)
        VALUES ($1, 'hermes_pair_started',
          ((statement_timestamp() AT TIME ZONE 'UTC')::date - 50)::timestamp AT TIME ZONE 'UTC'),
          ($1, 'hermes_paired',
          ((statement_timestamp() AT TIME ZONE 'UTC')::date - $2::integer)::timestamp AT TIME ZONE 'UTC'),
          ($1, 'hermes_first_message',
          ((statement_timestamp() AT TIME ZONE 'UTC')::date - $2::integer)::timestamp AT TIME ZONE 'UTC')
      `,
        [device, age],
      );
      await db.query(
        `
        INSERT INTO public.feature_usage VALUES ($1, 'hermes_message',
          (statement_timestamp() AT TIME ZONE 'UTC')::date - $2::integer + $3::integer,
          1)
      `,
        [device, age, visit],
      );
    }
    await db.exec(`INSERT INTO public.user_milestones VALUES
      ('only-started', 'hermes_pair_started',
       ((statement_timestamp() AT TIME ZONE 'UTC')::date - 50)::timestamp AT TIME ZONE 'UTC',
       NULL, NULL, NULL, NULL, NULL)`);
    const result = await db.query(`
      SELECT pair_started_devices::int, paired_devices::int,
             first_message_devices::int, d7_eligible_devices::int,
             d7_active_devices::int, d30_eligible_devices::int,
             d30_active_devices::int FROM public.hermes_funnel_daily
    `);
    assertEquals(result.rows, [{
      pair_started_devices: 7,
      paired_devices: 6,
      first_message_devices: 6,
      d7_eligible_devices: 5,
      d7_active_devices: 1,
      d30_eligible_devices: 4,
      d30_active_devices: 1,
    }]);
    for (const role of ["anon", "authenticated", "service_role"]) {
      const grants = await db.query<{ allowed: boolean }>(
        `SELECT has_table_privilege($1, 'public.hermes_funnel_daily', 'SELECT') AS allowed`,
        [role],
      );
      assertEquals(grants.rows[0].allowed, role === "service_role");
    }
  } finally {
    await db.close();
  }
});
