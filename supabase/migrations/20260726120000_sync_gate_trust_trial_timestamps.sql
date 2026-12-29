-- SPDX-License-Identifier: MIT
-- Make the sync gate read trial state from the trial timestamps, not plan_id.
--
-- plan_id is owned exclusively by the RevenueCat snapshot writer
-- (apply_revenuecat_subscription_snapshot, 20260719185000). That writer
-- validates p_plan_id IN ('free', 'pro_monthly', 'pro_yearly') and then assigns
-- plan_id = EXCLUDED.plan_id unconditionally, so 'trial' is not a value it can
-- ever store, and any row that somehow holds 'trial' is reset to 'free' the
-- next time sync-subscription runs — which the client calls on every launch.
--
-- can_user_sync's trial branch required plan_id = 'trial', so for every
-- RevenueCat-managed account that branch is unreachable: a user with a valid,
-- unexpired trial is denied every sync write with 42501 while the client
-- correctly reports an active trial. Repairing plan_id by hand does not hold;
-- the next snapshot write reverts it.
--
-- The trial_* columns are the durable record. The snapshot writer never
-- includes them, start_own_trial refuses to restart a used trial, and its
-- EXECUTE grant is already revoked from authenticated (20260724130000), so
-- trial_started_at is written once and never rewritten. Gate on those instead.
--
-- Scope: only the trial branch changes. Every other branch, and the function's
-- attributes, are byte-identical to the deployed definition.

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
  has_verified_active_billing BOOLEAN := FALSE;
  has_verified_expired_billing BOOLEAN := FALSE;
BEGIN
  IF current_user_id IS NULL OR current_user_id <> check_user_id THEN
    RETURN FALSE;
  END IF;

  IF NOT public.is_sync_write_format_compatible(check_user_id) THEN
    RETURN FALSE;
  END IF;

  SELECT
    is_pro,
    plan_id,
    status,
    subscription_expires_at,
    has_promo_access,
    promo_access_expires_at,
    trial_expires_at,
    trial_started_at,
    billing_source,
    billing_verified_at,
    revenuecat_product_id,
    revenuecat_entitlement_id,
    revenuecat_environment,
    revenuecat_observed_at_ms
  INTO sub
  FROM public.user_subscriptions
  WHERE user_id = check_user_id;

  IF NOT FOUND THEN
    RETURN FALSE;
  END IF;

  has_verified_active_billing :=
    sub.billing_source = 'revenuecat' AND
    sub.billing_verified_at IS NOT NULL AND
    sub.revenuecat_environment = 'production' AND
    (
      (sub.plan_id = 'pro_monthly' AND
       sub.revenuecat_product_id = 'pro_subscription:monthly-plan')
      OR
      (sub.plan_id = 'pro_yearly' AND
       sub.revenuecat_product_id IN (
         'pro_subscription:yearly-plan',
         'pro_yearly_web'
       ))
    ) AND
    sub.is_pro = TRUE AND
    sub.status IN ('active', 'cancelled', 'grace_period') AND
    sub.revenuecat_entitlement_id = 'UnboundChat Pro' AND
    sub.revenuecat_observed_at_ms IS NOT NULL AND
    sub.revenuecat_observed_at_ms > 0 AND
    sub.subscription_expires_at IS NOT NULL AND
    sub.subscription_expires_at > pg_catalog.now();

  IF has_verified_active_billing THEN
    RETURN TRUE;
  END IF;

  has_verified_expired_billing :=
    sub.billing_source = 'revenuecat' AND
    sub.billing_verified_at IS NOT NULL AND
    sub.revenuecat_environment = 'production' AND
    sub.plan_id = 'free' AND
    sub.is_pro = FALSE AND
    sub.status = 'expired' AND
    sub.revenuecat_product_id IN (
      'pro_subscription:monthly-plan',
      'pro_subscription:yearly-plan',
      'pro_yearly_web'
    ) AND
    sub.revenuecat_entitlement_id = 'UnboundChat Pro' AND
    sub.revenuecat_observed_at_ms IS NOT NULL AND
    sub.revenuecat_observed_at_ms > 0 AND
    sub.subscription_expires_at IS NOT NULL AND
    sub.subscription_expires_at <= pg_catalog.now();

  IF sub.has_promo_access = TRUE AND (
    sub.promo_access_expires_at IS NULL OR
    sub.promo_access_expires_at > pg_catalog.now()
  ) THEN
    RETURN TRUE;
  END IF;

  -- Trial branch. A concrete, unexpired trial_expires_at now grants sync for
  -- any plan_id, because RevenueCat pins plan_id to 'free' for every
  -- non-paying account. status is still checked, so a lapsed paid subscriber
  -- ('expired') falls through to the grace branch below instead of silently
  -- reviving an old trial.
  --
  -- The open-ended trial_expires_at IS NULL case stays restricted to
  -- plan_id = 'trial'. That shape only exists on grandfathered pre-RevenueCat
  -- rows and already passed this gate; admitting it for any plan_id would turn
  -- a legacy quirk into an unbounded entitlement.
  IF sub.trial_started_at IS NOT NULL
     AND sub.status IN ('none', 'active')
     AND (
       sub.trial_expires_at > pg_catalog.now()
       OR (sub.trial_expires_at IS NULL AND sub.plan_id = 'trial')
     )
  THEN
    RETURN TRUE;
  END IF;

  IF has_verified_expired_billing AND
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

REVOKE ALL ON FUNCTION public.can_user_sync(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_user_sync(UUID) TO authenticated;
