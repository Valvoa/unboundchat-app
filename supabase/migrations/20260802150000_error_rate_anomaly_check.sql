-- SPDX-License-Identifier: MIT
-- Per-version error-rate anomaly check.
--
-- Discovery of a bad release has been 100% pull-based: nothing anywhere
-- notices that a version is failing until a human opens a dashboard. This
-- adds the missing push edge without adding infrastructure. The check runs
-- beside the existing retention job on pg_cron, and when it trips it raises
-- a Sentry event through the project's public DSN, so the alert rules that
-- already page on production issues carry it. No secret is involved: a
-- Sentry DSN is a public client-side key by design.
--
-- The verdict is also persisted in telemetry_runtime_state so the admin
-- console can show the current state and so a missed notification is still
-- recoverable after the fact.

BEGIN;

CREATE EXTENSION IF NOT EXISTS pg_net;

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

    tripped := baseline IS NOT NULL
      AND baseline > 0
      AND newest.errors_per_1000_active_devices >= absolute_floor
      AND newest.errors_per_1000_active_devices >= baseline * ratio_threshold;

    verdict := pg_catalog.jsonb_build_object(
      'state', CASE WHEN tripped THEN 'anomalous' ELSE 'ok' END,
      'app_version', newest.app_version,
      'errors_per_1000_active_devices', newest.errors_per_1000_active_devices,
      'baseline_median', baseline,
      'active_devices', newest.active_devices,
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
  'versions it replaces. Requires both a 3x ratio and an absolute floor, so '
  'a proportionally large jump between two tiny numbers does not trip it. '
  'Writes its verdict to telemetry_runtime_state under error_rate_anomaly.';

REVOKE ALL ON FUNCTION public.check_app_logs_error_rate_anomaly() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.check_app_logs_error_rate_anomaly()
  TO service_role;

-- Beside the existing retention job (unboundchat-app-logs-retention-v1, 03:17
-- daily). Hourly: a bad release does its damage in hours, not days, and the
-- check is two aggregate scans over a table that is already capped at 30 days
-- and 150 MB.
SELECT cron.unschedule('unboundchat-error-rate-anomaly-v1')
WHERE EXISTS (
  SELECT 1 FROM cron.job WHERE jobname = 'unboundchat-error-rate-anomaly-v1'
);

SELECT cron.schedule(
  'unboundchat-error-rate-anomaly-v1',
  '43 * * * *',
  $anomaly$
    SELECT public.check_app_logs_error_rate_anomaly();
  $anomaly$
);

COMMIT;
