-- SPDX-License-Identifier: MIT
BEGIN;

-- One entitlement bucket per account, in the same precedence as
-- public.can_user_sync (20260922090000_apple_byok_platform_sync_grant.sql):
--   paying  verified production RevenueCat billing, allowlisted plan/product,
--           active/cancelled/grace_period status, unexpired
--   promo   active promo (NULL expiry or expiry in the future)
--   trial   the trial branch of can_user_sync
--   grace   the two seven-day grace branches (lapsed verified billing, lapsed
--           promo): these accounts can still sync
--   free    everything else, including accounts with no subscription row and
--           is_pro rows that are sandbox, stale or unverified
-- The per-request Apple BYOK free-sync branch depends on the caller platform
-- header, so it cannot be assigned to an account and is reported as a flag.
CREATE FUNCTION public.admin_subscription_bucket(
  s public.user_subscriptions,
  p_now timestamptz
) RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE
    WHEN s.user_id IS NULL THEN 'free'
    WHEN s.billing_source = 'revenuecat'
      AND s.billing_verified_at IS NOT NULL
      AND s.revenuecat_environment = 'production'
      AND (
        (s.plan_id = 'pro_monthly'
          AND s.revenuecat_product_id = 'pro_subscription:monthly-plan')
        OR (s.plan_id = 'pro_yearly'
          AND s.revenuecat_product_id IN ('pro_subscription:yearly-plan', 'pro_yearly_web'))
      )
      AND s.is_pro = TRUE
      AND s.status IN ('active', 'cancelled', 'grace_period')
      AND s.revenuecat_entitlement_id = 'UnboundChat Pro'
      AND s.revenuecat_observed_at_ms IS NOT NULL
      AND s.revenuecat_observed_at_ms > 0
      AND s.subscription_expires_at IS NOT NULL
      AND s.subscription_expires_at > p_now
      THEN 'paying'
    WHEN s.has_promo_access = TRUE
      AND (s.promo_access_expires_at IS NULL OR s.promo_access_expires_at > p_now)
      THEN 'promo'
    WHEN s.trial_started_at IS NOT NULL
      AND s.status IN ('none', 'active')
      AND (
        s.trial_expires_at > p_now
        OR (s.trial_expires_at IS NULL AND s.plan_id = 'trial')
      )
      THEN 'trial'
    WHEN s.billing_source = 'revenuecat'
      AND s.billing_verified_at IS NOT NULL
      AND s.revenuecat_environment = 'production'
      AND s.plan_id = 'free'
      AND s.is_pro = FALSE
      AND s.status = 'expired'
      AND s.revenuecat_product_id IN (
        'pro_subscription:monthly-plan', 'pro_subscription:yearly-plan', 'pro_yearly_web'
      )
      AND s.revenuecat_entitlement_id = 'UnboundChat Pro'
      AND s.revenuecat_observed_at_ms IS NOT NULL
      AND s.revenuecat_observed_at_ms > 0
      AND s.subscription_expires_at IS NOT NULL
      AND s.subscription_expires_at <= p_now
      AND s.subscription_expires_at + INTERVAL '7 days' > p_now
      THEN 'grace'
    WHEN s.has_promo_access = FALSE
      AND s.promo_access_expires_at IS NOT NULL
      AND s.promo_access_expires_at + INTERVAL '7 days' > p_now
      THEN 'grace'
    ELSE 'free'
  END
$$;

REVOKE ALL ON FUNCTION public.admin_subscription_bucket(public.user_subscriptions, timestamptz) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_subscription_bucket(public.user_subscriptions, timestamptz) FROM anon;
REVOKE ALL ON FUNCTION public.admin_subscription_bucket(public.user_subscriptions, timestamptz) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.admin_subscription_bucket(public.user_subscriptions, timestamptz) TO service_role;

-- Every auth account lands in exactly one bucket, so the bucket counts add up
-- to total_users. rows is one bounded page, optionally for one bucket.
CREATE FUNCTION public.admin_get_subscription_summary(
  p_now timestamptz DEFAULT statement_timestamp(),
  p_bucket text DEFAULT NULL,
  p_limit integer DEFAULT 50,
  p_offset integer DEFAULT 0
) RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  result jsonb;
BEGIN
  IF p_now IS NULL OR NOT isfinite(p_now) THEN
    RAISE EXCEPTION 'Invalid subscription anchor' USING ERRCODE = '22023';
  END IF;
  IF p_bucket IS NOT NULL
    AND p_bucket NOT IN ('paying', 'promo', 'trial', 'grace', 'free') THEN
    RAISE EXCEPTION 'Invalid subscription bucket' USING ERRCODE = '22023';
  END IF;
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 200 THEN
    RAISE EXCEPTION 'Invalid subscription page size' USING ERRCODE = '22023';
  END IF;
  IF p_offset IS NULL OR p_offset < 0 OR p_offset > 100000 THEN
    RAISE EXCEPTION 'Invalid subscription offset' USING ERRCODE = '22023';
  END IF;

  WITH accounts AS MATERIALIZED (
    SELECT u.id AS user_id,
      u.email::text AS email,
      s AS sub,
      public.admin_subscription_bucket(s, p_now) AS bucket
    FROM auth.users u
    LEFT JOIN public.user_subscriptions s ON s.user_id = u.id
  ),
  filtered AS (
    SELECT * FROM accounts WHERE p_bucket IS NULL OR bucket = p_bucket
  ),
  page AS (
    SELECT * FROM filtered
    ORDER BY
      CASE bucket WHEN 'paying' THEN 0 WHEN 'grace' THEN 1 WHEN 'trial' THEN 2
        WHEN 'promo' THEN 3 ELSE 4 END,
      (sub).updated_at DESC NULLS LAST,
      user_id
    LIMIT p_limit OFFSET p_offset
  )
  SELECT jsonb_build_object(
    'as_of', p_now,
    'total_users', (SELECT count(*) FROM accounts),
    'buckets', jsonb_build_object(
      'paying', (SELECT count(*) FROM accounts WHERE bucket = 'paying'),
      'promo', (SELECT count(*) FROM accounts WHERE bucket = 'promo'),
      'trial', (SELECT count(*) FROM accounts WHERE bucket = 'trial'),
      'grace', (SELECT count(*) FROM accounts WHERE bucket = 'grace'),
      'free', (SELECT count(*) FROM accounts WHERE bucket = 'free')
    ),
    'paying_by_plan', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object('key', k, 'count', n) ORDER BY n DESC, k), '[]'::jsonb)
      FROM (SELECT COALESCE((sub).plan_id, 'unknown') AS k, count(*) AS n
            FROM accounts WHERE bucket = 'paying' GROUP BY 1) x
    ),
    'paying_by_store', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object('key', k, 'count', n) ORDER BY n DESC, k), '[]'::jsonb)
      FROM (SELECT COALESCE((sub).current_store, (sub).original_purchase_platform, 'unknown') AS k,
              count(*) AS n
            FROM accounts WHERE bucket = 'paying' GROUP BY 1) x
    ),
    'paying_by_status', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object('key', k, 'count', n) ORDER BY n DESC, k), '[]'::jsonb)
      FROM (SELECT COALESCE((sub).status, 'unknown') AS k, count(*) AS n
            FROM accounts WHERE bucket = 'paying' GROUP BY 1) x
    ),
    'unverified_pro_rows', (
      SELECT count(*) FROM accounts WHERE (sub).is_pro = TRUE AND bucket <> 'paying'
    ),
    'sandbox_rows', (
      SELECT count(*) FROM accounts
      WHERE (sub).revenuecat_environment IS NOT NULL
        AND (sub).revenuecat_environment <> 'production'
    ),
    'orphan_subscription_rows', (
      SELECT count(*) FROM public.user_subscriptions s
      WHERE NOT EXISTS (SELECT 1 FROM auth.users u WHERE u.id = s.user_id)
    ),
    'apple_byok_free_sync', (
      SELECT COALESCE((
        SELECT c.apple_byok_free_sync_enabled
          AND (c.apple_byok_free_sync_until IS NULL OR c.apple_byok_free_sync_until > p_now)
        FROM public.sync_entitlement_config c LIMIT 1
      ), false)
    ),
    'rows_total', (SELECT count(*) FROM filtered),
    'rows', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'user_id', p.user_id,
        'email', p.email,
        'bucket', p.bucket,
        'plan_id', (p.sub).plan_id,
        'status', (p.sub).status,
        'store', COALESCE((p.sub).current_store, (p.sub).original_purchase_platform),
        'environment', (p.sub).revenuecat_environment,
        'is_pro', COALESCE((p.sub).is_pro, false),
        'auto_renew_enabled', (p.sub).auto_renew_enabled,
        'expires_at', (p.sub).subscription_expires_at,
        'trial_expires_at', (p.sub).trial_expires_at,
        'promo_reason', CASE WHEN (p.sub).has_promo_access THEN (p.sub).promo_access_reason END,
        'promo_expires_at', (p.sub).promo_access_expires_at,
        'updated_at', (p.sub).updated_at
      ) ORDER BY
        CASE p.bucket WHEN 'paying' THEN 0 WHEN 'grace' THEN 1 WHEN 'trial' THEN 2
          WHEN 'promo' THEN 3 ELSE 4 END,
        (p.sub).updated_at DESC NULLS LAST,
        p.user_id), '[]'::jsonb)
      FROM page p
    )
  ) INTO result;

  RETURN result;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_get_subscription_summary(timestamptz, text, integer, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_get_subscription_summary(timestamptz, text, integer, integer) FROM anon;
REVOKE ALL ON FUNCTION public.admin_get_subscription_summary(timestamptz, text, integer, integer) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_subscription_summary(timestamptz, text, integer, integer) TO service_role;

COMMENT ON FUNCTION public.admin_get_subscription_summary(timestamptz, text, integer, integer) IS
  'Read-only admin aggregate. Service role only. Buckets every auth user exactly once with the can_user_sync precedence.';

COMMIT;
