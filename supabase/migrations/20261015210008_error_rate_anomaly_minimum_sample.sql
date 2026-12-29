-- SPDX-License-Identifier: MIT
-- Keep low-volume releases visible without paging on one or two failures.
-- Replace the function only; the hourly cron job and grants keep their names.

BEGIN;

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
BEGIN
  SELECT app_version, error_count, active_devices, errors_per_1000_active_devices
  INTO newest
  FROM public.app_logs_error_rate_by_version
  WHERE active_devices >= min_active_devices
  ORDER BY pg_catalog.string_to_array(
             pg_catalog.regexp_replace(app_version, '[^0-9.].*$', ''), '.'
           )::INT[] DESC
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
      AND app_version <> newest.app_version;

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

COMMENT ON FUNCTION public.check_app_logs_error_rate_anomaly() IS
  'Compares the newest app version''s error rate against the median of the '
  'versions it replaces. Requires 25 active devices, 10 error/fatal events '
  'from at least 3 devices, a 3x ratio, and 50 errors per 1,000 devices. '
  'Writes its verdict to telemetry_runtime_state under error_rate_anomaly.';

REVOKE ALL ON FUNCTION public.check_app_logs_error_rate_anomaly() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.check_app_logs_error_rate_anomaly()
  TO service_role;

COMMIT;
