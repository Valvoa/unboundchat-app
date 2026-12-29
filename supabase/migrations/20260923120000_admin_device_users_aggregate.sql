-- SPDX-License-Identifier: MIT
BEGIN;

-- Each call returns one bounded page of devices, ordered by an immutable key.
CREATE FUNCTION public.admin_get_device_users(
  p_after_device_id text DEFAULT NULL,
  p_limit integer DEFAULT 1000
) RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  result jsonb;
BEGIN
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 1000 THEN
    RAISE EXCEPTION 'Invalid device page size' USING ERRCODE = '22023';
  END IF;

  WITH page AS MATERIALIZED (
    SELECT DISTINCT d.device_id COLLATE "C" AS device_id
    FROM public.daily_active_users d
    WHERE p_after_device_id IS NULL
      OR d.device_id COLLATE "C" > p_after_device_id COLLATE "C"
    ORDER BY d.device_id COLLATE "C"
    LIMIT p_limit
  ), dau AS (
    SELECT d.device_id,
      min(d.active_date) AS first_seen,
      sum(COALESCE(d.session_count, 0)::bigint) AS total_sessions,
      sum(COALESCE(d.messages_sent, 0)::bigint) AS total_messages,
      sum(COALESCE(d.total_duration_seconds, 0)::bigint) AS total_duration_seconds,
      count(*) AS active_days
    FROM public.daily_active_users d
    JOIN page p ON p.device_id = d.device_id
    GROUP BY d.device_id
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'device_id', d.device_id,
    'last_active', COALESCE(to_jsonb(latest.updated_at), to_jsonb(latest.active_date)),
    'first_seen', d.first_seen,
    'total_sessions', d.total_sessions,
    'total_messages', d.total_messages,
    'total_duration_seconds', d.total_duration_seconds,
    'active_days', d.active_days,
    'latest_version', COALESCE(latest.app_version, 'unknown'),
    'platform', COALESCE(platform_row.platform, 'unknown'),
    'installed_at', COALESCE(to_jsonb(install.reached_at),
      to_jsonb(earliest.reached_at), to_jsonb(d.first_seen)),
    'install_version', COALESCE(install.app_version, earliest.app_version, 'unknown')
  ) ORDER BY d.device_id COLLATE "C"), '[]'::jsonb)
  INTO result
  FROM dau d
  LEFT JOIN LATERAL (
    SELECT x.app_version, x.updated_at, x.active_date
    FROM public.daily_active_users x
    WHERE x.device_id = d.device_id
    ORDER BY COALESCE(x.updated_at, x.active_date::timestamp AT TIME ZONE 'UTC') DESC,
      x.id ASC
    LIMIT 1
  ) latest ON true
  LEFT JOIN LATERAL (
    SELECT m.reached_at, m.app_version
    FROM public.user_milestones m
    WHERE m.device_id = d.device_id AND m.milestone = 'install'
    ORDER BY m.reached_at ASC, m.id ASC
    LIMIT 1
  ) install ON true
  LEFT JOIN LATERAL (
    SELECT m.reached_at, m.app_version
    FROM public.user_milestones m
    WHERE m.device_id = d.device_id
    ORDER BY m.reached_at ASC, m.id ASC
    LIMIT 1
  ) earliest ON true
  LEFT JOIN LATERAL (
    SELECT m.platform
    FROM public.user_milestones m
    WHERE m.device_id = d.device_id
      AND m.platform IS NOT NULL AND m.platform <> 'unknown'
    ORDER BY m.reached_at ASC, m.id ASC
    LIMIT 1
  ) platform_row ON true;

  RETURN result;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_get_device_users(text, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_get_device_users(text, integer) FROM anon;
REVOKE ALL ON FUNCTION public.admin_get_device_users(text, integer) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_device_users(text, integer) TO service_role;

COMMENT ON FUNCTION public.admin_get_device_users(text, integer) IS
  'Read-only device aggregates. Service role only. Returns at most 1000 devices per keyset page.';

COMMIT;
