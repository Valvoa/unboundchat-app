-- SPDX-License-Identifier: MIT
-- Rolls back the agent-run write-policy migration after a committed apply.
-- Never applied automatically; only on the operator's announced rollback.
-- When rolling back the reset finish format too, run its rollback first.
BEGIN;
SET LOCAL lock_timeout = '5s';

-- Restore the ownership and entitlement checks from the helper-hoisting migration.
DROP POLICY "Users can insert own agent runs" ON public.sync_agent_runs;
CREATE POLICY "Users can insert own agent runs" ON public.sync_agent_runs
  FOR INSERT
  TO authenticated
  WITH CHECK (
    auth.uid() = user_id
    AND (SELECT public.can_user_sync((SELECT auth.uid())))
  );

DROP POLICY "Users can update own agent runs" ON public.sync_agent_runs;
CREATE POLICY "Users can update own agent runs" ON public.sync_agent_runs
  FOR UPDATE
  TO authenticated
  USING (auth.uid() = user_id)
  WITH CHECK (
    auth.uid() = user_id
    AND (SELECT public.can_user_sync((SELECT auth.uid())))
  );

COMMIT;
