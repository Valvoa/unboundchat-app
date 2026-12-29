-- SPDX-License-Identifier: MIT
BEGIN;

-- Growth, engagement, retention and device mix for the admin console.
-- All dates are UTC. The series cover p_days whole UTC dates ending on the
-- anchor date and are zero-filled.
--   signups           auth.users created per day; sync_enabled is
--                     user_sync_profiles created per day
--   engagement        dau = devices active that day; wau/mau = distinct
--                     devices active in the 7/30 dates ending that day;
--                     stickiness = dau / mau (NULL when mau is 0)
--   retention         weekly install cohorts (first install milestone) for the
--                     last p_cohort_weeks weeks; dN = devices with an activity
--                     row exactly N dates after their install date, among
--                     devices whose install date + N is not in the future
--   distribution      devices active in the last 30 dates by first known
--                     platform, latest app version, and first known locale
CREATE FUNCTION public.admin_get_growth(
  p_days integer DEFAULT 30,
  p_cohort_weeks integer DEFAULT 8,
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
  cohort_start date;
  result jsonb;
BEGIN
  IF p_days IS NULL OR p_days < 1 OR p_days > 180 THEN
    RAISE EXCEPTION 'Invalid growth days' USING ERRCODE = '22023';
  END IF;
  IF p_cohort_weeks IS NULL OR p_cohort_weeks < 1 OR p_cohort_weeks > 26 THEN
    RAISE EXCEPTION 'Invalid cohort weeks' USING ERRCODE = '22023';
  END IF;
  IF p_now IS NULL OR NOT isfinite(p_now) THEN
    RAISE EXCEPTION 'Invalid growth anchor' USING ERRCODE = '22023';
  END IF;

  today_utc := (p_now AT TIME ZONE 'UTC')::date;
  start_date := today_utc - (p_days - 1);
  end_date := today_utc + 1;
  start_at := start_date::timestamp AT TIME ZONE 'UTC';
  end_at := end_date::timestamp AT TIME ZONE 'UTC';
  cohort_start := date_trunc('week', today_utc::timestamp)::date - 7 * (p_cohort_weeks - 1);

  WITH days AS MATERIALIZED (
    SELECT d::date AS day
    FROM generate_series(start_date, today_utc, INTERVAL '1 day') d
  ),
  activity AS MATERIALIZED (
    SELECT DISTINCT a.device_id, a.active_date
    FROM public.daily_active_users a
    WHERE a.active_date >= start_date - 29 AND a.active_date < end_date
  ),
  engagement AS (
    SELECT d.day,
      count(DISTINCT a.device_id) FILTER (WHERE a.active_date = d.day) AS dau,
      count(DISTINCT a.device_id) FILTER (WHERE a.active_date > d.day - 7) AS wau,
      count(DISTINCT a.device_id) AS mau
    FROM days d
    LEFT JOIN activity a ON a.active_date > d.day - 30 AND a.active_date <= d.day
    GROUP BY d.day
  ),
  installs AS MATERIALIZED (
    SELECT m.device_id, (min(m.reached_at) AT TIME ZONE 'UTC')::date AS install_date
    FROM public.user_milestones m
    WHERE m.milestone = 'install'
    GROUP BY m.device_id
    HAVING (min(m.reached_at) AT TIME ZONE 'UTC')::date >= cohort_start
      AND (min(m.reached_at) AT TIME ZONE 'UTC')::date <= today_utc
  ),
  retained AS (
    SELECT i.device_id, i.install_date,
      EXISTS (SELECT 1 FROM public.daily_active_users a
        WHERE a.device_id = i.device_id AND a.active_date = i.install_date + 1) AS d1,
      EXISTS (SELECT 1 FROM public.daily_active_users a
        WHERE a.device_id = i.device_id AND a.active_date = i.install_date + 7) AS d7,
      EXISTS (SELECT 1 FROM public.daily_active_users a
        WHERE a.device_id = i.device_id AND a.active_date = i.install_date + 30) AS d30
    FROM installs i
  ),
  cohorts AS (
    SELECT date_trunc('week', r.install_date::timestamp)::date AS week_start,
      count(*) AS installs,
      count(*) FILTER (WHERE r.install_date + 1 <= today_utc) AS d1_eligible,
      count(*) FILTER (WHERE r.install_date + 1 <= today_utc AND r.d1) AS d1_retained,
      count(*) FILTER (WHERE r.install_date + 7 <= today_utc) AS d7_eligible,
      count(*) FILTER (WHERE r.install_date + 7 <= today_utc AND r.d7) AS d7_retained,
      count(*) FILTER (WHERE r.install_date + 30 <= today_utc) AS d30_eligible,
      count(*) FILTER (WHERE r.install_date + 30 <= today_utc AND r.d30) AS d30_retained
    FROM retained r
    GROUP BY 1
  ),
  recent AS MATERIALIZED (
    SELECT DISTINCT a.device_id
    FROM public.daily_active_users a
    WHERE a.active_date > today_utc - 30 AND a.active_date <= today_utc
  ),
  device_platform AS (
    SELECT r.device_id, COALESCE((
      SELECT m.platform FROM public.user_milestones m
      WHERE m.device_id = r.device_id AND m.platform IS NOT NULL AND m.platform <> 'unknown'
      ORDER BY m.reached_at, m.id LIMIT 1
    ), 'unknown') AS platform,
    COALESCE((
      SELECT a.app_version FROM public.daily_active_users a
      WHERE a.device_id = r.device_id AND a.app_version IS NOT NULL AND a.app_version <> ''
      ORDER BY a.active_date DESC, a.updated_at DESC NULLS LAST, a.id LIMIT 1
    ), 'unknown') AS app_version,
    COALESCE((
      SELECT m.locale FROM public.user_milestones m
      WHERE m.device_id = r.device_id AND m.locale IS NOT NULL AND m.locale <> ''
      ORDER BY m.reached_at, m.id LIMIT 1
    ), 'unknown') AS locale
    FROM recent r
  )
  SELECT jsonb_build_object(
    'window', jsonb_build_object(
      'days', p_days, 'start_date', start_date, 'end_date_exclusive', end_date
    ),
    'signups', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'date', d.day,
        'signups', (SELECT count(*) FROM auth.users u
          WHERE u.created_at >= d.day::timestamp AT TIME ZONE 'UTC'
            AND u.created_at < (d.day + 1)::timestamp AT TIME ZONE 'UTC'),
        'sync_enabled', (SELECT count(*) FROM public.user_sync_profiles p
          WHERE p.created_at >= d.day::timestamp AT TIME ZONE 'UTC'
            AND p.created_at < (d.day + 1)::timestamp AT TIME ZONE 'UTC')
      ) ORDER BY d.day), '[]'::jsonb)
      FROM days d
    ),
    'signups_total', (SELECT count(*) FROM auth.users u
      WHERE u.created_at >= start_at AND u.created_at < end_at),
    'engagement', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'date', e.day, 'dau', e.dau, 'wau', e.wau, 'mau', e.mau,
        'stickiness', CASE WHEN e.mau > 0 THEN round(e.dau::numeric / e.mau, 3) END
      ) ORDER BY e.day), '[]'::jsonb)
      FROM engagement e
    ),
    'retention', (
      SELECT COALESCE(jsonb_agg(to_jsonb(c) ORDER BY c.week_start DESC), '[]'::jsonb)
      FROM cohorts c
    ),
    'distribution', jsonb_build_object(
      'active_devices_30d', (SELECT count(*) FROM recent),
      'platform', (
        SELECT COALESCE(jsonb_agg(jsonb_build_object('key', k, 'count', n) ORDER BY n DESC, k), '[]'::jsonb)
        FROM (SELECT platform AS k, count(*) AS n FROM device_platform GROUP BY 1
              ORDER BY 2 DESC, 1 LIMIT 20) x
      ),
      'app_version', (
        SELECT COALESCE(jsonb_agg(jsonb_build_object('key', k, 'count', n) ORDER BY n DESC, k), '[]'::jsonb)
        FROM (SELECT app_version AS k, count(*) AS n FROM device_platform GROUP BY 1
              ORDER BY 2 DESC, 1 LIMIT 20) x
      ),
      'locale', (
        SELECT COALESCE(jsonb_agg(jsonb_build_object('key', k, 'count', n) ORDER BY n DESC, k), '[]'::jsonb)
        FROM (SELECT locale AS k, count(*) AS n FROM device_platform GROUP BY 1
              ORDER BY 2 DESC, 1 LIMIT 20) x
      )
    )
  ) INTO result;

  RETURN result;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_get_growth(integer, integer, timestamptz) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_get_growth(integer, integer, timestamptz) FROM anon;
REVOKE ALL ON FUNCTION public.admin_get_growth(integer, integer, timestamptz) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_growth(integer, integer, timestamptz) TO service_role;

COMMENT ON FUNCTION public.admin_get_growth(integer, integer, timestamptz) IS
  'Read-only admin aggregate. Service role only. Signups, DAU/WAU/MAU, install-cohort retention and device mix over UTC dates.';

COMMIT;
