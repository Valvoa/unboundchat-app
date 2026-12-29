-- SPDX-License-Identifier: MIT
BEGIN;

-- Admin reads return aggregates only; each kind uses one statement snapshot.
CREATE FUNCTION public.admin_get_analytics(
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
          prompt_tokens, completion_tokens,
          (event_created_at AT TIME ZONE 'UTC')::date AS date
        FROM public.sync_cost_events
        WHERE event_created_at >= start_at AND event_created_at < end_at
      ),
      totals AS (
        SELECT count(*) AS event_count,
          COALESCE(sum(cost), 0) AS total_cost,
          COALESCE(sum(COALESCE(prompt_tokens, 0)::bigint), 0)
            + COALESCE(sum(COALESCE(completion_tokens, 0)::bigint), 0) AS total_tokens,
          count(DISTINCT user_id) AS unique_users,
          count(DISTINCT model_id) AS unique_models
        FROM events
      ),
      models AS (
        SELECT model_id AS model, sum(cost) AS cost, count(*) AS count
        FROM events GROUP BY model_id
        ORDER BY cost DESC, model_id COLLATE "C" ASC LIMIT 15
      ),
      daily AS (
        SELECT date, sum(cost) AS cost, count(*) AS events
        FROM events GROUP BY date
      ),
      users AS (
        SELECT user_id, sum(cost) AS cost
        FROM events GROUP BY user_id
        ORDER BY cost DESC, user_id ASC LIMIT 10
      )
      SELECT to_jsonb(t) || jsonb_build_object(
        'by_model', (SELECT COALESCE(jsonb_agg(to_jsonb(m)
          ORDER BY m.cost DESC, m.model COLLATE "C"), '[]'::jsonb) FROM models m),
        'daily_cost', (SELECT COALESCE(jsonb_agg(to_jsonb(d)
          ORDER BY d.date), '[]'::jsonb) FROM daily d),
        'by_user', (SELECT COALESCE(jsonb_agg(to_jsonb(u)
          ORDER BY u.cost DESC, u.user_id), '[]'::jsonb) FROM users u)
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

COMMIT;
