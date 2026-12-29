// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assertEquals, assertRejects } from "@std/assert";

const migrationUrl = new URL(
  "../../migrations/20260720080000_sync_revision_conflict_guards.sql",
  import.meta.url,
);

async function productionShapedDatabase(): Promise<PGlite> {
  const db = new PGlite();
  await db.waitReady;
  await db.exec(`
    CREATE ROLE anon;
    CREATE ROLE authenticated;

    CREATE TABLE public.sync_folders (
      user_id TEXT NOT NULL,
      sync_id TEXT NOT NULL,
      revision INTEGER NOT NULL DEFAULT 1,
      is_deleted BOOLEAN NOT NULL DEFAULT FALSE,
      created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
      updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
      PRIMARY KEY (user_id, sync_id)
    );
    CREATE TABLE public.sync_conversations (
      user_id TEXT NOT NULL,
      sync_id TEXT NOT NULL,
      revision INTEGER NOT NULL DEFAULT 1,
      is_deleted BOOLEAN NOT NULL DEFAULT FALSE,
      created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
      updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
      PRIMARY KEY (user_id, sync_id)
    );
    CREATE TABLE public.sync_messages (
      user_id TEXT NOT NULL,
      sync_id TEXT NOT NULL,
      conversation_sync_id TEXT,
      revision INTEGER NOT NULL DEFAULT 1,
      is_deleted BOOLEAN NOT NULL DEFAULT FALSE,
      created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
      updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
      PRIMARY KEY (user_id, sync_id)
    );
    CREATE TABLE public.sync_tool_data (
      user_id TEXT NOT NULL,
      sync_id TEXT NOT NULL,
      conversation_sync_id TEXT,
      revision INTEGER NOT NULL DEFAULT 1,
      is_deleted BOOLEAN NOT NULL DEFAULT FALSE,
      created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
      updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
      PRIMARY KEY (user_id, sync_id)
    );
    CREATE TABLE public.sync_agent_memories (
      user_id TEXT NOT NULL,
      sync_id TEXT NOT NULL,
      conversation_sync_id TEXT,
      revision INTEGER NOT NULL DEFAULT 1,
      is_deleted BOOLEAN NOT NULL DEFAULT FALSE,
      created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
      updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
      PRIMARY KEY (user_id, sync_id)
    );
    CREATE TABLE public.sync_attachments (
      user_id TEXT NOT NULL,
      sync_id TEXT NOT NULL,
      message_sync_id TEXT,
      revision INTEGER NOT NULL DEFAULT 1,
      is_deleted BOOLEAN NOT NULL DEFAULT FALSE,
      created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
      updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
      PRIMARY KEY (user_id, sync_id)
    );

    INSERT INTO public.sync_folders (user_id, sync_id, revision)
      VALUES ('user-1', 'legacy-folder', 0);
    INSERT INTO public.sync_conversations (user_id, sync_id, revision)
      VALUES
        ('user-1', 'active-parent', 1),
        ('user-1', 'cascade-parent', 1);
    INSERT INTO public.sync_messages (
      user_id, sync_id, conversation_sync_id, revision
    ) VALUES
      ('user-1', 'legacy-valid', 'active-parent', 0),
      ('user-1', 'legacy-orphan', 'missing-parent', 0),
      ('user-1', 'legacy-cascade-child', 'cascade-parent', 0);
    INSERT INTO public.sync_tool_data (
      user_id, sync_id, conversation_sync_id, revision
    ) VALUES ('user-1', 'legacy-tool-orphan', 'missing-parent', 0);
    INSERT INTO public.sync_agent_memories (
      user_id, sync_id, conversation_sync_id, revision
    ) VALUES ('user-1', 'legacy-memory-orphan', 'missing-parent', 0);
    INSERT INTO public.sync_attachments (
      user_id, sync_id, message_sync_id, revision
    ) VALUES ('user-1', 'legacy-attachment', 'legacy-orphan', 0);

    CREATE OR REPLACE FUNCTION public.sync_apply_mutable_row_invariants()
    RETURNS TRIGGER
    LANGUAGE plpgsql
    SET search_path = public
    AS $$
    DECLARE
      old_revision INTEGER;
      incoming_revision INTEGER;
    BEGIN
      incoming_revision := GREATEST(COALESCE(NEW.revision, 1), 1);
      IF TG_OP = 'INSERT' THEN
        NEW.revision := incoming_revision;
        RETURN NEW;
      END IF;
      old_revision := GREATEST(COALESCE(OLD.revision, 1), 1);
      NEW.created_at := OLD.created_at;
      NEW.updated_at := now();
      NEW.revision := CASE
        WHEN incoming_revision <= old_revision THEN old_revision + 1
        ELSE incoming_revision
      END;
      RETURN NEW;
    END;
    $$;

    DO $$
    DECLARE table_name TEXT;
    BEGIN
      FOREACH table_name IN ARRAY ARRAY[
        'sync_folders', 'sync_conversations', 'sync_messages',
        'sync_tool_data', 'sync_agent_memories', 'sync_attachments'
      ] LOOP
        EXECUTE format(
          'CREATE TRIGGER %I BEFORE INSERT OR UPDATE ON public.%I '
          'FOR EACH ROW EXECUTE FUNCTION '
          'public.sync_apply_mutable_row_invariants()',
          'trigger_' || table_name || '_invariants',
          table_name
        );
      END LOOP;
    END;
    $$;

    CREATE OR REPLACE FUNCTION public.cascade_conversation_delete()
    RETURNS TRIGGER LANGUAGE plpgsql SET search_path = public AS $$
    BEGIN
      IF NEW.is_deleted AND NOT OLD.is_deleted THEN
        UPDATE public.sync_messages
        SET is_deleted = TRUE
        WHERE user_id = NEW.user_id
          AND conversation_sync_id = NEW.sync_id
          AND NOT is_deleted;
      END IF;
      RETURN NEW;
    END;
    $$;
    CREATE TRIGGER trigger_cascade_conversation_delete
      AFTER UPDATE ON public.sync_conversations
      FOR EACH ROW EXECUTE FUNCTION public.cascade_conversation_delete();

    CREATE OR REPLACE FUNCTION public.cascade_message_delete()
    RETURNS TRIGGER LANGUAGE plpgsql SET search_path = public AS $$
    BEGIN
      IF NEW.is_deleted AND NOT OLD.is_deleted THEN
        UPDATE public.sync_attachments
        SET is_deleted = TRUE
        WHERE user_id = NEW.user_id
          AND message_sync_id = NEW.sync_id
          AND NOT is_deleted;
      END IF;
      RETURN NEW;
    END;
    $$;
    CREATE TRIGGER trigger_cascade_message_delete
      AFTER UPDATE ON public.sync_messages
      FOR EACH ROW EXECUTE FUNCTION public.cascade_message_delete();
  `);
  return db;
}

async function rowState(
  db: PGlite,
  table: string,
  syncId: string,
): Promise<
  { is_deleted: boolean; revision: number; base_revision: number | null }
> {
  const result = await db.query<{
    is_deleted: boolean;
    revision: number;
    base_revision: number | null;
  }>(
    `SELECT is_deleted, revision, base_revision FROM public.${table} ` +
      `WHERE sync_id = $1`,
    [syncId],
  );
  return result.rows[0];
}

Deno.test("revision migration accepts and repairs released revision-zero rows", async () => {
  const db = await productionShapedDatabase();
  try {
    await db.exec(await Deno.readTextFile(migrationUrl));

    assertEquals(
      await rowState(db, "sync_messages", "legacy-orphan"),
      { is_deleted: true, revision: 2, base_revision: null },
    );
    assertEquals(
      await rowState(db, "sync_attachments", "legacy-attachment"),
      { is_deleted: true, revision: 2, base_revision: null },
    );
    assertEquals(
      await rowState(db, "sync_tool_data", "legacy-tool-orphan"),
      { is_deleted: true, revision: 2, base_revision: null },
    );
    assertEquals(
      await rowState(db, "sync_agent_memories", "legacy-memory-orphan"),
      { is_deleted: true, revision: 2, base_revision: null },
    );

    await db.exec(`
      UPDATE public.sync_messages
      SET base_revision = 0
      WHERE sync_id = 'legacy-valid'
    `);
    assertEquals(
      await rowState(db, "sync_messages", "legacy-valid"),
      { is_deleted: false, revision: 2, base_revision: null },
    );

    await db.exec(`
      UPDATE public.sync_revision_rollout_config
      SET legacy_null_base_revision_enabled = FALSE
      WHERE singleton = TRUE;
      UPDATE public.sync_conversations
      SET is_deleted = TRUE, base_revision = 1
      WHERE sync_id = 'cascade-parent';
    `);
    assertEquals(
      await rowState(db, "sync_messages", "legacy-cascade-child"),
      { is_deleted: true, revision: 2, base_revision: null },
    );

    await assertRejects(
      () =>
        db.exec(`
          UPDATE public.sync_folders
          SET base_revision = 0
          WHERE sync_id = 'legacy-folder'
        `),
      Error,
      "SYNC_BASE_REVISION_REQUIRED",
    );
  } finally {
    await db.close();
  }
});
