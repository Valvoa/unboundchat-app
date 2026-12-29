-- SPDX-License-Identifier: MIT
-- ============================================================
-- Fix function_search_path_mutable security warnings
-- Sets search_path = '' and uses fully-qualified object names
-- ============================================================

-- 1. Fix update_updated_at_column
CREATE OR REPLACE FUNCTION public.update_updated_at_column()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  NEW.updated_at = pg_catalog.now();
  RETURN NEW;
END;
$$;

-- 2. Fix grant_promo_access_by_email
CREATE OR REPLACE FUNCTION public.grant_promo_access_by_email(
  user_email TEXT,
  reason TEXT DEFAULT 'promo',
  expires_at TIMESTAMPTZ DEFAULT NULL,
  granted_by TEXT DEFAULT 'admin'
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target_user_id UUID;
BEGIN
  -- Find user ID from email
  SELECT id INTO target_user_id
  FROM auth.users
  WHERE email = user_email;

  IF target_user_id IS NULL THEN
    RAISE EXCEPTION 'User with email % not found', user_email;
  END IF;

  -- Upsert subscription record with promo access
  INSERT INTO public.user_subscriptions (
    user_id,
    has_promo_access,
    promo_access_reason,
    promo_access_expires_at,
    promo_granted_by,
    promo_granted_at
  ) VALUES (
    target_user_id,
    TRUE,
    reason,
    expires_at,
    granted_by,
    pg_catalog.now()
  )
  ON CONFLICT (user_id) DO UPDATE SET
    has_promo_access = TRUE,
    promo_access_reason = reason,
    promo_access_expires_at = expires_at,
    promo_granted_by = granted_by,
    promo_granted_at = pg_catalog.now(),
    updated_at = pg_catalog.now();

  RETURN TRUE;
END;
$$;

-- 3. Fix grant_promo_access (by user_id)
CREATE OR REPLACE FUNCTION public.grant_promo_access(
  target_user_id UUID,
  reason TEXT DEFAULT 'promo',
  expires_at TIMESTAMPTZ DEFAULT NULL,
  granted_by TEXT DEFAULT 'admin'
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  INSERT INTO public.user_subscriptions (
    user_id,
    has_promo_access,
    promo_access_reason,
    promo_access_expires_at,
    promo_granted_by,
    promo_granted_at
  ) VALUES (
    target_user_id,
    TRUE,
    reason,
    expires_at,
    granted_by,
    pg_catalog.now()
  )
  ON CONFLICT (user_id) DO UPDATE SET
    has_promo_access = TRUE,
    promo_access_reason = reason,
    promo_access_expires_at = expires_at,
    promo_granted_by = granted_by,
    promo_granted_at = pg_catalog.now(),
    updated_at = pg_catalog.now();

  RETURN TRUE;
END;
$$;

-- 4. Fix revoke_promo_access_by_email
CREATE OR REPLACE FUNCTION public.revoke_promo_access_by_email(user_email TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target_user_id UUID;
BEGIN
  SELECT id INTO target_user_id
  FROM auth.users
  WHERE email = user_email;

  IF target_user_id IS NULL THEN
    RAISE EXCEPTION 'User with email % not found', user_email;
  END IF;

  UPDATE public.user_subscriptions
  SET
    has_promo_access = FALSE,
    promo_access_reason = NULL,
    promo_access_expires_at = NULL,
    updated_at = pg_catalog.now()
  WHERE user_id = target_user_id;

  RETURN TRUE;
END;
$$;

-- 5. Fix revoke_promo_access (by user_id)
CREATE OR REPLACE FUNCTION public.revoke_promo_access(target_user_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  UPDATE public.user_subscriptions
  SET
    has_promo_access = FALSE,
    promo_access_reason = NULL,
    promo_access_expires_at = NULL,
    updated_at = pg_catalog.now()
  WHERE user_id = target_user_id;

  RETURN TRUE;
END;
$$;

-- 6. Fix list_promo_users
-- Must drop first because CREATE OR REPLACE can't change return type structure
DROP FUNCTION IF EXISTS public.list_promo_users();

CREATE OR REPLACE FUNCTION public.list_promo_users()
RETURNS TABLE (
  user_id UUID,
  email TEXT,
  promo_reason TEXT,
  expires_at TIMESTAMPTZ,
  granted_by TEXT,
  granted_at TIMESTAMPTZ
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RETURN QUERY
  SELECT
    s.user_id,
    u.email,
    s.promo_access_reason,
    s.promo_access_expires_at,
    s.promo_granted_by,
    s.promo_granted_at
  FROM public.user_subscriptions s
  JOIN auth.users u ON s.user_id = u.id
  WHERE s.has_promo_access = TRUE
    AND (s.promo_access_expires_at IS NULL OR s.promo_access_expires_at > pg_catalog.now())
  ORDER BY s.promo_granted_at DESC;
END;
$$;

-- Re-apply permissions (CREATE OR REPLACE preserves them, but let's be explicit)
REVOKE ALL ON FUNCTION public.grant_promo_access_by_email FROM PUBLIC;
REVOKE ALL ON FUNCTION public.grant_promo_access FROM PUBLIC;
REVOKE ALL ON FUNCTION public.revoke_promo_access_by_email FROM PUBLIC;
REVOKE ALL ON FUNCTION public.revoke_promo_access FROM PUBLIC;
REVOKE ALL ON FUNCTION public.list_promo_users FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.grant_promo_access_by_email TO service_role;
GRANT EXECUTE ON FUNCTION public.grant_promo_access TO service_role;
GRANT EXECUTE ON FUNCTION public.revoke_promo_access_by_email TO service_role;
GRANT EXECUTE ON FUNCTION public.revoke_promo_access TO service_role;
GRANT EXECUTE ON FUNCTION public.list_promo_users TO service_role;

-- ============================================================
-- Fix auth_rls_initplan performance warnings
-- Wrap auth.uid() in SELECT to evaluate once per query, not per row
-- ============================================================

-- Drop and recreate policies (can't ALTER policy expressions)
DROP POLICY IF EXISTS "Users can view own subscription" ON public.user_subscriptions;
DROP POLICY IF EXISTS "Users can insert own subscription" ON public.user_subscriptions;

-- Recreate with optimized auth.uid() call
CREATE POLICY "Users can view own subscription"
  ON public.user_subscriptions
  FOR SELECT
  USING ((SELECT auth.uid()) = user_id);

CREATE POLICY "Users can insert own subscription"
  ON public.user_subscriptions
  FOR INSERT
  WITH CHECK ((SELECT auth.uid()) = user_id);
