-- SPDX-License-Identifier: MIT
-- Align billing provenance with the live RevenueCat product catalog.
--
-- Google Play Customer Info exposes `pro_subscription` plus a separate base
-- plan. Edge Functions canonicalize those fields to the same identifiers used
-- by RevenueCat webhooks: `pro_subscription:<base-plan-id>`.

ALTER TABLE public.user_subscriptions
  DROP CONSTRAINT IF EXISTS user_subscriptions_revenuecat_product_check,
  DROP CONSTRAINT IF EXISTS user_subscriptions_revenuecat_product_plan_check,
  DROP CONSTRAINT IF EXISTS user_subscriptions_revenuecat_product_store_check,
  ADD CONSTRAINT user_subscriptions_revenuecat_product_check
    CHECK (
      revenuecat_product_id IS NULL OR
      revenuecat_product_id IN (
        'pro_subscription:monthly-plan',
        'pro_subscription:yearly-plan',
        'pro_yearly_web'
      )
    ),
  ADD CONSTRAINT user_subscriptions_revenuecat_product_plan_check
    CHECK (
      revenuecat_product_id IS NULL OR
      (
        revenuecat_product_id = 'pro_subscription:monthly-plan' AND
        plan_id IN ('free', 'pro_monthly')
      ) OR
      (
        revenuecat_product_id IN (
          'pro_subscription:yearly-plan',
          'pro_yearly_web'
        ) AND
        plan_id IN ('free', 'pro_yearly')
      )
    ),
  ADD CONSTRAINT user_subscriptions_revenuecat_product_store_check
    CHECK (
      revenuecat_product_id IS NULL OR
      (
        revenuecat_product_id IN (
          'pro_subscription:monthly-plan',
          'pro_subscription:yearly-plan'
        ) AND
        current_store = 'play_store'
      ) OR
      (
        revenuecat_product_id = 'pro_yearly_web' AND
        current_store = 'rc_billing'
      )
    );

CREATE OR REPLACE FUNCTION public.apply_revenuecat_subscription_snapshot(
  p_user_id UUID,
  p_revenuecat_app_user_id TEXT,
  p_plan_id TEXT,
  p_is_pro BOOLEAN,
  p_status TEXT,
  p_started_at TIMESTAMPTZ,
  p_expires_at TIMESTAMPTZ,
  p_auto_renew BOOLEAN,
  p_store TEXT,
  p_verified_at TIMESTAMPTZ,
  p_product_id TEXT,
  p_entitlement_id TEXT,
  p_environment TEXT,
  p_app_id TEXT,
  p_observed_at_ms BIGINT,
  p_event_id TEXT DEFAULT NULL,
  p_event_timestamp_ms BIGINT DEFAULT NULL,
  p_event_type TEXT DEFAULT NULL
)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  existing_observed_at_ms BIGINT;
  existing_event_at_ms BIGINT;
  inserted_events INTEGER := 0;
  write_outcome TEXT := 'applied';
BEGIN
  IF p_user_id IS NULL OR p_revenuecat_app_user_id IS NULL OR
     length(trim(p_revenuecat_app_user_id)) = 0 THEN
    RAISE EXCEPTION 'Invalid RevenueCat customer identity';
  END IF;
  IF p_observed_at_ms IS NULL OR p_observed_at_ms <= 0 THEN
    RAISE EXCEPTION 'Invalid RevenueCat observation timestamp';
  END IF;
  IF p_plan_id IS NULL OR
     p_plan_id NOT IN ('free', 'pro_monthly', 'pro_yearly') OR
     p_status IS NULL OR
     p_status NOT IN ('none', 'active', 'cancelled', 'expired', 'grace_period') OR
     p_is_pro IS NULL OR
     p_auto_renew IS NULL THEN
    RAISE EXCEPTION 'Invalid subscription snapshot';
  END IF;
  IF p_environment IS DISTINCT FROM 'production' THEN
    RAISE EXCEPTION 'Non-production RevenueCat snapshot rejected';
  END IF;
  IF p_product_id IS NOT NULL AND
     p_product_id NOT IN (
       'pro_subscription:monthly-plan',
       'pro_subscription:yearly-plan',
       'pro_yearly_web'
     ) THEN
    RAISE EXCEPTION 'Unexpected RevenueCat product';
  END IF;
  IF p_entitlement_id IS NOT NULL AND
     p_entitlement_id IS DISTINCT FROM 'UnboundChat Pro' THEN
    RAISE EXCEPTION 'Unexpected RevenueCat entitlement';
  END IF;
  IF (p_product_id IS NULL) <> (p_entitlement_id IS NULL) THEN
    RAISE EXCEPTION 'Incomplete RevenueCat product provenance';
  END IF;
  IF p_product_id IS NOT NULL AND NOT (
    (
      p_product_id IN (
        'pro_subscription:monthly-plan',
        'pro_subscription:yearly-plan'
      ) AND
      p_store = 'play_store'
    ) OR (
      p_product_id = 'pro_yearly_web' AND
      p_store = 'rc_billing'
    )
  ) THEN
    RAISE EXCEPTION 'RevenueCat product/store mismatch';
  END IF;
  IF p_is_pro AND NOT (
    (
      p_plan_id = 'pro_monthly' AND
      p_product_id = 'pro_subscription:monthly-plan'
    ) OR (
      p_plan_id = 'pro_yearly' AND
      p_product_id IN (
        'pro_subscription:yearly-plan',
        'pro_yearly_web'
      )
    )
  ) THEN
    RAISE EXCEPTION 'RevenueCat product/plan mismatch';
  END IF;
  IF p_is_pro AND (
    p_entitlement_id IS DISTINCT FROM 'UnboundChat Pro' OR
    p_expires_at IS NULL OR
    p_expires_at <= pg_catalog.now() OR
    p_status NOT IN ('active', 'cancelled', 'grace_period')
  ) THEN
    RAISE EXCEPTION 'Unverified RevenueCat Pro grant rejected';
  END IF;
  IF NOT p_is_pro AND p_product_id IS NOT NULL AND (
    p_plan_id <> 'free' OR
    p_status <> 'expired' OR
    p_entitlement_id IS DISTINCT FROM 'UnboundChat Pro' OR
    p_expires_at IS NULL OR
    p_expires_at > pg_catalog.now() OR
    p_auto_renew
  ) THEN
    RAISE EXCEPTION 'Invalid expired RevenueCat snapshot';
  END IF;
  IF (p_event_id IS NULL) <> (p_event_timestamp_ms IS NULL) OR
     (p_event_id IS NULL) <> (p_event_type IS NULL) OR
     (p_event_id IS NULL) <> (p_app_id IS NULL) THEN
    RAISE EXCEPTION 'Incomplete RevenueCat webhook metadata';
  END IF;

  IF p_event_id IS NOT NULL THEN
    IF length(p_event_id) NOT BETWEEN 1 AND 200 OR
       p_event_timestamp_ms <= 0 OR
       length(p_event_type) NOT BETWEEN 1 AND 100 OR
       length(p_app_id) NOT BETWEEN 1 AND 200 THEN
      RAISE EXCEPTION 'Invalid RevenueCat webhook metadata';
    END IF;

    INSERT INTO public.revenuecat_webhook_events (
      event_id,
      event_timestamp_ms,
      user_id,
      app_id,
      event_type
    ) VALUES (
      p_event_id,
      p_event_timestamp_ms,
      p_user_id,
      p_app_id,
      p_event_type
    )
    ON CONFLICT (event_id) DO NOTHING;
    GET DIAGNOSTICS inserted_events = ROW_COUNT;
    IF inserted_events = 0 THEN
      RETURN 'duplicate';
    END IF;
  END IF;

  SELECT
    revenuecat_observed_at_ms,
    revenuecat_last_event_at_ms
  INTO existing_observed_at_ms, existing_event_at_ms
  FROM public.user_subscriptions
  WHERE user_id = p_user_id
  FOR UPDATE;

  IF existing_observed_at_ms IS NOT NULL AND
     existing_observed_at_ms > p_observed_at_ms THEN
    write_outcome := 'stale';
  END IF;
  IF p_event_timestamp_ms IS NOT NULL AND
     existing_event_at_ms IS NOT NULL AND
     existing_event_at_ms >= p_event_timestamp_ms THEN
    write_outcome := 'stale';
  END IF;

  IF write_outcome = 'applied' THEN
    INSERT INTO public.user_subscriptions (
      user_id,
      revenuecat_app_user_id,
      plan_id,
      is_pro,
      status,
      subscription_started_at,
      subscription_expires_at,
      auto_renew_enabled,
      original_purchase_platform,
      current_store,
      billing_source,
      billing_verified_at,
      revenuecat_product_id,
      revenuecat_entitlement_id,
      revenuecat_environment,
      revenuecat_app_id,
      revenuecat_observed_at_ms,
      revenuecat_last_event_id,
      revenuecat_last_event_at_ms,
      updated_at
    ) VALUES (
      p_user_id,
      p_revenuecat_app_user_id,
      p_plan_id,
      p_is_pro,
      p_status,
      p_started_at,
      p_expires_at,
      p_auto_renew,
      p_store,
      p_store,
      'revenuecat',
      p_verified_at,
      p_product_id,
      p_entitlement_id,
      p_environment,
      p_app_id,
      p_observed_at_ms,
      p_event_id,
      p_event_timestamp_ms,
      pg_catalog.now()
    )
    ON CONFLICT (user_id) DO UPDATE SET
      revenuecat_app_user_id = EXCLUDED.revenuecat_app_user_id,
      plan_id = EXCLUDED.plan_id,
      is_pro = EXCLUDED.is_pro,
      status = EXCLUDED.status,
      subscription_started_at = EXCLUDED.subscription_started_at,
      subscription_expires_at = EXCLUDED.subscription_expires_at,
      auto_renew_enabled = EXCLUDED.auto_renew_enabled,
      original_purchase_platform = EXCLUDED.original_purchase_platform,
      current_store = EXCLUDED.current_store,
      billing_source = EXCLUDED.billing_source,
      billing_verified_at = EXCLUDED.billing_verified_at,
      revenuecat_product_id = EXCLUDED.revenuecat_product_id,
      revenuecat_entitlement_id = EXCLUDED.revenuecat_entitlement_id,
      revenuecat_environment = EXCLUDED.revenuecat_environment,
      revenuecat_app_id = COALESCE(EXCLUDED.revenuecat_app_id, public.user_subscriptions.revenuecat_app_id),
      revenuecat_observed_at_ms = EXCLUDED.revenuecat_observed_at_ms,
      revenuecat_last_event_id = COALESCE(EXCLUDED.revenuecat_last_event_id, public.user_subscriptions.revenuecat_last_event_id),
      revenuecat_last_event_at_ms = COALESCE(EXCLUDED.revenuecat_last_event_at_ms, public.user_subscriptions.revenuecat_last_event_at_ms),
      updated_at = pg_catalog.now();
  END IF;

  IF p_event_id IS NOT NULL THEN
    UPDATE public.revenuecat_webhook_events
    SET outcome = write_outcome,
        processed_at = pg_catalog.now()
    WHERE event_id = p_event_id;
  END IF;

  RETURN write_outcome;
END;
$$;

REVOKE ALL ON FUNCTION public.apply_revenuecat_subscription_snapshot(
  UUID,
  TEXT,
  TEXT,
  BOOLEAN,
  TEXT,
  TIMESTAMPTZ,
  TIMESTAMPTZ,
  BOOLEAN,
  TEXT,
  TIMESTAMPTZ,
  TEXT,
  TEXT,
  TEXT,
  TEXT,
  BIGINT,
  TEXT,
  BIGINT,
  TEXT
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.apply_revenuecat_subscription_snapshot(
  UUID,
  TEXT,
  TEXT,
  BOOLEAN,
  TEXT,
  TIMESTAMPTZ,
  TIMESTAMPTZ,
  BOOLEAN,
  TEXT,
  TIMESTAMPTZ,
  TEXT,
  TEXT,
  TEXT,
  TEXT,
  BIGINT,
  TEXT,
  BIGINT,
  TEXT
) TO service_role;
