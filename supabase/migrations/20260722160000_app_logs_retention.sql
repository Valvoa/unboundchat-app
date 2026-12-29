-- SPDX-License-Identifier: MIT
-- Keep anonymous diagnostics within the documented 30-day window.
-- Supabase Cron is backed by pg_cron; a stable job name makes this migration
-- idempotent because scheduling the same name updates the existing job.

CREATE EXTENSION IF NOT EXISTS pg_cron;

CREATE INDEX IF NOT EXISTS idx_app_logs_created_at
  ON public.app_logs(created_at DESC);

SELECT cron.schedule(
  'unboundchat-app-logs-retention-v1',
  '17 3 * * *',
  $retention$
    DELETE FROM public.app_logs
    WHERE created_at < pg_catalog.now() - INTERVAL '30 days';
  $retention$
);
