-- SPDX-License-Identifier: MIT
-- Contract legacy telemetry table writes after the RPC client has replaced
-- them.

DROP POLICY IF EXISTS "Allow anonymous inserts" ON public.app_logs;
DROP POLICY IF EXISTS "Allow authenticated inserts" ON public.app_logs;
DROP POLICY IF EXISTS "anon_insert_milestones" ON public.user_milestones;
DROP POLICY IF EXISTS "auth_insert_milestones" ON public.user_milestones;
DROP POLICY IF EXISTS "anon_insert_dau" ON public.daily_active_users;
DROP POLICY IF EXISTS "auth_insert_dau" ON public.daily_active_users;
DROP POLICY IF EXISTS "anon_update_dau" ON public.daily_active_users;
DROP POLICY IF EXISTS "auth_update_dau" ON public.daily_active_users;
DROP POLICY IF EXISTS "anon_insert_feature" ON public.feature_usage;
DROP POLICY IF EXISTS "auth_insert_feature" ON public.feature_usage;
DROP POLICY IF EXISTS "anon_update_feature" ON public.feature_usage;
DROP POLICY IF EXISTS "auth_update_feature" ON public.feature_usage;

REVOKE INSERT, UPDATE, DELETE, TRUNCATE
  ON public.app_logs,
     public.user_milestones,
     public.daily_active_users,
     public.feature_usage
  FROM anon, authenticated;
