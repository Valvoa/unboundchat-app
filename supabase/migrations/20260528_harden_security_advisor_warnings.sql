-- SPDX-License-Identifier: MIT
-- ============================================================
-- Harden Supabase security advisor warnings
-- ============================================================
-- - Make the diagnostic sync policy view use invoker privileges.
-- - Restrict that diagnostic view to the service role.
-- - Add explicit search_path settings to older helper functions.
-- - Ensure SECURITY DEFINER cleanup cannot target another user.
-- ============================================================

ALTER VIEW IF EXISTS public.sync_policy_audit SET (security_invoker = true);

DO $$
BEGIN
  IF to_regclass('public.sync_policy_audit') IS NOT NULL THEN
    REVOKE ALL ON TABLE public.sync_policy_audit FROM PUBLIC;
    REVOKE ALL ON TABLE public.sync_policy_audit FROM anon;
    REVOKE ALL ON TABLE public.sync_policy_audit FROM authenticated;
    GRANT SELECT ON TABLE public.sync_policy_audit TO service_role;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION public.cascade_conversation_delete()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF NEW.is_deleted = true AND OLD.is_deleted = false THEN
    UPDATE public.sync_messages
    SET is_deleted = true, updated_at = pg_catalog.now()
    WHERE conversation_sync_id = NEW.sync_id
      AND user_id = NEW.user_id
      AND is_deleted = false;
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
  IF NEW.is_deleted = true AND OLD.is_deleted = false THEN
    UPDATE public.sync_attachments
    SET is_deleted = true, updated_at = pg_catalog.now()
    WHERE message_sync_id = NEW.sync_id
      AND user_id = NEW.user_id
      AND is_deleted = false;
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.cleanup_orphan_messages(p_user_id UUID)
RETURNS TABLE(cleaned_messages INT, cleaned_attachments INT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_msg_count INT;
  v_att_count INT;
BEGIN
  IF p_user_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Cannot clean another user''s sync data'
      USING ERRCODE = '42501';
  END IF;

  -- Mark orphan messages as deleted (conversation is deleted but message is not).
  WITH updated AS (
    UPDATE public.sync_messages m
    SET is_deleted = true, updated_at = pg_catalog.now()
    FROM public.sync_conversations c
    WHERE m.conversation_sync_id = c.sync_id
      AND m.user_id = c.user_id
      AND c.is_deleted = true
      AND m.is_deleted = false
      AND m.user_id = p_user_id
    RETURNING m.sync_id
  )
  SELECT COUNT(*) INTO v_msg_count FROM updated;

  -- Mark orphan attachments as deleted (message is deleted but attachment is not).
  WITH updated AS (
    UPDATE public.sync_attachments a
    SET is_deleted = true, updated_at = pg_catalog.now()
    FROM public.sync_messages m
    WHERE a.message_sync_id = m.sync_id
      AND a.user_id = m.user_id
      AND m.is_deleted = true
      AND a.is_deleted = false
      AND a.user_id = p_user_id
    RETURNING a.sync_id
  )
  SELECT COUNT(*) INTO v_att_count FROM updated;

  RETURN QUERY SELECT v_msg_count, v_att_count;
END;
$$;

REVOKE ALL ON FUNCTION public.cleanup_orphan_messages(UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.cleanup_orphan_messages(UUID) FROM anon;
REVOKE ALL ON FUNCTION public.cleanup_orphan_messages(UUID) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.cleanup_orphan_messages(UUID) TO service_role;

CREATE OR REPLACE FUNCTION public.cascade_conversation_delete_tool_data()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF NEW.is_deleted = true AND OLD.is_deleted = false THEN
    UPDATE public.sync_tool_data
    SET is_deleted = true, updated_at = pg_catalog.now()
    WHERE conversation_sync_id = NEW.sync_id
      AND user_id = NEW.user_id
      AND is_deleted = false;
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.prune_inactive_devices()
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  pruned_count INTEGER;
BEGIN
  UPDATE public.user_devices
  SET is_active = FALSE
  WHERE is_active = TRUE
    AND last_active_at < pg_catalog.now() - INTERVAL '90 days';

  GET DIAGNOSTICS pruned_count = ROW_COUNT;
  RETURN pruned_count;
END;
$$;

REVOKE ALL ON FUNCTION public.prune_inactive_devices() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.prune_inactive_devices() FROM anon;
REVOKE ALL ON FUNCTION public.prune_inactive_devices() FROM authenticated;
GRANT EXECUTE ON FUNCTION public.prune_inactive_devices() TO service_role;

-- Existing live helper created outside the tracked migrations. Keep the
-- signature/body intact and only pin its search path.
DO $$
BEGIN
  IF to_regprocedure('public.list_promo_users()') IS NOT NULL THEN
    ALTER FUNCTION public.list_promo_users() SET search_path = '';
  END IF;
END $$;

-- The subscription gate only needs caller privileges: users can read their own
-- subscription row through RLS, and the function should never answer for a
-- different user id.
CREATE OR REPLACE FUNCTION public.can_user_sync(check_user_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  sub RECORD;
  current_user_id UUID := auth.uid();
BEGIN
  IF current_user_id IS NULL OR current_user_id <> check_user_id THEN
    RETURN FALSE;
  END IF;

  -- Launch promotion: all authenticated users can sync until July 1, 2026.
  IF pg_catalog.now() < TIMESTAMP '2026-07-01 23:59:59' THEN
    RETURN TRUE;
  END IF;

  SELECT
    is_pro,
    status,
    subscription_expires_at,
    has_promo_access,
    promo_access_expires_at,
    trial_expires_at
  INTO sub
  FROM public.user_subscriptions
  WHERE user_id = check_user_id;

  IF NOT FOUND THEN
    RETURN FALSE;
  END IF;

  IF sub.is_pro = TRUE AND sub.status IN ('active', 'cancelled', 'grace_period') THEN
    RETURN TRUE;
  END IF;

  IF sub.has_promo_access = TRUE AND (
    sub.promo_access_expires_at IS NULL OR
    sub.promo_access_expires_at > pg_catalog.now()
  ) THEN
    RETURN TRUE;
  END IF;

  IF sub.trial_expires_at IS NOT NULL AND sub.trial_expires_at > pg_catalog.now() THEN
    RETURN TRUE;
  END IF;

  IF sub.subscription_expires_at IS NOT NULL AND
     sub.subscription_expires_at + INTERVAL '7 days' > pg_catalog.now() THEN
    RETURN TRUE;
  END IF;

  IF sub.has_promo_access = FALSE AND
     sub.promo_access_expires_at IS NOT NULL AND
     sub.promo_access_expires_at + INTERVAL '7 days' > pg_catalog.now() THEN
    RETURN TRUE;
  END IF;

  RETURN FALSE;
END;
$$;

-- Sync version increments only need invoker permissions and must be scoped to
-- the signed-in user's own profile.
CREATE OR REPLACE FUNCTION public.increment_sync_version(p_user_id UUID)
RETURNS VOID
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
BEGIN
  IF p_user_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Cannot increment another user''s sync version'
      USING ERRCODE = '42501';
  END IF;

  UPDATE public.user_sync_profiles
  SET sync_version = sync_version + 1,
      updated_at = pg_catalog.now()
  WHERE id = p_user_id;
END;
$$;

-- Functions that already validate auth.uid() can run as invoker and avoid
-- exposed SECURITY DEFINER warnings.
DO $$
DECLARE
  fn regprocedure;
BEGIN
  FOREACH fn IN ARRAY ARRAY[
    to_regprocedure('public.increment_own_failed_decryption_attempts()'),
    to_regprocedure('public.reset_own_failed_decryption_attempts()'),
    to_regprocedure('public.is_sync_profile_active(uuid)'),
    to_regprocedure('public.upsert_daily_metric(text, date, text, integer, text)'),
    to_regprocedure('public.upsert_feature_usage(text, text, date, integer)')
  ] LOOP
    IF fn IS NOT NULL THEN
      EXECUTE format('ALTER FUNCTION %s SECURITY INVOKER', fn);
      EXECUTE format('ALTER FUNCTION %s SET search_path TO %L', fn, '');
    END IF;
  END LOOP;
END $$;

-- Remove default PUBLIC/anon execution from SECURITY DEFINER functions. Grant
-- back only the functions that the app intentionally calls.
DO $$
DECLARE
  service_only regprocedure;
  authenticated_only regprocedure;
  public_rpc regprocedure;
BEGIN
  FOREACH service_only IN ARRAY ARRAY[
    to_regprocedure('public.admin_delete_user_data(uuid)'),
    to_regprocedure('public.admin_get_aggregate_stats()'),
    to_regprocedure('public.admin_get_cost_summary()'),
    to_regprocedure('public.admin_get_funnel_stats(integer)'),
    to_regprocedure('public.admin_get_inactive_users(integer)'),
    to_regprocedure('public.admin_get_user_stats()'),
    to_regprocedure('public.grant_promo_access(uuid, text, timestamp with time zone, text)'),
    to_regprocedure('public.grant_promo_access_by_email(text, text, timestamp with time zone, text)'),
    to_regprocedure('public.list_promo_users()'),
    to_regprocedure('public.revoke_promo_access(uuid)'),
    to_regprocedure('public.revoke_promo_access_by_email(text)'),
    to_regprocedure('public.cleanup_orphan_messages(uuid)'),
    to_regprocedure('public.prune_inactive_devices()')
  ] LOOP
    IF service_only IS NOT NULL THEN
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC', service_only);
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM anon', service_only);
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM authenticated', service_only);
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', service_only);
    END IF;
  END LOOP;

  FOREACH authenticated_only IN ARRAY ARRAY[
    to_regprocedure('public.start_own_trial(text)'),
    to_regprocedure('public.increment_own_failed_decryption_attempts()'),
    to_regprocedure('public.reset_own_failed_decryption_attempts()'),
    to_regprocedure('public.increment_sync_version(uuid)')
  ] LOOP
    IF authenticated_only IS NOT NULL THEN
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC', authenticated_only);
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM anon', authenticated_only);
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', authenticated_only);
    END IF;
  END LOOP;

  FOREACH public_rpc IN ARRAY ARRAY[
    to_regprocedure('public.can_user_sync(uuid)'),
    to_regprocedure('public.is_sync_profile_active(uuid)'),
    to_regprocedure('public.upsert_daily_metric(text, date, text, integer, text)'),
    to_regprocedure('public.upsert_feature_usage(text, text, date, integer)')
  ] LOOP
    IF public_rpc IS NOT NULL THEN
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC', public_rpc);
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO anon', public_rpc);
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', public_rpc);
    END IF;
  END LOOP;
END $$;

-- Rewrite sync/user-device policies so auth.uid() is evaluated once per query.
DROP POLICY IF EXISTS "Users can view own conversations" ON public.sync_conversations;
DROP POLICY IF EXISTS "Users can insert own conversations" ON public.sync_conversations;
DROP POLICY IF EXISTS "Users can update own conversations" ON public.sync_conversations;
DROP POLICY IF EXISTS "Users can delete own conversations" ON public.sync_conversations;
CREATE POLICY "Users can view own conversations" ON public.sync_conversations
  FOR SELECT USING (user_id = (SELECT auth.uid()));
CREATE POLICY "Users can insert own conversations" ON public.sync_conversations
  FOR INSERT WITH CHECK (
    user_id = (SELECT auth.uid())
    AND public.can_user_sync((SELECT auth.uid()))
    AND public.is_sync_profile_active((SELECT auth.uid()))
  );
CREATE POLICY "Users can update own conversations" ON public.sync_conversations
  FOR UPDATE
  USING (
    user_id = (SELECT auth.uid())
    AND public.is_sync_profile_active((SELECT auth.uid()))
  )
  WITH CHECK (
    user_id = (SELECT auth.uid())
    AND public.can_user_sync((SELECT auth.uid()))
    AND public.is_sync_profile_active((SELECT auth.uid()))
  );
CREATE POLICY "Users can delete own conversations" ON public.sync_conversations
  FOR DELETE USING (user_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS "Users can view own messages" ON public.sync_messages;
DROP POLICY IF EXISTS "Users can insert own messages" ON public.sync_messages;
DROP POLICY IF EXISTS "Users can update own messages" ON public.sync_messages;
DROP POLICY IF EXISTS "Users can delete own messages" ON public.sync_messages;
CREATE POLICY "Users can view own messages" ON public.sync_messages
  FOR SELECT USING (user_id = (SELECT auth.uid()));
CREATE POLICY "Users can insert own messages" ON public.sync_messages
  FOR INSERT WITH CHECK (
    user_id = (SELECT auth.uid())
    AND public.can_user_sync((SELECT auth.uid()))
    AND public.is_sync_profile_active((SELECT auth.uid()))
  );
CREATE POLICY "Users can update own messages" ON public.sync_messages
  FOR UPDATE
  USING (
    user_id = (SELECT auth.uid())
    AND public.is_sync_profile_active((SELECT auth.uid()))
  )
  WITH CHECK (
    user_id = (SELECT auth.uid())
    AND public.can_user_sync((SELECT auth.uid()))
    AND public.is_sync_profile_active((SELECT auth.uid()))
  );
CREATE POLICY "Users can delete own messages" ON public.sync_messages
  FOR DELETE USING (user_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS "Users can view own attachments" ON public.sync_attachments;
DROP POLICY IF EXISTS "Users can insert own attachments" ON public.sync_attachments;
DROP POLICY IF EXISTS "Users can update own attachments" ON public.sync_attachments;
DROP POLICY IF EXISTS "Users can delete own attachments" ON public.sync_attachments;
CREATE POLICY "Users can view own attachments" ON public.sync_attachments
  FOR SELECT USING (user_id = (SELECT auth.uid()));
CREATE POLICY "Users can insert own attachments" ON public.sync_attachments
  FOR INSERT WITH CHECK (
    user_id = (SELECT auth.uid())
    AND public.can_user_sync((SELECT auth.uid()))
    AND public.is_sync_profile_active((SELECT auth.uid()))
  );
CREATE POLICY "Users can update own attachments" ON public.sync_attachments
  FOR UPDATE
  USING (
    user_id = (SELECT auth.uid())
    AND public.is_sync_profile_active((SELECT auth.uid()))
  )
  WITH CHECK (
    user_id = (SELECT auth.uid())
    AND public.can_user_sync((SELECT auth.uid()))
    AND public.is_sync_profile_active((SELECT auth.uid()))
  );
CREATE POLICY "Users can delete own attachments" ON public.sync_attachments
  FOR DELETE USING (user_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS "Users can view own folders" ON public.sync_folders;
DROP POLICY IF EXISTS "Users can insert own folders" ON public.sync_folders;
DROP POLICY IF EXISTS "Users can update own folders" ON public.sync_folders;
DROP POLICY IF EXISTS "Users can delete own folders" ON public.sync_folders;
CREATE POLICY "Users can view own folders" ON public.sync_folders
  FOR SELECT USING (user_id = (SELECT auth.uid()));
CREATE POLICY "Users can insert own folders" ON public.sync_folders
  FOR INSERT WITH CHECK (
    user_id = (SELECT auth.uid())
    AND public.can_user_sync((SELECT auth.uid()))
    AND public.is_sync_profile_active((SELECT auth.uid()))
  );
CREATE POLICY "Users can update own folders" ON public.sync_folders
  FOR UPDATE
  USING (
    user_id = (SELECT auth.uid())
    AND public.is_sync_profile_active((SELECT auth.uid()))
  )
  WITH CHECK (
    user_id = (SELECT auth.uid())
    AND public.can_user_sync((SELECT auth.uid()))
    AND public.is_sync_profile_active((SELECT auth.uid()))
  );
CREATE POLICY "Users can delete own folders" ON public.sync_folders
  FOR DELETE USING (user_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS "Users can select own tool data" ON public.sync_tool_data;
DROP POLICY IF EXISTS "Users can insert own tool data" ON public.sync_tool_data;
DROP POLICY IF EXISTS "Users can update own tool data" ON public.sync_tool_data;
DROP POLICY IF EXISTS "Users can delete own tool data" ON public.sync_tool_data;
CREATE POLICY "Users can select own tool data" ON public.sync_tool_data
  FOR SELECT TO authenticated USING (user_id = (SELECT auth.uid()));
CREATE POLICY "Users can insert own tool data" ON public.sync_tool_data
  FOR INSERT TO authenticated WITH CHECK (
    user_id = (SELECT auth.uid())
    AND public.can_user_sync((SELECT auth.uid()))
    AND public.is_sync_profile_active((SELECT auth.uid()))
  );
CREATE POLICY "Users can update own tool data" ON public.sync_tool_data
  FOR UPDATE TO authenticated
  USING (
    user_id = (SELECT auth.uid())
    AND public.is_sync_profile_active((SELECT auth.uid()))
  )
  WITH CHECK (
    user_id = (SELECT auth.uid())
    AND public.can_user_sync((SELECT auth.uid()))
    AND public.is_sync_profile_active((SELECT auth.uid()))
  );
CREATE POLICY "Users can delete own tool data" ON public.sync_tool_data
  FOR DELETE TO authenticated USING (user_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS "Users can read own cost events" ON public.sync_cost_events;
DROP POLICY IF EXISTS "Users can insert own cost events" ON public.sync_cost_events;
DROP POLICY IF EXISTS "Users can update own cost events" ON public.sync_cost_events;
CREATE POLICY "Users can read own cost events" ON public.sync_cost_events
  FOR SELECT USING (user_id = (SELECT auth.uid()));
CREATE POLICY "Users can insert own cost events" ON public.sync_cost_events
  FOR INSERT WITH CHECK (
    user_id = (SELECT auth.uid())
    AND public.can_user_sync((SELECT auth.uid()))
    AND public.is_sync_profile_active((SELECT auth.uid()))
  );
CREATE POLICY "Users can update own cost events" ON public.sync_cost_events
  FOR UPDATE
  USING (
    user_id = (SELECT auth.uid())
    AND public.is_sync_profile_active((SELECT auth.uid()))
  )
  WITH CHECK (
    user_id = (SELECT auth.uid())
    AND public.can_user_sync((SELECT auth.uid()))
    AND public.is_sync_profile_active((SELECT auth.uid()))
  );

DROP POLICY IF EXISTS user_devices_select ON public.user_devices;
DROP POLICY IF EXISTS user_devices_insert ON public.user_devices;
DROP POLICY IF EXISTS user_devices_update ON public.user_devices;
DROP POLICY IF EXISTS user_devices_delete ON public.user_devices;
CREATE POLICY user_devices_select ON public.user_devices
  FOR SELECT USING (user_id = (SELECT auth.uid()));
CREATE POLICY user_devices_insert ON public.user_devices
  FOR INSERT WITH CHECK (user_id = (SELECT auth.uid()));
CREATE POLICY user_devices_update ON public.user_devices
  FOR UPDATE USING (user_id = (SELECT auth.uid()))
  WITH CHECK (user_id = (SELECT auth.uid()));
CREATE POLICY user_devices_delete ON public.user_devices
  FOR DELETE USING (user_id = (SELECT auth.uid()));

-- Tighten public analytics write policies while keeping anonymous telemetry
-- compatible with current clients.
DROP POLICY IF EXISTS "Allow authenticated reads" ON public.app_logs;
DROP POLICY IF EXISTS "Allow anonymous inserts" ON public.app_logs;
DROP POLICY IF EXISTS "Allow authenticated inserts" ON public.app_logs;
CREATE POLICY "Allow anonymous inserts" ON public.app_logs
  FOR INSERT TO anon
  WITH CHECK (
    level IN ('debug', 'info', 'warning', 'error', 'fatal')
    AND char_length(message) BETWEEN 1 AND 4096
    AND (device_id IS NULL OR char_length(device_id) BETWEEN 1 AND 128)
  );
CREATE POLICY "Allow authenticated inserts" ON public.app_logs
  FOR INSERT TO authenticated
  WITH CHECK (
    level IN ('debug', 'info', 'warning', 'error', 'fatal')
    AND char_length(message) BETWEEN 1 AND 4096
    AND (device_id IS NULL OR char_length(device_id) BETWEEN 1 AND 128)
  );
CREATE POLICY "Service role reads logs" ON public.app_logs
  FOR SELECT TO service_role USING (true);

DROP POLICY IF EXISTS "anon_insert_milestones" ON public.user_milestones;
DROP POLICY IF EXISTS "auth_insert_milestones" ON public.user_milestones;
CREATE POLICY "anon_insert_milestones" ON public.user_milestones
  FOR INSERT TO anon WITH CHECK (
    char_length(device_id) BETWEEN 1 AND 128
    AND milestone IN ('install', 'api_key_added', 'first_message', 'first_conversation')
  );
CREATE POLICY "auth_insert_milestones" ON public.user_milestones
  FOR INSERT TO authenticated WITH CHECK (
    char_length(device_id) BETWEEN 1 AND 128
    AND milestone IN ('install', 'api_key_added', 'first_message', 'first_conversation')
  );

DROP POLICY IF EXISTS "anon_insert_dau" ON public.daily_active_users;
DROP POLICY IF EXISTS "auth_insert_dau" ON public.daily_active_users;
DROP POLICY IF EXISTS "anon_update_dau" ON public.daily_active_users;
DROP POLICY IF EXISTS "auth_update_dau" ON public.daily_active_users;
CREATE POLICY "anon_insert_dau" ON public.daily_active_users
  FOR INSERT TO anon WITH CHECK (
    char_length(device_id) BETWEEN 1 AND 128
    AND session_count >= 0
    AND total_duration_seconds >= 0
    AND messages_sent >= 0
  );
CREATE POLICY "auth_insert_dau" ON public.daily_active_users
  FOR INSERT TO authenticated WITH CHECK (
    char_length(device_id) BETWEEN 1 AND 128
    AND session_count >= 0
    AND total_duration_seconds >= 0
    AND messages_sent >= 0
  );
CREATE POLICY "anon_update_dau" ON public.daily_active_users
  FOR UPDATE TO anon
  USING (char_length(device_id) BETWEEN 1 AND 128)
  WITH CHECK (
    char_length(device_id) BETWEEN 1 AND 128
    AND session_count >= 0
    AND total_duration_seconds >= 0
    AND messages_sent >= 0
  );
CREATE POLICY "auth_update_dau" ON public.daily_active_users
  FOR UPDATE TO authenticated
  USING (char_length(device_id) BETWEEN 1 AND 128)
  WITH CHECK (
    char_length(device_id) BETWEEN 1 AND 128
    AND session_count >= 0
    AND total_duration_seconds >= 0
    AND messages_sent >= 0
  );

DROP POLICY IF EXISTS "anon_insert_feature" ON public.feature_usage;
DROP POLICY IF EXISTS "auth_insert_feature" ON public.feature_usage;
DROP POLICY IF EXISTS "anon_update_feature" ON public.feature_usage;
DROP POLICY IF EXISTS "auth_update_feature" ON public.feature_usage;
CREATE POLICY "anon_insert_feature" ON public.feature_usage
  FOR INSERT TO anon WITH CHECK (
    char_length(device_id) BETWEEN 1 AND 128
    AND char_length(feature_name) BETWEEN 1 AND 128
    AND usage_count >= 0
  );
CREATE POLICY "auth_insert_feature" ON public.feature_usage
  FOR INSERT TO authenticated WITH CHECK (
    char_length(device_id) BETWEEN 1 AND 128
    AND char_length(feature_name) BETWEEN 1 AND 128
    AND usage_count >= 0
  );
CREATE POLICY "anon_update_feature" ON public.feature_usage
  FOR UPDATE TO anon
  USING (
    char_length(device_id) BETWEEN 1 AND 128
    AND char_length(feature_name) BETWEEN 1 AND 128
  )
  WITH CHECK (
    char_length(device_id) BETWEEN 1 AND 128
    AND char_length(feature_name) BETWEEN 1 AND 128
    AND usage_count >= 0
  );
CREATE POLICY "auth_update_feature" ON public.feature_usage
  FOR UPDATE TO authenticated
  USING (
    char_length(device_id) BETWEEN 1 AND 128
    AND char_length(feature_name) BETWEEN 1 AND 128
  )
  WITH CHECK (
    char_length(device_id) BETWEEN 1 AND 128
    AND char_length(feature_name) BETWEEN 1 AND 128
    AND usage_count >= 0
  );

-- Service-role-only tables intentionally have no client access, but the advisor
-- expects at least one policy when RLS is enabled.
DO $$
BEGIN
  IF to_regclass('public.free_tier_usage') IS NOT NULL THEN
    DROP POLICY IF EXISTS "Service role manages free tier usage" ON public.free_tier_usage;
    CREATE POLICY "Service role manages free tier usage" ON public.free_tier_usage
      FOR ALL TO service_role USING (true) WITH CHECK (true);
  END IF;

  IF to_regclass('public.free_tier_client_usage') IS NOT NULL THEN
    DROP POLICY IF EXISTS "Service role manages free tier client usage" ON public.free_tier_client_usage;
    CREATE POLICY "Service role manages free tier client usage" ON public.free_tier_client_usage
      FOR ALL TO service_role USING (true) WITH CHECK (true);
  END IF;
END $$;
