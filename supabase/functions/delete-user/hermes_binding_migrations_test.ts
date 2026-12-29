// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assertEquals, assertRejects } from "@std/assert";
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
const otherSession = "44444444-4444-4444-8444-444444444444";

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

Deno.test("binding migration registry is owner scoped with live-session admission", async () => {
  const db = await migratedDatabase();
  try {
    await db.exec(
      `INSERT INTO auth.users(id) VALUES ('${target}'), ('${other}');
      INSERT INTO auth.sessions(id,user_id) VALUES ('${lease}', '${target}');
      GRANT USAGE ON SCHEMA auth TO authenticated;
      SET request.jwt.claim.sub = '${target}';
      SET request.jwt.claim.role = 'authenticated';
      SET request.jwt.claims = '{"session_id":"${lease}"}';
      SET ROLE authenticated;
      INSERT INTO public.hermes_binding_migrations(user_id,legacy_binding_id,encrypted_binding_id)
      VALUES ('${target}', 'gw-legacy-agent', 'gw-encrypted-agent');`,
    );
    const result = await db.query(
      "SELECT legacy_binding_id FROM public.hermes_binding_migrations",
    );
    assertEquals(result.rows, [{ legacy_binding_id: "gw-legacy-agent" }]);
  } finally {
    await db.close();
  }
});

Deno.test("registry rejects forged ownership, revoked sessions and destructive client writes", async () => {
  const db = await migratedDatabase();
  try {
    await db.exec(
      `INSERT INTO auth.users(id) VALUES ('${target}'), ('${other}');
      INSERT INTO auth.sessions(id,user_id) VALUES ('${lease}', '${target}');
      GRANT USAGE ON SCHEMA auth TO authenticated;
      SET request.jwt.claim.sub = '${target}';
      SET request.jwt.claim.role = 'authenticated';
      SET request.jwt.claims = '{"session_id":"${lease}"}';
      SET ROLE authenticated;
      INSERT INTO public.hermes_binding_migrations(user_id,legacy_binding_id,encrypted_binding_id)
      VALUES ('${target}', 'gw-source', 'gw-encrypted');`,
    );
    await assertRejects(() =>
      db.exec(`
      INSERT INTO public.hermes_binding_migrations(user_id,legacy_binding_id,encrypted_binding_id)
      VALUES ('${other}', 'gw-forged', 'gw-encrypted');`)
    );
    await assertRejects(() =>
      db.exec(
        `UPDATE public.hermes_binding_migrations SET user_id='${other}', revision=2`,
      )
    );
    await assertRejects(() =>
      db.exec("DELETE FROM public.hermes_binding_migrations")
    );
    await assertRejects(() =>
      db.exec("UPDATE public.hermes_binding_migrations SET state='retracted'")
    );
    await db.exec(
      "UPDATE public.hermes_binding_migrations SET state='retracted', revision=2",
    );
    await db.exec(
      `INSERT INTO public.hermes_binding_migrations(user_id,legacy_binding_id,encrypted_binding_id)
      VALUES ('${target}', 'gw-source', 'gw-encrypted') ON CONFLICT (user_id,legacy_binding_id) DO NOTHING`,
    );
    assertEquals(
      (await db.query(
        "SELECT state,revision::int FROM public.hermes_binding_migrations",
      )).rows,
      [{ state: "retracted", revision: 2 }],
    );
    await db.exec(`RESET ROLE;
      INSERT INTO auth.sessions(id,user_id) VALUES ('${otherSession}', '${other}');
      SET request.jwt.claim.sub='${other}';
      SET request.jwt.claims='{"session_id":"${otherSession}"}';
      SET ROLE authenticated;`);
    assertEquals(
      (await db.query("SELECT * FROM public.hermes_binding_migrations")).rows,
      [],
    );
    assertEquals(
      (await db.query(`UPDATE public.hermes_binding_migrations
      SET state='active', revision=3 WHERE user_id='${target}' RETURNING user_id`))
        .rows,
      [],
    );
    // Even the owner cannot read/write with a revoked or mismatched session.
    await db.exec(`RESET ROLE; SET request.jwt.claim.sub='${target}';
      SET request.jwt.claims='{"session_id":"${lease}"}';
      DELETE FROM auth.sessions WHERE id='${lease}'; SET ROLE authenticated;`);
    assertEquals(
      (await db.query("SELECT * FROM public.hermes_binding_migrations")).rows,
      [],
    );
    await assertRejects(() =>
      db.exec(
        `INSERT INTO public.hermes_binding_migrations(user_id,legacy_binding_id,encrypted_binding_id)
      VALUES ('${target}', 'gw-source-2', 'gw-encrypted')`,
      )
    );
  } finally {
    await db.close();
  }
});

Deno.test("deletion scheduler's shared sweep counts and removes only the retiring owner's registry", async () => {
  const db = await migratedDatabase();
  try {
    await db.exec(
      `INSERT INTO auth.users(id) VALUES ('${target}'), ('${other}');
      INSERT INTO public.hermes_binding_migrations(user_id,legacy_binding_id,encrypted_binding_id)
      VALUES ('${target}', 'gw-source', 'gw-encrypted'), ('${other}', 'gw-source', 'gw-encrypted');`,
    );
    const created = await db.query<{ operation_id: string }>(
      `
      SELECT operation_id FROM public.begin_account_deletion(
        $1, $2, 'self', $1, 'required', 'https://relay.example.test', 'baseline-v1')`,
      [target, "a".repeat(64)],
    );
    const operation = created.rows[0].operation_id;
    await db.query(
      `UPDATE public.account_deletion_receipts
      SET status='relational', lease_token=$2, lease_expires_at=now()+interval '2 minutes'
      WHERE operation_id=$1`,
      [operation, lease],
    );
    const before = await db.query<{ residuals: Record<string, number> }>(
      "SELECT public.account_deletion_relational_residuals($1) AS residuals",
      [operation],
    );
    assertEquals(before.rows[0].residuals.hermes_binding_migrations, 1);
    await assertRejects(() =>
      db.exec(
        `INSERT INTO public.hermes_binding_migrations(user_id,legacy_binding_id,encrypted_binding_id)
      VALUES ('${target}', 'gw-source-2', 'gw-encrypted')`,
      )
    );
    const swept = await db.query<
      {
        result: {
          deleted: Record<string, number>;
          residuals: Record<string, number>;
        };
      }
    >(
      "SELECT public.delete_account_relational_data($1,$2) AS result",
      [operation, lease],
    );
    assertEquals(swept.rows[0].result.deleted.hermes_binding_migrations, 1);
    assertEquals(swept.rows[0].result.residuals.hermes_binding_migrations, 0);
    const after = await db.query<{ residuals: Record<string, number> }>(
      "SELECT public.account_deletion_relational_residuals($1) AS residuals",
      [operation],
    );
    assertEquals(after.rows[0].residuals.hermes_binding_migrations, 0);
    assertEquals(
      (await db.query("SELECT user_id FROM public.hermes_binding_migrations"))
        .rows,
      [{ user_id: other }],
    );
  } finally {
    await db.close();
  }
});
