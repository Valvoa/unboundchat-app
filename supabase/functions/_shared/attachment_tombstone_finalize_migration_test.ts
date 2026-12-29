// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assertEquals, assertRejects } from "@std/assert";

const OWNER = "11111111-1111-4111-8111-111111111111";
const OTHER = "22222222-2222-4222-8222-222222222222";

const migrationUrl = new URL(
  "../../migrations/20260723150000_attachment_tombstone_blob_finalize.sql",
  import.meta.url,
);

async function migratedDatabase(): Promise<PGlite> {
  const db = new PGlite();
  await db.waitReady;
  await db.exec(`
    CREATE ROLE anon;
    CREATE ROLE authenticated;
    CREATE SCHEMA auth;

    CREATE FUNCTION auth.uid() RETURNS UUID LANGUAGE sql STABLE AS $$
      SELECT NULLIF(current_setting('request.jwt.claim.sub', TRUE), '')::UUID
    $$;
    CREATE FUNCTION public.is_sync_profile_active(UUID)
    RETURNS BOOLEAN LANGUAGE sql STABLE AS $$
      SELECT current_setting('test.sync_profile_active', TRUE)
        IS DISTINCT FROM 'false'
    $$;
    CREATE FUNCTION public.is_sync_write_format_compatible(UUID)
    RETURNS BOOLEAN LANGUAGE sql STABLE AS $$
      SELECT current_setting('test.sync_write_format_compatible', TRUE)
        IS DISTINCT FROM 'false'
    $$;

    CREATE TABLE public.sync_attachments (
      user_id UUID NOT NULL,
      sync_id TEXT NOT NULL,
      encrypted_metadata TEXT NOT NULL,
      nonce TEXT NOT NULL,
      storage_path TEXT,
      revision INTEGER NOT NULL,
      base_revision INTEGER,
      is_deleted BOOLEAN NOT NULL,
      created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
      updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
      PRIMARY KEY (user_id, sync_id)
    );

    ALTER TABLE public.sync_attachments ENABLE ROW LEVEL SECURITY;
    GRANT SELECT, UPDATE ON public.sync_attachments TO authenticated;
    CREATE POLICY attachment_read ON public.sync_attachments
      FOR SELECT TO authenticated
      USING (user_id = auth.uid());
    CREATE POLICY attachment_update_denied ON public.sync_attachments
      FOR UPDATE TO authenticated
      USING (user_id = auth.uid())
      WITH CHECK (FALSE);

    CREATE FUNCTION public.test_sync_apply_mutable_row_invariants()
    RETURNS TRIGGER LANGUAGE plpgsql AS $$
    BEGIN
      IF current_setting('unboundchat.sync_ciphertext_rewrap', TRUE) = 'true'
      THEN
        NEW.revision := OLD.revision;
        NEW.base_revision := OLD.base_revision;
        NEW.created_at := OLD.created_at;
        NEW.updated_at := OLD.updated_at;
      ELSE
        NEW.revision := OLD.revision + 1;
        NEW.updated_at := now();
      END IF;
      RETURN NEW;
    END
    $$;
    CREATE TRIGGER sync_attachment_mutable_row_invariants
      BEFORE UPDATE ON public.sync_attachments
      FOR EACH ROW EXECUTE FUNCTION
        public.test_sync_apply_mutable_row_invariants();

    INSERT INTO public.sync_attachments (
      user_id, sync_id, encrypted_metadata, nonce, storage_path,
      revision, base_revision, is_deleted
    ) VALUES
      ('${OWNER}', 'deleted', 'ciphertext', 'nonce',
       '${OWNER}/deleted/file.bin', 7, NULL, TRUE),
      ('${OWNER}', 'active', 'ciphertext', 'nonce',
       '${OWNER}/active/file.bin', 3, NULL, FALSE),
      ('${OTHER}', 'other', 'ciphertext', 'nonce',
       '${OTHER}/other/file.bin', 5, NULL, TRUE);
  `);
  await db.exec(await Deno.readTextFile(migrationUrl));
  await db.query(
    "SELECT set_config('request.jwt.claim.sub', $1, FALSE)",
    [OWNER],
  );
  await db.exec("SET ROLE authenticated");
  return db;
}

Deno.test("owner cleanup bypasses subscription UPDATE RLS without changing revision", async () => {
  const db = await migratedDatabase();
  try {
    await assertRejects(() =>
      db.query(
        `UPDATE public.sync_attachments SET storage_path = NULL
         WHERE user_id = $1 AND sync_id = 'deleted'`,
        [OWNER],
      )
    );

    const result = await db.query<{ count: number }>(
      `SELECT public.finalize_own_attachment_blob_deletions($1::JSONB)
         AS count`,
      [[{
        sync_id: "deleted",
        revision: 7,
        storage_path: `${OWNER}/deleted/file.bin`,
      }]],
    );
    assertEquals(result.rows[0].count, 1);

    const row = await db.query<{
      storage_path: string | null;
      revision: number;
      encrypted_metadata: string;
      nonce: string;
    }>(
      `SELECT storage_path, revision, encrypted_metadata, nonce
       FROM public.sync_attachments
       WHERE user_id = $1 AND sync_id = 'deleted'`,
      [OWNER],
    );
    assertEquals(row.rows[0], {
      storage_path: null,
      revision: 7,
      encrypted_metadata: "ciphertext",
      nonce: "nonce",
    });
  } finally {
    await db.close();
  }
});

Deno.test("cleanup ignores active, changed, and other-owner rows", async () => {
  const db = await migratedDatabase();
  try {
    const result = await db.query<{ count: number }>(
      `SELECT public.finalize_own_attachment_blob_deletions($1::JSONB)
         AS count`,
      [[
        {
          sync_id: "active",
          revision: 3,
          storage_path: `${OWNER}/active/file.bin`,
        },
        {
          sync_id: "deleted",
          revision: 8,
          storage_path: `${OWNER}/deleted/file.bin`,
        },
        {
          sync_id: "other",
          revision: 5,
          storage_path: `${OWNER}/other/file.bin`,
        },
      ]],
    );
    assertEquals(result.rows[0].count, 0);
  } finally {
    await db.close();
  }
});

Deno.test("cleanup rejects duplicate or malformed requests", async () => {
  const db = await migratedDatabase();
  try {
    const item = {
      sync_id: "deleted",
      revision: 7,
      storage_path: `${OWNER}/deleted/file.bin`,
    };
    await assertRejects(() =>
      db.query(
        "SELECT public.finalize_own_attachment_blob_deletions($1::JSONB)",
        [[item, item]],
      )
    );
    await assertRejects(() =>
      db.query(
        "SELECT public.finalize_own_attachment_blob_deletions($1::JSONB)",
        [[{ ...item, storage_path: `${OTHER}/deleted/file.bin` }]],
      )
    );
  } finally {
    await db.close();
  }
});

Deno.test("cleanup fails closed when profile or write format is invalid", async () => {
  const db = await migratedDatabase();
  const request = [[{
    sync_id: "deleted",
    revision: 7,
    storage_path: `${OWNER}/deleted/file.bin`,
  }]];
  try {
    await db.query(
      "SELECT set_config('test.sync_profile_active', 'false', FALSE)",
    );
    await assertRejects(() =>
      db.query(
        "SELECT public.finalize_own_attachment_blob_deletions($1::JSONB)",
        request,
      )
    );
    await db.query(
      "SELECT set_config('test.sync_profile_active', 'true', FALSE)",
    );
    await db.query(
      "SELECT set_config('test.sync_write_format_compatible', 'false', FALSE)",
    );
    await assertRejects(() =>
      db.query(
        "SELECT public.finalize_own_attachment_blob_deletions($1::JSONB)",
        request,
      )
    );

    const row = await db.query<{ storage_path: string }>(
      `SELECT storage_path FROM public.sync_attachments
       WHERE user_id = $1 AND sync_id = 'deleted'`,
      [OWNER],
    );
    assertEquals(row.rows[0].storage_path, `${OWNER}/deleted/file.bin`);
  } finally {
    await db.close();
  }
});

Deno.test("anonymous callers cannot execute cleanup", async () => {
  const db = await migratedDatabase();
  try {
    await db.exec("RESET ROLE; SET ROLE anon");
    await assertRejects(() =>
      db.query(
        "SELECT public.finalize_own_attachment_blob_deletions($1::JSONB)",
        [[{
          sync_id: "deleted",
          revision: 7,
          storage_path: `${OWNER}/deleted/file.bin`,
        }]],
      )
    );
  } finally {
    await db.close();
  }
});
