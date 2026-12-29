-- SPDX-License-Identifier: MIT
-- Match the active-profile write admission of other encrypted sync rows.
BEGIN;
SET LOCAL lock_timeout = '5s';

DROP POLICY "Users can insert own agent runs" ON public.sync_agent_runs;
CREATE POLICY "Users can insert own agent runs" ON public.sync_agent_runs
  FOR INSERT TO authenticated
  WITH CHECK (
    auth.uid() = user_id
    AND (SELECT public.can_user_sync((SELECT auth.uid())))
    AND (SELECT public.is_sync_profile_active((SELECT auth.uid())))
  );

DROP POLICY "Users can update own agent runs" ON public.sync_agent_runs;
CREATE POLICY "Users can update own agent runs" ON public.sync_agent_runs
  FOR UPDATE TO authenticated
  USING (
    auth.uid() = user_id
    AND (SELECT public.is_sync_profile_active((SELECT auth.uid())))
  )
  WITH CHECK (
    auth.uid() = user_id
    AND (SELECT public.can_user_sync((SELECT auth.uid())))
    AND (SELECT public.is_sync_profile_active((SELECT auth.uid())))
  );

COMMIT;
