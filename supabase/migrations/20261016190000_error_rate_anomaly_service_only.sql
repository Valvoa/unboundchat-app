-- SPDX-License-Identifier: MIT
-- The hourly anomaly check is cron-only. REVOKE ... FROM PUBLIC in
-- 20260802150000 and 20261015210008 left Supabase's explicit default grants to
-- anon and authenticated in place, so any client could call it through
-- PostgREST, read per-version error rates and, while a release is anomalous,
-- push one Sentry event per call.

BEGIN;

REVOKE ALL ON FUNCTION public.check_app_logs_error_rate_anomaly()
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.check_app_logs_error_rate_anomaly()
  TO service_role;

COMMIT;
