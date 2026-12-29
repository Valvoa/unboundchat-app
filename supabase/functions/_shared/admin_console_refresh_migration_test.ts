// SPDX-License-Identifier: MIT
import { assert, assertEquals, assertRejects } from "@std/assert";
import type { PGlite } from "@electric-sql/pglite";
import { createAdminFixture, rpc } from "./admin_console_fixture.ts";

const NOW = "2026-09-24T12:00:00Z";
const uid = (n: number) => `00000000-0000-4000-8000-${String(n).padStart(12, "0")}`;

const NEW_FUNCTIONS = [
  "public.admin_get_activation_funnel(integer,timestamp with time zone)",
  "public.admin_subscription_bucket(public.user_subscriptions,timestamp with time zone)",
  "public.admin_get_subscription_summary(timestamp with time zone,text,integer,integer)",
  "public.admin_get_analytics(text,integer,timestamp with time zone)",
  "public.admin_get_free_tier_summary(integer,timestamp with time zone)",
  "public.admin_get_error_analytics(integer,timestamp with time zone)",
  "public.admin_get_user_stats()",
  "public.admin_get_inactive_users(integer)",
  "public.admin_get_aggregate_stats()",
  "public.admin_get_cost_summary()",
  "public.admin_get_funnel_stats(integer)",
  "public.admin_list_users(text,text,integer,integer,timestamp with time zone,text,text)",
  "public.admin_get_user_detail(uuid,integer,timestamp with time zone)",
  "public.admin_get_growth(integer,integer,timestamp with time zone)",
  "public.admin_get_revenue_health(integer,integer,timestamp with time zone)",
  "public.admin_get_ops_health(integer,integer,timestamp with time zone)",
  "public.admin_get_ops_records(text,integer,integer)",
  "public.admin_activity_recency(timestamp with time zone,timestamp with time zone)",
  "public.admin_device_activity(text[],timestamp with time zone)",
  "public.admin_get_device_users(text,integer)",
  "public.admin_get_support_reasons(integer,text,text,timestamp with time zone)",
];

async function withDb(run: (db: PGlite) => Promise<void>) {
  const db = await createAdminFixture({ legacyDelete: true });
  try {
    await run(db);
  } finally {
    await db.close();
  }
}

// Only this in-memory test database is changed. The production RPC keeps its
// real pg_catalog.now(); tests pin that same function so seeding and reading
// cannot drift onto different clocks. No production migration is needed.
async function pinDatabaseClock(db: PGlite, at: string) {
  await db.query("SELECT set_config('test.admin_now', $1, false)", [at]);
  await db.exec(`
    CREATE OR REPLACE FUNCTION pg_catalog.now() RETURNS timestamptz
    LANGUAGE sql STABLE AS $$
      SELECT current_setting('test.admin_now')::timestamptz
    $$;
  `);
}

// A verified production RevenueCat row that can_user_sync treats as paying.
const PAYING = {
  billing_source: "revenuecat",
  billing_verified_at: "2026-09-01T00:00:00Z",
  revenuecat_environment: "production",
  plan_id: "pro_monthly",
  revenuecat_product_id: "pro_subscription:monthly-plan",
  revenuecat_entitlement_id: "UnboundChat Pro",
  revenuecat_observed_at_ms: 1,
  is_pro: true,
  status: "active",
  auto_renew_enabled: true,
  subscription_expires_at: "2026-10-20T00:00:00Z",
  subscription_started_at: "2026-09-01T00:00:00Z",
};

async function insertUser(
  db: PGlite,
  n: number,
  created = "2026-09-01T00:00:00Z",
  email = `user${n}@example.com`,
) {
  await db.query(
    "INSERT INTO auth.users(id, email, created_at) VALUES ($1, $2, $3)",
    [uid(n), email, created],
  );
}

async function insertSub(db: PGlite, n: number, fields: Record<string, unknown>) {
  const row = { user_id: uid(n), ...fields };
  const keys = Object.keys(row);
  await db.query(
    `INSERT INTO public.user_subscriptions(${keys.join(",")}) VALUES (${
      keys.map((_, i) => `$${i + 1}`).join(",")
    })`,
    Object.values(row),
  );
}

Deno.test("admin refresh RPCs: definer, pinned path, service role only", async () => {
  await withDb(async (db) => {
    for (const signature of NEW_FUNCTIONS) {
      const proc = (await db.query<{ prosecdef: boolean; proconfig: string[] }>(
        "SELECT prosecdef, proconfig FROM pg_proc WHERE oid = $1::regprocedure",
        [signature],
      )).rows[0];
      assertEquals(proc, { prosecdef: true, proconfig: ['search_path=""'] }, signature);
      const grantees = (await db.query<{ grantee: string }>(
        `SELECT CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE a.grantee::regrole::text END AS grantee
         FROM pg_proc p, LATERAL aclexplode(p.proacl) a
         WHERE p.oid = $1::regprocedure AND a.privilege_type = 'EXECUTE'`,
        [signature],
      )).rows.map((r) => r.grantee);
      assert(grantees.includes("service_role"), signature);
      for (const denied of ["PUBLIC", "anon", "authenticated"]) {
        assert(!grantees.includes(denied), `${signature} executable by ${denied}`);
      }
    }
    for (const role of ["anon", "authenticated"]) {
      await db.exec(`SET ROLE ${role}`);
      try {
        await assertRejects(
          () => rpc(db, "SELECT public.admin_get_growth(7, 2, now()) AS value"),
          Error,
          "permission denied",
        );
      } finally {
        await db.exec("RESET ROLE");
      }
    }
    // The unused legacy partial delete is gone.
    const legacy = await db.query<{ r: string | null }>(
      "SELECT to_regprocedure('public.admin_delete_user_data(uuid)')::text AS r",
    );
    assertEquals(legacy.rows[0].r, null);
  });
});

Deno.test("activation funnel: install cohorts, ordered cumulative steps, no rate above 100%", async () => {
  await withDb(async (db) => {
    const m = (device: string, milestone: string, at: string) =>
      db.query(
        "INSERT INTO public.user_milestones(device_id, milestone, reached_at) VALUES ($1,$2,$3)",
        [device, milestone, at],
      );
    // a: installs Sunday, converts the following Monday (across a week edge).
    await m("a", "install", "2026-09-20T10:00:00Z");
    await m("a", "first_conversation", "2026-09-21T10:00:00Z");
    await m("a", "first_message", "2026-09-21T10:00:05Z");
    // b: message without a conversation row does not skip the funnel step.
    await m("b", "install", "2026-09-22T10:00:00Z");
    await m("b", "first_message", "2026-09-22T11:00:00Z");
    await m("b", "api_key_added", "2026-09-22T10:30:00Z");
    // c: steps recorded BEFORE install are not "later".
    await m("c", "first_conversation", "2026-09-10T10:00:00Z");
    await m("c", "install", "2026-09-23T10:00:00Z");
    // d: installed before the window, active inside it: not in this cohort.
    await m("d", "install", "2026-07-01T10:00:00Z");
    await m("d", "first_conversation", "2026-09-23T10:00:00Z");
    // e: duplicate install rows count once, from the first.
    await m("e", "install", "2026-09-23T09:00:00Z");
    await m("e", "install", "2026-09-23T09:05:00Z");
    await m("e", "first_conversation", "2026-09-23T09:10:00Z");
    // f: a conversation after the window end is ignored.
    await m("f", "install", "2026-09-24T10:00:00Z");
    await m("f", "first_conversation", "2026-09-25T00:00:01Z");

    const funnel = await rpc<{
      steps: { step: string; devices: number }[];
      api_key_added: number;
      cohorts: Record<string, unknown>[];
      window: Record<string, unknown>;
    }>(db, "SELECT public.admin_get_activation_funnel(30, $1::timestamptz) AS value", [NOW]);
    assertEquals(funnel.steps, [
      { step: "install", devices: 5 },
      { step: "first_conversation", devices: 2 },
      { step: "first_message", devices: 1 },
    ]);
    assertEquals(funnel.api_key_added, 1);
    assertEquals(funnel.window, {
      days: 30, start_date: "2026-08-26", end_date_exclusive: "2026-09-25",
    });
    assertEquals(funnel.cohorts, [
      { week_start: "2026-09-21", installs: 4, first_conversation: 1, first_message: 0, api_key_added: 1 },
      { week_start: "2026-09-14", installs: 1, first_conversation: 1, first_message: 1, api_key_added: 0 },
    ]);
    for (let i = 1; i < funnel.steps.length; i += 1) {
      assert(funnel.steps[i].devices <= funnel.steps[i - 1].devices);
    }
    await assertRejects(
      () => rpc(db, "SELECT public.admin_get_activation_funnel(0, now()) AS value"),
      Error,
      "Invalid funnel days",
    );
  });
});

Deno.test("subscription summary: one bucket per auth user, can_user_sync precedence", async () => {
  await withDb(async (db) => {
    for (let n = 1; n <= 12; n += 1) await insertUser(db, n);
    await insertSub(db, 1, PAYING);
    await insertSub(db, 2, { ...PAYING, status: "cancelled", auto_renew_enabled: false,
      subscription_expires_at: "2026-09-30T00:00:00Z", plan_id: "pro_yearly",
      revenuecat_product_id: "pro_yearly_web", current_store: "stripe" });
    // Sandbox is_pro is not paying.
    await insertSub(db, 3, { ...PAYING, revenuecat_environment: "sandbox" });
    // Stale snapshot: is_pro but already expired.
    await insertSub(db, 4, { ...PAYING, subscription_expires_at: "2026-09-01T00:00:00Z" });
    await insertSub(db, 5, { has_promo_access: true, promo_access_reason: "friend" });
    await insertSub(db, 6, { has_promo_access: true, promo_access_expires_at: "2026-08-01T00:00:00Z" });
    await insertSub(db, 7, { has_promo_access: false, promo_access_expires_at: "2026-09-20T00:00:00Z" });
    await insertSub(db, 8, { trial_started_at: "2026-09-20T00:00:00Z",
      trial_expires_at: "2026-09-27T00:00:00Z", status: "none" });
    await insertSub(db, 9, { ...PAYING, plan_id: "free", is_pro: false, status: "expired",
      subscription_expires_at: "2026-09-20T00:00:00Z" });
    // Promo precedence over a paying-looking but unverified row.
    await insertSub(db, 10, { is_pro: true, has_promo_access: true });
    // 11 and 12 have no subscription row at all.
    await insertSub(db, 99, { is_pro: true }); // orphan row: no auth user

    const summary = await rpc<{
      total_users: number;
      buckets: Record<string, number>;
      unverified_pro_rows: number;
      sandbox_rows: number;
      orphan_subscription_rows: number;
      paying_by_plan: { key: string; count: number }[];
      paying_by_status: { key: string; count: number }[];
      rows_total: number;
      rows: { user_id: string; bucket: string }[];
    }>(db, "SELECT public.admin_get_subscription_summary($1::timestamptz, NULL, 50, 0) AS value", [NOW]);
    assertEquals(summary.total_users, 12);
    assertEquals(summary.buckets, { paying: 2, promo: 2, trial: 1, grace: 2, free: 5 });
    assertEquals(
      Object.values(summary.buckets).reduce((a, b) => a + b, 0),
      summary.total_users,
    );
    assertEquals(summary.unverified_pro_rows, 3);
    assertEquals(summary.sandbox_rows, 1);
    assertEquals(summary.orphan_subscription_rows, 1);
    assertEquals(summary.paying_by_plan, [
      { key: "pro_monthly", count: 1 }, { key: "pro_yearly", count: 1 },
    ]);
    assertEquals(summary.paying_by_status, [
      { key: "active", count: 1 }, { key: "cancelled", count: 1 },
    ]);
    const bucketOf = Object.fromEntries(summary.rows.map((r) => [r.user_id, r.bucket]));
    assertEquals(
      [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12].map((n) => bucketOf[uid(n)]),
      ["paying", "paying", "free", "free", "promo", "free", "grace", "trial", "grace", "promo", "free", "free"],
    );

    const page = await rpc<{ rows_total: number; rows: { bucket: string }[] }>(
      db,
      "SELECT public.admin_get_subscription_summary($1::timestamptz, 'free', 2, 2) AS value",
      [NOW],
    );
    assertEquals(page.rows_total, 5);
    assertEquals(page.rows.length, 2);
    assert(page.rows.every((r) => r.bucket === "free"));
    await assertRejects(
      () => rpc(db, "SELECT public.admin_get_subscription_summary(now(), 'gold', 50, 0) AS value"),
      Error,
      "Invalid subscription bucket",
    );
  });
});

Deno.test("costs: BYOK spend includes search cost; free tier reports operator spend", async () => {
  await withDb(async (db) => {
    await db.exec(`
      INSERT INTO public.sync_cost_events(user_id, model_id, cost, search_cost, prompt_tokens, completion_tokens, event_created_at) VALUES
        ('${uid(1)}', 'm1', 1.0, 0.5, 10, 5, '2026-09-24T01:00:00Z'),
        ('${uid(1)}', 'm2', 0.25, NULL, 1, 1, '2026-09-22T23:59:59Z'),
        ('${uid(2)}', 'm1', 9.0, 0, 1, 1, '2026-09-21T23:59:59Z');
      INSERT INTO public.free_tier_global_usage(usage_day, request_count, estimated_cost_usd, reserved_cost_usd) VALUES
        ('2026-09-24', 40, 1.25, 0.05), ('2026-09-22', 10, 0.5, 0);
      INSERT INTO public.free_tier_request_reservations(request_id, state, kind, reserved_cost_usd, actual_cost_usd, created_at) VALUES
        (gen_random_uuid(), 'settled', 'chat', 0.02, 0.01, '2026-09-24T10:00:00Z'),
        (gen_random_uuid(), 'reserved', 'chat', 0.02, NULL, '2026-09-24T11:00:00Z'),
        (gen_random_uuid(), 'reserved', 'naming', 0.01, NULL, '2026-09-24T11:59:00Z'),
        (gen_random_uuid(), 'fail_safe_charged', 'chat', 0.02, 0.02, '2026-09-23T11:00:00Z');
      INSERT INTO public.free_tier_usage(device_id, messages_used, total_cost_usd, is_exhausted, last_used_at) VALUES
        ('d1', 10, 0.4, true, '2026-09-24T09:00:00Z'), ('d2', 2, 0.1, false, '2026-08-01T00:00:00Z');
    `);
    const costs = await rpc<{
      total_cost: number; total_search_cost: number; event_count: number;
      daily_cost: { date: string; cost: number; search_cost: number; events: number }[];
      by_user: { user_id: string; cost: number; search_cost: number }[];
    }>(db, "SELECT public.admin_get_analytics('costs', 3, $1::timestamptz) AS value", [NOW]);
    assertEquals(costs.event_count, 2);
    assertEquals(costs.total_cost, 1.25);
    assertEquals(costs.total_search_cost, 0.5);
    assertEquals(costs.daily_cost, [
      { date: "2026-09-22", cost: 0.25, search_cost: 0, events: 1 },
      { date: "2026-09-23", cost: 0, search_cost: 0, events: 0 },
      { date: "2026-09-24", cost: 1, search_cost: 0.5, events: 1 },
    ]);
    assertEquals(costs.by_user[0].search_cost, 0.5);

    const free = await rpc<{
      daily: { date: string; requests: number; estimated_cost_usd: number }[];
      reservations: { state: string; kind: string; count: number }[];
      stuck_reservations: { count: number };
      devices: { total: number; active_in_window: number; exhausted: number };
    }>(db, "SELECT public.admin_get_free_tier_summary(3, $1::timestamptz) AS value", [NOW]);
    assertEquals(free.daily.map((d) => [d.date, d.requests, d.estimated_cost_usd]), [
      ["2026-09-22", 10, 0.5], ["2026-09-23", 0, 0], ["2026-09-24", 40, 1.25],
    ]);
    assertEquals(free.reservations.map((r) => [r.state, r.kind, r.count]), [
      ["fail_safe_charged", "chat", 1], ["reserved", "chat", 1],
      ["reserved", "naming", 1], ["settled", "chat", 1],
    ]);
    assertEquals(free.stuck_reservations.count, 1);
    assertEquals(free.devices, { total: 2, active_in_window: 1, exhausted: 1 });
  });
});

Deno.test("error analytics: active-device denominator shared with the numerator", async () => {
  await withDb(async (db) => {
    await db.exec(`
      INSERT INTO public.daily_active_users(device_id, active_date, app_version) VALUES
        ('a', '2026-09-20', '1.0'), ('a', '2026-09-21', '1.0'),
        ('b', '2026-09-20', '1.0'), ('c', '2026-09-20', '1.1'),
        ('old', '2026-06-01', '0.9');
      INSERT INTO public.user_milestones(device_id, milestone, reached_at, platform) VALUES
        ('a', 'install', '2026-09-01', 'android'), ('b', 'install', '2026-09-01', 'unknown'),
        ('b', 'first_message', '2026-09-02', 'windows'), ('c', 'install', '2026-09-01', 'android');
      INSERT INTO public.app_logs(created_at, level, device_id, app_version, event, error_code, stack_digest) VALUES
        ('2026-09-20T01:00:00Z', 'error', 'a', '1.0', 'sync_failed', 'E1', 'dg1'),
        ('2026-09-20T02:00:00Z', 'fatal', 'a', '1.0', 'sync_failed', 'E1', 'dg1'),
        ('2026-09-20T03:00:00Z', 'warning', 'b', '1.0', 'slow', NULL, NULL),
        ('2026-09-20T04:00:00Z', 'error', 'ghost', '1.0', 'sync_failed', 'E1', 'dg1'),
        ('2026-05-01T04:00:00Z', 'error', 'a', '1.0', 'ancient', NULL, NULL);
    `);
    const result = await rpc<{
      by_version: Record<string, unknown>[];
      unmatched_error_count: number;
      top_groups: Record<string, unknown>[];
    }>(db, "SELECT public.admin_get_error_analytics(30, $1::timestamptz) AS value", [NOW]);
    // Busiest first, then newest version; platform "unknown" milestones are skipped.
    assertEquals(result.by_version, [
      { app_version: "1.1", platform: "android", active_devices: 1, error_count: 0,
        devices_with_errors: 0, errors_per_1000_active_devices: 0 },
      { app_version: "1.0", platform: "android", active_devices: 1, error_count: 2,
        devices_with_errors: 1, errors_per_1000_active_devices: 2000 },
      { app_version: "1.0", platform: "windows", active_devices: 1, error_count: 0,
        devices_with_errors: 0, errors_per_1000_active_devices: 0 },
    ]);
    assertEquals(result.unmatched_error_count, 1);
    assertEquals(result.top_groups.length, 1);
    assertEquals(result.top_groups[0].occurrences, 3);
    assertEquals(result.top_groups[0].devices, 2);
    assertEquals(result.top_groups[0].versions, ["1.0"]);
  });
});

Deno.test("legacy admin RPCs keep their columns and count per user in one pass", async () => {
  await withDb(async (db) => {
    await insertUser(db, 1, "2026-01-01T00:00:00Z");
    await insertUser(db, 2, "2026-01-01T00:00:00Z");
    // This legacy RPC uses the database clock, unlike the dated analytics RPCs.
    await pinDatabaseClock(db, "2026-10-24T01:30:00Z");
    await db.exec(`
      INSERT INTO public.user_sync_profiles(id, last_sync_at, device_count, created_at) VALUES
        ('${uid(1)}', now() - interval '1 day', 2, '2026-01-02T00:00:00Z');
      INSERT INTO public.sync_conversations(user_id, is_deleted) VALUES
        ('${uid(1)}', false), ('${uid(1)}', true), ('${uid(2)}', false);
      INSERT INTO public.sync_messages(user_id, is_deleted) VALUES
        ('${uid(1)}', false), ('${uid(1)}', false), ('${uid(1)}', true);
      INSERT INTO public.sync_attachments(user_id, is_deleted, file_size) VALUES
        ('${uid(1)}', false, 100), ('${uid(1)}', true, 999);
      INSERT INTO public.user_milestones(device_id, milestone, reached_at) VALUES
        ('a', 'install', now() - interval '1 day'), ('a', 'first_message', now() - interval '1 day');
    `);
    const stats = await rpc<Record<string, unknown>[]>(
      db,
      "SELECT jsonb_agg(to_jsonb(x)) AS value FROM public.admin_get_user_stats() x",
    );
    assertEquals(stats.map((s) => [s.user_id, s.conversation_count, s.message_count,
      s.attachment_count, s.storage_bytes, s.device_count]), [
      [uid(1), 1, 2, 1, 100, 2],
      [uid(2), 1, 0, 0, 0, 0],
    ]);
    const inactive = await rpc<Record<string, unknown>[]>(
      db,
      "SELECT jsonb_agg(to_jsonb(x)) AS value FROM public.admin_get_inactive_users(30) x",
    );
    assertEquals(inactive.map((r) => [r.user_id, r.conversation_count]), [[uid(2), 1]]);
    const funnel = await rpc<Record<string, unknown>[]>(
      db,
      "SELECT jsonb_agg(to_jsonb(x)) AS value FROM public.admin_get_funnel_stats(8) x",
    );
    assertEquals(funnel.length, 1);
    assertEquals(funnel[0].installs, 1);
    assertEquals(funnel[0].first_message, 1);
    const aggregate = await rpc<Record<string, unknown>[]>(
      db,
      "SELECT jsonb_agg(to_jsonb(x)) AS value FROM public.admin_get_aggregate_stats() x",
    );
    assertEquals(aggregate[0].total_users, 2);
    assertEquals(aggregate[0].total_messages, 2);
  });
});

Deno.test("inactive users: clock and timezone boundaries are deterministic", async () => {
  await withDb(async (db) => {
    for (const at of ["2026-10-24T01:30:00Z", "2026-10-24T12:00:00Z"]) {
      for (const zone of ["UTC", "Europe/Zagreb", "America/New_York", "Pacific/Kiritimati"]) {
        await db.query("SELECT set_config('TimeZone', $1, false)", [zone]);
        await pinDatabaseClock(db, at);
        // The seed and the RPC must share one clock, even across statements.
        const clock = (await db.query<{ clock: string }>(
          "SELECT to_char(pg_catalog.now() AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"') AS clock",
        )).rows[0].clock;
        assertEquals(clock, at, `database clock at ${zone}`);
        await db.exec("TRUNCATE auth.users, public.user_sync_profiles");
        for (let n = 1; n <= 4; n += 1) await insertUser(db, n, "2026-01-01T00:00:00Z");
        await db.exec(`
          INSERT INTO public.user_sync_profiles(id, last_sync_at, created_at) VALUES
            ('${uid(1)}', now() - interval '1 day', '2026-01-02T00:00:00Z'),
            ('${uid(3)}', now() - interval '30 days', '2026-01-02T00:00:00Z'),
            ('${uid(4)}', now() - interval '30 days 1 second', '2026-01-02T00:00:00Z');
        `);
        const rows = (await db.query<{ user_id: string }>(
          "SELECT user_id FROM public.admin_get_inactive_users(30)",
        )).rows;
        assertEquals(rows.map((r) => r.user_id), [uid(2), uid(4)], `${at} ${zone}`);
      }
    }
  });
});

Deno.test("user directory: paged totals, literal search, SQL cost totals past 1,000 events", async () => {
  await withDb(async (db) => {
    await insertUser(db, 1, "2026-01-01T00:00:00Z", "a_b@example.com");
    await insertUser(db, 2, "2026-02-01T00:00:00Z", "axb@example.com");
    await insertUser(db, 3, "2026-03-01T00:00:00Z", "zed@example.com");
    await insertSub(db, 1, PAYING);
    await db.exec(`
      INSERT INTO public.user_sync_profiles(id, last_sync_at) VALUES
        ('${uid(1)}', '2026-09-20T00:00:00Z'), ('${uid(3)}', '2026-09-23T00:00:00Z');
      INSERT INTO public.sync_messages(user_id) SELECT '${uid(1)}' FROM generate_series(1, 3);
      INSERT INTO public.sync_cost_events(user_id, model_id, cost, search_cost, event_created_at)
        SELECT '${uid(1)}', 'm', 0.01, 0.001, '2026-09-24T00:00:00Z'::timestamptz - (g || ' minutes')::interval
        FROM generate_series(1, 1205) g;
      INSERT INTO public.sync_cost_events(user_id, model_id, cost, event_created_at) VALUES
        ('${uid(1)}', 'm', 50, '2026-01-01T00:00:00Z');
      INSERT INTO public.user_devices(user_id, device_id, platform, last_active_at) VALUES
        ('${uid(1)}', 'dev1', 'android', '2026-09-20T00:00:00Z');
      INSERT INTO public.free_tier_usage(device_id, messages_used, total_cost_usd, is_exhausted) VALUES
        ('dev1', 10, 0.5, true), ('other', 3, 0.1, false);
      INSERT INTO public.account_deletion_receipts(user_id, status, attempt_count, created_at) VALUES
        ('${uid(1)}', 'relational', 2, '2026-09-24T00:00:00Z');
    `);
    const all = await rpc<{ total: number; rows: { email: string; message_count: number; bucket: string }[] }>(
      db, "SELECT public.admin_list_users(NULL, 'last_sync', 2, 0, $1::timestamptz) AS value", [NOW],
    );
    assertEquals(all.total, 3);
    assertEquals(all.rows.map((r) => r.email), ["zed@example.com", "a_b@example.com"]);
    assertEquals(all.rows[1].message_count, 3);
    assertEquals(all.rows[1].bucket, "paying");
    const next = await rpc<{ total: number; rows: { email: string }[] }>(
      db, "SELECT public.admin_list_users(NULL, 'last_sync', 2, 2, $1::timestamptz) AS value", [NOW],
    );
    assertEquals(next.rows.map((r) => r.email), ["axb@example.com"]);
    const literal = await rpc<{ total: number }>(
      db, "SELECT public.admin_list_users('A_B', 'email', 50, 0, $1::timestamptz) AS value", [NOW],
    );
    assertEquals(literal.total, 1);

    const detail = await rpc<{
      costs: { events: number; cost: number; search_cost: number };
      subscription: { bucket: string };
      devices: unknown[];
      free_tier: { devices: number; messages_used: number; exhausted_devices: number };
      deletion: { receipt: { status: string } | null; tombstoned: boolean };
      counts: { messages: number };
    }>(db, "SELECT public.admin_get_user_detail($1::uuid, 90, $2::timestamptz) AS value", [uid(1), NOW]);
    assertEquals(detail.costs.events, 1205);
    assertEquals(Math.round(detail.costs.cost * 100) / 100, 12.05);
    assertEquals(Math.round(detail.costs.search_cost * 1000) / 1000, 1.205);
    assertEquals(detail.subscription.bucket, "paying");
    assertEquals(detail.devices.length, 1);
    assertEquals(detail.free_tier.devices, 1);
    assertEquals(detail.free_tier.messages_used, 10);
    assertEquals(detail.deletion.receipt?.status, "relational");
    assertEquals(detail.deletion.tombstoned, false);
    assertEquals(detail.counts.messages, 3);
    const none = await rpc<unknown>(
      db, "SELECT public.admin_get_user_detail($1::uuid, 90, $2::timestamptz) AS value", [uid(42), NOW],
    );
    assertEquals(none, null);
    await assertRejects(
      () => rpc(db, "SELECT public.admin_list_users(NULL, 'message_count', 50, 0, now()) AS value"),
      Error,
      "Invalid user sort",
    );
  });
});

Deno.test("growth: zero-filled signups, DAU/WAU/MAU, exact-day retention", async () => {
  await withDb(async (db) => {
    await insertUser(db, 1, "2026-09-24T00:30:00Z");
    await insertUser(db, 2, "2026-09-22T23:59:59Z");
    await db.exec(`
      INSERT INTO public.daily_active_users(device_id, active_date, app_version) VALUES
        ('a', '2026-09-24', '1.2'), ('a', '2026-09-23', '1.1'), ('b', '2026-09-18', '1.1'),
        ('c', '2026-09-01', '1.0'), ('a', '2026-09-15', '1.1'), ('a', '2026-09-16', '1.1');
      INSERT INTO public.user_milestones(device_id, milestone, reached_at, platform, locale) VALUES
        ('a', 'install', '2026-09-15T08:00:00Z', 'android', 'hr'),
        ('b', 'install', '2026-09-17T08:00:00Z', 'windows', 'en');
    `);
    const growth = await rpc<{
      signups: { date: string; signups: number }[];
      signups_total: number;
      engagement: { date: string; dau: number; wau: number; mau: number; stickiness: number | null }[];
      retention: Record<string, unknown>[];
      distribution: { active_devices_30d: number; platform: unknown[]; app_version: unknown[] };
    }>(db, "SELECT public.admin_get_growth(3, 2, $1::timestamptz) AS value", [NOW]);
    assertEquals(growth.signups.map((s) => [s.date, s.signups]), [
      ["2026-09-22", 1], ["2026-09-23", 0], ["2026-09-24", 1],
    ]);
    assertEquals(growth.signups_total, 2);
    assertEquals(growth.engagement.at(-1), {
      date: "2026-09-24", dau: 1, wau: 2, mau: 3, stickiness: 0.333,
    });
    assertEquals(growth.retention, [
      { week_start: "2026-09-14", installs: 2, d1_eligible: 2, d1_retained: 2,
        d7_eligible: 2, d7_retained: 0, d30_eligible: 0, d30_retained: 0 },
    ]);
    assertEquals(growth.distribution.active_devices_30d, 3);
    assertEquals(growth.distribution.app_version, [
      { key: "1.0", count: 1 }, { key: "1.1", count: 1 }, { key: "1.2", count: 1 },
    ]);
  });
});

Deno.test("revenue health: webhook counts, churn, at-risk renewals, trial conversion", async () => {
  await withDb(async (db) => {
    for (let n = 1; n <= 5; n += 1) await insertUser(db, n);
    await insertSub(db, 1, PAYING);
    await insertSub(db, 2, { ...PAYING, auto_renew_enabled: false,
      subscription_expires_at: "2026-09-30T00:00:00Z" });
    await insertSub(db, 3, { ...PAYING, plan_id: "free", is_pro: false, status: "expired",
      subscription_expires_at: "2026-09-10T00:00:00Z" });
    await insertSub(db, 4, { ...PAYING, trial_started_at: "2026-09-02T00:00:00Z",
      subscription_started_at: "2026-09-09T00:00:00Z" });
    await insertSub(db, 5, { trial_started_at: "2026-09-20T00:00:00Z",
      trial_expires_at: "2026-09-27T00:00:00Z", status: "none" });
    await db.exec(`
      INSERT INTO public.revenuecat_webhook_events(event_id, event_type, outcome, processed_at) VALUES
        ('e1', 'RENEWAL', 'applied', '2026-09-24T01:00:00Z'),
        ('e2', 'RENEWAL', 'applied', '2026-09-24T02:00:00Z'),
        ('e3', 'CANCELLATION', 'stale', '2026-09-23T02:00:00Z'),
        ('e4', 'RENEWAL', 'applied', '2026-01-23T02:00:00Z');
    `);
    const health = await rpc<{
      webhook_events: Record<string, unknown>[];
      churn: { paying_now: number; churned_in_window: number; churn_rate: number };
      at_risk: { total: number; rows: { user_id: string; email: string }[] };
      trials: { started_in_window: number; still_trialing: number; converted: number };
    }>(db, "SELECT public.admin_get_revenue_health(30, 14, $1::timestamptz) AS value", [NOW]);
    assertEquals(health.webhook_events, [
      { date: "2026-09-24", event_type: "RENEWAL", outcome: "applied", count: 2 },
      { date: "2026-09-23", event_type: "CANCELLATION", outcome: "stale", count: 1 },
    ]);
    assertEquals(health.churn, { paying_now: 3, churned_in_window: 1, churn_rate: 0.25 });
    assertEquals(health.at_risk.total, 1);
    assertEquals(health.at_risk.rows[0].email, "user2@example.com");
    assertEquals(health.trials, { started_in_window: 2, still_trialing: 1, converted: 1 });
  });
});

Deno.test("ops health and records: telemetry cap pressure, stale payers, no content fields", async () => {
  await withDb(async (db) => {
    await insertUser(db, 1);
    await insertUser(db, 2);
    await insertSub(db, 1, PAYING);
    await insertSub(db, 2, PAYING);
    await db.exec(`
      INSERT INTO public.user_sync_profiles(id, last_sync_at, failed_decryption_attempts) VALUES
        ('${uid(1)}', '2026-09-01T00:00:00Z', 3), ('${uid(2)}', '2026-09-24T00:00:00Z', 0);
      INSERT INTO public.telemetry_ingest_counters(scope, day, count) VALUES
        ('global', '2026-09-24', 20000), ('device:x', '2026-09-24', 500),
        ('device:y', '2026-09-24', 3), ('device:x', '2026-09-23', 10);
      INSERT INTO public.telemetry_runtime_state(key, value) VALUES
        ('app_logs_budget_bytes', '"1000"'), ('measured', '{"app_logs_bytes": "2000"}');
      INSERT INTO public.ai_content_reports(reason, user_note, content_excerpt, model_id) VALUES
        ('harmful', 'secret note', 'secret excerpt', 'm');
      INSERT INTO public.account_deletion_receipts(user_id, status, capability_hash, lease_token) VALUES
        ('${uid(1)}', 'completed', 'hash', gen_random_uuid());
      INSERT INTO public.account_deletion_tombstones(user_id) VALUES ('${uid(1)}');
    `);
    const health = await rpc<{
      sync: Record<string, unknown>;
      telemetry: { capacity_guard_active: boolean; daily: Record<string, unknown>[] };
    }>(db, "SELECT public.admin_get_ops_health(2, 14, $1::timestamptz) AS value", [NOW]);
    assertEquals(health.sync.profiles_with_failed_decryption, 1);
    assertEquals(health.sync.failed_decryption_attempts, 3);
    assertEquals(health.sync.paying_users, 2);
    assertEquals(health.sync.stale_paying_users, 1);
    assertEquals(health.telemetry.capacity_guard_active, true);
    assertEquals(health.telemetry.daily, [
      { date: "2026-09-23", global_admitted: 0, devices_reporting: 1, devices_at_cap: 0 },
      { date: "2026-09-24", global_admitted: 20000, devices_reporting: 2, devices_at_cap: 1 },
    ]);
    const reports = await rpc<Record<string, unknown>>(
      db, "SELECT public.admin_get_ops_records('ai_content_reports', 50, 0) AS value",
    );
    const text = JSON.stringify(reports);
    assert(!text.includes("secret"), text);
    assertEquals(reports.total, 1);
    const deletions = await rpc<Record<string, unknown>>(
      db, "SELECT public.admin_get_ops_records('account_deletions', 50, 0) AS value",
    );
    assertEquals(deletions.tombstones, 1);
    assert(!JSON.stringify(deletions).includes("hash"));
    assert(!JSON.stringify(deletions).includes("lease"));
  });
});
