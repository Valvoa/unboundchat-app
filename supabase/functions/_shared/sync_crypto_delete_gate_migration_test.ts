// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assertEquals } from "@std/assert";
import {
  applyPGliteMigrationChain,
  createPGliteMigrationDatabase,
} from "./pglite_migration_test_helper.ts";

const USER = "11111111-1111-4111-8111-111111111111";
const OLD_SESSION = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const NEW_SESSION = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
const migrationUrl = new URL(
  "../../migrations/20260927120000_sync_crypto_delete_gate.sql",
  import.meta.url,
);

const PLATFORM = `
  CREATE ROLE anon;
  CREATE ROLE authenticated;
  CREATE ROLE service_role;
  CREATE ROLE authenticator;
  CREATE ROLE supabase_admin;
  ALTER DEFAULT PRIVILEGES IN SCHEMA public
    GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO authenticated;
  CREATE SCHEMA auth;
  CREATE SCHEMA IF NOT EXISTS extensions;
  CREATE SCHEMA storage;
  CREATE SCHEMA graphql_public;
  GRANT USAGE ON SCHEMA auth TO authenticated;
  GRANT USAGE ON SCHEMA storage TO authenticated;
  CREATE TABLE auth.users (id UUID PRIMARY KEY, email TEXT,
    raw_user_meta_data JSONB DEFAULT '{}'::JSONB,
    created_at TIMESTAMPTZ DEFAULT now());
  CREATE TABLE auth.sessions (id UUID PRIMARY KEY,
    user_id UUID NOT NULL REFERENCES auth.users(id));
  CREATE FUNCTION auth.uid() RETURNS UUID LANGUAGE sql STABLE AS $$
    SELECT NULLIF(current_setting('request.jwt.claim.sub', TRUE), '')::UUID
  $$;
  CREATE FUNCTION auth.role() RETURNS TEXT LANGUAGE sql STABLE AS $$
    SELECT NULLIF(current_setting('request.jwt.claim.role', TRUE), '')
  $$;
  CREATE FUNCTION auth.jwt() RETURNS JSONB LANGUAGE sql STABLE AS $$
    SELECT COALESCE(NULLIF(current_setting('request.jwt.claims', TRUE), '')::JSONB,
      '{}'::JSONB)
  $$;
  CREATE TABLE storage.objects (id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    bucket_id TEXT, name TEXT, owner UUID,
    created_at TIMESTAMPTZ DEFAULT now());
  ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;
  GRANT SELECT, DELETE ON storage.objects TO authenticated;
  CREATE TABLE storage.buckets (id TEXT PRIMARY KEY, name TEXT);
  CREATE FUNCTION storage.foldername(name TEXT) RETURNS TEXT[]
  LANGUAGE sql IMMUTABLE AS $$ SELECT string_to_array(name, '/') $$;
`;

async function asOperator(db: PGlite, sql: string): Promise<void> {
  await db.exec("RESET ROLE");
  await db.exec(sql);
  await db.exec("SET ROLE authenticated");
}

async function session(db: PGlite, id: string): Promise<void> {
  await db.exec("RESET ROLE");
  await db.query(
    "INSERT INTO auth.sessions(id, user_id) VALUES ($1, $2) ON CONFLICT DO NOTHING",
    [id, USER],
  );
  await db.query("SELECT set_config('request.jwt.claim.sub', $1, FALSE)", [
    USER,
  ]);
  await db.query(
    "SELECT set_config('request.jwt.claim.role', 'authenticated', FALSE)",
  );
  await db.query("SELECT set_config('request.jwt.claims', $1, FALSE)", [
    JSON.stringify({ sub: USER, role: "authenticated", session_id: id }),
  ]);
  await db.exec("SET ROLE authenticated");
}

async function seed(db: PGlite, ciphertext = "ciphertext"): Promise<void> {
  await asOperator(
    db,
    `
    INSERT INTO public.sync_folders(user_id, sync_id, encrypted_data, nonce)
      VALUES ('${USER}', 'folder', '${ciphertext}', 'nonce')
      ON CONFLICT (user_id, sync_id) DO NOTHING;
    INSERT INTO public.sync_agent_runs
      (user_id, sync_id, encrypted_data, nonce, change_seq)
      VALUES ('${USER}', 'run', '${ciphertext}', 'nonce', 1)
      ON CONFLICT (user_id, sync_id) DO NOTHING;
    INSERT INTO storage.objects(bucket_id, name)
      SELECT 'sync-attachments', '${USER}/attachment'
      WHERE NOT EXISTS (SELECT 1 FROM storage.objects
        WHERE name = '${USER}/attachment');
  `,
  );
  for (
    const table of [
      "sync_agent_skills",
      "sync_conversation_preferences",
      "sync_agent_skill_files",
      "sync_tasks",
      "sync_workspace_files",
    ]
  ) {
    await asOperator(
      db,
      `INSERT INTO public.${table}
      (user_id, sync_id, encrypted_data, nonce, change_seq${
        table === "sync_agent_skill_files" ? ", skill_sync_id" : ""
      })
      VALUES ('${USER}', 'runtime', '${ciphertext}', 'nonce', 1${
        table === "sync_agent_skill_files" ? ", 'parent'" : ""
      })
      ON CONFLICT (user_id, sync_id) DO NOTHING`,
    );
  }
}

async function deleteCounts(db: PGlite): Promise<number[]> {
  const folder = await db.query(
    "DELETE FROM public.sync_folders WHERE sync_id = 'folder'",
  );
  const run = await db.query(
    "DELETE FROM public.sync_agent_runs WHERE sync_id = 'run'",
  );
  const object = await db.query(
    "DELETE FROM storage.objects WHERE bucket_id = 'sync-attachments' AND name = $1",
    [`${USER}/attachment`],
  );
  const runtime: number[] = [];
  for (
    const table of [
      "sync_agent_skills",
      "sync_conversation_preferences",
      "sync_agent_skill_files",
      "sync_tasks",
      "sync_workspace_files",
    ]
  ) {
    const deleted = await db.query(
      `DELETE FROM public.${table} WHERE sync_id = 'runtime'`,
    );
    runtime.push(deleted.affectedRows ?? 0);
  }
  return [
    folder.affectedRows ?? 0,
    run.affectedRows ?? 0,
    object.affectedRows ?? 0,
    ...runtime,
  ];
}

Deno.test("sync row and attachment DELETE follow the crypto write epoch", async () => {
  const db = await createPGliteMigrationDatabase(PLATFORM);
  try {
    await applyPGliteMigrationChain(db);
    // The full chain must leave exactly one gated DELETE policy per target.
    const policies = await db.query<{ tablename: string; qual: string }>(`
      SELECT tablename, qual FROM pg_policies
      WHERE cmd = 'DELETE' AND (
        (schemaname = 'public' AND tablename IN (
          'sync_folders', 'sync_conversations', 'sync_messages',
          'sync_tool_data', 'sync_agent_memories', 'sync_attachments',
          'sync_agent_runs', 'sync_conversation_preferences', 'sync_agent_skills', 'sync_agent_skill_files', 'sync_tasks', 'sync_workspace_files'))
        OR (schemaname = 'storage' AND tablename = 'objects'
          AND policyname = 'Users can delete own sync attachments'))
      ORDER BY schemaname, tablename`);
    assertEquals(policies.rows.length, 13);
    assertEquals(policies.rows.map((policy) => policy.tablename), [
      "sync_agent_memories",
      "sync_agent_runs",
      "sync_agent_skill_files",
      "sync_agent_skills",
      "sync_attachments",
      "sync_conversation_preferences",
      "sync_conversations",
      "sync_folders",
      "sync_messages",
      "sync_tasks",
      "sync_tool_data",
      "sync_workspace_files",
      "objects",
    ]);
    for (const policy of policies.rows) {
      assertEquals(
        policy.qual.includes("is_sync_write_format_compatible"),
        true,
        `${policy.tablename} DELETE must check the crypto epoch`,
      );
    }
    await db.exec(await Deno.readTextFile(migrationUrl));
    await db.query("INSERT INTO auth.users(id) VALUES ($1)", [USER]);
    await db.query(
      `INSERT INTO public.user_subscriptions (
      user_id, revenuecat_app_user_id, plan_id, is_pro,
      subscription_started_at, subscription_expires_at, current_store, status,
      auto_renew_enabled, billing_source, billing_verified_at,
      revenuecat_product_id, revenuecat_entitlement_id, revenuecat_environment,
      revenuecat_observed_at_ms
    ) VALUES ($1::uuid, $1::text, 'pro_monthly', TRUE,
      now() - INTERVAL '1 day', now() + INTERVAL '30 days', 'play_store',
      'active', TRUE, 'revenuecat', now(), 'pro_subscription:monthly-plan',
      'UnboundChat Pro', 'production', 1)`,
      [USER],
    );
    await session(db, OLD_SESSION);
    await db.query(
      "SELECT * FROM public.initialize_own_sync_encryption_v3($1, 0, $2, $3, $4)",
      [
        USER,
        "AAAAAAAAAAAAAAAAAAAAAA==",
        "AAAAAAAAAAAAAAAAAAAAAA==",
        "AAAAAAAAAAAAAAAA",
      ],
    );

    await seed(db);
    assertEquals(
      await deleteCounts(db),
      [1, 1, 1, 1, 1, 1, 1, 1],
      "switch off keeps old deletes",
    );

    await seed(db);
    await asOperator(
      db,
      `UPDATE public.sync_encryption_rollout_config
      SET argon2id_sync_writes_enabled = TRUE`,
    );
    assertEquals(
      await deleteCounts(db),
      [0, 0, 0, 0, 0, 0, 0, 0],
      "v1 must stop deleting when v2 writes start",
    );

    await asOperator(
      db,
      `INSERT INTO public.sync_account_ciphertext_epochs
      (user_id, ciphertext_version, migration_state, migration_session_id,
       migration_started_at)
      VALUES ('${USER}', 1, 'migrating', '${NEW_SESSION}', now())`,
    );
    assertEquals(
      await deleteCounts(db),
      [0, 0, 0, 0, 0, 0, 0, 0],
      "old session cannot delete a frozen account",
    );

    await session(db, NEW_SESSION);
    await asOperator(
      db,
      `INSERT INTO public.sync_session_ciphertext_capabilities
      (session_id, user_id, max_format_version)
      VALUES ('${NEW_SESSION}', '${USER}', 2)`,
    );
    assertEquals(
      await deleteCounts(db),
      [1, 1, 1, 1, 1, 1, 1, 1],
      "migration session can delete",
    );

    await seed(db, "v2:ciphertext");
    await asOperator(
      db,
      `UPDATE public.sync_account_ciphertext_epochs
      SET ciphertext_version = 2, migration_state = 'stable',
          migration_session_id = NULL, migration_started_at = NULL
      WHERE user_id = '${USER}'`,
    );
    await session(db, OLD_SESSION);
    assertEquals(
      await deleteCounts(db),
      [0, 0, 0, 0, 0, 0, 0, 0],
      "v1 cannot delete v2 rows",
    );
    await session(db, NEW_SESSION);
    assertEquals(
      await deleteCounts(db),
      [1, 1, 1, 1, 1, 1, 1, 1],
      "v2 can delete v2 rows",
    );

    await seed(db, "v2:ciphertext");
    await asOperator(
      db,
      `UPDATE public.user_subscriptions SET is_pro = FALSE, status = 'expired',
       subscription_expires_at = now() - INTERVAL '30 days'
       WHERE user_id = '${USER}'`,
    );
    assertEquals(
      await deleteCounts(db),
      [1, 1, 1, 1, 1, 1, 1, 1],
      "expired subscriber keeps cleanup access",
    );

    await seed(db, "v2:ciphertext");
    await asOperator(
      db,
      `
      UPDATE public.sync_revision_rollout_config
        SET legacy_null_base_revision_enabled = FALSE;
      UPDATE public.sync_encryption_rollout_config
        SET aad_sync_writes_enabled = TRUE;`,
    );
    assertEquals(
      await deleteCounts(db),
      [0, 0, 0, 0, 0, 0, 0, 0],
      "v2 must stop deleting when v3 writes start",
    );
    await asOperator(
      db,
      `
      UPDATE public.sync_session_ciphertext_capabilities
        SET max_format_version = 3 WHERE session_id = '${NEW_SESSION}';
      UPDATE public.sync_account_ciphertext_epochs
        SET migration_state = 'migrating',
            migration_session_id = '${NEW_SESSION}',
            migration_started_at = now()
        WHERE user_id = '${USER}';`,
    );
    assertEquals(
      await deleteCounts(db),
      [1, 1, 1, 1, 1, 1, 1, 1],
      "v3 migration session can delete",
    );
  } finally {
    await db.close();
  }
});
