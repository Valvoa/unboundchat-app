-- SPDX-License-Identifier: MIT
-- Align server-side sync writes with the client launch-promo sync grace.
-- Global launch promotion ends at 2026-07-01 23:59:59; cloud sync keeps
-- its intended 7-day recovery grace for unpaid users after that point.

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

  -- Launch promotion + global cloud-sync grace through July 8, 2026.
  IF pg_catalog.now() < TIMESTAMP '2026-07-08 23:59:59' THEN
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

GRANT EXECUTE ON FUNCTION public.can_user_sync(UUID) TO authenticated;
