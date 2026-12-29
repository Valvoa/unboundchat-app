-- SPDX-License-Identifier: MIT
-- Anonymous version strings must not abort the hourly checker. Notification
-- receipts are private, server-timed and bounded without changing the RPC
-- signature or its atomic 30-day replay contract. No table/index changes.
BEGIN;
SET LOCAL lock_timeout = '5s';

CREATE OR REPLACE FUNCTION public.check_app_logs_error_rate_anomaly()
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  -- A version needs this many active devices before its rate means anything;
  -- below it, one unlucky device dominates the ratio.
  min_active_devices CONSTANT INTEGER := 25;
  min_error_events CONSTANT INTEGER := 10;
  min_error_devices CONSTANT INTEGER := 3;
  error_devices BIGINT;
  -- Trip when the newest version is this many times worse than the median of
  -- the versions it is replacing, and is above an absolute floor. Both
  -- conditions are required: a jump from 0.2 to 1.0 errors per 1,000 devices
  -- is a 5x change and still nothing.
  ratio_threshold CONSTANT NUMERIC := 3.0;
  absolute_floor CONSTANT NUMERIC := 50.0;
  newest RECORD;
  baseline NUMERIC;
  tripped BOOLEAN := FALSE;
  verdict JSONB;
  ingest JSONB;
  comparable_versions TEXT[];
  invalid_versions BIGINT;
BEGIN
  -- Anonymous versions are untrusted. CASE guards the numeric conversion;
  -- NUMERIC holds every digit of the bounded input without INT overflow.
  -- Keep numeric-prefix ordering and +build/-prerelease client formats,
  -- but reject malformed suffixes as well as malformed/overflowing numbers.
  WITH parsed AS MATERIALIZED (
    SELECT app_version,
      CASE WHEN pg_catalog.length(app_version) BETWEEN 1 AND 64
        AND app_version ~ '^[0-9]+(\.[0-9]+)*(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?(\+[0-9]+)?$'
      THEN pg_catalog.string_to_array(
        pg_catalog.regexp_replace(app_version, '[^0-9.].*$', ''), '.'
      )::NUMERIC[] END AS parts
    FROM public.app_logs_error_rate_by_version
    WHERE active_devices >= min_active_devices
  ), classified AS (
    SELECT app_version, parts, COALESCE(
      0 <= ALL(parts) AND 2147483647 >= ALL(parts), FALSE
    ) AS valid
    FROM parsed
  )
  SELECT pg_catalog.array_agg(app_version ORDER BY parts DESC, app_version DESC)
      FILTER (WHERE valid),
    pg_catalog.count(*) FILTER (WHERE NOT valid)
  INTO comparable_versions, invalid_versions
  FROM classified;

  SELECT app_version, error_count, active_devices, errors_per_1000_active_devices
  INTO newest
  FROM public.app_logs_error_rate_by_version
  WHERE app_version = comparable_versions[1]
  LIMIT 1;

  IF newest IS NULL THEN
    verdict := pg_catalog.jsonb_build_object(
      'state', 'insufficient_data',
      'checked_at', pg_catalog.statement_timestamp()
    );
  ELSE
    SELECT pg_catalog.percentile_cont(0.5) WITHIN GROUP (
             ORDER BY errors_per_1000_active_devices
           )
    INTO baseline
    FROM public.app_logs_error_rate_by_version
    WHERE active_devices >= min_active_devices
      AND app_version <> newest.app_version
      AND app_version = ANY(comparable_versions);

    -- Match the view's population and rolling window exactly. Repeated
    -- failures from one installation are not evidence of a bad release.
    SELECT pg_catalog.count(DISTINCT device_id)
    INTO error_devices
    FROM public.app_logs
    WHERE app_version = newest.app_version
      AND created_at >= pg_catalog.statement_timestamp() - INTERVAL '30 days'
      AND device_id IS NOT NULL
      AND device_id <> ''
      AND level IN ('error', 'fatal');

    tripped := newest.error_count >= min_error_events
      AND error_devices >= min_error_devices
      AND baseline IS NOT NULL
      AND baseline > 0
      AND newest.errors_per_1000_active_devices >= absolute_floor
      AND newest.errors_per_1000_active_devices >= baseline * ratio_threshold;

    verdict := pg_catalog.jsonb_build_object(
      'state', CASE WHEN tripped THEN 'anomalous' ELSE 'ok' END,
      'app_version', newest.app_version,
      'errors_per_1000_active_devices', newest.errors_per_1000_active_devices,
      'baseline_median', baseline,
      'active_devices', newest.active_devices,
      'error_count', newest.error_count,
      'error_devices', error_devices,
      'checked_at', pg_catalog.statement_timestamp()
    );
  END IF;

  -- Report counts, never the rejected caller-supplied version strings.
  verdict := verdict || pg_catalog.jsonb_build_object(
    'invalid_version_count', invalid_versions
  );
  IF invalid_versions > 0 THEN
    RAISE LOG 'storage.error_rate_versions.degraded invalid_version_count=%',
      invalid_versions;
  END IF;

  INSERT INTO public.telemetry_runtime_state(key, value, updated_at)
  VALUES ('error_rate_anomaly', verdict, pg_catalog.statement_timestamp())
  ON CONFLICT (key) DO UPDATE
    SET value = EXCLUDED.value, updated_at = EXCLUDED.updated_at;

  -- Push edge. The ingest endpoint and its public client key live in
  -- telemetry_runtime_state under 'sentry_ingest', not in this file: a Sentry
  -- DSN is a public client-side key, but a key-shaped literal in a migration
  -- trips the repository's secret scanner, and keeping it in configuration
  -- makes rotation a one-row UPDATE instead of a migration. When the row is
  -- absent the check still records its verdict and simply does not push.
  --
  -- Raising the anomaly as a Sentry event means the alert rules that already
  -- page on production issues carry it, so this check needs no notification
  -- channel of its own. net.http_post is asynchronous: a delivery failure
  -- lands in net._http_response and can never fail the cron job or hold a
  -- transaction open.
  IF tripped THEN
    SELECT value INTO ingest
    FROM public.telemetry_runtime_state
    WHERE key = 'sentry_ingest';

    IF ingest IS NOT NULL
        AND ingest ? 'store_url'
        AND ingest ? 'client_key' THEN
      PERFORM net.http_post(
        url := ingest ->> 'store_url',
        headers := pg_catalog.jsonb_build_object(
          'Content-Type', 'application/json',
          'X-Sentry-Auth',
          'Sentry sentry_version=7, sentry_client=supabase-pg-cron/1.0, '
          || 'sentry_key=' || (ingest ->> 'client_key')
        ),
        body := pg_catalog.jsonb_build_object(
          'platform', 'other',
          'level', 'error',
          'environment', 'production',
          'logger', 'supabase.telemetry',
          'message', 'storage.error_rate_anomaly.degraded',
          'fingerprint', pg_catalog.jsonb_build_array(
            'storage.error_rate_anomaly.degraded',
            verdict ->> 'app_version'
          ),
          'tags', pg_catalog.jsonb_build_object(
            'source', 'supabase_anomaly',
            'app_version', verdict ->> 'app_version'
          ),
          'extra', verdict
        ),
        timeout_milliseconds := 3000
      );
    END IF;
  END IF;

  RETURN verdict;
END;
$$;

-- Existing clients may not allocate or erase replay evidence directly.
REVOKE ALL ON TABLE public.sync_version_increment_ledger
  FROM PUBLIC, anon, authenticated, service_role;

-- Keep historical replay evidence, including over-cap accounts, until expiry.
-- Caller-forged future/infinite timestamps must not make it immortal. Existing
-- over-cap accounts can replay but cannot allocate until their receipts expire.
UPDATE public.sync_version_increment_ledger
SET applied_at = pg_catalog.statement_timestamp()
WHERE NOT pg_catalog.isfinite(applied_at)
   OR applied_at > pg_catalog.statement_timestamp();
DELETE FROM public.sync_version_increment_ledger
WHERE applied_at < pg_catalog.statement_timestamp() - INTERVAL '30 days';

CREATE OR REPLACE FUNCTION public.increment_sync_version(
  p_user_id UUID,
  p_request_id UUID DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_user_id UUID := auth.uid();
  receipt_owner UUID;
  receipt_count INTEGER;
  inserted_count INTEGER;
  authority_time TIMESTAMPTZ;
BEGIN
  IF current_user_id IS NULL OR p_user_id IS DISTINCT FROM current_user_id THEN
    RAISE EXCEPTION 'Cannot increment another user''s sync version'
      USING ERRCODE = '42501';
  END IF;

  -- Share the account's existing admission with reset/wipe writers. NOWAIT
  -- avoids the profile/binding lock-order cycle documented in owner admission.
  PERFORM private.try_sync_owner_admission(ARRAY[current_user_id]);
  PERFORM 1 FROM public.user_sync_profiles
  WHERE id = current_user_id FOR NO KEY UPDATE NOWAIT;
  IF NOT FOUND THEN
    RETURN;
  END IF;
  authority_time := pg_catalog.clock_timestamp();

  -- SECURITY DEFINER owns the private ledger, so explicitly preserve both
  -- SELECT and UPDATE profile RLS gates before allocating or updating anything.
  IF NOT COALESCE(public.is_sync_read_format_compatible(current_user_id), FALSE)
     OR NOT COALESCE(public.can_user_sync(current_user_id), FALSE)
     OR NOT COALESCE(public.is_current_sync_session_generation(current_user_id), FALSE) THEN
    RETURN;
  END IF;

  IF p_request_id IS NOT NULL THEN
    DELETE FROM public.sync_version_increment_ledger
    WHERE user_id = current_user_id
      AND applied_at < authority_time - INTERVAL '30 days';

    SELECT user_id INTO receipt_owner
    FROM public.sync_version_increment_ledger WHERE request_id = p_request_id;
    IF FOUND THEN
      -- Global UUID uniqueness remains the legacy replay contract.
      RETURN;
    END IF;

    SELECT pg_catalog.count(*) INTO receipt_count FROM (
      SELECT 1 FROM public.sync_version_increment_ledger
      WHERE user_id = current_user_id LIMIT 4096
    ) AS bounded_receipts;
    IF receipt_count >= 4096 THEN
      RAISE EXCEPTION 'sync_notification_capacity' USING ERRCODE = 'PT429';
    END IF;

    INSERT INTO public.sync_version_increment_ledger(request_id, user_id, applied_at)
    VALUES (p_request_id, current_user_id, authority_time)
    ON CONFLICT (request_id) DO NOTHING;
    GET DIAGNOSTICS inserted_count = ROW_COUNT;
    IF inserted_count = 0 THEN
      RETURN;
    END IF;
  END IF;

  UPDATE public.user_sync_profiles
  SET sync_version = sync_version + 1,
      updated_at = pg_catalog.now()
  WHERE id = current_user_id;
END;
$$;
REVOKE ALL ON FUNCTION public.increment_sync_version(UUID, UUID)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.increment_sync_version(UUID, UUID)
  TO authenticated;

-- Idle and lapsed accounts must expire without calling the increment RPC.
SELECT cron.unschedule('unboundchat-sync-notification-expiry-v1')
WHERE EXISTS (SELECT 1 FROM cron.job
  WHERE jobname = 'unboundchat-sync-notification-expiry-v1');
SELECT cron.schedule(
  'unboundchat-sync-notification-expiry-v1', '29 * * * *',
  $expiry$
    DO $cleanup$
    DECLARE removed BIGINT;
    BEGIN
      DELETE FROM public.sync_version_increment_ledger
      WHERE applied_at < pg_catalog.statement_timestamp() - INTERVAL '30 days';
      GET DIAGNOSTICS removed = ROW_COUNT;
      RAISE LOG 'sync.notification_expiry.observed removed=%', removed;
    END;
    $cleanup$;
  $expiry$
);

NOTIFY pgrst, 'reload schema';
COMMIT;
