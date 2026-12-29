-- SPDX-License-Identifier: MIT
-- Add the correlation field accepted by the support Worker, then expose a
-- service-role-only diagnostic view over the existing bounded log history.

BEGIN;

-- reason keeps its NOT NULL. A submission from a client that predates the
-- structured context has no reason to report, but "unknown" is a truthful
-- value and a nullable column is a permanent weakening bought for a
-- transient client-rollout gap; the Worker supplies the fallback instead.
ALTER TABLE public.developer_contacts
  ADD COLUMN IF NOT EXISTS session_id TEXT;

CREATE INDEX IF NOT EXISTS idx_developer_contacts_session
  ON public.developer_contacts(session_id);

CREATE OR REPLACE VIEW public.app_logs_error_rate_by_version
WITH (security_invoker = true)
AS
WITH recent_logs AS MATERIALIZED (
  SELECT app_version, device_id, level
  FROM public.app_logs
  WHERE created_at >= pg_catalog.statement_timestamp() - INTERVAL '30 days'
    AND app_version IS NOT NULL
    AND app_version <> ''
    AND device_id IS NOT NULL
    AND device_id <> ''
)
SELECT
  app_version,
  30::INTEGER AS window_days,
  pg_catalog.statement_timestamp() - INTERVAL '30 days' AS window_start,
  pg_catalog.statement_timestamp() AS window_end,
  pg_catalog.count(*) FILTER (
    WHERE level IN ('error', 'fatal')
  ) AS error_count,
  pg_catalog.count(DISTINCT device_id) AS active_devices,
  pg_catalog.round(
    (
      pg_catalog.count(*) FILTER (WHERE level IN ('error', 'fatal'))
    )::NUMERIC * 1000
      / NULLIF(pg_catalog.count(DISTINCT device_id), 0),
    2
  ) AS errors_per_1000_active_devices
FROM recent_logs
GROUP BY app_version;

COMMENT ON VIEW public.app_logs_error_rate_by_version IS
  'Errors per 1,000 active devices by app version over the last 30 days. '
  'An active device is a distinct non-empty app_logs.device_id with any log '
  'for that app_version inside the same 30-day window; errors are error/fatal '
  'rows in that population and window.';

REVOKE ALL ON TABLE public.app_logs_error_rate_by_version
  FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON TABLE public.app_logs_error_rate_by_version TO service_role;

NOTIFY pgrst, 'reload schema';

COMMIT;
