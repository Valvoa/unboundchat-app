-- SPDX-License-Identifier: MIT
BEGIN;

-- Customer activity for the admin console.
--
-- "Last used" for a device is the latest signal from either source:
--   * public.daily_active_users.updated_at (every device, signed in or not;
--     one row per device per UTC day, updated on each activity that day), and
--   * public.user_devices.last_active_at (signed-in devices; refreshed on app
--     start, session restore and token refresh).
-- Both use the same device_id space. An account's "last used" is the latest
-- of its devices. Everything is computed set-based with grouped CTEs.

-- Recency bucket for a last-used instant relative to p_now's UTC day.
CREATE FUNCTION public.admin_activity_recency(
  p_last_used timestamptz,
  p_now timestamptz
) RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE
    WHEN p_last_used IS NULL THEN 'never'
    WHEN p_last_used >= ((p_now AT TIME ZONE 'UTC')::date::timestamp AT TIME ZONE 'UTC') THEN 'today'
    WHEN p_last_used >= (((p_now AT TIME ZONE 'UTC')::date - 6)::timestamp AT TIME ZONE 'UTC') THEN 'week'
    WHEN p_last_used >= (((p_now AT TIME ZONE 'UTC')::date - 29)::timestamp AT TIME ZONE 'UTC') THEN 'month'
    ELSE 'dormant'
  END
$$;

-- Per-device activity for a bounded set of device ids: last used, and
-- sessions / seconds / messages over the 7 and 30 UTC days ending p_now.
CREATE FUNCTION public.admin_device_activity(
  p_device_ids text[],
  p_now timestamptz
) RETURNS TABLE(
  device_id text,
  last_used_at timestamptz,
  sessions_7d bigint,
  seconds_7d bigint,
  sessions_30d bigint,
  seconds_30d bigint,
  messages_30d bigint,
  active_days_30d bigint,
  last_seen_version text
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  WITH bounds AS (
    SELECT (p_now AT TIME ZONE 'UTC')::date AS today
  ),
  ids AS (
    SELECT DISTINCT x.id AS device_id
    FROM unnest(COALESCE(p_device_ids, ARRAY[]::text[])) AS x(id)
    WHERE x.id IS NOT NULL
  ),
  dau AS (
    SELECT d.device_id,
      max(COALESCE(d.updated_at, d.active_date::timestamp AT TIME ZONE 'UTC')) AS last_at,
      COALESCE(sum(d.session_count) FILTER (WHERE d.active_date > b.today - 7), 0)::bigint AS sessions_7d,
      COALESCE(sum(d.total_duration_seconds) FILTER (WHERE d.active_date > b.today - 7), 0)::bigint AS seconds_7d,
      COALESCE(sum(d.session_count) FILTER (WHERE d.active_date > b.today - 30), 0)::bigint AS sessions_30d,
      COALESCE(sum(d.total_duration_seconds) FILTER (WHERE d.active_date > b.today - 30), 0)::bigint AS seconds_30d,
      COALESCE(sum(d.messages_sent) FILTER (WHERE d.active_date > b.today - 30), 0)::bigint AS messages_30d,
      count(*) FILTER (WHERE d.active_date > b.today - 30) AS active_days_30d,
      (array_agg(d.app_version ORDER BY d.active_date DESC, d.updated_at DESC NULLS LAST)
        FILTER (WHERE d.app_version IS NOT NULL))[1] AS version
    FROM public.daily_active_users d
    CROSS JOIN bounds b
    WHERE d.device_id IN (SELECT ids.device_id FROM ids)
      AND d.active_date <= b.today
    GROUP BY d.device_id
  ),
  signed AS (
    SELECT ud.device_id, max(ud.last_active_at) AS last_at,
      (array_agg(ud.app_version ORDER BY ud.last_active_at DESC NULLS LAST)
        FILTER (WHERE ud.app_version IS NOT NULL))[1] AS version
    FROM public.user_devices ud
    WHERE ud.device_id IN (SELECT ids.device_id FROM ids)
    GROUP BY ud.device_id
  )
  SELECT i.device_id,
    GREATEST(dau.last_at, signed.last_at),
    COALESCE(dau.sessions_7d, 0),
    COALESCE(dau.seconds_7d, 0),
    COALESCE(dau.sessions_30d, 0),
    COALESCE(dau.seconds_30d, 0),
    COALESCE(dau.messages_30d, 0),
    COALESCE(dau.active_days_30d, 0),
    COALESCE(dau.version, signed.version)
  FROM ids i
  LEFT JOIN dau ON dau.device_id = i.device_id
  LEFT JOIN signed ON signed.device_id = i.device_id
$$;

-- The directory gains per-account activity, a last-used sort, and bucket and
-- recency filters. The old five-argument signature is replaced so PostgREST
-- never has two candidates for the same call.
DROP FUNCTION public.admin_list_users(text, text, integer, integer, timestamptz);

CREATE FUNCTION public.admin_list_users(
  p_search text DEFAULT NULL,
  p_sort text DEFAULT 'last_sync',
  p_limit integer DEFAULT 50,
  p_offset integer DEFAULT 0,
  p_now timestamptz DEFAULT statement_timestamp(),
  p_bucket text DEFAULT NULL,
  p_recency text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  pattern text;
  today_start timestamptz;
  result jsonb;
BEGIN
  IF p_sort IS NULL OR p_sort NOT IN ('last_used', 'last_sync', 'created', 'last_sign_in', 'email') THEN
    RAISE EXCEPTION 'Invalid user sort' USING ERRCODE = '22023';
  END IF;
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 200 THEN
    RAISE EXCEPTION 'Invalid user page size' USING ERRCODE = '22023';
  END IF;
  IF p_offset IS NULL OR p_offset < 0 OR p_offset > 100000 THEN
    RAISE EXCEPTION 'Invalid user offset' USING ERRCODE = '22023';
  END IF;
  IF p_search IS NOT NULL AND pg_catalog.char_length(p_search) > 254 THEN
    RAISE EXCEPTION 'Invalid user search' USING ERRCODE = '22023';
  END IF;
  IF p_now IS NULL OR NOT isfinite(p_now) THEN
    RAISE EXCEPTION 'Invalid user anchor' USING ERRCODE = '22023';
  END IF;
  IF p_bucket IS NOT NULL AND p_bucket NOT IN ('paying', 'grace', 'trial', 'promo', 'free') THEN
    RAISE EXCEPTION 'Invalid user bucket' USING ERRCODE = '22023';
  END IF;
  IF p_recency IS NOT NULL AND p_recency NOT IN ('today', '7d', '30d', 'dormant', 'never') THEN
    RAISE EXCEPTION 'Invalid user recency' USING ERRCODE = '22023';
  END IF;

  IF p_search IS NOT NULL AND pg_catalog.btrim(p_search) <> '' THEN
    pattern := '%' || pg_catalog.replace(pg_catalog.replace(pg_catalog.replace(
      pg_catalog.lower(pg_catalog.btrim(p_search)), '\', '\\'), '%', '\%'), '_', '\_') || '%';
  END IF;
  today_start := ((p_now AT TIME ZONE 'UTC')::date)::timestamp AT TIME ZONE 'UTC';

  WITH searched AS MATERIALIZED (
    SELECT u.id, u.email::text AS email, u.created_at, u.last_sign_in_at,
      p.last_sync_at, COALESCE(p.device_count, 0) AS device_count,
      public.admin_subscription_bucket(s, p_now) AS bucket
    FROM auth.users u
    LEFT JOIN public.user_sync_profiles p ON p.id = u.id
    LEFT JOIN public.user_subscriptions s ON s.user_id = u.id
    WHERE pattern IS NULL OR pg_catalog.lower(u.email::text) LIKE pattern ESCAPE '\'
  ),
  links AS MATERIALIZED (
    SELECT DISTINCT ud.user_id, ud.device_id
    FROM public.user_devices ud
    WHERE ud.user_id IN (SELECT searched.id FROM searched) AND ud.device_id IS NOT NULL
  ),
  device_activity AS MATERIALIZED (
    SELECT * FROM public.admin_device_activity(
      ARRAY(SELECT DISTINCT links.device_id FROM links), p_now)
  ),
  account_activity AS (
    SELECT l.user_id,
      max(a.last_used_at) AS last_used_at,
      sum(a.sessions_7d) AS sessions_7d, sum(a.seconds_7d) AS seconds_7d,
      sum(a.sessions_30d) AS sessions_30d, sum(a.seconds_30d) AS seconds_30d,
      count(*) AS linked_devices
    FROM links l
    JOIN device_activity a ON a.device_id = l.device_id
    GROUP BY l.user_id
  ),
  matched AS MATERIALIZED (
    SELECT s.*, a.last_used_at,
      COALESCE(a.sessions_7d, 0) AS sessions_7d, COALESCE(a.seconds_7d, 0) AS seconds_7d,
      COALESCE(a.sessions_30d, 0) AS sessions_30d, COALESCE(a.seconds_30d, 0) AS seconds_30d,
      COALESCE(a.linked_devices, 0) AS linked_devices,
      public.admin_activity_recency(a.last_used_at, p_now) AS recency
    FROM searched s
    LEFT JOIN account_activity a ON a.user_id = s.id
    WHERE (p_bucket IS NULL OR s.bucket = p_bucket)
      AND (p_recency IS NULL
        OR (p_recency = 'today' AND a.last_used_at >= today_start)
        OR (p_recency = '7d' AND a.last_used_at >= today_start - interval '6 days')
        OR (p_recency = '30d' AND a.last_used_at >= today_start - interval '29 days')
        OR (p_recency = 'dormant' AND a.last_used_at < today_start - interval '29 days')
        OR (p_recency = 'never' AND a.last_used_at IS NULL))
  ),
  page AS MATERIALIZED (
    SELECT ranked.* FROM (
      SELECT matched.*, row_number() OVER (ORDER BY
        CASE WHEN p_sort = 'last_used' THEN matched.last_used_at END DESC NULLS LAST,
        CASE WHEN p_sort = 'last_sync' THEN matched.last_sync_at END DESC NULLS LAST,
        CASE WHEN p_sort = 'created' THEN matched.created_at END DESC NULLS LAST,
        CASE WHEN p_sort = 'last_sign_in' THEN matched.last_sign_in_at END DESC NULLS LAST,
        CASE WHEN p_sort = 'email' THEN matched.email END ASC,
        matched.id
      ) AS position
      FROM matched
    ) ranked
    WHERE ranked.position > p_offset AND ranked.position <= p_offset + p_limit
  ),
  conversations AS (
    SELECT c.user_id, count(*) AS n FROM public.sync_conversations c
    WHERE NOT c.is_deleted AND c.user_id IN (SELECT id FROM page) GROUP BY c.user_id
  ),
  messages AS (
    SELECT s.user_id, count(*) AS n FROM public.sync_messages s
    WHERE NOT s.is_deleted AND s.user_id IN (SELECT id FROM page) GROUP BY s.user_id
  ),
  attachments AS (
    SELECT a.user_id, count(*) AS n, COALESCE(sum(a.file_size), 0) AS bytes
    FROM public.sync_attachments a
    WHERE NOT a.is_deleted AND a.user_id IN (SELECT id FROM page) GROUP BY a.user_id
  )
  SELECT jsonb_build_object(
    'total', (SELECT count(*) FROM matched),
    'rows', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'user_id', p.id,
        'email', p.email,
        'account_created_at', p.created_at,
        'last_sign_in_at', p.last_sign_in_at,
        'last_sync_at', p.last_sync_at,
        'device_count', p.device_count,
        'conversation_count', COALESCE(c.n, 0),
        'message_count', COALESCE(m.n, 0),
        'attachment_count', COALESCE(a.n, 0),
        'storage_bytes', COALESCE(a.bytes, 0),
        'bucket', p.bucket,
        'last_used_at', p.last_used_at,
        'recency', p.recency,
        'linked_devices', p.linked_devices,
        'sessions_7d', p.sessions_7d,
        'minutes_7d', round(p.seconds_7d / 60.0)::bigint,
        'sessions_30d', p.sessions_30d,
        'minutes_30d', round(p.seconds_30d / 60.0)::bigint
      ) ORDER BY p.position), '[]'::jsonb)
      FROM page p
      LEFT JOIN conversations c ON c.user_id = p.id
      LEFT JOIN messages m ON m.user_id = p.id
      LEFT JOIN attachments a ON a.user_id = p.id
    )
  ) INTO result;

  RETURN result;
END;
$$;

-- Account detail: the same contract, plus account-level activity and per-device
-- last used, 30-day sessions/minutes/messages and the version last seen.
CREATE OR REPLACE FUNCTION public.admin_get_user_detail(
  p_user_id uuid,
  p_cost_days integer DEFAULT 90,
  p_now timestamptz DEFAULT statement_timestamp()
) RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  cost_start timestamptz;
  cost_end timestamptz;
  result jsonb;
BEGIN
  IF p_user_id IS NULL THEN
    RAISE EXCEPTION 'Invalid user id' USING ERRCODE = '22023';
  END IF;
  IF p_cost_days IS NULL OR p_cost_days < 1 OR p_cost_days > 365 THEN
    RAISE EXCEPTION 'Invalid cost window' USING ERRCODE = '22023';
  END IF;
  IF p_now IS NULL OR NOT isfinite(p_now) THEN
    RAISE EXCEPTION 'Invalid user anchor' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM auth.users u WHERE u.id = p_user_id) THEN
    RETURN NULL;
  END IF;

  cost_start := (((p_now AT TIME ZONE 'UTC')::date - (p_cost_days - 1))::timestamp) AT TIME ZONE 'UTC';
  cost_end := (((p_now AT TIME ZONE 'UTC')::date + 1)::timestamp) AT TIME ZONE 'UTC';

  WITH devices AS MATERIALIZED (
    SELECT * FROM public.user_devices ud WHERE ud.user_id = p_user_id
    ORDER BY ud.last_active_at DESC NULLS LAST, ud.device_id LIMIT 50
  ),
  activity AS MATERIALIZED (
    SELECT * FROM public.admin_device_activity(
      ARRAY(SELECT DISTINCT d.device_id FROM devices d WHERE d.device_id IS NOT NULL), p_now)
  ),
  totals AS (
    SELECT max(a.last_used_at) AS last_used_at,
      COALESCE(sum(a.sessions_7d), 0) AS sessions_7d, COALESCE(sum(a.seconds_7d), 0) AS seconds_7d,
      COALESCE(sum(a.sessions_30d), 0) AS sessions_30d, COALESCE(sum(a.seconds_30d), 0) AS seconds_30d,
      COALESCE(sum(a.messages_30d), 0) AS messages_30d
    FROM activity a
  )
  SELECT jsonb_build_object(
    'user', (
      SELECT jsonb_build_object(
        'user_id', u.id,
        'email', u.email::text,
        'account_created_at', u.created_at,
        'last_sign_in_at', u.last_sign_in_at,
        'last_sync_at', p.last_sync_at,
        'sync_enabled_at', p.created_at,
        'device_count', COALESCE(p.device_count, 0),
        'failed_decryption_attempts', COALESCE(p.failed_decryption_attempts, 0)
      )
      FROM auth.users u
      LEFT JOIN public.user_sync_profiles p ON p.id = u.id
      WHERE u.id = p_user_id
    ),
    'activity', (
      SELECT jsonb_build_object(
        'last_used_at', t.last_used_at,
        'recency', public.admin_activity_recency(t.last_used_at, p_now),
        'sessions_7d', t.sessions_7d,
        'minutes_7d', round(t.seconds_7d / 60.0)::bigint,
        'sessions_30d', t.sessions_30d,
        'minutes_30d', round(t.seconds_30d / 60.0)::bigint,
        'messages_30d', t.messages_30d
      )
      FROM totals t
    ),
    'counts', jsonb_build_object(
      'conversations', (SELECT count(*) FROM public.sync_conversations c
        WHERE c.user_id = p_user_id AND NOT c.is_deleted),
      'messages', (SELECT count(*) FROM public.sync_messages m
        WHERE m.user_id = p_user_id AND NOT m.is_deleted),
      'attachments', (SELECT count(*) FROM public.sync_attachments a
        WHERE a.user_id = p_user_id AND NOT a.is_deleted),
      'storage_bytes', (SELECT COALESCE(sum(a.file_size), 0) FROM public.sync_attachments a
        WHERE a.user_id = p_user_id AND NOT a.is_deleted),
      'agent_runs', (SELECT count(*) FROM public.sync_agent_runs r
        WHERE r.user_id = p_user_id AND NOT r.is_deleted),
      'support_submissions', (SELECT count(*) FROM public.developer_contacts d
        WHERE d.user_id = p_user_id)
    ),
    'subscription', (
      SELECT jsonb_build_object(
        'bucket', public.admin_subscription_bucket(s, p_now),
        'plan_id', s.plan_id,
        'status', s.status,
        'is_pro', COALESCE(s.is_pro, false),
        'store', COALESCE(s.current_store, s.original_purchase_platform),
        'environment', s.revenuecat_environment,
        'auto_renew_enabled', s.auto_renew_enabled,
        'started_at', s.subscription_started_at,
        'expires_at', s.subscription_expires_at,
        'trial_started_at', s.trial_started_at,
        'trial_expires_at', s.trial_expires_at,
        'has_promo_access', COALESCE(s.has_promo_access, false),
        'promo_reason', s.promo_access_reason,
        'promo_expires_at', s.promo_access_expires_at,
        'promo_granted_at', s.promo_granted_at,
        'updated_at', s.updated_at
      )
      FROM (SELECT 1) one
      LEFT JOIN public.user_subscriptions s ON s.user_id = p_user_id
    ),
    'devices', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'device_id', d.device_id,
        'device_name', d.device_name,
        'platform', d.platform,
        'app_version', d.app_version,
        'is_active', d.is_active,
        'first_registered_at', d.first_registered_at,
        'last_active_at', d.last_active_at,
        'last_used_at', a.last_used_at,
        'last_seen_version', a.last_seen_version,
        'sessions_30d', COALESCE(a.sessions_30d, 0),
        'minutes_30d', round(COALESCE(a.seconds_30d, 0) / 60.0)::bigint,
        'messages_30d', COALESCE(a.messages_30d, 0),
        'active_days_30d', COALESCE(a.active_days_30d, 0)
      ) ORDER BY COALESCE(a.last_used_at, d.last_active_at) DESC NULLS LAST, d.device_id), '[]'::jsonb)
      FROM devices d
      LEFT JOIN activity a ON a.device_id = d.device_id
    ),
    'free_tier', (
      SELECT jsonb_build_object(
        'devices', count(f.device_id),
        'messages_used', COALESCE(sum(f.messages_used), 0),
        'total_cost_usd', COALESCE(sum(f.total_cost_usd), 0),
        'exhausted_devices', count(*) FILTER (WHERE f.is_exhausted),
        'last_used_at', max(f.last_used_at)
      )
      FROM public.free_tier_usage f
      WHERE f.device_id IN (
        SELECT ud.device_id FROM public.user_devices ud WHERE ud.user_id = p_user_id
      )
    ),
    'costs', (
      SELECT jsonb_build_object(
        'window_days', p_cost_days,
        'events', count(*),
        'cost', COALESCE(sum(e.cost), 0),
        'search_cost', COALESCE(sum(e.search_cost), 0),
        'prompt_tokens', COALESCE(sum(e.prompt_tokens), 0),
        'completion_tokens', COALESCE(sum(e.completion_tokens), 0)
      )
      FROM public.sync_cost_events e
      WHERE e.user_id = p_user_id
        AND e.event_created_at >= cost_start AND e.event_created_at < cost_end
    ),
    'deletion', (
      SELECT jsonb_build_object(
        'receipt', (
          SELECT jsonb_build_object(
            'status', r.status,
            'attempt_count', r.attempt_count,
            'last_error_code', r.last_error_code,
            'created_at', r.created_at,
            'updated_at', r.updated_at,
            'completed_at', r.completed_at
          )
          FROM public.account_deletion_receipts r
          WHERE r.user_id = p_user_id
          ORDER BY r.created_at DESC LIMIT 1
        ),
        'tombstoned', EXISTS (
          SELECT 1 FROM public.account_deletion_tombstones t WHERE t.user_id = p_user_id
        )
      )
    )
  ) INTO result;

  RETURN result;
END;
$$;

-- All-devices page: same keyset contract; "last active" now uses the shared
-- last-used definition, and each device carries 30-day sessions/minutes and
-- whether it is signed in. Lookups are grouped over the page, not per row.
CREATE OR REPLACE FUNCTION public.admin_get_device_users(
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
  ),
  dau AS (
    SELECT d.device_id,
      min(d.active_date) AS first_seen,
      sum(COALESCE(d.session_count, 0)::bigint) AS total_sessions,
      sum(COALESCE(d.messages_sent, 0)::bigint) AS total_messages,
      sum(COALESCE(d.total_duration_seconds, 0)::bigint) AS total_duration_seconds,
      count(*) AS active_days,
      (array_agg(d.app_version ORDER BY
        COALESCE(d.updated_at, d.active_date::timestamp AT TIME ZONE 'UTC') DESC, d.id ASC))[1] AS latest_version
    FROM public.daily_active_users d
    JOIN page p ON p.device_id = d.device_id
    GROUP BY d.device_id
  ),
  activity AS MATERIALIZED (
    SELECT * FROM public.admin_device_activity(ARRAY(SELECT page.device_id FROM page), statement_timestamp())
  ),
  milestones AS (
    SELECT m.device_id,
      (array_agg(m.reached_at ORDER BY m.reached_at, m.id) FILTER (WHERE m.milestone = 'install'))[1] AS install_at,
      (array_agg(m.app_version ORDER BY m.reached_at, m.id) FILTER (WHERE m.milestone = 'install'))[1] AS install_version,
      (array_agg(m.reached_at ORDER BY m.reached_at, m.id))[1] AS earliest_at,
      (array_agg(m.app_version ORDER BY m.reached_at, m.id))[1] AS earliest_version,
      (array_agg(m.platform ORDER BY m.reached_at, m.id)
        FILTER (WHERE m.platform IS NOT NULL AND m.platform <> 'unknown'))[1] AS platform
    FROM public.user_milestones m
    JOIN page p ON p.device_id = m.device_id
    GROUP BY m.device_id
  ),
  signed AS (
    SELECT DISTINCT ud.device_id FROM public.user_devices ud
    JOIN page p ON p.device_id = ud.device_id
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'device_id', d.device_id,
    'last_active', COALESCE(to_jsonb(a.last_used_at), to_jsonb(d.first_seen)),
    'first_seen', d.first_seen,
    'total_sessions', d.total_sessions,
    'total_messages', d.total_messages,
    'total_duration_seconds', d.total_duration_seconds,
    'active_days', d.active_days,
    'latest_version', COALESCE(d.latest_version, 'unknown'),
    'platform', COALESCE(m.platform, 'unknown'),
    'installed_at', COALESCE(to_jsonb(m.install_at), to_jsonb(m.earliest_at), to_jsonb(d.first_seen)),
    'install_version', COALESCE(m.install_version, m.earliest_version, 'unknown'),
    'sessions_30d', COALESCE(a.sessions_30d, 0),
    'minutes_30d', round(COALESCE(a.seconds_30d, 0) / 60.0)::bigint,
    'signed_in', s.device_id IS NOT NULL
  ) ORDER BY d.device_id COLLATE "C"), '[]'::jsonb)
  INTO result
  FROM dau d
  LEFT JOIN activity a ON a.device_id = d.device_id
  LEFT JOIN milestones m ON m.device_id = d.device_id
  LEFT JOIN signed s ON s.device_id = d.device_id;

  RETURN result;
END;
$$;

-- Support reasons across every submission in the window (not one page), with
-- the same exact-match platform/version filters as the list. Bounded to the
-- 50 most frequent reasons.
CREATE FUNCTION public.admin_get_support_reasons(
  p_days integer DEFAULT 7,
  p_platform text DEFAULT NULL,
  p_version text DEFAULT NULL,
  p_now timestamptz DEFAULT statement_timestamp()
) RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  window_start timestamptz;
  window_end timestamptz;
  result jsonb;
BEGIN
  IF p_days IS NULL OR p_days < 1 OR p_days > 365 THEN
    RAISE EXCEPTION 'Invalid support window' USING ERRCODE = '22023';
  END IF;
  IF p_now IS NULL OR NOT isfinite(p_now) THEN
    RAISE EXCEPTION 'Invalid support anchor' USING ERRCODE = '22023';
  END IF;
  IF (p_platform IS NOT NULL AND pg_catalog.char_length(p_platform) > 64)
    OR (p_version IS NOT NULL AND pg_catalog.char_length(p_version) > 64) THEN
    RAISE EXCEPTION 'Invalid support filter' USING ERRCODE = '22023';
  END IF;

  window_start := (((p_now AT TIME ZONE 'UTC')::date - (p_days - 1))::timestamp) AT TIME ZONE 'UTC';
  window_end := (((p_now AT TIME ZONE 'UTC')::date + 1)::timestamp) AT TIME ZONE 'UTC';

  WITH matched AS (
    SELECT COALESCE(NULLIF(pg_catalog.btrim(c.reason), ''), 'unspecified') AS reason
    FROM public.developer_contacts c
    WHERE c.created_at >= window_start AND c.created_at < window_end
      AND (p_platform IS NULL OR c.platform = p_platform)
      AND (p_version IS NULL OR c.app_version = p_version)
  ),
  grouped AS (
    SELECT reason, count(*) AS n FROM matched GROUP BY reason
    ORDER BY n DESC, reason LIMIT 50
  )
  SELECT jsonb_build_object(
    'total', (SELECT count(*) FROM matched),
    'reasons', COALESCE((SELECT jsonb_agg(jsonb_build_object('key', g.reason, 'count', g.n)
      ORDER BY g.n DESC, g.reason) FROM grouped g), '[]'::jsonb)
  ) INTO result;

  RETURN result;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_activity_recency(timestamptz, timestamptz) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_activity_recency(timestamptz, timestamptz) FROM anon;
REVOKE ALL ON FUNCTION public.admin_activity_recency(timestamptz, timestamptz) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.admin_activity_recency(timestamptz, timestamptz) TO service_role;

REVOKE ALL ON FUNCTION public.admin_device_activity(text[], timestamptz) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_device_activity(text[], timestamptz) FROM anon;
REVOKE ALL ON FUNCTION public.admin_device_activity(text[], timestamptz) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.admin_device_activity(text[], timestamptz) TO service_role;

REVOKE ALL ON FUNCTION public.admin_list_users(text, text, integer, integer, timestamptz, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_list_users(text, text, integer, integer, timestamptz, text, text) FROM anon;
REVOKE ALL ON FUNCTION public.admin_list_users(text, text, integer, integer, timestamptz, text, text) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.admin_list_users(text, text, integer, integer, timestamptz, text, text) TO service_role;

REVOKE ALL ON FUNCTION public.admin_get_user_detail(uuid, integer, timestamptz) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_get_user_detail(uuid, integer, timestamptz) FROM anon;
REVOKE ALL ON FUNCTION public.admin_get_user_detail(uuid, integer, timestamptz) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_user_detail(uuid, integer, timestamptz) TO service_role;

REVOKE ALL ON FUNCTION public.admin_get_device_users(text, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_get_device_users(text, integer) FROM anon;
REVOKE ALL ON FUNCTION public.admin_get_device_users(text, integer) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_device_users(text, integer) TO service_role;

REVOKE ALL ON FUNCTION public.admin_get_support_reasons(integer, text, text, timestamptz) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_get_support_reasons(integer, text, text, timestamptz) FROM anon;
REVOKE ALL ON FUNCTION public.admin_get_support_reasons(integer, text, text, timestamptz) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_support_reasons(integer, text, text, timestamptz) TO service_role;

COMMENT ON FUNCTION public.admin_activity_recency(timestamptz, timestamptz) IS
  'Admin helper. Service role only. today / week / month / dormant / never for a last-used instant.';
COMMENT ON FUNCTION public.admin_device_activity(text[], timestamptz) IS
  'Admin helper. Service role only. Last used (daily_active_users.updated_at or user_devices.last_active_at) and 7/30-day activity per device.';
COMMENT ON FUNCTION public.admin_list_users(text, text, integer, integer, timestamptz, text, text) IS
  'Read-only admin directory. Service role only. One bounded page of auth users with a total, activity, and bucket/recency filters.';
COMMENT ON FUNCTION public.admin_get_user_detail(uuid, integer, timestamptz) IS
  'Read-only admin detail for one account, with per-device activity. Service role only. NULL when the account does not exist.';
COMMENT ON FUNCTION public.admin_get_device_users(text, integer) IS
  'Read-only device aggregates with last used and 30-day activity. Service role only. At most 1000 devices per keyset page.';
COMMENT ON FUNCTION public.admin_get_support_reasons(integer, text, text, timestamptz) IS
  'Read-only support reason counts over a UTC-day window. Service role only. At most 50 reasons.';

COMMIT;
