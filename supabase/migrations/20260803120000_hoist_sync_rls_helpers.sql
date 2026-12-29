-- SPDX-License-Identifier: MIT
-- Evaluate row-independent sync authorization helpers once per statement.
--
-- Scalar subqueries make PostgreSQL plan these auth.uid()-only predicates as
-- InitPlans instead of invoking them once for every candidate row. The helper
-- arguments, policy commands, roles, and USING/WITH CHECK split are unchanged.
--
-- Every rewritten policy is semantically identical to the one it replaces.
-- ALTER POLICY takes an AccessExclusiveLock on each table, so the lock_timeout
-- below keeps a replay from queueing behind live traffic.














SET lock_timeout = '5s';

BEGIN;

-- These helpers only read statement-stable authentication and table state.
ALTER FUNCTION public.can_user_sync(UUID) STABLE;
ALTER FUNCTION public.is_sync_read_format_compatible(UUID) STABLE;

-- is_current_sync_session_generation writes the first session-generation
-- binding, and is_sync_profile_active invokes it. Both must remain VOLATILE.

DO $$
DECLARE
  table_name TEXT;
  label TEXT;
BEGIN
  FOREACH table_name IN ARRAY ARRAY[
    'sync_folders',
    'sync_conversations',
    'sync_messages',
    'sync_tool_data',
    'sync_agent_memories',
    'sync_attachments'
  ] LOOP
    label := pg_catalog.replace(table_name, 'sync_', '');

    EXECUTE pg_catalog.format(
      'ALTER POLICY %I ON public.%I USING ('
      'user_id = (SELECT auth.uid()) '
      'AND (SELECT public.is_sync_read_format_compatible('
      '(SELECT auth.uid()))))',
      'Users can view own ' || label,
      table_name
    );

    EXECUTE pg_catalog.format(
      'ALTER POLICY %I ON public.%I WITH CHECK ('
      'user_id = (SELECT auth.uid()) '
      'AND (SELECT public.can_user_sync((SELECT auth.uid()))) '
      'AND (SELECT public.is_sync_profile_active('
      '(SELECT auth.uid()))))',
      'Users can insert own ' || label,
      table_name
    );

    EXECUTE pg_catalog.format(
      'ALTER POLICY %I ON public.%I USING ('
      'user_id = (SELECT auth.uid()) '
      'AND (SELECT public.is_sync_read_format_compatible('
      '(SELECT auth.uid()))) '
      'AND (SELECT public.is_sync_profile_active('
      '(SELECT auth.uid())))) '
      'WITH CHECK ('
      'user_id = (SELECT auth.uid()) '
      'AND (SELECT public.can_user_sync((SELECT auth.uid()))) '
      'AND (SELECT public.is_sync_profile_active('
      '(SELECT auth.uid()))))',
      'Users can update own ' || label,
      table_name
    );

    EXECUTE pg_catalog.format(
      'ALTER POLICY %I ON public.%I USING ('
      'user_id = (SELECT auth.uid()) '
      'AND (SELECT public.is_sync_read_format_compatible('
      '(SELECT auth.uid()))) '
      'AND (SELECT public.is_current_sync_session_generation('
      '(SELECT auth.uid()))))',
      'Users can delete own ' || label,
      table_name
    );
  END LOOP;
END
$$;

ALTER POLICY "Users can view own sync profile"
  ON public.user_sync_profiles
  USING (
    id = (SELECT auth.uid())
    AND (SELECT public.is_sync_read_format_compatible((SELECT auth.uid())))
  );

ALTER POLICY "Users can insert own sync profile"
  ON public.user_sync_profiles
  WITH CHECK (
    id = (SELECT auth.uid())
    AND (SELECT public.can_user_sync((SELECT auth.uid())))
  );

ALTER POLICY "Users can update own sync profile"
  ON public.user_sync_profiles
  USING (
    id = (SELECT auth.uid())
    AND (SELECT public.is_current_sync_session_generation(
      (SELECT auth.uid())
    ))
    AND (SELECT public.can_user_sync((SELECT auth.uid())))
  )
  WITH CHECK (
    id = (SELECT auth.uid())
    AND (SELECT public.is_current_sync_session_generation(
      (SELECT auth.uid())
    ))
    AND (SELECT public.can_user_sync((SELECT auth.uid())))
  );

ALTER POLICY "Users can insert own cost events"
  ON public.sync_cost_events
  WITH CHECK (
    user_id = (SELECT auth.uid())
    AND (SELECT public.can_user_sync((SELECT auth.uid())))
    AND (SELECT public.is_sync_profile_active((SELECT auth.uid())))
  );

ALTER POLICY "Users can update own cost events"
  ON public.sync_cost_events
  USING (
    user_id = (SELECT auth.uid())
    AND (SELECT public.is_sync_profile_active((SELECT auth.uid())))
  )
  WITH CHECK (
    user_id = (SELECT auth.uid())
    AND (SELECT public.can_user_sync((SELECT auth.uid())))
    AND (SELECT public.is_sync_profile_active((SELECT auth.uid())))
  );

ALTER POLICY "Users can insert own agent runs"
  ON public.sync_agent_runs
  WITH CHECK (
    auth.uid() = user_id
    AND (SELECT public.can_user_sync((SELECT auth.uid())))
  );

ALTER POLICY "Users can update own agent runs"
  ON public.sync_agent_runs
  USING (auth.uid() = user_id)
  WITH CHECK (
    auth.uid() = user_id
    AND (SELECT public.can_user_sync((SELECT auth.uid())))
  );

COMMIT;
