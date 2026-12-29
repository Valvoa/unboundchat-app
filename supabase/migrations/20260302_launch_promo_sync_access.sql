-- SPDX-License-Identifier: MIT
-- ============================================================
-- Fix: Grant sync access during launch promotion period
-- ============================================================
-- The client-side `syncAccessProvider` checks
-- `AppConfig.isLaunchPromotionActive` and grants sync access
-- during the promotion, but the server-side `can_user_sync()`
-- RLS function had no awareness of the launch promotion.
--
-- This caused sync writes to fail with RLS violations for
-- free users during the promo period: the client allowed the
-- attempt, but the server rejected it.
--
-- Fix: Add a launch promotion date check as the FIRST check
-- in `can_user_sync()`, matching the client-side logic.
-- ============================================================

CREATE OR REPLACE FUNCTION public.can_user_sync(check_user_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  sub RECORD;
BEGIN
  -- 0. Launch promotion: all authenticated users can sync until April 1, 2026
  IF NOW() < TIMESTAMP '2026-04-01 23:59:59' THEN
    RETURN TRUE;
  END IF;

  -- Single indexed lookup on user_subscriptions(user_id) UNIQUE constraint
  SELECT
    is_pro,
    status,
    subscription_expires_at,
    has_promo_access,
    promo_access_expires_at,
    trial_expires_at
  INTO sub
  FROM user_subscriptions
  WHERE user_id = check_user_id;

  -- No subscription record at all → no sync access
  IF NOT FOUND THEN
    RETURN FALSE;
  END IF;

  -- 1. Active paid subscription
  IF sub.is_pro = TRUE AND sub.status IN ('active', 'cancelled', 'grace_period') THEN
    RETURN TRUE;
  END IF;

  -- 2. Valid promo access (not expired, or no expiry = forever)
  IF sub.has_promo_access = TRUE AND (
    sub.promo_access_expires_at IS NULL OR
    sub.promo_access_expires_at > NOW()
  ) THEN
    RETURN TRUE;
  END IF;

  -- 3. Active trial
  IF sub.trial_expires_at IS NOT NULL AND sub.trial_expires_at > NOW() THEN
    RETURN TRUE;
  END IF;

  -- 4. 7-day sync grace period after subscription expiration
  IF sub.subscription_expires_at IS NOT NULL AND
     sub.subscription_expires_at + INTERVAL '7 days' > NOW() THEN
    RETURN TRUE;
  END IF;

  -- 5. 7-day grace period after promo access expiration (promo revoked/expired)
  IF sub.has_promo_access = FALSE AND
     sub.promo_access_expires_at IS NOT NULL AND
     sub.promo_access_expires_at + INTERVAL '7 days' > NOW() THEN
    RETURN TRUE;
  END IF;

  RETURN FALSE;
END;
$$;
