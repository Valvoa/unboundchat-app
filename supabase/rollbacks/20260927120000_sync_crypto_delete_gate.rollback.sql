-- SPDX-License-Identifier: MIT
-- Rolls back the sync DELETE gate after a committed apply.
-- Never applied automatically; only on the operator's announced rollback.
BEGIN;
SET LOCAL lock_timeout = '5s';

-- Hold the matching ledger row until this transaction removes it and commits.
DO $$
BEGIN
  PERFORM 1
  FROM supabase_migrations.schema_migrations
  WHERE version = '20260927120000'
    AND name = 'sync_crypto_delete_gate'
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Rollback refused: migration 20260927120000 (sync_crypto_delete_gate) is missing or mismatched in the ledger';
  END IF;
END;
$$;

-- Restore the six DELETE predicates from the helper-hoisting migration.
ALTER POLICY "Users can delete own folders"
  ON public.sync_folders
  USING (
    user_id = (SELECT auth.uid())
    AND (SELECT public.is_sync_read_format_compatible((SELECT auth.uid())))
    AND (SELECT public.is_current_sync_session_generation((SELECT auth.uid())))
  );

ALTER POLICY "Users can delete own conversations"
  ON public.sync_conversations
  USING (
    user_id = (SELECT auth.uid())
    AND (SELECT public.is_sync_read_format_compatible((SELECT auth.uid())))
    AND (SELECT public.is_current_sync_session_generation((SELECT auth.uid())))
  );

ALTER POLICY "Users can delete own messages"
  ON public.sync_messages
  USING (
    user_id = (SELECT auth.uid())
    AND (SELECT public.is_sync_read_format_compatible((SELECT auth.uid())))
    AND (SELECT public.is_current_sync_session_generation((SELECT auth.uid())))
  );

ALTER POLICY "Users can delete own tool_data"
  ON public.sync_tool_data
  USING (
    user_id = (SELECT auth.uid())
    AND (SELECT public.is_sync_read_format_compatible((SELECT auth.uid())))
    AND (SELECT public.is_current_sync_session_generation((SELECT auth.uid())))
  );

ALTER POLICY "Users can delete own agent_memories"
  ON public.sync_agent_memories
  USING (
    user_id = (SELECT auth.uid())
    AND (SELECT public.is_sync_read_format_compatible((SELECT auth.uid())))
    AND (SELECT public.is_current_sync_session_generation((SELECT auth.uid())))
  );

ALTER POLICY "Users can delete own attachments"
  ON public.sync_attachments
  USING (
    user_id = (SELECT auth.uid())
    AND (SELECT public.is_sync_read_format_compatible((SELECT auth.uid())))
    AND (SELECT public.is_current_sync_session_generation((SELECT auth.uid())))
  );

ALTER POLICY "Users can delete own agent runs"
  ON public.sync_agent_runs
  USING (auth.uid() = user_id);

ALTER POLICY "Users can delete own sync attachments"
  ON storage.objects
  USING (
    bucket_id = 'sync-attachments'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::TEXT
    AND public.is_sync_read_format_compatible((SELECT auth.uid()))
    AND public.is_current_sync_session_generation((SELECT auth.uid()))
  );

DO $$
DECLARE
  removed_rows BIGINT;
BEGIN
  DELETE FROM supabase_migrations.schema_migrations
  WHERE version = '20260927120000'
    AND name = 'sync_crypto_delete_gate';

  GET DIAGNOSTICS removed_rows = ROW_COUNT;
  IF removed_rows <> 1 THEN
    RAISE EXCEPTION 'Expected to remove one ledger row for migration 20260927120000 (sync_crypto_delete_gate), removed %', removed_rows;
  END IF;
END;
$$;

COMMIT;
