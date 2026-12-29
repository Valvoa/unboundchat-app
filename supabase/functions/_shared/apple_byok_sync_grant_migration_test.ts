// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assert, assertEquals } from "@std/assert";
import {
  applyPGliteMigrationChain,
  createPGliteMigrationDatabase,
} from "./pglite_migration_test_helper.ts";

const USER = "11111111-1111-4111-8111-111111111111";
const FOREIGN = "22222222-2222-4222-8222-222222222222";
const SESSION = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";

const migrationUrl = new URL(
  "../../migrations/20260922090000_apple_byok_platform_sync_grant.sql",
  import.meta.url,
);

const SUPABASE_PLATFORM_SHIM = `
  CREATE ROLE anon;
  CREATE ROLE authenticated;
  CREATE ROLE service_role;
  CREATE ROLE authenticator;
  CREATE ROLE supabase_admin;

  -- Supabase grants table access by default; RLS remains the real write gate.
  ALTER DEFAULT PRIVILEGES IN SCHEMA public
    GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO authenticated;
  CREATE SCHEMA IF NOT EXISTS auth;
  CREATE SCHEMA IF NOT EXISTS extensions;
  CREATE SCHEMA IF NOT EXISTS storage;
  CREATE SCHEMA IF NOT EXISTS graphql_public;
  GRANT USAGE ON SCHEMA auth TO authenticated;

  CREATE TABLE auth.users (
    id UUID PRIMARY KEY,
    email TEXT,
    raw_user_meta_data JSONB DEFAULT '{}'::JSONB,
    created_at TIMESTAMPTZ DEFAULT now()
  );

  CREATE TABLE auth.sessions (
    id UUID PRIMARY KEY,
    user_id UUID NOT NULL REFERENCES auth.users(id)
  );

  CREATE FUNCTION auth.uid() RETURNS UUID LANGUAGE sql STABLE AS $$
    SELECT NULLIF(current_setting('request.jwt.claim.sub', TRUE), '')::UUID
  $$;

  CREATE FUNCTION auth.role() RETURNS TEXT LANGUAGE sql STABLE AS $$
    SELECT NULLIF(current_setting('request.jwt.claim.role', TRUE), '')
  $$;

  CREATE FUNCTION auth.jwt() RETURNS JSONB LANGUAGE sql STABLE AS $$
    SELECT COALESCE(
      NULLIF(current_setting('request.jwt.claims', TRUE), '')::JSONB,
      '{}'::JSONB
    )
  $$;

  CREATE TABLE storage.objects (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    bucket_id TEXT,
    name TEXT,
    owner UUID,
    created_at TIMESTAMPTZ DEFAULT now()
  );
  CREATE TABLE storage.buckets (
    id TEXT PRIMARY KEY,
    name TEXT
  );

  CREATE FUNCTION storage.foldername(name TEXT) RETURNS TEXT[]
  LANGUAGE sql IMMUTABLE AS $$
    SELECT string_to_array(name, '/')
  $$;

`;

/// A migrated database with USER authenticated and no `request.headers` GUC
/// ever set — the state a 1.5.135 client (or a cron/service-role job) leaves.
async function migratedDatabase(): Promise<PGlite> {
  const db = await createPGliteMigrationDatabase(SUPABASE_PLATFORM_SHIM);
  await applyPGliteMigrationChain(db);
  await db.query("INSERT INTO auth.users(id) VALUES ($1), ($2)", [
    USER,
    FOREIGN,
  ]);
  await db.query("INSERT INTO auth.sessions(id, user_id) VALUES ($1, $2)", [
    SESSION,
    USER,
  ]);
  await db.query("SELECT set_config('request.jwt.claim.sub', $1, FALSE)", [
    USER,
  ]);
  await db.query(
    "SELECT set_config('request.jwt.claim.role', 'authenticated', FALSE)",
  );
  await db.query("SELECT set_config('request.jwt.claims', $1, FALSE)", [
    JSON.stringify({
      sub: USER,
      role: "authenticated",
      session_id: SESSION,
    }),
  ]);
  await db.exec("SET ROLE authenticated");
  return db;
}

async function canSync(db: PGlite, userId = USER): Promise<boolean> {
  const result = await db.query<{ allowed: boolean }>(
    "SELECT public.can_user_sync($1) AS allowed",
    [userId],
  );
  return result.rows[0].allowed;
}

/// Sets the raw `request.headers` GUC exactly as PostgREST would.
async function setRawHeaders(db: PGlite, raw: string): Promise<void> {
  await db.query("SELECT set_config('request.headers', $1, FALSE)", [raw]);
}

async function setPlatformHeader(db: PGlite, value: string): Promise<void> {
  await setRawHeaders(
    db,
    JSON.stringify({ "user-agent": "test", "x-unbound-platform": value }),
  );
}

/// Runs as the table owner; `authenticated` deliberately has no access to the
/// switch table at all.
async function asOperator(db: PGlite, sql: string): Promise<void> {
  await db.exec("RESET ROLE");
  await db.exec(sql);
  await db.exec("SET ROLE authenticated");
}

Deno.test(
  "Apple platform header grants sync only for ios/macos with the switch on",
  async () => {
    const db = await migratedDatabase();
    try {
      // A free account with no user_subscriptions row and no request.headers
      // GUC at all: the cast must not raise and the branch must not fire.
      // This is the 1.5.135 compatibility case.
      assertEquals(await canSync(db), false);

      await setPlatformHeader(db, "ios");
      assertEquals(await canSync(db), true);

      await setPlatformHeader(db, "macos");
      assertEquals(await canSync(db), true);

      // The official Android/desktop builds send their own platform and must
      // never take the branch.
      for (const platform of ["android", "windows", "linux"]) {
        await setPlatformHeader(db, platform);
        assertEquals(await canSync(db), false, platform);
      }

      // Exact-match vocabulary: no case folding, no trimming, and hostile text
      // never reaches anything but an equality test.
      for (
        const garbage of [
          "IOS",
          "iOS",
          " ios ",
          "ios\n",
          "ios,macos",
          "'; DROP TABLE public.sync_entitlement_config; --",
          "x".repeat(10 * 1024),
          "",
        ]
      ) {
        await setPlatformHeader(db, garbage);
        assertEquals(await canSync(db), false, JSON.stringify(garbage));
      }

      // A header set but with no platform key at all.
      await setRawHeaders(db, JSON.stringify({ "user-agent": "test" }));
      assertEquals(await canSync(db), false);

      // request.headers holding a non-JSON value must be swallowed, not raise.
      for (const raw of ["", "not json", "[1,2,3", '"ios"']) {
        await setRawHeaders(db, raw);
        assertEquals(await canSync(db), false, JSON.stringify(raw));
      }

      // The identity check still runs first: a valid Apple header cannot be
      // used to probe another account.
      await setPlatformHeader(db, "ios");
      assertEquals(await canSync(db, FOREIGN), false);
      assertEquals(await canSync(db), true);
    } finally {
      await db.close();
    }
  },
);

Deno.test(
  "the kill switch, its cutoff and a missing config row all deny Apple sync",
  async () => {
    const db = await migratedDatabase();
    try {
      await setPlatformHeader(db, "ios");
      assertEquals(await canSync(db), true);

      await asOperator(
        db,
        "UPDATE public.sync_entitlement_config " +
          "SET apple_byok_free_sync_enabled = FALSE",
      );
      assertEquals(await canSync(db), false);

      await asOperator(
        db,
        "UPDATE public.sync_entitlement_config " +
          "SET apple_byok_free_sync_enabled = TRUE",
      );
      assertEquals(await canSync(db), true);

      // Cutoff in the past: the grant lapses with no further UPDATE.
      await asOperator(
        db,
        "UPDATE public.sync_entitlement_config SET apple_byok_free_sync_until " +
          "= pg_catalog.now() - INTERVAL '1 second'",
      );
      assertEquals(await canSync(db), false);

      await asOperator(
        db,
        "UPDATE public.sync_entitlement_config SET apple_byok_free_sync_until " +
          "= pg_catalog.now() + INTERVAL '30 days'",
      );
      assertEquals(await canSync(db), true);

      // A missing row fails closed rather than open.
      await asOperator(db, "DELETE FROM public.sync_entitlement_config");
      assertEquals(await canSync(db), false);

      // `authenticated` can neither read nor probe the switch directly.
      const denied = await db
        .query("SELECT * FROM public.sync_entitlement_config")
        .then(() => null)
        .catch((error: unknown) => error);
      assert(denied !== null, "authenticated must not read the kill switch");
    } finally {
      await db.close();
    }
  },
);

Deno.test(
  "the Apple branch does not weaken the format guard or the paid branches",
  async () => {
    const db = await migratedDatabase();
    try {
      // Regression: verified Pro billing still grants sync with no header at
      // all, exactly as before this migration.
      await asOperator(
        db,
        `INSERT INTO public.user_subscriptions (
           user_id, revenuecat_app_user_id, plan_id, is_pro,
           subscription_started_at, subscription_expires_at, current_store,
           status, auto_renew_enabled, billing_source, billing_verified_at,
           revenuecat_product_id, revenuecat_entitlement_id,
           revenuecat_environment, revenuecat_observed_at_ms
         ) VALUES (
           '${USER}', '${USER}', 'pro_monthly', TRUE,
           pg_catalog.now() - INTERVAL '1 day',
           pg_catalog.now() + INTERVAL '30 days', 'play_store',
           'active', TRUE, 'revenuecat', pg_catalog.now(),
           'pro_subscription:monthly-plan', 'UnboundChat Pro',
           'production', 1
         )`,
      );
      assertEquals(await canSync(db), true);

      await setPlatformHeader(db, "android");
      assertEquals(await canSync(db), true);

      // The branch sits after is_sync_write_format_compatible, so an
      // incompatible writer stays denied even with a valid Apple header.
      await asOperator(
        db,
        "UPDATE public.sync_encryption_rollout_config " +
          "SET argon2id_sync_writes_enabled = TRUE",
      );
      const compatible = await db.query<{ compatible: boolean }>(
        "SELECT public.is_sync_write_format_compatible($1) AS compatible",
        [USER],
      );
      assertEquals(compatible.rows[0].compatible, false);
      await setPlatformHeader(db, "ios");
      assertEquals(await canSync(db), false);
    } finally {
      await db.close();
    }
  },
);

Deno.test("the migration keeps the grant branch behind the format guard", async () => {
  const sql = await Deno.readTextFile(migrationUrl);
  const statements = sql
    .split("\n")
    .filter((line) => !line.trimStart().startsWith("--"))
    .join("\n");

  const body = sql.slice(
    sql.indexOf("CREATE OR REPLACE FUNCTION public.can_user_sync"),
  );
  const formatGuard = body.indexOf(
    "IF NOT public.is_sync_write_format_compatible(check_user_id) THEN",
  );
  const grant = body.indexOf("IF request_platform IN ('ios', 'macos')");
  const subscriptionRead = body.indexOf("FROM public.user_subscriptions");

  assert(formatGuard > 0, "format guard is missing");
  assert(grant > formatGuard, "grant branch must follow the format guard");
  assert(
    subscriptionRead > grant,
    "grant branch must precede the user_subscriptions read",
  );

  // One replacement of can_user_sync, keeping its OID, so no policy is
  // re-pointed and no ALTER POLICY deadlock is possible.
  assertEquals(
    statements.match(/FUNCTION public\.can_user_sync/g)?.length,
    3,
    "expected exactly one CREATE OR REPLACE plus its REVOKE and GRANT",
  );
  assert(!statements.includes("ALTER POLICY"), "no policy may be re-pointed");
  assert(!statements.includes("CREATE POLICY"), "no policy may be added");
  assert(
    statements.includes("STABLE\nSECURITY INVOKER\nSET search_path = ''"),
    "can_user_sync attributes must be preserved",
  );
  assert(
    !statements.includes("FUNCTION public.is_sync_write_format_compatible"),
    "the format guard must not be redefined",
  );
});
