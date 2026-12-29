-- SPDX-License-Identifier: MIT
-- 14-digit version preserves ordering before the noon migration.
-- ============================================================
-- Fix: "column reference trial_started_at is ambiguous" (42702)
-- ============================================================
-- start_own_trial declares RETURNS TABLE (trial_started_at, ...). In PL/pgSQL
-- those output column names are in-scope variables inside the body, so the bare
-- `trial_started_at` reference in the post-upsert IF EXISTS re-check was
-- ambiguous between the OUT variable and the user_subscriptions column, causing
-- the trial RPC to raise 42702 and blocking the free-trial flow.
--
-- Re-create the function with that reference fully qualified. This is the only
-- change from 20260524_harden_sync_auth_consistency.sql; all other references
-- were already qualified.
-- ============================================================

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
      AND public.user_subscriptions.trial_started_at IS DISTINCT FROM started_at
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
