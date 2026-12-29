-- SPDX-License-Identifier: MIT
-- RevenueCat authority cutover.
--
-- Deployment prerequisite: run the one-time RevenueCat Customer Info sweep from
-- scripts/reconcile_revenuecat_subscriptions.ts against every legacy paid row
-- with zero failures. The update below revokes only rows the sweep could not
-- establish as exact production RevenueCat Pro grants.

UPDATE public.user_subscriptions
SET is_pro = FALSE,
    plan_id = 'free',
    status = 'none',
    subscription_started_at = NULL,
    subscription_expires_at = NULL,
    subscription_renewed_at = NULL,
    auto_renew_enabled = FALSE,
    updated_at = pg_catalog.now()
WHERE (is_pro = TRUE OR plan_id IN ('pro_monthly', 'pro_yearly'))
  AND NOT (
    billing_source = 'revenuecat' AND
    billing_verified_at IS NOT NULL AND
    revenuecat_environment = 'production' AND
    (
      (
        plan_id = 'pro_monthly' AND
        revenuecat_product_id = 'pro_subscription:monthly-plan'
      ) OR (
        plan_id = 'pro_yearly' AND
        revenuecat_product_id IN (
          'pro_subscription:yearly-plan',
          'pro_yearly_web'
        )
      )
    ) AND
    is_pro = TRUE AND
    status IN ('active', 'cancelled', 'grace_period') AND
    revenuecat_entitlement_id = 'UnboundChat Pro' AND
    revenuecat_observed_at_ms IS NOT NULL AND
    revenuecat_observed_at_ms > 0 AND
    subscription_expires_at IS NOT NULL AND
    subscription_expires_at > pg_catalog.now()
  );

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
      (
        sub.plan_id = 'pro_monthly' AND
        sub.revenuecat_product_id = 'pro_subscription:monthly-plan'
      ) OR (
        sub.plan_id = 'pro_yearly' AND
        sub.revenuecat_product_id IN (
          'pro_subscription:yearly-plan',
          'pro_yearly_web'
        )
      )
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

  IF sub.plan_id = 'trial' AND
     sub.status IN ('none', 'active') AND
     sub.trial_started_at IS NOT NULL AND (
       sub.trial_expires_at IS NULL OR
       sub.trial_expires_at > pg_catalog.now()
     ) THEN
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
