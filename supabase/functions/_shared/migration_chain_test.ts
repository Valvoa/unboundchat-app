// SPDX-License-Identifier: MIT
/**
 * Applies EVERY migration in `supabase/migrations/`, in filename order, to a
 * genuinely empty database.
 *
 * This is the test that did not exist. Every other migration test hand-rolls
 * the tables its migration depends on, so a migration referencing a relation
 * that NO migration creates still passes in isolation. That is how the
 * disaster-recovery blocker survived: the five core sync tables were created by
 * hand in the Supabase dashboard, and `20260226_sync_subscription_gate.sql`
 * referenced them happily because its own test built them first.
 *
 * The only thing this file sets up is the Supabase PLATFORM: roles, the `auth`
 * schema, and extensions. It deliberately creates NO table in `public` — every
 * one of those must come from a migration, or the chain is not reproducible and
 * `supabase db reset` cannot rebuild production from scratch.
 *
 * A failure names the exact migration that stopped the chain. PGlite-only
 * platform gaps belong in the shared helper; all other failures stay visible.
 */

import { assertEquals } from "@std/assert";
import {
  applyPGliteMigrationChain,
  createPGliteMigrationDatabase,
} from "./pglite_migration_test_helper.ts";

/** Platform-only shim. Creating a `public` table here would defeat the test. */
const SUPABASE_PLATFORM_SHIM = `
  CREATE ROLE anon;
  CREATE ROLE authenticated;
  CREATE ROLE service_role;
  CREATE ROLE authenticator;
  CREATE ROLE supabase_admin;

  CREATE SCHEMA IF NOT EXISTS auth;
  CREATE SCHEMA IF NOT EXISTS extensions;
  CREATE SCHEMA IF NOT EXISTS storage;
  CREATE SCHEMA IF NOT EXISTS graphql_public;

  CREATE TABLE auth.users (
    id UUID PRIMARY KEY,
    email TEXT,
    raw_user_meta_data JSONB DEFAULT '{}'::JSONB,
    created_at TIMESTAMPTZ DEFAULT now()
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

  -- Storage objects are referenced by cleanup/deletion migrations.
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

  -- Supabase ships this helper; sync RLS policies use it to derive the owner
  -- segment of an object path.
  CREATE FUNCTION storage.foldername(name TEXT) RETURNS TEXT[]
  LANGUAGE sql IMMUTABLE AS $$
    SELECT string_to_array(name, '/')
  $$;

`;

Deno.test("every migration applies in order to an empty database", async () => {
  const db = await createPGliteMigrationDatabase(SUPABASE_PLATFORM_SHIM);
  try {
    const files = await applyPGliteMigrationChain(db);
    assertEquals(files.length > 0, true, "the migration chain was empty");
  } finally {
    await db.close();
  }
});

/**
 * A clean-applying chain is not enough: a rebuilt database must also end up
 * with production's security posture, not merely a working one.
 *
 * This asserts the end state directly — every INSERT/UPDATE policy on
 * user_sync_profiles must carry a can_user_sync() gate — so a future migration
 * that weakens the paid gate fails here rather than in a recovery drill.
 *
 * Honest limit, established by running the negative control: reintroducing the
 * old differently-named genesis policies does NOT trip this, because
 * 20260721120000 bulk-drops every policy on the table before recreating the
 * canonical set. This guards the FINAL state, not intermediate name drift.
 */
Deno.test("a rebuilt database gates sync-profile writes on subscription", async () => {
  const db = await createPGliteMigrationDatabase(SUPABASE_PLATFORM_SHIM);
  try {
    await applyPGliteMigrationChain(db);

    const result = await db.query<{
      cmd: string;
      qual: string;
      with_check: string;
    }>(
      `SELECT cmd, COALESCE(qual, '') AS qual, COALESCE(with_check, '') AS with_check
       FROM pg_policies
      WHERE schemaname = 'public' AND tablename = 'user_sync_profiles'`,
    );

    const writes = result.rows.filter((r) =>
      r.cmd === "UPDATE" || r.cmd === "INSERT"
    );

    // There must be at least one write policy, or the assertion below is vacuous.
    assertEquals(
      writes.length > 0,
      true,
      "no INSERT/UPDATE policy on user_sync_profiles — the chain did not build " +
        "the sync-profile policies, so this test proves nothing",
    );

    const ungated = writes.filter(
      (r) => !`${r.qual} ${r.with_check}`.includes("can_user_sync"),
    );

    assertEquals(
      ungated.length,
      0,
      `${ungated.length} of ${writes.length} sync-profile write policies lack a ` +
        `can_user_sync() gate. An unpaid user could write encrypted API keys and ` +
        `settings on a rebuilt database. Offending policies: ` +
        JSON.stringify(ungated, null, 2),
    );
  } finally {
    await db.close();
  }
});

Deno.test("runtime-v2 sync policies and wipe survive the full chain", async () => {
  const db = await createPGliteMigrationDatabase(SUPABASE_PLATFORM_SHIM);
  try {
    await applyPGliteMigrationChain(db);
    const tables = [
      "sync_agent_skills",
      "sync_conversation_preferences",
      "sync_agent_skill_files",
      "sync_tasks",
      "sync_workspace_files",
    ];
    const result = await db.query<{
      tablename: string;
      cmd: string;
      qual: string | null;
      with_check: string | null;
    }>(
      `SELECT tablename, cmd, qual, with_check FROM pg_policies
       WHERE schemaname = 'public' AND tablename = ANY($1) AND policyname <> 'live_device_session'
       ORDER BY tablename, cmd`,
      [[...tables, "sync_folders"]],
    );
    assertEquals(result.rows.length, 24);
    const folderPolicies = result.rows.filter((row) =>
      row.tablename === "sync_folders"
    );
    for (const table of tables) {
      const policies = result.rows.filter((row) => row.tablename === table);
      for (const policy of policies) {
        // DELETE is entitlement-independent cleanup, but it shares the write
        // epoch gate with legacy rows and the authoritative blob claim RPC.
        if (policy.cmd === "DELETE") continue;
        const production = folderPolicies.find((row) => row.cmd === policy.cmd);
        assertEquals(policy.qual, production?.qual);
        assertEquals(policy.with_check, production?.with_check);
      }
      const select = policies.find((row) => row.cmd === "SELECT");
      const insert = policies.find((row) => row.cmd === "INSERT");
      const update = policies.find((row) => row.cmd === "UPDATE");
      const remove = policies.find((row) => row.cmd === "DELETE");
      assertEquals(
        select?.qual?.includes("is_sync_read_format_compatible"),
        true,
      );
      assertEquals(
        select?.qual?.includes("is_current_sync_session_generation"),
        false,
      );
      assertEquals(
        insert?.with_check?.includes("is_sync_profile_active"),
        true,
      );
      assertEquals(update?.qual?.includes("is_sync_profile_active"), true);
      assertEquals(
        update?.with_check?.includes("is_sync_profile_active"),
        true,
      );
      assertEquals(
        remove?.qual?.includes("is_current_sync_session_generation"),
        true,
      );
      assertEquals(
        remove?.qual?.includes("is_sync_write_format_compatible"),
        true,
      );
      assertEquals(remove?.qual?.includes("can_user_sync"), false);
    }
    const wipe = await db.query<{ prosrc: string }>(
      `SELECT prosrc FROM pg_proc
       WHERE oid = 'public.wipe_own_sync_data(text)'::regprocedure`,
    );
    for (const table of [...tables, "sync_agent_runs"]) {
      assertEquals(
        wipe.rows[0].prosrc.includes(`DELETE FROM public.${table}`),
        true,
      );
    }
  } finally {
    await db.close();
  }
});

Deno.test("all app RLS tables carry the live-session boundary after the full chain", async () => {
  const db = await createPGliteMigrationDatabase(SUPABASE_PLATFORM_SHIM);
  try {
    await applyPGliteMigrationChain(db);
    // These two durable issued-PUT ledgers are accessible only through their
    // owning SECURITY DEFINER RPCs. They intentionally survive retirement and
    // must not acquire any session-bound client table access.
    // Failure-alert state is operator-only in the same way: the proxy, the
    // relay dispatcher, pg_cron and the admin panel reach it only through
    // SECURITY DEFINER RPCs, so no role may hold direct table access.
    const internalLedgers = [
      "sync_blob_upload_reservations",
      "sync_blob_cleanup_jobs",
      "failure_registry",
      "failure_alert_config",
      "scheduled_job_expectations",
      "failure_proxy_buckets",
      "failure_keys",
      "failure_incidents",
      "failure_alert_outbox",
      "cloud_rollout_controls",
      "cloud_account_cohorts",
      "cloud_account_tombstones",
      "cloud_account_members",
      "cloud_account_billing",
      "cloud_update_outbox",
      // S1's rebind and rollout state, reached only through SECURITY DEFINER RPCs.
      "sync_rebind_verifiers",
      "sync_rebind_attempts",
      "sync_rebind_floors",
      "sync_reset_qa_users",
      "sync_reset_rollout_config",
      "sync_reset_rollout_audit",
    ];
    for (const table of internalLedgers) {
      const policies = await db.query(
        `SELECT * FROM pg_policies WHERE schemaname='public' AND tablename=$1`,
        [table],
      );
      assertEquals(policies.rows, []);
      for (const role of ["anon", "authenticated", "service_role"]) {
        const privileges = await db.query<{ accessible: boolean }>(
          `SELECT has_table_privilege($1, $2,
           'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER') AS accessible`,
          [role, `public.${table}`],
        );
        assertEquals(privileges.rows[0].accessible, false);
      }
    }
    const missing = await db.query<{ table_name: string }>(
      `SELECT n.nspname || '.' || c.relname AS table_name
      FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
      WHERE c.relrowsecurity AND c.relkind IN ('r','p')
      AND (n.nspname='public' OR (n.nspname='storage' AND c.relname='objects'))
      AND NOT (n.nspname='public' AND c.relname = ANY($1))
      AND NOT EXISTS (SELECT 1 FROM pg_policy p WHERE p.polrelid=c.oid AND p.polname='live_device_session' AND NOT p.polpermissive)`,
      [internalLedgers],
    );
    assertEquals(missing.rows, []);
    const internal = await db.query(
      `SELECT * FROM pg_policies WHERE schemaname='storage' AND tablename='migrations' AND policyname='live_device_session'`,
    );
    assertEquals(internal.rows, []);
  } finally {
    await db.close();
  }
});

Deno.test("app log boundaries survive future partition creation and retention", async () => {
  const db = await createPGliteMigrationDatabase(SUPABASE_PLATFORM_SHIM);
  try {
    await applyPGliteMigrationChain(db);
    // Beyond the migration's eight precreated days: exercise the same factory
    // cron will call later, including an idempotent call for an existing day.
    await db.exec(`
      SELECT public.ensure_app_logs_day((statement_timestamp() AT TIME ZONE 'UTC')::date + 9);
      SELECT public.ensure_app_logs_day((statement_timestamp() AT TIME ZONE 'UTC')::date + 9);
    `);
    for (let pass = 0; pass < 2; pass++) {
      // Retention drops and recreates DEFAULT, so checking only the migrated
      // catalog would miss a boundary lost on the first scheduled execution.
      await db.exec("SELECT public.retain_app_logs()");
      const tables = await db.query<{ tablename: string }>(`
        SELECT c.relname AS tablename FROM pg_class c
        JOIN pg_namespace n ON n.oid=c.relnamespace
        WHERE n.nspname='public' AND
          (c.oid IN (SELECT relid FROM pg_partition_tree('public.app_logs'::regclass))
           OR c.relname='app_log_receipts')
        ORDER BY c.relname
      `);
      assertEquals(tables.rows.length >= 12, true);
      for (const { tablename } of tables.rows) {
        const policies = await db.query<{
          permissive: string;
          roles: string[];
          cmd: string;
          qual: string;
          with_check: string;
        }>(
          `
          SELECT permissive, roles, cmd, qual, with_check FROM pg_policies
          WHERE schemaname='public' AND tablename=$1
            AND policyname='live_device_session'
        `,
          [tablename],
        );
        assertEquals(policies.rows.length, 1, tablename);
        const policy = policies.rows[0];
        assertEquals(policy.permissive, "RESTRICTIVE", tablename);
        assertEquals(policy.roles, ["authenticated"], tablename);
        assertEquals(policy.cmd, "ALL", tablename);
        assertEquals(
          policy.qual.includes("is_own_auth_session_live()"),
          true,
          tablename,
        );
        assertEquals(
          policy.with_check.includes("is_own_auth_session_live()"),
          true,
          tablename,
        );
        if (tablename === "app_logs") continue;
        for (const role of ["anon", "authenticated", "service_role"]) {
          const privileges = await db.query<{ accessible: boolean }>(
            `
            SELECT has_table_privilege($1, $2,
              'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER') AS accessible
          `,
            [role, `public.${tablename}`],
          );
          assertEquals(
            privileges.rows[0].accessible,
            false,
            `${role}: ${tablename}`,
          );
        }
      }
    }
  } finally {
    await db.close();
  }
});

Deno.test("shipped payload compatibility registry preserves the counters snapshot", async () => {
  const previous = await Deno.readTextFile(
    new URL(
      "../../migrations/20261116150311_builtin_agent_counters_failure_alert_registry.sql",
      import.meta.url,
    ),
  );
  const current = await Deno.readTextFile(
    new URL(
      "../../migrations/20261116150312_shipped_log_payloads_failure_alert_registry.sql",
      import.meta.url,
    ),
  );
  const tokens = (sql: string) =>
    new Set(
      [
        ...sql.slice(sql.indexOf("WITH registry(kind, token) AS (VALUES"))
          .matchAll(/\('(event|code)', '([^']+)'\)/g),
      ].map((m) => `${m[1]}:${m[2]}`),
    );
  const retained = tokens(current);
  assertEquals(retained.size >= 2974, true);
  for (const token of tokens(previous)) {
    assertEquals(retained.has(token), true, token);
  }
});
