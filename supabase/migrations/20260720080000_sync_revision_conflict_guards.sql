-- SPDX-License-Identifier: MIT
-- Reject stale mutable sync writes instead of silently overwriting newer rows.
--
-- A client records the authoritative server revision when it first queues a
-- local mutation and submits that value as base_revision. The server compares
-- the base, not the client's proposed next revision, then assigns the next
-- revision itself. A device therefore cannot win by incrementing a stale local
-- counter beyond a concurrent server revision.

DO $$
DECLARE
  table_name TEXT;
BEGIN
  FOREACH table_name IN ARRAY ARRAY[
    'sync_folders',
    'sync_conversations',
    'sync_messages',
    'sync_tool_data',
    'sync_attachments',
    'sync_agent_memories'
  ] LOOP
    IF pg_catalog.to_regclass('public.' || table_name) IS NOT NULL THEN
      EXECUTE pg_catalog.format(
        'ALTER TABLE public.%I ADD COLUMN IF NOT EXISTS base_revision INTEGER',
        table_name
      );
    END IF;
  END LOOP;
END
$$;

-- Temporary mixed-version rollout gate. Authenticated clients receive no
-- privileges on this table; only the invariant trigger reads it. Strict
-- mode refuses a write without base_revision:
--   UPDATE public.sync_revision_rollout_config
--   SET legacy_null_base_revision_enabled = FALSE WHERE singleton = TRUE;
CREATE TABLE IF NOT EXISTS public.sync_revision_rollout_config (
  singleton BOOLEAN PRIMARY KEY DEFAULT TRUE CHECK (singleton),
  legacy_null_base_revision_enabled BOOLEAN NOT NULL DEFAULT TRUE,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

INSERT INTO public.sync_revision_rollout_config (
  singleton,
  legacy_null_base_revision_enabled
) VALUES (TRUE, TRUE)
ON CONFLICT (singleton) DO NOTHING;

ALTER TABLE public.sync_revision_rollout_config ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.sync_revision_rollout_config
  FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.sync_apply_mutable_row_invariants()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  old_revision INTEGER;
  legacy_null_base_revision_enabled BOOLEAN;
BEGIN
  IF TG_OP = 'INSERT' THEN
    NEW.is_deleted := COALESCE(NEW.is_deleted, FALSE);
    NEW.revision := 1;
    NEW.created_at := COALESCE(NEW.created_at, pg_catalog.now());
    NEW.updated_at := pg_catalog.now();
    RETURN NEW;
  END IF;

  IF NEW.user_id IS DISTINCT FROM OLD.user_id THEN
    RAISE EXCEPTION 'sync row user_id is immutable'
      USING ERRCODE = '23514';
  END IF;

  IF NEW.sync_id IS DISTINCT FROM OLD.sync_id THEN
    RAISE EXCEPTION 'sync row sync_id is immutable'
      USING ERRCODE = '23514';
  END IF;

  old_revision := GREATEST(COALESCE(OLD.revision, 1), 1);
  -- PostgREST only updates columns present in an upsert payload. A legacy
  -- payload can therefore retain an insert-time -1 marker from OLD instead of
  -- producing NULL. Released rows can also carry revision/base zero from the
  -- pre-authoritative protocol. Treat all three shapes as legacy only while
  -- the gate is open.
  IF NEW.base_revision IS NULL
    OR NEW.base_revision < 1
    OR (
      OLD.base_revision = -1
      AND NEW.base_revision = OLD.base_revision
    ) THEN
    SELECT config.legacy_null_base_revision_enabled
    INTO legacy_null_base_revision_enabled
    FROM public.sync_revision_rollout_config AS config
    WHERE config.singleton = TRUE;
    IF COALESCE(legacy_null_base_revision_enabled, FALSE) = FALSE THEN
      RAISE EXCEPTION USING
        ERRCODE = '40001',
        MESSAGE = 'SYNC_BASE_REVISION_REQUIRED',
        DETAIL = pg_catalog.format(
          'table=%s stored_revision=%s',
          TG_TABLE_NAME,
          old_revision
        );
    END IF;
  ELSIF NEW.base_revision IS DISTINCT FROM old_revision THEN
    RAISE EXCEPTION USING
      ERRCODE = '40001',
      MESSAGE = 'SYNC_REVISION_CONFLICT',
      DETAIL = pg_catalog.format(
        'table=%s stored_revision=%s base_revision=%s',
        TG_TABLE_NAME,
        old_revision,
        NEW.base_revision
      );
  END IF;

  IF COALESCE(OLD.is_deleted, FALSE)
    AND NOT COALESCE(NEW.is_deleted, FALSE) THEN
    RAISE EXCEPTION USING
      ERRCODE = '40001',
      MESSAGE = 'SYNC_TOMBSTONE_CONFLICT',
      DETAIL = pg_catalog.format(
        'table=%s stored_revision=%s',
        TG_TABLE_NAME,
        old_revision
      );
  END IF;

  NEW.is_deleted := COALESCE(NEW.is_deleted, FALSE);
  NEW.revision := old_revision + 1;
  NEW.base_revision := NULL;
  NEW.created_at := OLD.created_at;
  NEW.updated_at := pg_catalog.now();
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.sync_enforce_create_base_revision()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  legacy_null_base_revision_enabled BOOLEAN;
BEGIN
  -- AFTER INSERT runs only when an upsert actually creates a row. A BEFORE
  -- INSERT check cannot distinguish that case from ON CONFLICT DO UPDATE.
  IF NEW.base_revision IS NULL THEN
    SELECT config.legacy_null_base_revision_enabled
    INTO legacy_null_base_revision_enabled
    FROM public.sync_revision_rollout_config AS config
    WHERE config.singleton = TRUE;
    IF COALESCE(legacy_null_base_revision_enabled, FALSE) = FALSE THEN
      RAISE EXCEPTION USING
        ERRCODE = '40001',
        MESSAGE = 'SYNC_BASE_REVISION_REQUIRED',
        DETAIL = pg_catalog.format(
          'table=%s create_base_revision=NULL',
          TG_TABLE_NAME
        );
    END IF;
  ELSIF NEW.base_revision <> -1 THEN
    RAISE EXCEPTION USING
      ERRCODE = '40001',
      MESSAGE = 'SYNC_REVISION_CONFLICT',
      DETAIL = pg_catalog.format(
        'table=%s create_base_revision=%s',
        TG_TABLE_NAME,
        NEW.base_revision
      );
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.sync_enforce_active_conversation_parent()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF COALESCE(NEW.is_deleted, FALSE)
    OR (
      TG_OP = 'UPDATE'
      AND NEW.conversation_sync_id IS NOT DISTINCT FROM
        OLD.conversation_sync_id
    )
    OR NEW.conversation_sync_id IS NULL THEN
    RETURN NEW;
  END IF;

  PERFORM 1
  FROM public.sync_conversations AS parent
  WHERE parent.user_id = NEW.user_id
    AND parent.sync_id = NEW.conversation_sync_id
    AND COALESCE(parent.is_deleted, FALSE) = FALSE
  FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING
      ERRCODE = '23503',
      MESSAGE = 'SYNC_PARENT_NOT_ACTIVE',
      DETAIL = pg_catalog.format(
        'table=%s parent_table=sync_conversations parent_sync_id=%s',
        TG_TABLE_NAME,
        NEW.conversation_sync_id
      );
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.sync_enforce_active_message_parent()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF COALESCE(NEW.is_deleted, FALSE)
    OR (
      TG_OP = 'UPDATE'
      AND NEW.message_sync_id IS NOT DISTINCT FROM OLD.message_sync_id
    )
    OR NEW.message_sync_id IS NULL THEN
    RETURN NEW;
  END IF;

  PERFORM 1
  FROM public.sync_messages AS parent
  WHERE parent.user_id = NEW.user_id
    AND parent.sync_id = NEW.message_sync_id
    AND COALESCE(parent.is_deleted, FALSE) = FALSE
  FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING
      ERRCODE = '23503',
      MESSAGE = 'SYNC_PARENT_NOT_ACTIVE',
      DETAIL = pg_catalog.format(
        'table=%s parent_table=sync_messages parent_sync_id=%s',
        TG_TABLE_NAME,
        NEW.message_sync_id
      );
  END IF;
  RETURN NEW;
END;
$$;

DO $$
DECLARE
  table_name TEXT;
  trigger_name TEXT;
BEGIN
  FOREACH table_name IN ARRAY ARRAY[
    'sync_folders',
    'sync_conversations',
    'sync_messages',
    'sync_tool_data',
    'sync_attachments',
    'sync_agent_memories'
  ] LOOP
    IF pg_catalog.to_regclass('public.' || table_name) IS NOT NULL THEN
      trigger_name := 'trigger_' || table_name || '_invariants';
      EXECUTE pg_catalog.format(
        'DROP TRIGGER IF EXISTS %I ON public.%I',
        trigger_name,
        table_name
      );
      EXECUTE pg_catalog.format(
        'CREATE TRIGGER %I BEFORE INSERT OR UPDATE ON public.%I FOR EACH ROW EXECUTE FUNCTION public.sync_apply_mutable_row_invariants()',
        trigger_name,
        table_name
      );
      trigger_name := 'trigger_' || table_name || '_create_base_revision';
      EXECUTE pg_catalog.format(
        'DROP TRIGGER IF EXISTS %I ON public.%I',
        trigger_name,
        table_name
      );
      EXECUTE pg_catalog.format(
        'CREATE TRIGGER %I AFTER INSERT ON public.%I FOR EACH ROW EXECUTE FUNCTION public.sync_enforce_create_base_revision()',
        trigger_name,
        table_name
      );
    END IF;
  END LOOP;
END
$$;
DO $$
DECLARE
  table_name TEXT;
  trigger_name TEXT;
BEGIN
  FOREACH table_name IN ARRAY ARRAY[
    'sync_messages',
    'sync_tool_data',
    'sync_agent_memories'
  ] LOOP
    IF pg_catalog.to_regclass('public.' || table_name) IS NOT NULL THEN
      trigger_name := 'trigger_00_' || table_name || '_parent_admission';
      EXECUTE pg_catalog.format(
        'DROP TRIGGER IF EXISTS %I ON public.%I',
        trigger_name,
        table_name
      );
      EXECUTE pg_catalog.format(
        'CREATE TRIGGER %I BEFORE INSERT OR UPDATE ON public.%I FOR EACH ROW EXECUTE FUNCTION public.sync_enforce_active_conversation_parent()',
        trigger_name,
        table_name
      );
    END IF;
  END LOOP;

  IF pg_catalog.to_regclass('public.sync_attachments') IS NOT NULL THEN
    DROP TRIGGER IF EXISTS trigger_00_sync_attachments_parent_admission
      ON public.sync_attachments;
    CREATE TRIGGER trigger_00_sync_attachments_parent_admission
      BEFORE INSERT OR UPDATE ON public.sync_attachments
      FOR EACH ROW
      EXECUTE FUNCTION public.sync_enforce_active_message_parent();
  END IF;
END
$$;


-- Server-side cascades use the child's current revision as their trusted base;
-- the same invariant trigger assigns the next revision and server timestamp.
CREATE OR REPLACE FUNCTION public.cascade_conversation_delete()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF NEW.is_deleted = TRUE AND COALESCE(OLD.is_deleted, FALSE) = FALSE THEN
    UPDATE public.sync_messages
    SET is_deleted = TRUE,
        base_revision = GREATEST(COALESCE(revision, 1), 1)
    WHERE conversation_sync_id = NEW.sync_id
      AND user_id = NEW.user_id
      AND COALESCE(is_deleted, FALSE) = FALSE;
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.cascade_message_delete()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF NEW.is_deleted = TRUE AND COALESCE(OLD.is_deleted, FALSE) = FALSE THEN
    UPDATE public.sync_attachments
    SET is_deleted = TRUE,
        base_revision = GREATEST(COALESCE(revision, 1), 1)
    WHERE message_sync_id = NEW.sync_id
      AND user_id = NEW.user_id
      AND COALESCE(is_deleted, FALSE) = FALSE;
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.cascade_conversation_delete_tool_data()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF NEW.is_deleted = TRUE AND COALESCE(OLD.is_deleted, FALSE) = FALSE THEN
    UPDATE public.sync_tool_data
    SET is_deleted = TRUE,
        base_revision = GREATEST(COALESCE(revision, 1), 1)
    WHERE conversation_sync_id = NEW.sync_id
      AND user_id = NEW.user_id
      AND COALESCE(is_deleted, FALSE) = FALSE;
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.cascade_conversation_delete_agent_memories()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF NEW.is_deleted = TRUE AND COALESCE(OLD.is_deleted, FALSE) = FALSE THEN
    UPDATE public.sync_agent_memories
    SET is_deleted = TRUE,
        base_revision = GREATEST(COALESCE(revision, 1), 1)
    WHERE conversation_sync_id = NEW.sync_id
      AND user_id = NEW.user_id
      AND COALESCE(is_deleted, FALSE) = FALSE;
  END IF;
  RETURN NEW;
END;
$$;

-- Repair legacy active children whose parent was deleted before every child
-- table participated in the server cascade. The mutable-row trigger advances
-- each repaired row's revision and timestamp.
UPDATE public.sync_messages AS child
SET is_deleted = TRUE,
    base_revision = GREATEST(COALESCE(child.revision, 1), 1)
WHERE COALESCE(child.is_deleted, FALSE) = FALSE
  AND NOT EXISTS (
    SELECT 1
    FROM public.sync_conversations AS parent
    WHERE parent.user_id = child.user_id
      AND parent.sync_id = child.conversation_sync_id
      AND COALESCE(parent.is_deleted, FALSE) = FALSE
  );

UPDATE public.sync_tool_data AS child
SET is_deleted = TRUE,
    base_revision = GREATEST(COALESCE(child.revision, 1), 1)
WHERE COALESCE(child.is_deleted, FALSE) = FALSE
  AND child.conversation_sync_id IS NOT NULL
  AND NOT EXISTS (
    SELECT 1
    FROM public.sync_conversations AS parent
    WHERE parent.user_id = child.user_id
      AND parent.sync_id = child.conversation_sync_id
      AND COALESCE(parent.is_deleted, FALSE) = FALSE
  );

UPDATE public.sync_agent_memories AS child
SET is_deleted = TRUE,
    base_revision = GREATEST(COALESCE(child.revision, 1), 1)
WHERE COALESCE(child.is_deleted, FALSE) = FALSE
  AND child.conversation_sync_id IS NOT NULL
  AND NOT EXISTS (
    SELECT 1
    FROM public.sync_conversations AS parent
    WHERE parent.user_id = child.user_id
      AND parent.sync_id = child.conversation_sync_id
      AND COALESCE(parent.is_deleted, FALSE) = FALSE
  );

UPDATE public.sync_attachments AS child
SET is_deleted = TRUE,
    base_revision = GREATEST(COALESCE(child.revision, 1), 1)
WHERE COALESCE(child.is_deleted, FALSE) = FALSE
  AND NOT EXISTS (
    SELECT 1
    FROM public.sync_messages AS parent
    WHERE parent.user_id = child.user_id
      AND parent.sync_id = child.message_sync_id
      AND COALESCE(parent.is_deleted, FALSE) = FALSE
  );
