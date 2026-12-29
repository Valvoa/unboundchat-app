-- SPDX-License-Identifier: MIT
-- ============================================================
-- Subscription Write RPC
-- ============================================================
-- Allows authenticated clients to write their subscription
-- status after verifying it with RevenueCat REST API.
--
-- This is needed because:
-- 1. user_subscriptions has no UPDATE grant for authenticated users
--    (by design — updates are normally via webhooks/service role)
-- 2. Desktop (Windows) verifies subscriptions via REST API, not SDK
-- 3. The can_user_sync() RLS gate checks user_subscriptions
-- 4. Without writing back, desktop subscribers can't sync
--
-- Uses SECURITY DEFINER so it runs as the function owner and
-- can update the table without needing GRANT UPDATE. Uses
-- auth.uid() to ensure users can only update their own record.
-- ============================================================

CREATE OR REPLACE FUNCTION public.update_own_subscription(
  p_plan_id TEXT,
  p_is_pro BOOLEAN,
  p_status TEXT,
  p_expires_at TIMESTAMPTZ DEFAULT NULL,
  p_started_at TIMESTAMPTZ DEFAULT NULL,
  p_original_platform TEXT DEFAULT NULL,
  p_auto_renew BOOLEAN DEFAULT FALSE
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  -- Ensure caller is authenticated
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Not authenticated';
  END IF;

  INSERT INTO user_subscriptions (
    user_id,
    plan_id,
    is_pro,
    status,
    subscription_expires_at,
    subscription_started_at,
    original_purchase_platform,
    auto_renew_enabled
  ) VALUES (
    auth.uid(),
    p_plan_id,
    p_is_pro,
    p_status,
    p_expires_at,
    p_started_at,
    p_original_platform,
    p_auto_renew
  )
  ON CONFLICT (user_id) DO UPDATE SET
    plan_id = p_plan_id,
    is_pro = p_is_pro,
    status = p_status,
    subscription_expires_at = p_expires_at,
    subscription_started_at = p_started_at,
    original_purchase_platform = p_original_platform,
    auto_renew_enabled = p_auto_renew,
    updated_at = NOW();
END;
$$;

-- Only authenticated users can call this
GRANT EXECUTE ON FUNCTION public.update_own_subscription TO authenticated;
REVOKE ALL ON FUNCTION public.update_own_subscription FROM PUBLIC;
