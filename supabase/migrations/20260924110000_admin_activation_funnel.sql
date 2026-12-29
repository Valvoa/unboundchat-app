-- SPDX-License-Identifier: MIT
BEGIN;

-- Install-cohort activation funnel for the admin console.
--
-- The cohort is every device whose FIRST install milestone falls inside the
-- window of p_days whole UTC dates ending on the anchor date. A later step
-- counts only when it was reached at or after that device's install and before
-- the window end, and only when every earlier step was reached too, so each
-- step is a subset of the previous one and a conversion rate can never exceed
-- 100%. api_key_added is reported beside the funnel, not inside it: free-tier
-- devices send messages without ever adding a key.
CREATE FUNCTION public.admin_get_activation_funnel(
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
    RAISE EXCEPTION 'Invalid funnel days' USING ERRCODE = '22023';
  END IF;
  IF p_now IS NULL OR NOT isfinite(p_now) THEN
    RAISE EXCEPTION 'Invalid funnel anchor' USING ERRCODE = '22023';
  END IF;

  today_utc := (p_now AT TIME ZONE 'UTC')::date;
  start_date := today_utc - (p_days - 1);
  end_date := today_utc + 1;
  start_at := start_date::timestamp AT TIME ZONE 'UTC';
  end_at := end_date::timestamp AT TIME ZONE 'UTC';

  WITH installs AS MATERIALIZED (
    SELECT m.device_id, min(m.reached_at) AS installed_at
    FROM public.user_milestones m
    WHERE m.milestone = 'install'
    GROUP BY m.device_id
    HAVING min(m.reached_at) >= start_at AND min(m.reached_at) < end_at
  ),
  reached AS MATERIALIZED (
    SELECT i.device_id,
      (i.installed_at AT TIME ZONE 'UTC')::date AS install_date,
      bool_or(m.milestone = 'first_conversation') AS conversation,
      bool_or(m.milestone = 'first_message') AS message,
      bool_or(m.milestone = 'api_key_added') AS api_key
    FROM installs i
    LEFT JOIN public.user_milestones m
      ON m.device_id = i.device_id
      AND m.milestone IN ('first_conversation', 'first_message', 'api_key_added')
      AND m.reached_at >= i.installed_at
      AND m.reached_at < end_at
    GROUP BY i.device_id, i.installed_at
  ),
  flags AS (
    SELECT device_id,
      install_date,
      COALESCE(conversation, false) AS conversation,
      COALESCE(conversation AND message, false) AS message,
      COALESCE(api_key, false) AS api_key
    FROM reached
  ),
  cohorts AS (
    SELECT date_trunc('week', install_date::timestamp)::date AS week_start,
      count(*) AS installs,
      count(*) FILTER (WHERE conversation) AS first_conversation,
      count(*) FILTER (WHERE message) AS first_message,
      count(*) FILTER (WHERE api_key) AS api_key_added
    FROM flags
    GROUP BY 1
  )
  SELECT jsonb_build_object(
    'window', jsonb_build_object(
      'days', p_days,
      'start_date', start_date,
      'end_date_exclusive', end_date
    ),
    'steps', jsonb_build_array(
      jsonb_build_object('step', 'install',
        'devices', (SELECT count(*) FROM flags)),
      jsonb_build_object('step', 'first_conversation',
        'devices', (SELECT count(*) FROM flags WHERE conversation)),
      jsonb_build_object('step', 'first_message',
        'devices', (SELECT count(*) FROM flags WHERE message))
    ),
    'api_key_added', (SELECT count(*) FROM flags WHERE api_key),
    'cohorts', (
      SELECT COALESCE(jsonb_agg(to_jsonb(c) ORDER BY c.week_start DESC), '[]'::jsonb)
      FROM cohorts c
    )
  ) INTO result;

  RETURN result;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_get_activation_funnel(integer, timestamptz) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_get_activation_funnel(integer, timestamptz) FROM anon;
REVOKE ALL ON FUNCTION public.admin_get_activation_funnel(integer, timestamptz) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_activation_funnel(integer, timestamptz) TO service_role;

COMMENT ON FUNCTION public.admin_get_activation_funnel(integer, timestamptz) IS
  'Read-only admin aggregate. Service role only. Install cohort over N whole UTC dates; each step is cumulative and reached at/after install.';

COMMIT;
