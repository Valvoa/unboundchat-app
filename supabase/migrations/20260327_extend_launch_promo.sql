-- SPDX-License-Identifier: MIT
-- ============================================================
-- Extend launch promotion period to July 1, 2026
-- ============================================================
-- Previously ended April 1, 2026. Extended to give more time
-- for users to try Pro features before requiring subscription.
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
  -- 0. Launch promotion: all authenticated users can sync until July 1, 2026
  IF NOW() < TIMESTAMP '2026-07-01 23:59:59' THEN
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
