-- SPDX-License-Identifier: MIT
-- Remove the per-account Cloud Sync storage limit. No synced data is changed.
-- To only stop refusals, set enforced = FALSE instead (see the migration).
-- sync-blob-storage falls back to the older reservation call, so its deployed
-- version may stay.
-- Stop the recount job first: it reads the sync tables while it holds a counter.
-- Without it nothing finds freed space, so stop refusing in the same step. If the
-- part below gives up on a busy table, nobody is refused; run this file again.
BEGIN;
SET LOCAL lock_timeout = '500ms';
UPDATE private.sync_storage_limits SET enforced = FALSE;
SELECT cron.unschedule(jobid) FROM cron.job
WHERE jobname = 'unboundchat-sync-storage-recount-v1';
COMMIT;

BEGIN;
SET LOCAL lock_timeout = '500ms';
-- Lock every table this rollback changes at once and without waiting. If one is
-- busy, let go of all and retry, so it never waits for a client or for a recount
-- still running while it holds one up. Dropping the counters locks auth.users too.
DO $$
BEGIN
  FOR attempt IN 1..100 LOOP
    BEGIN
      LOCK TABLE private.sync_storage_usage, private.sync_storage_limits, auth.users,
        public.sync_folders, public.sync_conversations,
        public.sync_messages, public.sync_tool_data, public.sync_agent_memories,
        public.sync_agent_runs, public.sync_agent_skills, public.sync_agent_skill_files,
        public.sync_conversation_preferences, public.sync_tasks, public.sync_workspace_files,
        public.sync_attachments, public.sync_cost_events, public.user_sync_profiles
        IN ACCESS EXCLUSIVE MODE NOWAIT;
      RETURN;
    EXCEPTION WHEN lock_not_available THEN PERFORM pg_catalog.pg_sleep(0.2);
    END;
  END LOOP;
  RAISE EXCEPTION USING ERRCODE = '55P03', MESSAGE = 'sync tables stayed busy, run again';
END $$;

DROP FUNCTION private.guard_sync_storage() CASCADE;
DROP FUNCTION public.reserve_own_sync_blob_upload_sized(TEXT, TEXT, BIGINT, BIGINT),
  private.add_sync_storage(UUID, BIGINT, BIGINT, BOOLEAN), private.recount_sync_storage(),
  private.refuse_sync_storage(TEXT), private.sync_storage_row_sql(NAME);
DROP TABLE private.sync_storage_usage, private.sync_storage_limits;
NOTIFY pgrst, 'reload schema';
COMMIT;
