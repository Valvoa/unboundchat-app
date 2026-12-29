-- SPDX-License-Identifier: MIT
BEGIN;

-- Sync and telemetry health, and read-only views of the operational tables
-- that had no console page. No message content, prompts, notes, capability
-- hashes or lease tokens are returned.
--
-- The telemetry caps below mirror public.admit_app_log
-- (20260922120000_app_logs_direct_insert_admission.sql): 20,000 admitted logs
-- per UTC day globally and 500 per device. A device scope at its cap had later
-- logs dropped that day.
CREATE FUNCTION public.admin_get_ops_health(
  p_days integer DEFAULT 14,
  p_stale_days integer DEFAULT 14,
  p_now timestamptz DEFAULT statement_timestamp()
) RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  global_daily_cap CONSTANT integer := 20000;
  device_daily_cap CONSTANT integer := 500;
  today_utc date;
  start_date date;
  stale_before timestamptz;
  budget_text text;
  measured_text text;
  result jsonb;
BEGIN
  IF p_days IS NULL OR p_days < 1 OR p_days > 90 THEN
    RAISE EXCEPTION 'Invalid health window' USING ERRCODE = '22023';
  END IF;
  IF p_stale_days IS NULL OR p_stale_days < 1 OR p_stale_days > 365 THEN
    RAISE EXCEPTION 'Invalid stale days' USING ERRCODE = '22023';
  END IF;
  IF p_now IS NULL OR NOT isfinite(p_now) THEN
    RAISE EXCEPTION 'Invalid health anchor' USING ERRCODE = '22023';
  END IF;

  today_utc := (p_now AT TIME ZONE 'UTC')::date;
  start_date := today_utc - (p_days - 1);
  stale_before := p_now - pg_catalog.make_interval(days => p_stale_days);

  SELECT value #>> '{}' INTO budget_text
  FROM public.telemetry_runtime_state WHERE key = 'app_logs_budget_bytes';
  SELECT value ->> 'app_logs_bytes' INTO measured_text
  FROM public.telemetry_runtime_state WHERE key = 'measured';

  WITH paying AS MATERIALIZED (
    SELECT s.user_id
    FROM public.user_subscriptions s
    WHERE public.admin_subscription_bucket(s, p_now) = 'paying'
  ),
  stale AS MATERIALIZED (
    SELECT p.user_id, pr.last_sync_at
    FROM paying p
    LEFT JOIN public.user_sync_profiles pr ON pr.id = p.user_id
    WHERE pr.last_sync_at IS NULL OR pr.last_sync_at < stale_before
  )
  SELECT jsonb_build_object(
    'as_of', p_now,
    'sync', jsonb_build_object(
      'profiles', (SELECT count(*) FROM public.user_sync_profiles),
      'synced_7d', (SELECT count(*) FROM public.user_sync_profiles
        WHERE last_sync_at > p_now - INTERVAL '7 days'),
      'profiles_with_failed_decryption', (SELECT count(*) FROM public.user_sync_profiles
        WHERE COALESCE(failed_decryption_attempts, 0) > 0),
      'failed_decryption_attempts', (SELECT COALESCE(sum(failed_decryption_attempts), 0)
        FROM public.user_sync_profiles),
      'paying_users', (SELECT count(*) FROM paying),
      'stale_days', p_stale_days,
      'stale_paying_users', (SELECT count(*) FROM stale),
      'stale_rows', (
        SELECT COALESCE(jsonb_agg(jsonb_build_object(
          'user_id', st.user_id,
          'email', (SELECT u.email::text FROM auth.users u WHERE u.id = st.user_id),
          'last_sync_at', st.last_sync_at
        ) ORDER BY st.last_sync_at ASC NULLS FIRST, st.user_id), '[]'::jsonb)
        FROM (SELECT * FROM stale ORDER BY last_sync_at ASC NULLS FIRST, user_id LIMIT 50) st
      )
    ),
    'telemetry', jsonb_build_object(
      'global_daily_cap', global_daily_cap,
      'device_daily_cap', device_daily_cap,
      'app_logs_budget_bytes', CASE WHEN budget_text ~ '^[0-9]+$' THEN budget_text::numeric END,
      'app_logs_measured_bytes', CASE WHEN measured_text ~ '^[0-9]+$' THEN measured_text::numeric END,
      'capacity_guard_active', COALESCE(
        budget_text ~ '^[0-9]+$' AND measured_text ~ '^[0-9]+$'
          AND measured_text::numeric > budget_text::numeric, false),
      'daily', (
        SELECT COALESCE(jsonb_agg(jsonb_build_object(
          'date', d::date,
          'global_admitted', COALESCE((
            SELECT c.count FROM public.telemetry_ingest_counters c
            WHERE c.scope = 'global' AND c.day = d::date), 0),
          'devices_reporting', (
            SELECT count(*) FROM public.telemetry_ingest_counters c
            WHERE c.scope LIKE 'device:%' AND c.day = d::date AND c.count > 0),
          'devices_at_cap', (
            SELECT count(*) FROM public.telemetry_ingest_counters c
            WHERE c.scope LIKE 'device:%' AND c.day = d::date AND c.count >= device_daily_cap)
        ) ORDER BY d), '[]'::jsonb)
        FROM generate_series(start_date, today_utc, INTERVAL '1 day') d
      )
    )
  ) INTO result;

  RETURN result;
END;
$$;

-- One bounded page of an operational table, with a total.
--   ai_content_reports       report metadata (no excerpt, note or image URL)
--   admin_operation_events   this console's own audit trail
--   account_deletions        deletion receipts: state and retry health only
CREATE FUNCTION public.admin_get_ops_records(
  p_kind text,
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
  IF p_kind IS NULL OR p_kind NOT IN (
    'ai_content_reports', 'admin_operation_events', 'account_deletions'
  ) THEN
    RAISE EXCEPTION 'Invalid ops kind' USING ERRCODE = '22023';
  END IF;
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 200 THEN
    RAISE EXCEPTION 'Invalid ops page size' USING ERRCODE = '22023';
  END IF;
  IF p_offset IS NULL OR p_offset < 0 OR p_offset > 100000 THEN
    RAISE EXCEPTION 'Invalid ops offset' USING ERRCODE = '22023';
  END IF;

  CASE p_kind
    WHEN 'ai_content_reports' THEN
      SELECT jsonb_build_object(
        'total', (SELECT count(*) FROM public.ai_content_reports),
        'summary', (
          SELECT COALESCE(jsonb_agg(jsonb_build_object('key', k, 'count', n) ORDER BY n DESC, k), '[]'::jsonb)
          FROM (SELECT COALESCE(reason, 'unknown') AS k, count(*) AS n
                FROM public.ai_content_reports GROUP BY 1) x
        ),
        'rows', (
          SELECT COALESCE(jsonb_agg(jsonb_build_object(
            'id', r.id,
            'created_at', r.created_at,
            'reason', r.reason,
            'provider', r.provider,
            'model_id', r.model_id,
            'message_role', r.message_role,
            'platform', r.platform,
            'app_version', r.app_version,
            'has_note', r.user_note IS NOT NULL AND r.user_note <> '',
            'has_image', r.image_url IS NOT NULL AND r.image_url <> ''
          ) ORDER BY r.created_at DESC, r.id), '[]'::jsonb)
          FROM (
            SELECT * FROM public.ai_content_reports
            ORDER BY created_at DESC, id LIMIT p_limit OFFSET p_offset
          ) r
        )
      ) INTO result;

    WHEN 'admin_operation_events' THEN
      SELECT jsonb_build_object(
        'total', (SELECT count(*) FROM public.admin_operation_events),
        'summary', (
          SELECT COALESCE(jsonb_agg(jsonb_build_object('key', k, 'count', n) ORDER BY n DESC, k), '[]'::jsonb)
          FROM (SELECT action || ':' || stage AS k, count(*) AS n
                FROM public.admin_operation_events GROUP BY 1) x
        ),
        'rows', (
          SELECT COALESCE(jsonb_agg(jsonb_build_object(
            'event_id', e.event_id,
            'operation_id', e.operation_id,
            'created_at', e.created_at,
            'action', e.action,
            'stage', e.stage,
            'error_code', e.error_code,
            'target_user_id', e.target_user_id
          ) ORDER BY e.created_at DESC, e.event_id), '[]'::jsonb)
          FROM (
            SELECT * FROM public.admin_operation_events
            ORDER BY created_at DESC, event_id LIMIT p_limit OFFSET p_offset
          ) e
        )
      ) INTO result;

    WHEN 'account_deletions' THEN
      SELECT jsonb_build_object(
        'total', (SELECT count(*) FROM public.account_deletion_receipts),
        'tombstones', (SELECT count(*) FROM public.account_deletion_tombstones),
        'summary', (
          SELECT COALESCE(jsonb_agg(jsonb_build_object('key', k, 'count', n) ORDER BY n DESC, k), '[]'::jsonb)
          FROM (SELECT COALESCE(status, 'unknown') AS k, count(*) AS n
                FROM public.account_deletion_receipts GROUP BY 1) x
        ),
        'rows', (
          SELECT COALESCE(jsonb_agg(jsonb_build_object(
            'operation_id', r.operation_id,
            'user_id', r.user_id,
            'status', r.status,
            'caller_kind', r.caller_kind,
            'attempt_count', r.attempt_count,
            'last_error_code', r.last_error_code,
            'hermes_policy', r.hermes_policy,
            'hermes_verified', r.hermes_verified,
            'created_at', r.created_at,
            'updated_at', r.updated_at,
            'completed_at', r.completed_at
          ) ORDER BY r.updated_at DESC NULLS LAST, r.created_at DESC, r.operation_id), '[]'::jsonb)
          FROM (
            SELECT * FROM public.account_deletion_receipts
            ORDER BY updated_at DESC NULLS LAST, created_at DESC, operation_id
            LIMIT p_limit OFFSET p_offset
          ) r
        )
      ) INTO result;
  END CASE;

  RETURN result;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_get_ops_health(integer, integer, timestamptz) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_get_ops_health(integer, integer, timestamptz) FROM anon;
REVOKE ALL ON FUNCTION public.admin_get_ops_health(integer, integer, timestamptz) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_ops_health(integer, integer, timestamptz) TO service_role;

REVOKE ALL ON FUNCTION public.admin_get_ops_records(text, integer, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_get_ops_records(text, integer, integer) FROM anon;
REVOKE ALL ON FUNCTION public.admin_get_ops_records(text, integer, integer) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_ops_records(text, integer, integer) TO service_role;

COMMENT ON FUNCTION public.admin_get_ops_health(integer, integer, timestamptz) IS
  'Read-only admin aggregate. Service role only. Sync health, stale paying accounts and telemetry ingest-cap pressure.';
COMMENT ON FUNCTION public.admin_get_ops_records(text, integer, integer) IS
  'Read-only admin page of ai_content_reports, admin_operation_events or account_deletion_receipts. Service role only; no content fields.';

COMMIT;
