-- SPDX-License-Identifier: MIT
BEGIN;

-- Subscription health as COUNTS only: prices are not stored, so nothing here
-- is a revenue amount.
--   webhook_events   RevenueCat webhook deliveries per UTC processed day,
--                    event type and processing outcome
--   churn            verified production subscriptions that expired inside
--                    the window and are now 'expired', against accounts that
--                    are paying now; churn_rate = churned / (paying + churned)
--   at_risk          paying accounts expiring within p_risk_days that will not
--                    renew on their own (auto-renew off, cancelled, or in a
--                    billing grace period); the list is capped at 50
--   trials           trials started in the window, how many are still active,
--                    and how many converted to verified paid billing
CREATE FUNCTION public.admin_get_revenue_health(
  p_days integer DEFAULT 30,
  p_risk_days integer DEFAULT 14,
  p_now timestamptz DEFAULT statement_timestamp()
) RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  today_utc date;
  start_date date;
  end_date date;
  start_at timestamptz;
  end_at timestamptz;
  result jsonb;
BEGIN
  IF p_days IS NULL OR p_days < 1 OR p_days > 365 THEN
    RAISE EXCEPTION 'Invalid revenue window' USING ERRCODE = '22023';
  END IF;
  IF p_risk_days IS NULL OR p_risk_days < 1 OR p_risk_days > 90 THEN
    RAISE EXCEPTION 'Invalid risk window' USING ERRCODE = '22023';
  END IF;
  IF p_now IS NULL OR NOT isfinite(p_now) THEN
    RAISE EXCEPTION 'Invalid revenue anchor' USING ERRCODE = '22023';
  END IF;

  today_utc := (p_now AT TIME ZONE 'UTC')::date;
  start_date := today_utc - (p_days - 1);
  end_date := today_utc + 1;
  start_at := start_date::timestamp AT TIME ZONE 'UTC';
  end_at := end_date::timestamp AT TIME ZONE 'UTC';

  WITH subs AS MATERIALIZED (
    SELECT s.user_id, s.plan_id, s.status, s.auto_renew_enabled,
      s.subscription_started_at, s.subscription_expires_at,
      s.trial_started_at, s.trial_expires_at,
      s.billing_source, s.revenuecat_environment,
      public.admin_subscription_bucket(s, p_now) AS bucket
    FROM public.user_subscriptions s
  ),
  churned AS (
    SELECT count(*) AS n FROM subs
    WHERE billing_source = 'revenuecat'
      AND revenuecat_environment = 'production'
      AND status = 'expired'
      AND subscription_expires_at >= start_at
      AND subscription_expires_at < LEAST(end_at, p_now)
  ),
  risk AS MATERIALIZED (
    SELECT s.user_id, s.plan_id, s.status, s.auto_renew_enabled, s.subscription_expires_at
    FROM subs s
    WHERE s.bucket = 'paying'
      AND s.subscription_expires_at < p_now + pg_catalog.make_interval(days => p_risk_days)
      AND (s.auto_renew_enabled IS DISTINCT FROM TRUE
        OR s.status IN ('cancelled', 'grace_period'))
  ),
  trials AS (
    SELECT * FROM subs
    WHERE trial_started_at >= start_at AND trial_started_at < end_at
  )
  SELECT jsonb_build_object(
    'window', jsonb_build_object(
      'days', p_days, 'start_date', start_date, 'end_date_exclusive', end_date
    ),
    'webhook_events', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'date', w.day, 'event_type', w.event_type, 'outcome', w.outcome, 'count', w.n
      ) ORDER BY w.day DESC, w.event_type, w.outcome), '[]'::jsonb)
      FROM (
        SELECT (e.processed_at AT TIME ZONE 'UTC')::date AS day,
          COALESCE(e.event_type, 'unknown') AS event_type,
          COALESCE(e.outcome, 'unknown') AS outcome,
          count(*) AS n
        FROM public.revenuecat_webhook_events e
        WHERE e.processed_at >= start_at AND e.processed_at < end_at
        GROUP BY 1, 2, 3
        ORDER BY 1 DESC, 2, 3
        LIMIT 1000
      ) w
    ),
    'webhook_totals', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'event_type', t.event_type, 'outcome', t.outcome, 'count', t.n
      ) ORDER BY t.n DESC, t.event_type, t.outcome), '[]'::jsonb)
      FROM (
        SELECT COALESCE(e.event_type, 'unknown') AS event_type,
          COALESCE(e.outcome, 'unknown') AS outcome, count(*) AS n
        FROM public.revenuecat_webhook_events e
        WHERE e.processed_at >= start_at AND e.processed_at < end_at
        GROUP BY 1, 2
      ) t
    ),
    'churn', jsonb_build_object(
      'paying_now', (SELECT count(*) FROM subs WHERE bucket = 'paying'),
      'churned_in_window', (SELECT n FROM churned),
      'churn_rate', (
        SELECT CASE WHEN (SELECT count(*) FROM subs WHERE bucket = 'paying') + c.n > 0
          THEN round(c.n::numeric / ((SELECT count(*) FROM subs WHERE bucket = 'paying') + c.n), 3)
        END FROM churned c
      )
    ),
    'at_risk', jsonb_build_object(
      'risk_days', p_risk_days,
      'total', (SELECT count(*) FROM risk),
      'rows', (
        SELECT COALESCE(jsonb_agg(jsonb_build_object(
          'user_id', r.user_id,
          'email', (SELECT u.email::text FROM auth.users u WHERE u.id = r.user_id),
          'plan_id', r.plan_id,
          'status', r.status,
          'auto_renew_enabled', r.auto_renew_enabled,
          'expires_at', r.subscription_expires_at
        ) ORDER BY r.subscription_expires_at, r.user_id), '[]'::jsonb)
        FROM (SELECT * FROM risk ORDER BY subscription_expires_at, user_id LIMIT 50) r
      )
    ),
    'trials', jsonb_build_object(
      'started_in_window', (SELECT count(*) FROM trials),
      'still_trialing', (SELECT count(*) FROM trials WHERE bucket = 'trial'),
      'converted', (
        SELECT count(*) FROM trials
        WHERE bucket = 'paying'
          OR (billing_source = 'revenuecat'
            AND revenuecat_environment = 'production'
            AND subscription_started_at IS NOT NULL
            AND subscription_started_at >= trial_started_at)
      )
    )
  ) INTO result;

  RETURN result;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_get_revenue_health(integer, integer, timestamptz) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_get_revenue_health(integer, integer, timestamptz) FROM anon;
REVOKE ALL ON FUNCTION public.admin_get_revenue_health(integer, integer, timestamptz) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_revenue_health(integer, integer, timestamptz) TO service_role;

COMMENT ON FUNCTION public.admin_get_revenue_health(integer, integer, timestamptz) IS
  'Read-only admin aggregate. Service role only. RevenueCat webhook counts, churn, at-risk renewals and trial conversion (counts, not amounts).';

COMMIT;
