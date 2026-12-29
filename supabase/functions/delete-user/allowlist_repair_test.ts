// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assertEquals } from "@std/assert";
import {
  applyPGliteMigrationChain,
  createPGliteMigrationDatabase,
} from "../_shared/pglite_migration_test_helper.ts";

// Only Supabase platform objects belong here. Every public table must come
// from the real migrations so this test sees future user-owned tables.
const platform = `
  CREATE ROLE anon;
  CREATE ROLE authenticated;
  CREATE ROLE service_role;
  CREATE ROLE authenticator;
  CREATE ROLE supabase_admin;
  CREATE SCHEMA auth;
  CREATE SCHEMA IF NOT EXISTS extensions;
  CREATE SCHEMA storage;
  CREATE SCHEMA graphql_public;
  CREATE TABLE auth.users (
    id UUID PRIMARY KEY, email TEXT,
    raw_user_meta_data JSONB DEFAULT '{}'::JSONB,
    created_at TIMESTAMPTZ DEFAULT now()
  );
  CREATE TABLE auth.sessions (
    id UUID PRIMARY KEY, user_id UUID REFERENCES auth.users,
    created_at TIMESTAMPTZ DEFAULT now(), updated_at TIMESTAMPTZ DEFAULT now(),
    not_after TIMESTAMPTZ, user_agent TEXT
  );
  CREATE TABLE auth.refresh_tokens (
    session_id UUID REFERENCES auth.sessions ON DELETE CASCADE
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
    bucket_id TEXT, name TEXT, owner UUID,
    created_at TIMESTAMPTZ DEFAULT now()
  );
  CREATE TABLE storage.buckets (id TEXT PRIMARY KEY, name TEXT);
  CREATE FUNCTION storage.foldername(name TEXT) RETURNS TEXT[]
  LANGUAGE sql IMMUTABLE AS $$ SELECT string_to_array(name, '/') $$;
`;

const target = "11111111-1111-4111-8111-111111111111";
const other = "22222222-2222-4222-8222-222222222222";
const lease = "33333333-3333-4333-8333-333333333333";

async function migratedDatabase(): Promise<PGlite> {
  const db = await createPGliteMigrationDatabase(platform);
  try {
    await applyPGliteMigrationChain(db);
    await db.query(
      "SELECT set_config('request.jwt.claim.role', 'service_role', FALSE)",
    );
    return db;
  } catch (error) {
    await db.close();
    throw error;
  }
}

Deno.test("full migration catalog allows every user-owned public table", async () => {
  const db = await migratedDatabase();
  try {
    const tables = await db.query<{ table_name: string }>(`
      SELECT table_name FROM information_schema.columns
      WHERE table_schema = 'public' AND column_name = 'user_id'
        AND table_name IN (
          'sync_version_increment_ledger',
          'sync_subscription_refresh_allowances',
          'user_ssh_authority'
        )
      ORDER BY table_name
    `);
    assertEquals(tables.rows.map((row) => row.table_name), [
      "sync_subscription_refresh_allowances",
      "sync_version_increment_ledger",
      "user_ssh_authority",
    ]);
    await db.query("SELECT public.assert_account_deletion_catalog_allowlist()");
  } finally {
    await db.close();
  }
});

Deno.test("relational deletion clears new tables and counts residuals", async () => {
  const db = await migratedDatabase();
  try {
    await db.query("INSERT INTO auth.users(id) VALUES ($1), ($2)", [
      target,
      other,
    ]);
    await db.query(
      `
      INSERT INTO public.sync_version_increment_ledger(request_id, user_id)
      VALUES ('44444444-4444-4444-8444-444444444444', $1),
             ('55555555-5555-4555-8555-555555555555', $2)
    `,
      [target, other],
    );
    await db.query(
      `
      INSERT INTO public.sync_subscription_refresh_allowances(
        user_id, window_started_at, attempt_count
      ) VALUES ($1, now(), 1), ($2, now(), 1)
    `,
      [target, other],
    );
    await db.query(
      `INSERT INTO public.user_ssh_authority(
         user_id, reset_generation, revision, ciphertext, nonce
       ) VALUES ($1, 0, 1, 'cipher-a', 'nonce-a'),
                ($2, 0, 1, 'cipher-b', 'nonce-b')`,
      [target, other],
    );
    const created = await db.query<{ operation_id: string }>(
      `
      SELECT operation_id FROM public.begin_account_deletion(
        $1, $2, 'self', $1, 'required',
        'https://relay.example.test', 'baseline-v1'
      )
    `,
      [target, "a".repeat(64)],
    );
    const operation = created.rows[0].operation_id;
    await db.query(
      `
      UPDATE public.account_deletion_receipts
      SET status = 'relational', lease_token = $2,
          lease_expires_at = now() + INTERVAL '2 minutes'
      WHERE operation_id = $1
    `,
      [operation, lease],
    );
    const before = await db.query<{
      residuals: Record<string, number>;
    }>(
      "SELECT public.account_deletion_relational_residuals($1) AS residuals",
      [operation],
    );
    assertEquals(before.rows[0].residuals.sync_version_increment_ledger, 1);
    assertEquals(
      before.rows[0].residuals.sync_subscription_refresh_allowances,
      1,
    );
    assertEquals(before.rows[0].residuals.user_ssh_authority, 1);
    const swept = await db.query<{
      result: {
        complete: boolean;
        deleted: Record<string, number>;
        residuals: Record<string, number>;
      };
    }>(
      "SELECT public.delete_account_relational_data($1, $2) AS result",
      [operation, lease],
    );
    assertEquals(swept.rows[0].result.complete, true);
    for (
      const table of [
        "sync_version_increment_ledger",
        "sync_subscription_refresh_allowances",
        "user_ssh_authority",
      ]
    ) {
      assertEquals(swept.rows[0].result.deleted[table], 1, table);
      assertEquals(swept.rows[0].result.residuals[table], 0, table);
    }
    const after = await db.query<{
      residuals: Record<string, number>;
    }>(
      "SELECT public.account_deletion_relational_residuals($1) AS residuals",
      [operation],
    );
    assertEquals(after.rows[0].residuals.sync_version_increment_ledger, 0);
    assertEquals(
      after.rows[0].residuals.sync_subscription_refresh_allowances,
      0,
    );
    assertEquals(after.rows[0].residuals.user_ssh_authority, 0);
    const rows = await db.query<
      { ledger: number; allowance: number; ssh: number }
    >(
      `
      SELECT
        (SELECT count(*)::INTEGER FROM public.sync_version_increment_ledger
         WHERE user_id = $1) AS ledger,
        (SELECT count(*)::INTEGER
         FROM public.sync_subscription_refresh_allowances
         WHERE user_id = $1) AS allowance,
        (SELECT count(*)::INTEGER FROM public.user_ssh_authority
         WHERE user_id = $1) AS ssh
    `,
      [target],
    );
    assertEquals(rows.rows, [{ ledger: 0, allowance: 0, ssh: 0 }]);
    const retained = await db.query<
      { ledger: number; allowance: number; ssh: number }
    >(
      `
      SELECT
        (SELECT count(*)::INTEGER FROM public.sync_version_increment_ledger
         WHERE user_id = $1) AS ledger,
        (SELECT count(*)::INTEGER
         FROM public.sync_subscription_refresh_allowances
         WHERE user_id = $1) AS allowance,
        (SELECT count(*)::INTEGER FROM public.user_ssh_authority
         WHERE user_id = $1) AS ssh
    `,
      [other],
    );
    assertEquals(retained.rows, [{ ledger: 1, allowance: 1, ssh: 1 }]);
  } finally {
    await db.close();
  }
});
