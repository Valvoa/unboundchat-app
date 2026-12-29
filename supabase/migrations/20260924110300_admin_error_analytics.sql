-- SPDX-License-Identifier: MIT
BEGIN;

-- Error rates whose numerator and denominator share one population.
--
-- An active device is a distinct daily_active_users device on that app
-- version inside the window of N whole UTC dates. Errors are error/fatal
-- app_logs rows from those same (device, version) pairs in the same window;
-- errors from devices with no activity row are reported separately as
-- unmatched_error_count instead of inflating a rate. Platform is the first
-- known platform the device reported in user_milestones. A version with no
-- active devices has a NULL rate, never 0.
CREATE FUNCTION public.admin_get_error_analytics(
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
  IF p_days IS NULL OR p_days < 1 OR p_days > 90 THEN
    RAISE EXCEPTION 'Invalid error window' USING ERRCODE = '22023';
  END IF;
  IF p_now IS NULL OR NOT isfinite(p_now) THEN
    RAISE EXCEPTION 'Invalid error anchor' USING ERRCODE = '22023';
  END IF;

  today_utc := (p_now AT TIME ZONE 'UTC')::date;
  start_date := today_utc - (p_days - 1);
  end_date := today_utc + 1;
  start_at := start_date::timestamp AT TIME ZONE 'UTC';
  end_at := end_date::timestamp AT TIME ZONE 'UTC';

  WITH active AS MATERIALIZED (
    SELECT DISTINCT d.device_id, d.app_version
    FROM public.daily_active_users d
    WHERE d.active_date >= start_date AND d.active_date < end_date
      AND d.app_version IS NOT NULL AND d.app_version <> ''
  ),
  platforms AS MATERIALIZED (
    SELECT DISTINCT ON (m.device_id) m.device_id, m.platform
    FROM public.user_milestones m
    WHERE m.platform IS NOT NULL AND m.platform <> 'unknown'
      AND m.device_id IN (SELECT device_id FROM active)
    ORDER BY m.device_id, m.reached_at, m.id
  ),
  errors AS MATERIALIZED (
    SELECT l.device_id, l.app_version, count(*) AS n
    FROM public.app_logs l
    WHERE l.created_at >= start_at AND l.created_at < end_at
      AND l.level IN ('error', 'fatal')
    GROUP BY l.device_id, l.app_version
  ),
  by_version AS (
    SELECT a.app_version,
      COALESCE(p.platform, 'unknown') AS platform,
      count(*) AS active_devices,
      COALESCE(sum(e.n), 0) AS error_count,
      count(e.device_id) AS devices_with_errors
    FROM active a
    LEFT JOIN platforms p ON p.device_id = a.device_id
    LEFT JOIN errors e ON e.device_id = a.device_id AND e.app_version = a.app_version
    GROUP BY a.app_version, COALESCE(p.platform, 'unknown')
  ),
  groups AS (
    SELECT l.event, l.error_code, l.stack_digest,
      count(*) AS occurrences,
      count(DISTINCT l.device_id) AS devices,
      min(l.created_at) AS first_seen,
      max(l.created_at) AS last_seen,
      (array_agg(DISTINCT l.app_version) FILTER (WHERE l.app_version IS NOT NULL))[1:5] AS versions
    FROM public.app_logs l
    WHERE l.created_at >= start_at AND l.created_at < end_at
      AND l.level IN ('error', 'fatal')
    GROUP BY l.event, l.error_code, l.stack_digest
    ORDER BY count(*) DESC, max(l.created_at) DESC
    LIMIT 50
  )
  SELECT jsonb_build_object(
    'window', jsonb_build_object(
      'days', p_days, 'start_date', start_date, 'end_date_exclusive', end_date
    ),
    'by_version', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'app_version', v.app_version,
        'platform', v.platform,
        'active_devices', v.active_devices,
        'error_count', v.error_count,
        'devices_with_errors', v.devices_with_errors,
        'errors_per_1000_active_devices', CASE WHEN v.active_devices > 0
          THEN round(v.error_count::numeric * 1000 / v.active_devices, 1) END
      ) ORDER BY v.active_devices DESC, v.app_version COLLATE "C" DESC, v.platform COLLATE "C"), '[]'::jsonb)
      FROM (SELECT * FROM by_version ORDER BY active_devices DESC LIMIT 200) v
    ),
    'unmatched_error_count', (
      SELECT COALESCE(sum(e.n), 0) FROM errors e
      WHERE NOT EXISTS (
        SELECT 1 FROM active a
        WHERE a.device_id = e.device_id AND a.app_version = e.app_version
      )
    ),
    'top_groups', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'event', g.event,
        'error_code', g.error_code,
        'stack_digest', g.stack_digest,
        'occurrences', g.occurrences,
        'devices', g.devices,
        'first_seen', g.first_seen,
        'last_seen', g.last_seen,
        'versions', to_jsonb(COALESCE(g.versions, ARRAY[]::text[]))
      ) ORDER BY g.occurrences DESC, g.last_seen DESC), '[]'::jsonb)
      FROM groups g
    )
  ) INTO result;

  RETURN result;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_get_error_analytics(integer, timestamptz) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_get_error_analytics(integer, timestamptz) FROM anon;
REVOKE ALL ON FUNCTION public.admin_get_error_analytics(integer, timestamptz) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_error_analytics(integer, timestamptz) TO service_role;

COMMENT ON FUNCTION public.admin_get_error_analytics(integer, timestamptz) IS
  'Read-only admin aggregate. Service role only. Errors per 1,000 active devices by version and platform over N UTC dates, plus top error groups.';

COMMIT;
