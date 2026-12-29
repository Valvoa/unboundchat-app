-- SPDX-License-Identifier: MIT
-- Keep cleanup available to expired subscribers, but require the same
-- ciphertext epoch as ordinary writes before an authenticated client deletes.
-- The format helper preserves pre-rollout behavior while each switch is off.
-- One transaction (repository rule for security changes): either every DELETE
-- policy follows the gate or none does. SET LOCAL lock_timeout makes a busy
-- table abort the whole change quickly instead of queueing behind live sync
-- traffic (an earlier all-tables policy change deadlocked); retry when quiet.
BEGIN;
SET LOCAL lock_timeout = '5s';

ALTER POLICY "Users can delete own folders"
  ON public.sync_folders
  USING (
    user_id = (SELECT auth.uid())
    AND (SELECT public.is_sync_read_format_compatible((SELECT auth.uid())))
    AND (SELECT public.is_current_sync_session_generation((SELECT auth.uid())))
    AND (SELECT public.is_sync_write_format_compatible((SELECT auth.uid())))
  );

ALTER POLICY "Users can delete own conversations"
  ON public.sync_conversations
  USING (
    user_id = (SELECT auth.uid())
    AND (SELECT public.is_sync_read_format_compatible((SELECT auth.uid())))
    AND (SELECT public.is_current_sync_session_generation((SELECT auth.uid())))
    AND (SELECT public.is_sync_write_format_compatible((SELECT auth.uid())))
  );

ALTER POLICY "Users can delete own messages"
  ON public.sync_messages
  USING (
    user_id = (SELECT auth.uid())
    AND (SELECT public.is_sync_read_format_compatible((SELECT auth.uid())))
    AND (SELECT public.is_current_sync_session_generation((SELECT auth.uid())))
    AND (SELECT public.is_sync_write_format_compatible((SELECT auth.uid())))
  );

ALTER POLICY "Users can delete own tool_data"
  ON public.sync_tool_data
  USING (
    user_id = (SELECT auth.uid())
    AND (SELECT public.is_sync_read_format_compatible((SELECT auth.uid())))
    AND (SELECT public.is_current_sync_session_generation((SELECT auth.uid())))
    AND (SELECT public.is_sync_write_format_compatible((SELECT auth.uid())))
  );

ALTER POLICY "Users can delete own agent_memories"
  ON public.sync_agent_memories
  USING (
    user_id = (SELECT auth.uid())
    AND (SELECT public.is_sync_read_format_compatible((SELECT auth.uid())))
    AND (SELECT public.is_current_sync_session_generation((SELECT auth.uid())))
    AND (SELECT public.is_sync_write_format_compatible((SELECT auth.uid())))
  );

ALTER POLICY "Users can delete own attachments"
  ON public.sync_attachments
  USING (
    user_id = (SELECT auth.uid())
    AND (SELECT public.is_sync_read_format_compatible((SELECT auth.uid())))
    AND (SELECT public.is_current_sync_session_generation((SELECT auth.uid())))
    AND (SELECT public.is_sync_write_format_compatible((SELECT auth.uid())))
  );

-- Agent runs were added after the six-table rollout policy loop.
ALTER POLICY "Users can delete own agent runs"
  ON public.sync_agent_runs
  USING (
    auth.uid() = user_id
    AND (SELECT public.is_sync_write_format_compatible((SELECT auth.uid())))
  );

ALTER POLICY "Users can delete own sync attachments"
  ON storage.objects
  USING (
    bucket_id = 'sync-attachments'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::TEXT
    AND public.is_sync_read_format_compatible((SELECT auth.uid()))
    AND public.is_current_sync_session_generation((SELECT auth.uid()))
    AND (SELECT public.is_sync_write_format_compatible((SELECT auth.uid())))
  );

COMMIT;
