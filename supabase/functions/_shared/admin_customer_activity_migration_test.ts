// SPDX-License-Identifier: MIT
import { assert, assertEquals, assertRejects } from "@std/assert";
import type { PGlite } from "@electric-sql/pglite";
import { createAdminFixture, rpc } from "./admin_console_fixture.ts";

// Customer activity (20260924111000): last used per device and account,
// 7/30-day activity, directory filters, per-device detail, all-devices page
// and support reason counts.

const NOW = "2026-09-24T12:00:00Z";
const uid = (n: number) => `00000000-0000-4000-8000-${String(n).padStart(12, "0")}`;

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

async function withDb(run: (db: PGlite) => Promise<void>) {
  const db = await createAdminFixture({ legacyDelete: true });
  try {
    await run(db);
  } finally {
    await db.close();
  }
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

// 1: paying, used today (DAU row updated this morning, two devices)
// 2: paying, last used 40 days ago (dormant) via user_devices only
// 3: free, used 3 days ago via DAU; the user_devices touch is older
// 4: free, never used (no devices)
// 5: trial, used 12 days ago (this month)
async function seed(db: PGlite) {
  await db.exec(`
    INSERT INTO auth.users(id, email, created_at) VALUES
      ('${uid(1)}', 'payer.active@example.com', '2026-01-01T00:00:00Z'),
      ('${uid(2)}', 'payer.quiet@example.com', '2026-01-02T00:00:00Z'),
      ('${uid(3)}', 'free.recent@example.com', '2026-01-03T00:00:00Z'),
      ('${uid(4)}', 'free.never@example.com', '2026-01-04T00:00:00Z'),
      ('${uid(5)}', 'trial.month@example.com', '2026-01-05T00:00:00Z');
    INSERT INTO public.user_devices(user_id, device_id, device_name, platform, app_version, last_active_at) VALUES
      ('${uid(1)}', 'd1a', 'Pixel', 'android', '1.5.120', '2026-09-20T08:00:00Z'),
      ('${uid(1)}', 'd1b', 'Desk', 'windows', '1.5.124', '2026-09-10T08:00:00Z'),
      ('${uid(2)}', 'd2', 'Old phone', 'ios', '1.4.0', '2026-08-15T08:00:00Z'),
      ('${uid(3)}', 'd3', 'Laptop', 'macos', '1.5.0', '2026-09-01T08:00:00Z'),
      ('${uid(5)}', 'd5', 'Tablet', 'android', '1.5.1', NULL);
    INSERT INTO public.daily_active_users(device_id, active_date, session_count, total_duration_seconds, messages_sent, app_version, updated_at) VALUES
      ('d1a', '2026-09-24', 2, 600, 5, '1.5.124', '2026-09-24T09:30:00Z'),
      ('d1a', '2026-09-20', 1, 120, 1, '1.5.123', '2026-09-20T08:00:00Z'),
      ('d1a', '2026-08-01', 9, 5400, 30, '1.5.100', '2026-08-01T20:00:00Z'),
      ('d1b', '2026-09-15', 3, 1800, 4, '1.5.124', '2026-09-15T18:00:00Z'),
      ('d3', '2026-09-21', 1, 90, 0, '1.5.124', '2026-09-21T22:15:00Z'),
      ('d5', '2026-09-12', 4, 2400, 7, '1.5.122', '2026-09-12T10:00:00Z'),
      ('anon', '2026-09-23', 1, 60, 0, '1.5.124', '2026-09-23T07:00:00Z'),
      ('anon', '2026-09-24', 1, 30, 0, '1.5.124', NULL),
      ('future', '2026-09-25', 5, 500, 5, '1.5.124', '2026-09-25T01:00:00Z');
    INSERT INTO public.user_milestones(device_id, milestone, reached_at, app_version, platform) VALUES
      ('anon', 'install', '2026-09-23T06:59:00Z', '1.5.124', 'linux');
  `);
  await insertSub(db, 1, PAYING);
  await insertSub(db, 2, PAYING);
  await insertSub(db, 5, {
    status: "none", trial_started_at: "2026-09-10T00:00:00Z", trial_expires_at: "2026-10-10T00:00:00Z",
  });
}

type Row = {
  email: string;
  bucket: string;
  last_used_at: string | null;
  recency: string;
  linked_devices: number;
  sessions_7d: number;
  minutes_7d: number;
  sessions_30d: number;
  minutes_30d: number;
};
type Directory = { total: number; rows: Row[] };

const list = (
  db: PGlite,
  opts: { sort?: string; bucket?: string | null; recency?: string | null; limit?: number; offset?: number } = {},
) =>
  rpc<Directory>(
    db,
    "SELECT public.admin_list_users(NULL, $1, $2, $3, $4::timestamptz, $5, $6) AS value",
    [opts.sort ?? "last_used", opts.limit ?? 50, opts.offset ?? 0, NOW, opts.bucket ?? null, opts.recency ?? null],
  );

Deno.test("directory: last used is the latest of DAU updated_at and user_devices touches", async () => {
  await withDb(async (db) => {
    await seed(db);
    const all = await list(db);
    assertEquals(all.total, 5);
    assertEquals(all.rows.map((r) => r.email), [
      "payer.active@example.com",
      "free.recent@example.com",
      "trial.month@example.com",
      "payer.quiet@example.com",
      "free.never@example.com",
    ]);
    const byEmail = Object.fromEntries(all.rows.map((r) => [r.email, r]));
    const active = byEmail["payer.active@example.com"];
    assertEquals(new Date(active.last_used_at!).toISOString(), "2026-09-24T09:30:00.000Z");
    assertEquals(active.recency, "today");
    assertEquals(active.linked_devices, 2);
    // 7 UTC days = Sep 18..24: d1a Sep 24 + Sep 20 = 3 sessions / 12 min.
    assertEquals([active.sessions_7d, active.minutes_7d], [3, 12]);
    // 30 UTC days = Aug 26..Sep 24: adds d1b Sep 15 (3 / 30 min), not Aug 1.
    assertEquals([active.sessions_30d, active.minutes_30d], [6, 42]);
    // user_devices-only activity still counts as last used.
    assertEquals(new Date(byEmail["payer.quiet@example.com"].last_used_at!).toISOString(), "2026-08-15T08:00:00.000Z");
    assertEquals(byEmail["payer.quiet@example.com"].recency, "dormant");
    assertEquals(byEmail["free.recent@example.com"].recency, "week");
    assertEquals(new Date(byEmail["free.recent@example.com"].last_used_at!).toISOString(), "2026-09-21T22:15:00.000Z");
    assertEquals(byEmail["trial.month@example.com"].recency, "month");
    assertEquals(byEmail["free.never@example.com"].recency, "never");
    assertEquals(byEmail["free.never@example.com"].last_used_at, null);
    assertEquals(byEmail["free.never@example.com"].sessions_30d, 0);
  });
});

Deno.test("directory: bucket and recency filters keep server paging and totals", async () => {
  await withDb(async (db) => {
    await seed(db);
    const quietPayers = await list(db, { bucket: "paying", recency: "dormant" });
    assertEquals(quietPayers.total, 1);
    assertEquals(quietPayers.rows.map((r) => r.email), ["payer.quiet@example.com"]);
    const payingWeek = await list(db, { bucket: "paying", recency: "7d" });
    assertEquals(payingWeek.total, 1);
    assertEquals((await list(db, { recency: "today" })).total, 1);
    assertEquals((await list(db, { recency: "7d" })).total, 2);
    assertEquals((await list(db, { recency: "30d" })).total, 3);
    assertEquals((await list(db, { recency: "never" })).rows.map((r) => r.email), ["free.never@example.com"]);
    assertEquals((await list(db, { bucket: "free" })).total, 2);
    const paged = await list(db, { limit: 2, offset: 2 });
    assertEquals(paged.total, 5);
    assertEquals(paged.rows.map((r) => r.email), ["trial.month@example.com", "payer.quiet@example.com"]);
    // The old five-argument call still resolves to the one function.
    const legacy = await rpc<Directory>(
      db, "SELECT public.admin_list_users(NULL, 'email', 50, 0, $1::timestamptz) AS value", [NOW],
    );
    assertEquals(legacy.total, 5);
    const overloads = await db.query<{ n: number }>(
      "SELECT count(*)::int AS n FROM pg_proc WHERE proname = 'admin_list_users'",
    );
    assertEquals(overloads.rows[0].n, 1);
    for (const [bucket, recency, message] of [
      ["vip", null, "Invalid user bucket"],
      [null, "yesterday", "Invalid user recency"],
    ] as const) {
      await assertRejects(() => list(db, { bucket, recency }), Error, message);
    }
  });
});

Deno.test("account detail: every device carries its own last used and 30-day activity", async () => {
  await withDb(async (db) => {
    await seed(db);
    const detail = await rpc<{
      activity: { last_used_at: string; recency: string; sessions_30d: number; minutes_30d: number; messages_30d: number };
      devices: {
        device_id: string; last_used_at: string | null; last_seen_version: string | null;
        sessions_30d: number; minutes_30d: number; messages_30d: number; active_days_30d: number; app_version: string;
      }[];
    }>(db, "SELECT public.admin_get_user_detail($1::uuid, 90, $2::timestamptz) AS value", [uid(1), NOW]);
    assertEquals(detail.activity.recency, "today");
    assertEquals([detail.activity.sessions_30d, detail.activity.minutes_30d, detail.activity.messages_30d], [6, 42, 10]);
    assertEquals(detail.devices.map((d) => d.device_id), ["d1a", "d1b"]);
    const [phone, desk] = detail.devices;
    assertEquals(new Date(phone.last_used_at!).toISOString(), "2026-09-24T09:30:00.000Z");
    assertEquals(phone.last_seen_version, "1.5.124");
    assertEquals(phone.app_version, "1.5.120");
    assertEquals([phone.sessions_30d, phone.minutes_30d, phone.messages_30d, phone.active_days_30d], [3, 12, 6, 2]);
    assertEquals(new Date(desk.last_used_at!).toISOString(), "2026-09-15T18:00:00.000Z");
    const quiet = await rpc<{ activity: { recency: string }; devices: { sessions_30d: number; last_used_at: string }[] }>(
      db, "SELECT public.admin_get_user_detail($1::uuid, 90, $2::timestamptz) AS value", [uid(2), NOW],
    );
    assertEquals(quiet.activity.recency, "dormant");
    assertEquals(quiet.devices[0].sessions_30d, 0);
    const never = await rpc<{ activity: { last_used_at: null; recency: string; sessions_7d: number } }>(
      db, "SELECT public.admin_get_user_detail($1::uuid, 90, $2::timestamptz) AS value", [uid(4), NOW],
    );
    assertEquals(never.activity, {
      last_used_at: null, recency: "never", sessions_7d: 0, minutes_7d: 0, sessions_30d: 0, minutes_30d: 0, messages_30d: 0,
    } as unknown as typeof never.activity);
  });
});

Deno.test("all devices: last active uses updated_at and signed-in touches, grouped per page", async () => {
  await withDb(async (db) => {
    await seed(db);
    type Device = {
      device_id: string; last_active: string; signed_in: boolean; sessions_30d: number; minutes_30d: number;
      platform: string; installed_at: string; latest_version: string; total_sessions: number;
    };
    const page = await rpc<Device[]>(db, "SELECT public.admin_get_device_users(NULL, 1000) AS value");
    assertEquals(page.map((d) => d.device_id), ["anon", "d1a", "d1b", "d3", "d5", "future"]);
    const byId = Object.fromEntries(page.map((d) => [d.device_id, d]));
    // d3: DAU updated_at (Sep 21 22:15) beats the older user_devices touch.
    assertEquals(new Date(byId.d3.last_active).toISOString(), "2026-09-21T22:15:00.000Z");
    assertEquals(byId.d3.signed_in, true);
    assertEquals(byId.anon.signed_in, false);
    assertEquals(byId.anon.platform, "linux");
    assertEquals(byId.anon.total_sessions, 2);
    assert(byId.d1a.minutes_30d >= 0);
    const next = await rpc<Device[]>(db, "SELECT public.admin_get_device_users('d1b', 2) AS value");
    assertEquals(next.map((d) => d.device_id), ["d3", "d5"]);
  });
});

Deno.test("support reasons: counts over every submission in the window, same filters", async () => {
  await withDb(async (db) => {
    await db.exec(`
      INSERT INTO public.developer_contacts(created_at, reason, platform, app_version) VALUES
        ('2026-09-24T01:00:00Z', 'bug', 'android', '1.5.124'),
        ('2026-09-23T01:00:00Z', 'bug', 'android', '1.5.123'),
        ('2026-09-22T01:00:00Z', 'bug', 'windows', '1.5.124'),
        ('2026-09-21T01:00:00Z', 'feedback', 'android', '1.5.124'),
        ('2026-09-20T01:00:00Z', NULL, 'android', '1.5.124'),
        ('2026-09-20T02:00:00Z', '  ', 'ios', '1.5.124'),
        ('2026-09-10T01:00:00Z', 'bug', 'android', '1.5.124');
    `);
    const all = await rpc<{ total: number; reasons: { key: string; count: number }[] }>(
      db, "SELECT public.admin_get_support_reasons(7, NULL, NULL, $1::timestamptz) AS value", [NOW],
    );
    assertEquals(all.total, 6);
    assertEquals(all.reasons, [
      { key: "bug", count: 3 }, { key: "unspecified", count: 2 }, { key: "feedback", count: 1 },
    ]);
    const android = await rpc<{ total: number; reasons: { key: string; count: number }[] }>(
      db, "SELECT public.admin_get_support_reasons(7, 'android', '1.5.124', $1::timestamptz) AS value", [NOW],
    );
    assertEquals(android.total, 3);
    assertEquals(android.reasons.map((r) => r.key), ["bug", "feedback", "unspecified"]);
    await assertRejects(
      () => rpc(db, "SELECT public.admin_get_support_reasons(0, NULL, NULL, now()) AS value"),
      Error,
      "Invalid support window",
    );
  });
});
