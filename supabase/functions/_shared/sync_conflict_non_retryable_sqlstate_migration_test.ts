// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assert, assertEquals, assertRejects } from "@std/assert";
import {
  applyPGliteMigrationChain,
  createPGliteMigrationDatabase,
} from "./pglite_migration_test_helper.ts";

/// Regression cover for an endless retry: the sync revision guards once
/// reported a permanent client-data conflict as SQLSTATE 40001
/// (serialization_failure), which PostgREST's hasql-transaction layer treats as
/// "retry me". The conflict is deterministic, so the retry loop ran on inside
/// the backend after the HTTP clients were gone. These tests
/// pin the non-retryable SQLSTATE and the byte-identical message/detail that
/// shipped clients classify on.

const USER = "11111111-1111-4111-8111-111111111111";
const SESSION = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const SALT = "AAAAAAAAAAAAAAAAAAAAAA==";
const CIPHER = "AAAAAAAAAAAAAAAAAAAAAA==";
const NONCE = "AAAAAAAAAAAAAAAA";

const CONFLICT_SQLSTATE = "PT409";
const RETRYABLE_SQLSTATE = "40001";

const migrationsDir = new URL("../../migrations/", import.meta.url);
const migrationName = "20260922100000_sync_conflict_non_retryable_sqlstate.sql";

/// The functions this migration re-codes. Nothing else may keep a 40001 that
/// a client can reach by sending a stale base revision.
const RECODED_FUNCTIONS = [
  "public.sync_apply_mutable_row_invariants",
  "public.sync_enforce_create_base_revision",
  "public.guard_sync_profile_ciphertext_format",
];

/// The one 40001 that must survive inside a re-coded function: a rewrap is in
/// flight, so the write really does become valid on a later attempt.
const TRANSIENT_RAISE = "MESSAGE = 'SYNC_CIPHERTEXT_MIGRATION_IN_PROGRESS'";

const SUPABASE_PLATFORM_SHIM = `
  CREATE ROLE anon;
  CREATE ROLE authenticated;
  CREATE ROLE service_role;
  CREATE ROLE authenticator;
  CREATE ROLE supabase_admin;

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

interface RaisedError {
  code?: string;
  message: string;
  detail?: string;
}

/// The write-format guards refuse a row from a session that never registered a
/// ciphertext capability, so a realistic client session is part of the fixture.
async function session(db: PGlite): Promise<void> {
  await db.exec("RESET ROLE");
  await db.query(
    "INSERT INTO auth.sessions(id, user_id) VALUES ($1, $2) " +
      "ON CONFLICT DO NOTHING",
    [SESSION, USER],
  );
  await db.query("SELECT set_config('request.jwt.claim.sub', $1, FALSE)", [
    USER,
  ]);
  await db.query(
    "SELECT set_config('request.jwt.claim.role', 'authenticated', FALSE)",
  );
  await db.query("SELECT set_config('request.jwt.claims', $1, FALSE)", [
    JSON.stringify({ sub: USER, role: "authenticated", session_id: SESSION }),
  ]);
  await db.exec("SET ROLE authenticated");
}

async function migratedDatabase(): Promise<PGlite> {
  const db = await createPGliteMigrationDatabase(SUPABASE_PLATFORM_SHIM);
  await applyPGliteMigrationChain(db);
  await db.query("INSERT INTO auth.users(id) VALUES ($1)", [USER]);
  await db.query(
    `INSERT INTO public.user_subscriptions (
      user_id, revenuecat_app_user_id, plan_id, is_pro,
      subscription_started_at, subscription_expires_at, current_store, status,
      auto_renew_enabled, billing_source, billing_verified_at,
      revenuecat_product_id, revenuecat_entitlement_id, revenuecat_environment,
      revenuecat_observed_at_ms
    ) VALUES ($1::uuid, $1::text, 'pro_monthly', TRUE, now() - INTERVAL '1 day',
      now() + INTERVAL '30 days', 'play_store', 'active', TRUE,
      'revenuecat', now(), 'pro_subscription:monthly-plan', 'UnboundChat Pro',
      'production', 1)`,
    [USER],
  );
  await session(db);
  await db.query(
    "SELECT * FROM public.initialize_own_sync_encryption_v3($1, 0, $2, $3, $4)",
    [USER, SALT, CIPHER, NONCE],
  );
  return db;
}

async function seedConversation(db: PGlite, syncId: string): Promise<void> {
  await db.query(
    `INSERT INTO public.sync_conversations
       (user_id, sync_id, encrypted_data, nonce, base_revision)
     VALUES ($1, $2, $3, $4, -1)`,
    [USER, syncId, CIPHER, NONCE],
  );
}

async function raised(
  db: PGlite,
  sql: string,
  params: unknown[],
): Promise<RaisedError> {
  return await assertRejects(
    () => db.query(sql, params),
  ) as unknown as RaisedError;
}

/// Rollout switches are deliberately unreachable from `authenticated`.
async function asOperator(db: PGlite, sql: string): Promise<void> {
  await db.exec("RESET ROLE");
  await db.exec(sql);
  await db.exec("SET ROLE authenticated");
}

async function rollout(
  db: PGlite,
  column: string,
  enabled: boolean,
): Promise<void> {
  await asOperator(
    db,
    `UPDATE public.sync_revision_rollout_config SET ${column} = ${
      enabled ? "TRUE" : "FALSE"
    } WHERE singleton = TRUE`,
  );
}

async function functionDefinition(db: PGlite, name: string): Promise<string> {
  const result = await db.query<{ definition: string }>(
    "SELECT pg_get_functiondef($1::regproc) AS definition",
    [name],
  );
  return result.rows[0].definition;
}

Deno.test("conversation preferences require -1 on create and an acknowledged base on update", async () => {
  const db = await migratedDatabase();
  const upsert = `INSERT INTO public.sync_conversation_preferences
    (user_id, sync_id, encrypted_data, nonce, revision, base_revision)
    VALUES ($1, $2, $3, $4, $5, $6)
    ON CONFLICT (user_id, sync_id) DO UPDATE SET
      encrypted_data = EXCLUDED.encrypted_data, nonce = EXCLUDED.nonce,
      revision = EXCLUDED.revision, base_revision = EXCLUDED.base_revision
    RETURNING revision`;
  try {
    // Exercise the production table and its installed triggers, including
    // AFTER INSERT: ON CONFLICT must distinguish creates from updates.
    const rejected = await raised(db, upsert, [
      USER,
      "preference-1",
      CIPHER,
      NONCE,
      1,
      0,
    ]);
    assertEquals(rejected.code, CONFLICT_SQLSTATE);
    assertEquals(rejected.message, "SYNC_REVISION_CONFLICT");
    assertEquals(
      rejected.detail,
      "table=sync_conversation_preferences create_base_revision=0",
    );
    assertEquals(
      (await db.query("SELECT * FROM public.sync_conversation_preferences"))
        .rows,
      [],
    );
    const created = await db.query<{ revision: number }>(upsert, [
      USER,
      "preference-1",
      CIPHER,
      NONCE,
      1,
      -1,
    ]);
    assertEquals(created.rows, [{ revision: 1 }]);
    const updated = await db.query<{ revision: number }>(upsert, [
      USER,
      "preference-1",
      CIPHER,
      NONCE,
      2,
      1,
    ]);
    assertEquals(updated.rows, [{ revision: 2 }]);
    const stale = await raised(db, upsert, [
      USER,
      "preference-1",
      CIPHER,
      NONCE,
      2,
      1,
    ]);
    assertEquals(stale.code, CONFLICT_SQLSTATE);
    assertEquals(stale.message, "SYNC_REVISION_CONFLICT");
    assertEquals(
      stale.detail,
      "table=sync_conversation_preferences stored_revision=2 base_revision=1",
    );
    assertEquals(
      (await db.query<{ revision: number }>(
        "SELECT revision FROM public.sync_conversation_preferences",
      )).rows,
      [{ revision: 2 }],
    );
  } finally {
    await db.close();
  }
});

Deno.test("a stale base revision is a non-retryable conflict", async () => {
  const db = await migratedDatabase();
  try {
    await seedConversation(db, "conversation-1");

    const stale = await raised(
      db,
      `UPDATE public.sync_conversations
          SET encrypted_data = $3, base_revision = 99
        WHERE user_id = $1 AND sync_id = $2`,
      [USER, "conversation-1", CIPHER],
    );
    assertEquals(stale.code, CONFLICT_SQLSTATE);
    assertEquals(stale.message, "SYNC_REVISION_CONFLICT");
    assertEquals(
      stale.detail,
      "table=sync_conversations stored_revision=1 base_revision=99",
    );

    // Under strict enforcement an absent base is the same permanent conflict.
    await rollout(db, "strict_mutable_base_revision_enabled", true);
    const strict = await raised(
      db,
      `UPDATE public.sync_conversations
          SET encrypted_data = $3, base_revision = NULL
        WHERE user_id = $1 AND sync_id = $2`,
      [USER, "conversation-1", CIPHER],
    );
    assertEquals(strict.code, CONFLICT_SQLSTATE);
    assertEquals(strict.message, "SYNC_REVISION_CONFLICT");
    assertEquals(
      strict.detail,
      "table=sync_conversations stored_revision=1 base_revision=NULL",
    );
    await rollout(db, "strict_mutable_base_revision_enabled", false);

    // With the legacy NULL gate closed the client must send a base revision,
    // and no retry can conjure one.
    await rollout(db, "legacy_null_base_revision_enabled", false);
    const missing = await raised(
      db,
      `UPDATE public.sync_conversations
          SET encrypted_data = $3, base_revision = NULL
        WHERE user_id = $1 AND sync_id = $2`,
      [USER, "conversation-1", CIPHER],
    );
    assertEquals(missing.code, CONFLICT_SQLSTATE);
    assertEquals(missing.message, "SYNC_BASE_REVISION_REQUIRED");
    assertEquals(missing.detail, "table=sync_conversations stored_revision=1");
    await rollout(db, "legacy_null_base_revision_enabled", true);

    // Resurrecting a tombstone cannot be retried into success either.
    await db.query(
      `UPDATE public.sync_conversations
          SET is_deleted = TRUE, base_revision = 1
        WHERE user_id = $1 AND sync_id = $2`,
      [USER, "conversation-1"],
    );
    const tombstone = await raised(
      db,
      `UPDATE public.sync_conversations
          SET is_deleted = FALSE, base_revision = 2
        WHERE user_id = $1 AND sync_id = $2`,
      [USER, "conversation-1"],
    );
    assertEquals(tombstone.code, CONFLICT_SQLSTATE);
    assertEquals(tombstone.message, "SYNC_TOMBSTONE_CONFLICT");
    assertEquals(
      tombstone.detail,
      "table=sync_conversations stored_revision=2",
    );

    // A create carrying a real base revision is the same class of mistake.
    const create = await raised(
      db,
      `INSERT INTO public.sync_conversations
         (user_id, sync_id, encrypted_data, nonce, base_revision)
       VALUES ($1, $2, $3, $4, 3)`,
      [USER, "conversation-2", CIPHER, NONCE],
    );
    assertEquals(create.code, CONFLICT_SQLSTATE);
    assertEquals(create.message, "SYNC_REVISION_CONFLICT");
    assertEquals(
      create.detail,
      "table=sync_conversations create_base_revision=3",
    );

    // The guards still let a correct write through.
    await db.query(
      `UPDATE public.sync_conversations
          SET is_deleted = TRUE, base_revision = 2
        WHERE user_id = $1 AND sync_id = $2`,
      [USER, "conversation-1"],
    );
    const stored = await db.query<{ revision: number }>(
      `SELECT revision FROM public.sync_conversations
        WHERE user_id = $1 AND sync_id = $2`,
      [USER, "conversation-1"],
    );
    assertEquals(stored.rows[0].revision, 3);
  } finally {
    await db.close();
  }
});

Deno.test(
  "no re-coded guard keeps a client-reachable serialization failure",
  async () => {
    const db = await migratedDatabase();
    try {
      for (const name of RECODED_FUNCTIONS) {
        const definition = await functionDefinition(db, name);
        const offending = definition
          .split("\n")
          .filter((line) => line.includes(RETRYABLE_SQLSTATE))
          .filter((line) => !line.includes(TRANSIENT_RAISE));
        assertEquals(
          offending,
          [],
          `${name} still raises ${RETRYABLE_SQLSTATE}:\n${
            offending.join("\n")
          }`,
        );
        assert(
          definition.includes(CONFLICT_SQLSTATE),
          `${name} does not raise ${CONFLICT_SQLSTATE}`,
        );
      }
    } finally {
      await db.close();
    }
  },
);

Deno.test("the migration re-codes only permanent conflicts", async () => {
  const sql = await Deno.readTextFile(new URL(migrationName, migrationsDir));
  const body = sql.split("\n").filter((line) =>
    !line.trimStart().startsWith("--")
  );

  const retained = body.filter((line) =>
    line.includes(`ERRCODE = '${RETRYABLE_SQLSTATE}'`)
  );
  assertEquals(
    retained.length,
    1,
    `expected exactly the transient rewrap raise to keep ` +
      `${RETRYABLE_SQLSTATE}, found:\n${retained.join("\n")}`,
  );
  assert(
    retained[0].includes(TRANSIENT_RAISE),
    `the retained ${RETRYABLE_SQLSTATE} is not the transient rewrap raise: ${
      retained[0]
    }`,
  );

  // Every conflict the client can provoke keeps its wire-visible text: shipped
  // builds classify on the message, not the SQLSTATE.
  for (
    const message of [
      "SYNC_REVISION_CONFLICT",
      "SYNC_BASE_REVISION_REQUIRED",
      "SYNC_TOMBSTONE_CONFLICT",
      "SYNC_PROFILE_REVISION_CONFLICT",
    ]
  ) {
    assert(
      sql.includes(`MESSAGE = '${message}'`),
      `${message} must survive the re-code verbatim`,
    );
  }
});
