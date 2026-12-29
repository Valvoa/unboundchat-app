// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assert, assertEquals, assertRejects } from "@std/assert";

const OWNER = "11111111-1111-4111-8111-111111111111";
const OTHER = "22222222-2222-4222-8222-222222222222";
const REQUEST = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";

const migrationUrl = new URL(
  "../../migrations/20260731100000_sync_version_idempotency.sql",
  import.meta.url,
);

async function migrationSql(): Promise<string> {
  return await Deno.readTextFile(migrationUrl);
}

async function migratedDatabase(): Promise<PGlite> {
  const db = new PGlite();
  await db.waitReady;
  await db.exec(`
    CREATE ROLE anon;
    CREATE ROLE authenticated;
    CREATE SCHEMA auth;
    GRANT USAGE ON SCHEMA auth TO authenticated;

    CREATE FUNCTION auth.uid() RETURNS UUID LANGUAGE sql STABLE AS $$
      SELECT NULLIF(current_setting('request.jwt.claim.sub', TRUE), '')::UUID
    $$;

    CREATE TABLE public.user_sync_profiles (
      id UUID PRIMARY KEY,
      sync_version INTEGER NOT NULL DEFAULT 0,
      updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
    );

    ALTER TABLE public.user_sync_profiles ENABLE ROW LEVEL SECURITY;
    GRANT SELECT, UPDATE ON public.user_sync_profiles TO authenticated;
    CREATE POLICY user_sync_profiles_select_own
      ON public.user_sync_profiles
      FOR SELECT TO authenticated
      USING (id = auth.uid());
    CREATE POLICY user_sync_profiles_update_own
      ON public.user_sync_profiles
      FOR UPDATE TO authenticated
      USING (id = auth.uid())
      WITH CHECK (id = auth.uid());

    INSERT INTO public.user_sync_profiles(id) VALUES
      ('${OWNER}'),
      ('${OTHER}');

    CREATE FUNCTION public.increment_sync_version(p_user_id UUID)
    RETURNS VOID
    LANGUAGE plpgsql
    SECURITY INVOKER
    SET search_path = ''
    AS $$
    BEGIN
      IF p_user_id IS DISTINCT FROM auth.uid() THEN
        RAISE EXCEPTION 'Cannot increment another user''s sync version'
          USING ERRCODE = '42501';
      END IF;

      UPDATE public.user_sync_profiles
      SET sync_version = sync_version + 1,
          updated_at = pg_catalog.now()
      WHERE id = p_user_id;
    END;
    $$;

    REVOKE ALL ON FUNCTION public.increment_sync_version(UUID) FROM PUBLIC;
    GRANT EXECUTE ON FUNCTION public.increment_sync_version(UUID)
      TO authenticated;
  `);
  await db.exec(await migrationSql());
  await db.query(
    "SELECT set_config('request.jwt.claim.sub', $1, FALSE)",
    [OWNER],
  );
  await db.exec("SET ROLE authenticated");
  return db;
}

async function syncVersion(db: PGlite, userId: string): Promise<number> {
  const result = await db.query<{ sync_version: number }>(
    "SELECT sync_version FROM public.user_sync_profiles WHERE id = $1",
    [userId],
  );
  return result.rows[0].sync_version;
}

Deno.test("same request id increments sync_version exactly once", async () => {
  const db = await migratedDatabase();
  try {
    await db.query(
      "SELECT public.increment_sync_version($1, $2)",
      [OWNER, REQUEST],
    );
    await db.query(
      "SELECT public.increment_sync_version($1, $2)",
      [OWNER, REQUEST],
    );

    assertEquals(await syncVersion(db, OWNER), 1);
  } finally {
    await db.close();
  }
});

Deno.test("null request id preserves legacy non-idempotent behavior", async () => {
  const db = await migratedDatabase();
  try {
    await db.query(
      "SELECT public.increment_sync_version($1, NULL)",
      [OWNER],
    );
    await db.query(
      "SELECT public.increment_sync_version($1)",
      [OWNER],
    );

    assertEquals(await syncVersion(db, OWNER), 2);
  } finally {
    await db.close();
  }
});

Deno.test("cross-user request is forbidden with SQLSTATE 42501", async () => {
  const db = await migratedDatabase();
  try {
    const error = await assertRejects(() =>
      db.query(
        "SELECT public.increment_sync_version($1, $2)",
        [OTHER, REQUEST],
      )
    );
    assertEquals((error as { code?: string }).code, "42501");
    assertEquals(await syncVersion(db, OWNER), 0);
  } finally {
    await db.close();
  }
});

Deno.test("cleanup removes only the caller's expired ledger rows", async () => {
  const db = await migratedDatabase();
  try {
    await db.exec("RESET ROLE");
    await db.query(
      `INSERT INTO public.sync_version_increment_ledger(
         request_id, user_id, applied_at
       ) VALUES
         ($1, $2, now() - INTERVAL '31 days'),
         ($3, $4, now() - INTERVAL '31 days')`,
      [
        "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
        OWNER,
        "cccccccc-cccc-4ccc-8ccc-cccccccccccc",
        OTHER,
      ],
    );
    await db.exec("SET ROLE authenticated");

    await db.query(
      "SELECT public.increment_sync_version($1, $2)",
      [OWNER, REQUEST],
    );

    await db.exec("RESET ROLE");
    const rows = await db.query<{ request_id: string; user_id: string }>(
      `SELECT request_id, user_id
       FROM public.sync_version_increment_ledger
       ORDER BY request_id`,
    );
    assertEquals(rows.rows, [
      { request_id: REQUEST, user_id: OWNER },
      {
        request_id: "cccccccc-cccc-4ccc-8ccc-cccccccccccc",
        user_id: OTHER,
      },
    ]);
  } finally {
    await db.close();
  }
});

Deno.test("ledger RLS permits only owner-scoped access", async () => {
  const db = await migratedDatabase();
  try {
    await assertRejects(() =>
      db.query(
        `INSERT INTO public.sync_version_increment_ledger(request_id, user_id)
         VALUES ($1, $2)`,
        ["dddddddd-dddd-4ddd-8ddd-dddddddddddd", OTHER],
      )
    );

    await db.query(
      `INSERT INTO public.sync_version_increment_ledger(request_id, user_id)
       VALUES ($1, $2)`,
      ["eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee", OWNER],
    );
    const visible = await db.query<{ user_id: string }>(
      "SELECT user_id FROM public.sync_version_increment_ledger",
    );
    assertEquals(visible.rows, [{ user_id: OWNER }]);
    await db.query(
      "DELETE FROM public.sync_version_increment_ledger WHERE user_id = $1",
      [OTHER],
    );

    await db.exec("RESET ROLE");
    const result = await db.query<{ user_id: string }>(
      `SELECT user_id FROM public.sync_version_increment_ledger
       WHERE request_id = $1`,
      ["eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee"],
    );
    assertEquals(result.rows, [{ user_id: OWNER }]);
  } finally {
    await db.close();
  }
});

Deno.test("migration transaction pins grants and schema notification", async () => {
  const sql = await migrationSql();
  const begin = sql.indexOf("BEGIN;");
  const createLedger = sql.indexOf(
    "CREATE TABLE public.sync_version_increment_ledger",
  );
  const createFunction = sql.indexOf(
    "CREATE FUNCTION public.increment_sync_version(",
  );
  const grant = sql.indexOf(
    "GRANT EXECUTE ON FUNCTION public.increment_sync_version(UUID, UUID)",
  );
  const notify = sql.indexOf("NOTIFY pgrst, 'reload schema';");
  const commit = sql.lastIndexOf("COMMIT;");

  assert(begin >= 0);
  assert(createLedger > begin);
  assert(createFunction > createLedger);
  assert(grant > createFunction);
  assert(notify > grant);
  assert(commit > notify);
  assertEquals(sql.trimEnd().endsWith("COMMIT;"), true);
});
