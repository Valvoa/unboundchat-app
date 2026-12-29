// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assertEquals, assertRejects } from "@std/assert";

const migrationUrl = new URL(
  "../../migrations/20260725100000_harden_mutable_sync_revision_rollout.sql",
  import.meta.url,
);

const userId = "00000000-0000-4000-8000-000000000001";

async function productionShapedDatabase(): Promise<PGlite> {
  const db = new PGlite();
  await db.waitReady;
  await db.exec(`
    CREATE ROLE anon;
    CREATE ROLE authenticated;

    CREATE TABLE public.sync_revision_rollout_config (
      singleton BOOLEAN PRIMARY KEY DEFAULT TRUE CHECK (singleton),
      legacy_null_base_revision_enabled BOOLEAN NOT NULL DEFAULT TRUE,
      updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
    );
    INSERT INTO public.sync_revision_rollout_config (
      singleton,
      legacy_null_base_revision_enabled
    ) VALUES (TRUE, TRUE);

    CREATE TABLE public.sync_account_ciphertext_epochs (
      user_id UUID PRIMARY KEY,
      ciphertext_version INTEGER NOT NULL DEFAULT 1,
      migration_state TEXT NOT NULL DEFAULT 'stable'
    );

    CREATE OR REPLACE FUNCTION public.is_sync_write_format_compatible(UUID)
    RETURNS BOOLEAN
    LANGUAGE sql
    AS $$ SELECT TRUE $$;

    CREATE TABLE public.sync_conversations (
      user_id UUID NOT NULL,
      sync_id TEXT NOT NULL,
      revision INTEGER NOT NULL DEFAULT 1,
      base_revision INTEGER,
      is_deleted BOOLEAN NOT NULL DEFAULT FALSE,
      created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
      updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
      PRIMARY KEY (user_id, sync_id)
    );

    INSERT INTO public.sync_conversations (
      user_id, sync_id, revision, base_revision
    ) VALUES
      ('${userId}', 'legacy-null', 5, NULL),
      ('${userId}', 'legacy-retained-minus-one', 1, -1);

    CREATE OR REPLACE FUNCTION public.sync_apply_mutable_row_invariants()
    RETURNS TRIGGER
    LANGUAGE plpgsql
    AS $$
    BEGIN
      RETURN NEW;
    END;
    $$;

    CREATE TRIGGER trigger_sync_conversations_invariants
      BEFORE INSERT OR UPDATE ON public.sync_conversations
      FOR EACH ROW
      EXECUTE FUNCTION public.sync_apply_mutable_row_invariants();
  `);
  return db;
}

async function revision(
  db: PGlite,
  syncId: string,
): Promise<{ revision: number; base_revision: number | null }> {
  const result = await db.query<{
    revision: number;
    base_revision: number | null;
  }>(
    `SELECT revision, base_revision
       FROM public.sync_conversations
      WHERE user_id = $1 AND sync_id = $2`,
    [userId, syncId],
  );
  return result.rows[0];
}

Deno.test("strict mutable revision rollout preserves legacy default and rejects invalid update bases when enabled", async () => {
  const db = await productionShapedDatabase();
  try {
    await db.exec(await Deno.readTextFile(migrationUrl));

    await db.exec(`
      UPDATE public.sync_conversations
         SET base_revision = -1
       WHERE user_id = '${userId}' AND sync_id = 'legacy-null'
    `);
    assertEquals(
      await revision(db, "legacy-null"),
      { revision: 6, base_revision: null },
    );

    await db.exec(`
      UPDATE public.sync_revision_rollout_config
         SET strict_mutable_base_revision_enabled = TRUE
       WHERE singleton = TRUE
    `);

    await assertRejects(
      () =>
        db.exec(`
          UPDATE public.sync_conversations
             SET base_revision = NULL
           WHERE user_id = '${userId}' AND sync_id = 'legacy-null'
        `),
      Error,
      "SYNC_REVISION_CONFLICT",
    );
    await assertRejects(
      () =>
        db.exec(`
          UPDATE public.sync_conversations
             SET base_revision = 0
           WHERE user_id = '${userId}' AND sync_id = 'legacy-null'
        `),
      Error,
      "SYNC_REVISION_CONFLICT",
    );
    await assertRejects(
      () =>
        db.exec(`
          UPDATE public.sync_conversations
             SET base_revision = base_revision
           WHERE user_id = '${userId}'
             AND sync_id = 'legacy-retained-minus-one'
        `),
      Error,
      "SYNC_REVISION_CONFLICT",
    );

    assertEquals(
      await revision(db, "legacy-null"),
      { revision: 6, base_revision: null },
    );
    await db.exec(`
      UPDATE public.sync_conversations
         SET base_revision = 6
       WHERE user_id = '${userId}' AND sync_id = 'legacy-null'
    `);
    assertEquals(
      await revision(db, "legacy-null"),
      { revision: 7, base_revision: null },
    );
  } finally {
    await db.close();
  }
});
