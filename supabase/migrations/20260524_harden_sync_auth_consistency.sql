-- SPDX-License-Identifier: MIT
-- ============================================================
-- Harden Sync Auth and Subscription Write Boundaries
-- ============================================================
-- 1. Remove client-controlled subscription entitlement writes.
-- 2. Move trial creation behind a server-owned RPC with fixed duration.
-- 3. Prevent sync writes after a cloud profile is wiped/deleted.
-- ============================================================

-- Clients must not be able to write authoritative subscription fields.
REVOKE INSERT ON public.user_subscriptions FROM authenticated;
DROP POLICY IF EXISTS "Users can insert own subscription" ON public.user_subscriptions;

DROP FUNCTION IF EXISTS public.update_own_subscription(
  TEXT,
  BOOLEAN,
  TEXT,
  TIMESTAMPTZ,
  TIMESTAMPTZ,
  TEXT,
  BOOLEAN
);

-- Authenticated users may start exactly one fixed-duration Supabase trial.
-- Entitlement fields and expiry are server-controlled.
CREATE OR REPLACE FUNCTION public.start_own_trial(p_platform TEXT DEFAULT NULL)
RETURNS TABLE (
  trial_started_at TIMESTAMPTZ,
  trial_expires_at TIMESTAMPTZ,
  trial_platform TEXT
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  current_user_id UUID := auth.uid();
  normalized_platform TEXT;
  started_at TIMESTAMPTZ := NOW();
  expires_at TIMESTAMPTZ := started_at + INTERVAL '30 days';
  existing_started_at TIMESTAMPTZ;
BEGIN
  IF current_user_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated';
  END IF;

  normalized_platform := lower(coalesce(nullif(trim(p_platform), ''), 'supabase'));
  IF normalized_platform NOT IN ('supabase', 'windows', 'macos', 'linux', 'android', 'ios', 'play_store') THEN
    normalized_platform := 'supabase';
  END IF;

  SELECT user_subscriptions.trial_started_at
    INTO existing_started_at
  FROM public.user_subscriptions
  WHERE user_id = current_user_id;

  IF existing_started_at IS NOT NULL THEN
    RAISE EXCEPTION 'Free trial has already been used';
  END IF;

  INSERT INTO public.user_subscriptions (
    user_id,
    plan_id,
    is_pro,
    status,
    trial_started_at,
    trial_expires_at,
    trial_platform
  ) VALUES (
    current_user_id,
    'trial',
    FALSE,
    'none',
    started_at,
    expires_at,
    normalized_platform
  )
  ON CONFLICT (user_id) DO UPDATE SET
    trial_started_at = CASE
      WHEN public.user_subscriptions.trial_started_at IS NULL
      THEN started_at
      ELSE public.user_subscriptions.trial_started_at
    END,
    trial_expires_at = CASE
      WHEN public.user_subscriptions.trial_started_at IS NULL
      THEN expires_at
      ELSE public.user_subscriptions.trial_expires_at
    END,
    trial_platform = CASE
      WHEN public.user_subscriptions.trial_started_at IS NULL
      THEN normalized_platform
      ELSE public.user_subscriptions.trial_platform
    END,
    updated_at = NOW();

  IF EXISTS (
    SELECT 1
    FROM public.user_subscriptions
    WHERE user_id = current_user_id
      AND trial_started_at IS DISTINCT FROM started_at
      AND existing_started_at IS NOT NULL
  ) THEN
    RAISE EXCEPTION 'Free trial has already been used';
  END IF;

  RETURN QUERY
  SELECT s.trial_started_at, s.trial_expires_at, s.trial_platform
  FROM public.user_subscriptions s
  WHERE s.user_id = current_user_id;
END;
$$;

REVOKE ALL ON FUNCTION public.start_own_trial(TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.start_own_trial(TEXT) TO authenticated;

-- Atomic failed-passphrase counters. Clients may read the counter for UI, but
-- increments/resets happen server-side to avoid read-modify-write races.
CREATE OR REPLACE FUNCTION public.increment_own_failed_decryption_attempts()
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  current_user_id UUID := auth.uid();
  new_count INTEGER;
BEGIN
  IF current_user_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated';
  END IF;

  UPDATE public.user_sync_profiles
  SET failed_decryption_attempts = LEAST(
        COALESCE(failed_decryption_attempts, 0) + 1,
        10
      )
  WHERE id = current_user_id
  RETURNING failed_decryption_attempts INTO new_count;

  IF new_count IS NULL THEN
    RAISE EXCEPTION 'Sync profile not found';
  END IF;

  RETURN new_count;
END;
$$;

CREATE OR REPLACE FUNCTION public.reset_own_failed_decryption_attempts()
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  current_user_id UUID := auth.uid();
BEGIN
  IF current_user_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated';
  END IF;

  UPDATE public.user_sync_profiles
  SET failed_decryption_attempts = 0
  WHERE id = current_user_id;
END;
$$;

REVOKE ALL ON FUNCTION public.increment_own_failed_decryption_attempts() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.reset_own_failed_decryption_attempts() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.increment_own_failed_decryption_attempts() TO authenticated;
GRANT EXECUTE ON FUNCTION public.reset_own_failed_decryption_attempts() TO authenticated;

-- Sync writes are only valid while the user still has an active sync profile.
CREATE OR REPLACE FUNCTION public.is_sync_profile_active(check_user_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF auth.uid() IS NULL OR auth.uid() <> check_user_id THEN
    RETURN FALSE;
  END IF;

  RETURN EXISTS (
    SELECT 1
    FROM public.user_sync_profiles p
    WHERE p.id = check_user_id
      AND COALESCE(p.is_deleted, FALSE) = FALSE
      AND COALESCE(p.encryption_salt, '') <> 'DELETED'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.is_sync_profile_active(UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_sync_profile_active(UUID) TO authenticated;

-- ---- sync_conversations ----
DROP POLICY IF EXISTS "Users can insert own conversations" ON sync_conversations;
CREATE POLICY "Users can insert own conversations" ON sync_conversations
  FOR INSERT
  WITH CHECK (
    auth.uid() = user_id
    AND public.can_user_sync(auth.uid())
    AND public.is_sync_profile_active(auth.uid())
  );

DROP POLICY IF EXISTS "Users can update own conversations" ON sync_conversations;
CREATE POLICY "Users can update own conversations" ON sync_conversations
  FOR UPDATE
  USING (
    auth.uid() = user_id
    AND public.is_sync_profile_active(auth.uid())
  )
  WITH CHECK (
    auth.uid() = user_id
    AND public.can_user_sync(auth.uid())
    AND public.is_sync_profile_active(auth.uid())
  );

-- ---- sync_messages ----
DROP POLICY IF EXISTS "Users can insert own messages" ON sync_messages;
CREATE POLICY "Users can insert own messages" ON sync_messages
  FOR INSERT
  WITH CHECK (
    auth.uid() = user_id
    AND public.can_user_sync(auth.uid())
    AND public.is_sync_profile_active(auth.uid())
  );

DROP POLICY IF EXISTS "Users can update own messages" ON sync_messages;
CREATE POLICY "Users can update own messages" ON sync_messages
  FOR UPDATE
  USING (
    auth.uid() = user_id
    AND public.is_sync_profile_active(auth.uid())
  )
  WITH CHECK (
    auth.uid() = user_id
    AND public.can_user_sync(auth.uid())
    AND public.is_sync_profile_active(auth.uid())
  );

-- ---- sync_attachments ----
DROP POLICY IF EXISTS "Users can insert own attachments" ON sync_attachments;
CREATE POLICY "Users can insert own attachments" ON sync_attachments
  FOR INSERT
  WITH CHECK (
    auth.uid() = user_id
    AND public.can_user_sync(auth.uid())
    AND public.is_sync_profile_active(auth.uid())
  );

DROP POLICY IF EXISTS "Users can update own attachments" ON sync_attachments;
CREATE POLICY "Users can update own attachments" ON sync_attachments
  FOR UPDATE
  USING (
    auth.uid() = user_id
    AND public.is_sync_profile_active(auth.uid())
  )
  WITH CHECK (
    auth.uid() = user_id
    AND public.can_user_sync(auth.uid())
    AND public.is_sync_profile_active(auth.uid())
  );

-- ---- optional sync tables ----
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_tables WHERE schemaname = 'public' AND tablename = 'sync_folders') THEN
    DROP POLICY IF EXISTS "Users can insert own folders" ON sync_folders;
    CREATE POLICY "Users can insert own folders" ON sync_folders
      FOR INSERT
      WITH CHECK (
        auth.uid() = user_id
        AND public.can_user_sync(auth.uid())
        AND public.is_sync_profile_active(auth.uid())
      );

    DROP POLICY IF EXISTS "Users can update own folders" ON sync_folders;
    CREATE POLICY "Users can update own folders" ON sync_folders
      FOR UPDATE
      USING (
        auth.uid() = user_id
        AND public.is_sync_profile_active(auth.uid())
      )
      WITH CHECK (
        auth.uid() = user_id
        AND public.can_user_sync(auth.uid())
        AND public.is_sync_profile_active(auth.uid())
      );
  END IF;

  IF EXISTS (SELECT 1 FROM pg_tables WHERE schemaname = 'public' AND tablename = 'sync_tool_data') THEN
    DROP POLICY IF EXISTS "Users can insert own tool data" ON sync_tool_data;
    CREATE POLICY "Users can insert own tool data" ON sync_tool_data
      FOR INSERT
      TO authenticated
      WITH CHECK (
        auth.uid() = user_id
        AND public.can_user_sync(auth.uid())
        AND public.is_sync_profile_active(auth.uid())
      );

    DROP POLICY IF EXISTS "Users can update own tool data" ON sync_tool_data;
    CREATE POLICY "Users can update own tool data" ON sync_tool_data
      FOR UPDATE
      TO authenticated
      USING (
        auth.uid() = user_id
        AND public.is_sync_profile_active(auth.uid())
      )
      WITH CHECK (
        auth.uid() = user_id
        AND public.can_user_sync(auth.uid())
        AND public.is_sync_profile_active(auth.uid())
      );
  END IF;

  IF EXISTS (SELECT 1 FROM pg_tables WHERE schemaname = 'public' AND tablename = 'sync_cost_events') THEN
    DROP POLICY IF EXISTS "Users can insert own cost events" ON sync_cost_events;
    CREATE POLICY "Users can insert own cost events" ON sync_cost_events
      FOR INSERT
      WITH CHECK (
        auth.uid() = user_id
        AND public.can_user_sync(auth.uid())
        AND public.is_sync_profile_active(auth.uid())
      );

    DROP POLICY IF EXISTS "Users can update own cost events" ON sync_cost_events;
    CREATE POLICY "Users can update own cost events" ON sync_cost_events
      FOR UPDATE
      USING (
        auth.uid() = user_id
        AND public.is_sync_profile_active(auth.uid())
      )
      WITH CHECK (
        auth.uid() = user_id
        AND public.can_user_sync(auth.uid())
        AND public.is_sync_profile_active(auth.uid())
      );
  END IF;
END
$$;

-- ---- sync attachment storage ----
DROP POLICY IF EXISTS "Users can upload own attachments" ON storage.objects;
CREATE POLICY "Users can upload own attachments"
  ON storage.objects FOR INSERT
  WITH CHECK (
    bucket_id = 'sync-attachments'
    AND auth.uid()::text = (storage.foldername(name))[1]
    AND public.can_user_sync(auth.uid())
    AND public.is_sync_profile_active(auth.uid())
  );

DROP POLICY IF EXISTS "Users can update own attachments" ON storage.objects;
CREATE POLICY "Users can update own attachments"
  ON storage.objects FOR UPDATE
  USING (
    bucket_id = 'sync-attachments'
    AND auth.uid()::text = (storage.foldername(name))[1]
    AND public.is_sync_profile_active(auth.uid())
  )
  WITH CHECK (
    bucket_id = 'sync-attachments'
    AND auth.uid()::text = (storage.foldername(name))[1]
    AND public.can_user_sync(auth.uid())
    AND public.is_sync_profile_active(auth.uid())
  );
