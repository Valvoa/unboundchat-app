-- SPDX-License-Identifier: MIT
-- Harden sync revision and tombstone invariants.
--
-- The client still writes through the existing sync_* upsert API. These
-- triggers make the server the authority for row timestamps, monotonically
-- advance mutable-row revisions, and prevent stale devices from reviving
-- deleted rows.

DO $$
BEGIN
  IF to_regclass('public.sync_attachments') IS NOT NULL THEN
    ALTER TABLE public.sync_attachments
      ADD COLUMN IF NOT EXISTS revision INTEGER DEFAULT 1;
  END IF;

  IF to_regclass('public.sync_folders') IS NOT NULL THEN
    ALTER TABLE public.sync_folders ALTER COLUMN revision SET DEFAULT 1;
    UPDATE public.sync_folders SET revision = 1 WHERE revision IS NULL;
    ALTER TABLE public.sync_folders ALTER COLUMN revision SET NOT NULL;
  END IF;

  IF to_regclass('public.sync_conversations') IS NOT NULL THEN
    ALTER TABLE public.sync_conversations ALTER COLUMN revision SET DEFAULT 1;
    UPDATE public.sync_conversations SET revision = 1 WHERE revision IS NULL;
    ALTER TABLE public.sync_conversations ALTER COLUMN revision SET NOT NULL;
  END IF;

  IF to_regclass('public.sync_messages') IS NOT NULL THEN
    ALTER TABLE public.sync_messages ALTER COLUMN revision SET DEFAULT 1;
    UPDATE public.sync_messages SET revision = 1 WHERE revision IS NULL;
    ALTER TABLE public.sync_messages ALTER COLUMN revision SET NOT NULL;
  END IF;

  IF to_regclass('public.sync_tool_data') IS NOT NULL THEN
    ALTER TABLE public.sync_tool_data ALTER COLUMN revision SET DEFAULT 1;
    UPDATE public.sync_tool_data SET revision = 1 WHERE revision IS NULL;
    ALTER TABLE public.sync_tool_data ALTER COLUMN revision SET NOT NULL;
  END IF;

  IF to_regclass('public.sync_attachments') IS NOT NULL THEN
    ALTER TABLE public.sync_attachments ALTER COLUMN revision SET DEFAULT 1;
    UPDATE public.sync_attachments SET revision = 1 WHERE revision IS NULL;
    ALTER TABLE public.sync_attachments ALTER COLUMN revision SET NOT NULL;
  END IF;
END
$$;

CREATE OR REPLACE FUNCTION public.sync_apply_mutable_row_invariants()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  old_revision INTEGER;
  incoming_revision INTEGER;
  incoming_deleted BOOLEAN;
BEGIN
  incoming_deleted := COALESCE(NEW.is_deleted, FALSE);
  incoming_revision := GREATEST(COALESCE(NEW.revision, 1), 1);

  IF TG_OP = 'INSERT' THEN
    NEW.is_deleted := incoming_deleted;
    NEW.revision := incoming_revision;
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

  IF COALESCE(OLD.is_deleted, FALSE) THEN
    incoming_deleted := TRUE;
  END IF;

  NEW.is_deleted := incoming_deleted;
  NEW.created_at := OLD.created_at;
  NEW.updated_at := pg_catalog.now();

  IF incoming_deleted OR incoming_revision <= old_revision THEN
    NEW.revision := GREATEST(incoming_revision, old_revision + 1);
  ELSE
    NEW.revision := incoming_revision;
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
    'sync_attachments'
  ] LOOP
    IF to_regclass('public.' || table_name) IS NOT NULL THEN
      trigger_name := 'trigger_' || table_name || '_invariants';
      EXECUTE format(
        'DROP TRIGGER IF EXISTS %I ON public.%I',
        trigger_name,
        table_name
      );
      EXECUTE format(
        'CREATE TRIGGER %I BEFORE INSERT OR UPDATE ON public.%I FOR EACH ROW EXECUTE FUNCTION public.sync_apply_mutable_row_invariants()',
        trigger_name,
        table_name
      );
    END IF;
  END LOOP;
END
$$;

CREATE OR REPLACE FUNCTION public.sync_cost_events_enforce_append_only()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    NEW.revision := GREATEST(COALESCE(NEW.revision, 1), 1);
    NEW.created_at := COALESCE(NEW.created_at, pg_catalog.now());
    NEW.updated_at := pg_catalog.now();
    RETURN NEW;
  END IF;

  IF NEW.user_id IS DISTINCT FROM OLD.user_id
    OR NEW.sync_id IS DISTINCT FROM OLD.sync_id
    OR NEW.conversation_sync_id IS DISTINCT FROM OLD.conversation_sync_id
    OR NEW.message_sync_id IS DISTINCT FROM OLD.message_sync_id
    OR NEW.api_key_hash IS DISTINCT FROM OLD.api_key_hash
    OR NEW.model_id IS DISTINCT FROM OLD.model_id
    OR NEW.cost IS DISTINCT FROM OLD.cost
    OR NEW.search_cost IS DISTINCT FROM OLD.search_cost
    OR NEW.prompt_tokens IS DISTINCT FROM OLD.prompt_tokens
    OR NEW.completion_tokens IS DISTINCT FROM OLD.completion_tokens
    OR NEW.generation_id IS DISTINCT FROM OLD.generation_id
    OR NEW.event_created_at IS DISTINCT FROM OLD.event_created_at THEN
    RAISE EXCEPTION 'sync_cost_events rows are append-only'
      USING ERRCODE = '23514';
  END IF;

  NEW.created_at := OLD.created_at;
  NEW.updated_at := OLD.updated_at;
  NEW.revision := OLD.revision;
  RETURN NEW;
END;
$$;

DO $$
BEGIN
  IF to_regclass('public.sync_cost_events') IS NOT NULL THEN
    ALTER TABLE public.sync_cost_events ALTER COLUMN revision SET DEFAULT 1;
    UPDATE public.sync_cost_events SET revision = 1 WHERE revision IS NULL;
    ALTER TABLE public.sync_cost_events ALTER COLUMN revision SET NOT NULL;

    DROP TRIGGER IF EXISTS trigger_sync_cost_events_append_only
      ON public.sync_cost_events;
    CREATE TRIGGER trigger_sync_cost_events_append_only
      BEFORE INSERT OR UPDATE ON public.sync_cost_events
      FOR EACH ROW
      EXECUTE FUNCTION public.sync_cost_events_enforce_append_only();
  END IF;
END
$$;

CREATE OR REPLACE FUNCTION public.cascade_conversation_delete()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF NEW.is_deleted = TRUE AND COALESCE(OLD.is_deleted, FALSE) = FALSE THEN
    UPDATE public.sync_messages
    SET is_deleted = TRUE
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
SET search_path = public
AS $$
BEGIN
  IF NEW.is_deleted = TRUE AND COALESCE(OLD.is_deleted, FALSE) = FALSE THEN
    UPDATE public.sync_attachments
    SET is_deleted = TRUE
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
SET search_path = public
AS $$
BEGIN
  IF NEW.is_deleted = TRUE AND COALESCE(OLD.is_deleted, FALSE) = FALSE THEN
    UPDATE public.sync_tool_data
    SET is_deleted = TRUE
    WHERE conversation_sync_id = NEW.sync_id
      AND user_id = NEW.user_id
      AND COALESCE(is_deleted, FALSE) = FALSE;
  END IF;
  RETURN NEW;
END;
$$;

DO $$
BEGIN
  IF to_regclass('public.sync_conversations') IS NOT NULL
    AND to_regclass('public.sync_messages') IS NOT NULL THEN
    DROP TRIGGER IF EXISTS trigger_cascade_conversation_delete
      ON public.sync_conversations;
    CREATE TRIGGER trigger_cascade_conversation_delete
      AFTER UPDATE OF is_deleted ON public.sync_conversations
      FOR EACH ROW
      WHEN (NEW.is_deleted = TRUE AND COALESCE(OLD.is_deleted, FALSE) = FALSE)
      EXECUTE FUNCTION public.cascade_conversation_delete();
  END IF;

  IF to_regclass('public.sync_messages') IS NOT NULL
    AND to_regclass('public.sync_attachments') IS NOT NULL THEN
    DROP TRIGGER IF EXISTS trigger_cascade_message_delete
      ON public.sync_messages;
    CREATE TRIGGER trigger_cascade_message_delete
      AFTER UPDATE OF is_deleted ON public.sync_messages
      FOR EACH ROW
      WHEN (NEW.is_deleted = TRUE AND COALESCE(OLD.is_deleted, FALSE) = FALSE)
      EXECUTE FUNCTION public.cascade_message_delete();
  END IF;

  IF to_regclass('public.sync_conversations') IS NOT NULL
    AND to_regclass('public.sync_tool_data') IS NOT NULL THEN
    DROP TRIGGER IF EXISTS trigger_cascade_conversation_delete_tool_data
      ON public.sync_conversations;
    CREATE TRIGGER trigger_cascade_conversation_delete_tool_data
      AFTER UPDATE OF is_deleted ON public.sync_conversations
      FOR EACH ROW
      WHEN (NEW.is_deleted = TRUE AND COALESCE(OLD.is_deleted, FALSE) = FALSE)
      EXECUTE FUNCTION public.cascade_conversation_delete_tool_data();
  END IF;
END
$$;
