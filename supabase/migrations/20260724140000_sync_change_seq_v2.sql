-- SPDX-License-Identifier: MIT
-- Add a commit-order-safe v2 cursor to the six incremental sync pull tables.
--
-- This migration MUST run inside one explicit transaction, and opens it itself
-- rather than relying on a runner. This project deploys SQL through the
-- Supabase Management API, which executes in autocommit, and two statements
-- below silently or loudly break there:
--
--   * `LOCK TABLE` errors outright ("can only be used in transaction blocks");
--   * `CREATE TEMP TABLE ... ON COMMIT DROP` would be dropped the moment its
--     own statement committed, so the later INSERT that reads
--     `pg_temp.sync_change_backfill` would find nothing.
--
-- Wrapping the whole file also makes the backfill atomic: a failure part-way
-- rolls back rather than leaving half the tables carrying change_seq.
-- The lock and backfill must still run during a brief sync-write quiesce
-- window; this is not safe as a routine hot-path deploy.
BEGIN;

-- Stabilize the complete write set before backfill. Attachments do not receive
-- change_seq yet, but conversation/message cascades can touch them in the same
-- transaction.
LOCK TABLE
  public.sync_conversations,
  public.sync_messages,
  public.sync_attachments,
  public.sync_tool_data,
  public.sync_agent_memories,
  public.sync_folders,
  public.sync_cost_events
IN SHARE ROW EXCLUSIVE MODE;

CREATE TABLE public.user_sync_change_heads (
  user_id UUID PRIMARY KEY
    REFERENCES auth.users(id) ON DELETE CASCADE,
  committed_head BIGINT NOT NULL DEFAULT 0
    CHECK (committed_head >= 0),
  backfill_head BIGINT NOT NULL DEFAULT 0
    CHECK (backfill_head >= 0),
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

ALTER TABLE public.user_sync_change_heads ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.user_sync_change_heads
  FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.user_sync_change_heads TO service_role;

ALTER TABLE public.sync_folders
  ADD COLUMN change_seq BIGINT;
ALTER TABLE public.sync_conversations
  ADD COLUMN change_seq BIGINT;
ALTER TABLE public.sync_messages
  ADD COLUMN change_seq BIGINT;
ALTER TABLE public.sync_tool_data
  ADD COLUMN change_seq BIGINT;
ALTER TABLE public.sync_agent_memories
  ADD COLUMN change_seq BIGINT;
ALTER TABLE public.sync_cost_events
  ADD COLUMN change_seq BIGINT;

-- Give every pre-existing row one deterministic per-user sequence across all
-- six pull tables. This is a one-time baseline, not a reconstruction of
-- historical commit order.
CREATE TEMP TABLE sync_change_backfill
ON COMMIT DROP
AS
SELECT
  rows.user_id,
  rows.table_name,
  rows.sync_id,
  pg_catalog.row_number() OVER (
    PARTITION BY rows.user_id
    ORDER BY rows.sort_updated_at, rows.table_name, rows.sync_id
  )::BIGINT AS change_seq
FROM (
  SELECT
    user_id,
    'sync_folders'::TEXT AS table_name,
    sync_id,
    COALESCE(updated_at, created_at, 'epoch'::TIMESTAMPTZ)
      AS sort_updated_at
  FROM public.sync_folders
  UNION ALL
  SELECT
    user_id,
    'sync_conversations',
    sync_id,
    COALESCE(updated_at, created_at, 'epoch'::TIMESTAMPTZ)
  FROM public.sync_conversations
  UNION ALL
  SELECT
    user_id,
    'sync_messages',
    sync_id,
    COALESCE(updated_at, created_at, 'epoch'::TIMESTAMPTZ)
  FROM public.sync_messages
  UNION ALL
  SELECT
    user_id,
    'sync_tool_data',
    sync_id,
    COALESCE(updated_at, created_at, 'epoch'::TIMESTAMPTZ)
  FROM public.sync_tool_data
  UNION ALL
  SELECT
    user_id,
    'sync_agent_memories',
    sync_id,
    COALESCE(updated_at, created_at, 'epoch'::TIMESTAMPTZ)
  FROM public.sync_agent_memories
  UNION ALL
  SELECT
    user_id,
    'sync_cost_events',
    sync_id,
    COALESCE(updated_at, created_at, 'epoch'::TIMESTAMPTZ)
  FROM public.sync_cost_events
) AS rows;

DO $migration$
DECLARE
  table_name TEXT;
  invariant_trigger TEXT;
  invariant_state "char";
BEGIN
  FOREACH table_name IN ARRAY ARRAY[
    'sync_folders',
    'sync_conversations',
    'sync_messages',
    'sync_tool_data',
    'sync_agent_memories',
    'sync_cost_events'
  ] LOOP
    -- Cursor assignment is not a logical edit. The existing mutable guard
    -- would increment revisions/timestamps or reject legacy base revisions.
    -- Suspend only that trigger while writes are locked out; all ciphertext,
    -- parent, deletion and append-only guards remain active. DDL rolls back
    -- with the backfill on failure, including each trigger's original mode.
    invariant_trigger := 'trigger_' || table_name || '_invariants';
    SELECT registered.tgenabled INTO invariant_state
    FROM pg_catalog.pg_trigger AS registered
    WHERE registered.tgrelid = pg_catalog.to_regclass('public.' || table_name)
      AND registered.tgname = invariant_trigger
      AND registered.tgfoid = pg_catalog.to_regprocedure(
        'public.sync_apply_mutable_row_invariants()'
      );
    IF invariant_state IN ('O', 'A', 'R') THEN
      EXECUTE pg_catalog.format(
        'ALTER TABLE public.%I DISABLE TRIGGER %I',
        table_name, invariant_trigger
      );
    END IF;
    EXECUTE pg_catalog.format(
      'UPDATE public.%I AS target
       SET change_seq = source.change_seq
       FROM pg_temp.sync_change_backfill AS source
       WHERE source.table_name = %L
         AND source.user_id = target.user_id
         AND source.sync_id = target.sync_id',
      table_name,
      table_name
    );
    IF invariant_state IN ('O', 'A', 'R') THEN
      EXECUTE pg_catalog.format(
        'ALTER TABLE public.%I ENABLE %sTRIGGER %I',
        table_name,
        CASE invariant_state
          WHEN 'A' THEN 'ALWAYS '
          WHEN 'R' THEN 'REPLICA '
          ELSE ''
        END,
        invariant_trigger
      );
    END IF;
  END LOOP;
END
$migration$;

INSERT INTO public.user_sync_change_heads (
  user_id,
  committed_head,
  backfill_head
)
SELECT
  user_id,
  MAX(change_seq),
  MAX(change_seq)
FROM pg_temp.sync_change_backfill
GROUP BY user_id;

ALTER TABLE public.sync_folders
  ALTER COLUMN change_seq SET NOT NULL,
  ADD CONSTRAINT sync_folders_change_seq_positive CHECK (change_seq > 0);
ALTER TABLE public.sync_conversations
  ALTER COLUMN change_seq SET NOT NULL,
  ADD CONSTRAINT sync_conversations_change_seq_positive
    CHECK (change_seq > 0);
ALTER TABLE public.sync_messages
  ALTER COLUMN change_seq SET NOT NULL,
  ADD CONSTRAINT sync_messages_change_seq_positive CHECK (change_seq > 0);
ALTER TABLE public.sync_tool_data
  ALTER COLUMN change_seq SET NOT NULL,
  ADD CONSTRAINT sync_tool_data_change_seq_positive CHECK (change_seq > 0);
ALTER TABLE public.sync_agent_memories
  ALTER COLUMN change_seq SET NOT NULL,
  ADD CONSTRAINT sync_agent_memories_change_seq_positive
    CHECK (change_seq > 0);
ALTER TABLE public.sync_cost_events
  ALTER COLUMN change_seq SET NOT NULL,
  ADD CONSTRAINT sync_cost_events_change_seq_positive CHECK (change_seq > 0);

CREATE INDEX idx_sync_folders_user_change_seq_sync_id
  ON public.sync_folders (user_id, change_seq, sync_id);
CREATE INDEX idx_sync_conversations_user_change_seq_sync_id
  ON public.sync_conversations (user_id, change_seq, sync_id);
CREATE INDEX idx_sync_messages_user_change_seq_sync_id
  ON public.sync_messages (user_id, change_seq, sync_id);
CREATE INDEX idx_sync_tool_data_user_change_seq_sync_id
  ON public.sync_tool_data (user_id, change_seq, sync_id);
CREATE INDEX idx_sync_agent_memories_user_change_seq_sync_id
  ON public.sync_agent_memories (user_id, change_seq, sync_id);
CREATE INDEX idx_sync_cost_events_user_change_seq_sync_id
  ON public.sync_cost_events (user_id, change_seq, sync_id);

-- Acquire the authenticated user's head before PostgreSQL begins locking
-- target entity rows. This prevents head/entity lock inversion for ordinary
-- PostgREST writes and the server cascades they invoke.
CREATE OR REPLACE FUNCTION public.sync_prelock_change_head()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  current_user_id UUID := auth.uid();
BEGIN
  IF current_user_id IS NULL THEN
    -- Administrative writers fall back to the row-trigger lock below.
    -- Multi-user maintenance must lock head rows in user_id order itself or
    -- handle and retry SQLSTATE 40P01.
    RETURN NULL;
  END IF;

  INSERT INTO public.user_sync_change_heads (user_id)
  VALUES (current_user_id)
  ON CONFLICT (user_id) DO NOTHING;

  PERFORM 1
  FROM public.user_sync_change_heads AS head
  WHERE head.user_id = current_user_id
  FOR UPDATE;

  RETURN NULL;
END;
$function$;

-- Transactional counter allocation. Unlike nextval(), this mutation and its
-- row lock roll back with the caller.
CREATE OR REPLACE FUNCTION public.sync_assign_change_seq()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  next_change_seq BIGINT;
BEGIN
  IF NEW.user_id IS NULL THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514',
      MESSAGE = 'SYNC_CHANGE_USER_REQUIRED',
      DETAIL = pg_catalog.format('table=%s', TG_TABLE_NAME);
  END IF;

  INSERT INTO public.user_sync_change_heads AS head (
    user_id,
    committed_head,
    updated_at
  )
  VALUES (
    NEW.user_id,
    1,
    pg_catalog.clock_timestamp()
  )
  ON CONFLICT (user_id) DO UPDATE
  SET committed_head = head.committed_head + 1,
      updated_at = pg_catalog.clock_timestamp()
  RETURNING committed_head INTO next_change_seq;

  -- Never trust or preserve a client-supplied value.
  NEW.change_seq := next_change_seq;
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.sync_prelock_change_head()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.sync_assign_change_seq()
  FROM PUBLIC, anon, authenticated;

DO $triggers$
DECLARE
  table_name TEXT;
BEGIN
  FOREACH table_name IN ARRAY ARRAY[
    'sync_folders',
    'sync_conversations',
    'sync_messages',
    'sync_tool_data',
    'sync_agent_memories',
    'sync_cost_events'
  ] LOOP
    EXECUTE pg_catalog.format(
      'DROP TRIGGER IF EXISTS trigger_00_sync_change_head_prelock
       ON public.%I',
      table_name
    );
    EXECUTE pg_catalog.format(
      'CREATE TRIGGER trigger_00_sync_change_head_prelock
       BEFORE INSERT OR UPDATE ON public.%I
       FOR EACH STATEMENT
       EXECUTE FUNCTION public.sync_prelock_change_head()',
      table_name
    );

    EXECUTE pg_catalog.format(
      'DROP TRIGGER IF EXISTS trigger_zz_sync_change_seq
       ON public.%I',
      table_name
    );
    EXECUTE pg_catalog.format(
      'CREATE TRIGGER trigger_zz_sync_change_seq
       BEFORE INSERT OR UPDATE ON public.%I
       FOR EACH ROW
       EXECUTE FUNCTION public.sync_assign_change_seq()',
      table_name
    );
  END LOOP;
END
$triggers$;

-- PostgreSQL runs same-kind triggers alphabetically. "trigger_zz..." executes
-- after the current trigger_sync_* revision/ciphertext/append-only BEFORE ROW
-- guards, so a rejected write does not allocate a change sequence. The
-- statement-level pre-lock has already run before target row processing.

CREATE OR REPLACE FUNCTION public.get_sync_change_horizon()
RETURNS TABLE (
  protocol_version INTEGER,
  committed_head BIGINT,
  backfill_head BIGINT
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  current_user_id UUID := auth.uid();
BEGIN
  IF current_user_id IS NULL THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'AUTHENTICATION_REQUIRED';
  END IF;

  RETURN QUERY
  SELECT
    2,
    COALESCE(head.committed_head, 0),
    COALESCE(head.backfill_head, 0)
  FROM (VALUES (1)) AS singleton(value)
  LEFT JOIN public.user_sync_change_heads AS head
    ON head.user_id = current_user_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_sync_change_horizon()
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_sync_change_horizon()
  TO authenticated;

COMMIT;
