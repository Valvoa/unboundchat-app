-- SPDX-License-Identifier: MIT
BEGIN;

-- 1. User API spend: sync_cost_events are the costs users pay on their own
--    (BYOK) provider keys. The costs kind now reports web-search cost beside
--    model cost, zero-fills every UTC date of the window, and widens the top
--    user list to 25. Every other kind is unchanged.
CREATE OR REPLACE FUNCTION public.admin_get_analytics(
  p_kind text,
  p_days integer DEFAULT 30,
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
  IF p_kind IS NULL OR p_kind NOT IN (
    'dau', 'feature_usage', 'device_stats', 'milestone_counts', 'costs'
  ) THEN
    RAISE EXCEPTION 'Invalid analytics kind' USING ERRCODE = '22023';
  END IF;
  IF p_days IS NULL OR p_days < 1 OR p_days > 365 THEN
    RAISE EXCEPTION 'Invalid analytics days' USING ERRCODE = '22023';
  END IF;
  IF p_now IS NULL OR NOT isfinite(p_now) THEN
    RAISE EXCEPTION 'Invalid analytics anchor' USING ERRCODE = '22023';
  END IF;

  -- N calendar dates including today, irrespective of the session timezone.
  today_utc := (p_now AT TIME ZONE 'UTC')::date;
  start_date := today_utc - (p_days - 1);
  end_date := today_utc + 1;
  start_at := start_date::timestamp AT TIME ZONE 'UTC';
  end_at := end_date::timestamp AT TIME ZONE 'UTC';

  CASE p_kind
    WHEN 'dau' THEN
      SELECT COALESCE(jsonb_agg(to_jsonb(d) ORDER BY d.date), '[]'::jsonb)
      INTO result
      FROM (
        SELECT active_date AS date,
          count(DISTINCT device_id) AS dau,
          sum(COALESCE(session_count, 0)::bigint) AS sessions,
          sum(COALESCE(messages_sent, 0)::bigint) AS messages,
          round(sum(COALESCE(total_duration_seconds, 0)::numeric)
            / count(DISTINCT device_id) / 60) AS avg_duration_min
        FROM public.daily_active_users
        WHERE active_date >= start_date AND active_date < end_date
        GROUP BY active_date
      ) d;

    WHEN 'feature_usage' THEN
      SELECT COALESCE(
        jsonb_agg(to_jsonb(f) ORDER BY f.unique_users DESC, f.feature COLLATE "C"),
        '[]'::jsonb
      ) INTO result
      FROM (
        SELECT feature_name AS feature,
          count(DISTINCT device_id) AS unique_users,
          sum(COALESCE(usage_count, 1)::bigint) AS total_usage
        FROM public.feature_usage
        WHERE usage_date >= start_date AND usage_date < end_date
        GROUP BY feature_name
      ) f;

    WHEN 'device_stats' THEN
      SELECT to_jsonb(d) || to_jsonb(i) INTO result
      FROM (
        SELECT
          count(DISTINCT device_id) FILTER (
            WHERE active_date >= today_utc AND active_date < end_date
          ) AS dau_today,
          count(DISTINCT device_id) FILTER (
            WHERE active_date >= today_utc - 6 AND active_date < end_date
          ) AS active_devices_7d,
          count(DISTINCT device_id) FILTER (
            WHERE active_date >= today_utc - 29 AND active_date < end_date
          ) AS active_devices_30d,
          count(DISTINCT device_id) AS total_devices
        FROM public.daily_active_users
      ) d
      CROSS JOIN (
        SELECT
          count(DISTINCT device_id) FILTER (
            WHERE reached_at >= (today_utc::timestamp AT TIME ZONE 'UTC')
          ) AS new_installs_today,
          count(DISTINCT device_id) AS new_installs_week
        FROM public.user_milestones
        WHERE milestone = 'install'
          AND reached_at >= ((today_utc - 6)::timestamp AT TIME ZONE 'UTC')
          AND reached_at < end_at
      ) i;

    WHEN 'milestone_counts' THEN
      SELECT jsonb_agg(
        jsonb_build_object('milestone', m.milestone, 'unique_devices', COALESCE(c.n, 0))
        ORDER BY m.position
      ) INTO result
      FROM (VALUES
        (1, 'install'), (2, 'api_key_added'),
        (3, 'first_conversation'), (4, 'first_message')
      ) m(position, milestone)
      LEFT JOIN (
        SELECT milestone, count(DISTINCT device_id) AS n
        FROM public.user_milestones
        WHERE milestone IN ('install', 'api_key_added', 'first_conversation', 'first_message')
        GROUP BY milestone
      ) c ON c.milestone = m.milestone;

    WHEN 'costs' THEN
      WITH events AS MATERIALIZED (
        SELECT user_id, model_id, cost::numeric AS cost,
          COALESCE(search_cost, 0)::numeric AS search_cost,
          prompt_tokens, completion_tokens,
          (event_created_at AT TIME ZONE 'UTC')::date AS date
        FROM public.sync_cost_events
        WHERE event_created_at >= start_at AND event_created_at < end_at
      ),
      totals AS (
        SELECT count(*) AS event_count,
          COALESCE(sum(cost), 0) AS total_cost,
          COALESCE(sum(search_cost), 0) AS total_search_cost,
          COALESCE(sum(COALESCE(prompt_tokens, 0)::bigint), 0)
            + COALESCE(sum(COALESCE(completion_tokens, 0)::bigint), 0) AS total_tokens,
          count(DISTINCT user_id) AS unique_users,
          count(DISTINCT model_id) AS unique_models
        FROM events
      ),
      models AS (
        SELECT model_id AS model, sum(cost) AS cost,
          sum(search_cost) AS search_cost, count(*) AS count
        FROM events GROUP BY model_id
        ORDER BY sum(cost) + sum(search_cost) DESC, model_id COLLATE "C" ASC LIMIT 15
      ),
      daily AS (
        SELECT d::date AS date,
          COALESCE(sum(e.cost), 0) AS cost,
          COALESCE(sum(e.search_cost), 0) AS search_cost,
          count(e.date) AS events
        FROM generate_series(start_date, today_utc, INTERVAL '1 day') d
        LEFT JOIN events e ON e.date = d::date
        GROUP BY d
      ),
      users AS (
        SELECT user_id, sum(cost) AS cost, sum(search_cost) AS search_cost,
          count(*) AS events
        FROM events GROUP BY user_id
        ORDER BY sum(cost) + sum(search_cost) DESC, user_id ASC LIMIT 25
      )
      SELECT to_jsonb(t) || jsonb_build_object(
        'by_model', (SELECT COALESCE(jsonb_agg(to_jsonb(m)
          ORDER BY m.cost + m.search_cost DESC, m.model COLLATE "C"), '[]'::jsonb) FROM models m),
        'daily_cost', (SELECT COALESCE(jsonb_agg(to_jsonb(d)
          ORDER BY d.date), '[]'::jsonb) FROM daily d),
        'by_user', (SELECT COALESCE(jsonb_agg(to_jsonb(u)
          ORDER BY u.cost + u.search_cost DESC, u.user_id), '[]'::jsonb) FROM users u)
      ) INTO result FROM totals t;
  END CASE;
  RETURN result;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_get_analytics(text, integer, timestamptz) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_get_analytics(text, integer, timestamptz) FROM anon;
REVOKE ALL ON FUNCTION public.admin_get_analytics(text, integer, timestamptz) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_analytics(text, integer, timestamptz) TO service_role;

COMMENT ON FUNCTION public.admin_get_analytics(text, integer, timestamptz) IS
  'Read-only admin aggregates. Service role only. Windows cover N UTC dates including the anchor date; total_devices and milestone counts remain all-time.';


-- 2. Operator spend: what the free tier (paid by the app owner through the
--    free-tier-proxy) cost per UTC day, plus reservation and exhaustion health.
--    The daily caps live in the proxy environment, so the admin route supplies
--    them; this function reports usage only.
CREATE FUNCTION public.admin_get_free_tier_summary(
  p_days integer DEFAULT 30,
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
    RAISE EXCEPTION 'Invalid free-tier days' USING ERRCODE = '22023';
  END IF;
  IF p_now IS NULL OR NOT isfinite(p_now) THEN
    RAISE EXCEPTION 'Invalid free-tier anchor' USING ERRCODE = '22023';
  END IF;

  today_utc := (p_now AT TIME ZONE 'UTC')::date;
  start_date := today_utc - (p_days - 1);
  end_date := today_utc + 1;
  start_at := start_date::timestamp AT TIME ZONE 'UTC';
  end_at := end_date::timestamp AT TIME ZONE 'UTC';

  SELECT jsonb_build_object(
    'window', jsonb_build_object(
      'days', p_days, 'start_date', start_date, 'end_date_exclusive', end_date
    ),
    'daily', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'date', d::date,
        'requests', COALESCE(g.request_count, 0),
        'estimated_cost_usd', COALESCE(g.estimated_cost_usd, 0),
        'reserved_cost_usd', COALESCE(g.reserved_cost_usd, 0)
      ) ORDER BY d), '[]'::jsonb)
      FROM generate_series(start_date, today_utc, INTERVAL '1 day') d
      LEFT JOIN public.free_tier_global_usage g ON g.usage_day = d::date
    ),
    'reservations', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'state', r.state, 'kind', r.kind, 'count', r.n,
        'reserved_cost_usd', r.reserved, 'actual_cost_usd', r.actual
      ) ORDER BY r.state, r.kind), '[]'::jsonb)
      FROM (
        SELECT state, kind, count(*) AS n,
          COALESCE(sum(reserved_cost_usd), 0) AS reserved,
          COALESCE(sum(actual_cost_usd), 0) AS actual
        FROM public.free_tier_request_reservations
        WHERE created_at >= start_at AND created_at < end_at
        GROUP BY state, kind
      ) r
    ),
    'stuck_reservations', (
      SELECT jsonb_build_object(
        'count', count(*),
        'reserved_cost_usd', COALESCE(sum(reserved_cost_usd), 0),
        'oldest_created_at', min(created_at)
      )
      FROM public.free_tier_request_reservations
      WHERE state = 'reserved' AND created_at < p_now - INTERVAL '15 minutes'
    ),
    'devices', (
      SELECT jsonb_build_object(
        'total', count(*),
        'active_in_window', count(*) FILTER (
          WHERE last_used_at >= start_at AND last_used_at < end_at),
        'exhausted', count(*) FILTER (WHERE is_exhausted)
      )
      FROM public.free_tier_usage
    ),
    'clients', (
      SELECT jsonb_build_object(
        'total', count(*),
        'active_in_window', count(*) FILTER (
          WHERE last_used_at >= start_at AND last_used_at < end_at),
        'exhausted', count(*) FILTER (WHERE is_exhausted)
      )
      FROM public.free_tier_client_usage
    )
  ) INTO result;

  RETURN result;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_get_free_tier_summary(integer, timestamptz) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_get_free_tier_summary(integer, timestamptz) FROM anon;
REVOKE ALL ON FUNCTION public.admin_get_free_tier_summary(integer, timestamptz) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_free_tier_summary(integer, timestamptz) TO service_role;

COMMENT ON FUNCTION public.admin_get_free_tier_summary(integer, timestamptz) IS
  'Read-only admin aggregate. Service role only. Free-tier (operator-paid) usage per UTC date and reservation health.';

COMMIT;
