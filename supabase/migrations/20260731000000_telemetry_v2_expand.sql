-- SPDX-License-Identifier: MIT
-- Expand-phase telemetry v2: record_app_log v1 remains live and the direct
-- app_logs INSERT policies remain untouched until the later contraction.
-- Admission deliberately keys on the app_logs relation budget, never total
-- database size; total size is measured only for operational visibility.
-- Daily global and device caps are server-owned constants, not caller inputs.

BEGIN;

ALTER TABLE public.app_logs
  ADD COLUMN IF NOT EXISTS event TEXT,
  ADD COLUMN IF NOT EXISTS error_code TEXT,
  ADD COLUMN IF NOT EXISTS fields JSONB,
  ADD COLUMN IF NOT EXISTS stack_digest TEXT,
  ADD COLUMN IF NOT EXISTS client_row_id UUID;

CREATE UNIQUE INDEX IF NOT EXISTS idx_app_logs_client_row_id_unique
  ON public.app_logs(client_row_id)
  WHERE client_row_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_app_logs_device_id_created_at
  ON public.app_logs(device_id, created_at);

CREATE TABLE IF NOT EXISTS public.telemetry_ingest_counters (
  scope TEXT NOT NULL,
  day DATE NOT NULL,
  count INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (scope, day)
);

ALTER TABLE public.telemetry_ingest_counters ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.telemetry_ingest_counters FROM PUBLIC;

CREATE TABLE IF NOT EXISTS public.telemetry_runtime_state (
  key TEXT PRIMARY KEY,
  value JSONB NOT NULL,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

ALTER TABLE public.telemetry_runtime_state ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.telemetry_runtime_state FROM PUBLIC;

INSERT INTO public.telemetry_runtime_state(key, value)
VALUES
  ('app_logs_budget_bytes', '157286400'::JSONB),
  ('measured', '{}'::JSONB)
ON CONFLICT (key) DO NOTHING;

CREATE OR REPLACE FUNCTION public.record_app_log_v2(
  p_event TEXT,
  p_level TEXT,
  p_error_code TEXT DEFAULT NULL,
  p_fields JSONB DEFAULT NULL,
  p_stack_digest TEXT DEFAULT NULL,
  p_device_id TEXT DEFAULT NULL,
  p_device_model TEXT DEFAULT NULL,
  p_os_version TEXT DEFAULT NULL,
  p_app_version TEXT DEFAULT NULL,
  p_client_row_id UUID DEFAULT NULL
)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  global_daily_cap CONSTANT INTEGER := 20000;
  device_daily_cap CONSTANT INTEGER := 500;
  server_usage_day CONSTANT DATE :=
    (pg_catalog.statement_timestamp() AT TIME ZONE 'UTC')::DATE;
  global_scope CONSTANT TEXT := 'global';
  device_scope TEXT;
  global_count INTEGER;
  device_count INTEGER;
  admitted_count INTEGER;
  app_logs_budget_text TEXT;
  measured_app_logs_text TEXT;
  inserted_id UUID;
BEGIN
  IF p_event IS NULL
      OR p_event !~ '^[a-z]{2,16}\.[a-z][a-z0-9_]{0,63}\.[a-z][a-z0-9_]{0,23}$' THEN
    RAISE EXCEPTION 'Invalid log event' USING ERRCODE = '22023';
  END IF;

  IF p_level IS NULL
      OR p_level NOT IN ('debug', 'info', 'warning', 'error', 'fatal') THEN
    RAISE EXCEPTION 'Invalid log level' USING ERRCODE = '22023';
  END IF;

  IF p_error_code IS NOT NULL
      AND p_error_code !~ '^[a-z][a-z0-9_]{0,63}$' THEN
    RAISE EXCEPTION 'Invalid error code' USING ERRCODE = '22023';
  END IF;

  IF p_stack_digest IS NOT NULL
      AND p_stack_digest !~ '^[a-f0-9]{16,64}$' THEN
    RAISE EXCEPTION 'Invalid stack digest' USING ERRCODE = '22023';
  END IF;

  IF p_fields IS NOT NULL AND (
    pg_catalog.jsonb_typeof(p_fields) <> 'object'
    OR pg_catalog.octet_length(p_fields::TEXT) > 2048
    OR (
      SELECT pg_catalog.count(*)
      FROM pg_catalog.jsonb_object_keys(p_fields)
    ) > 16
    OR EXISTS (
      SELECT 1
      FROM pg_catalog.jsonb_each(p_fields) AS field(field_key, field_value)
      WHERE field.field_key !~ '^[a-z][A-Za-z0-9]{0,31}$'
        OR field.field_key IN ('event', 'errorType')
        OR CASE pg_catalog.jsonb_typeof(field.field_value)
          WHEN 'string' THEN
            (field.field_value #>> '{}') !~ '^[A-Za-z0-9_.+-]{1,80}$'
          WHEN 'number' THEN FALSE
          WHEN 'boolean' THEN FALSE
          ELSE TRUE
        END
    )
  ) THEN
    RAISE EXCEPTION 'Invalid log fields' USING ERRCODE = '22023';
  END IF;

  -- PostgreSQL requires trailing defaults after the first defaulted argument,
  -- so p_device_id has a syntactic default but remains semantically required.
  IF p_device_id IS NULL
      OR pg_catalog.char_length(p_device_id) NOT BETWEEN 1 AND 128 THEN
    RAISE EXCEPTION 'Invalid device id' USING ERRCODE = '22023';
  END IF;
  IF p_device_model IS NOT NULL
      AND pg_catalog.char_length(p_device_model) NOT BETWEEN 1 AND 200 THEN
    RAISE EXCEPTION 'Invalid device model' USING ERRCODE = '22023';
  END IF;
  IF p_os_version IS NOT NULL
      AND pg_catalog.char_length(p_os_version) NOT BETWEEN 1 AND 200 THEN
    RAISE EXCEPTION 'Invalid OS version' USING ERRCODE = '22023';
  END IF;
  IF p_app_version IS NOT NULL
      AND pg_catalog.char_length(p_app_version) NOT BETWEEN 1 AND 64 THEN
    RAISE EXCEPTION 'Invalid app version' USING ERRCODE = '22023';
  END IF;

  device_scope := 'device:' || p_device_id;

  IF p_client_row_id IS NOT NULL THEN
    PERFORM pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended(p_client_row_id::TEXT, 0)
    );
    IF EXISTS (
      SELECT 1
      FROM public.app_logs
      WHERE client_row_id = p_client_row_id
    ) THEN
      RETURN 'duplicate';
    END IF;
  END IF;

  SELECT value #>> '{}'
  INTO app_logs_budget_text
  FROM public.telemetry_runtime_state
  WHERE key = 'app_logs_budget_bytes';

  SELECT value ->> 'app_logs_bytes'
  INTO measured_app_logs_text
  FROM public.telemetry_runtime_state
  WHERE key = 'measured';

  IF app_logs_budget_text ~ '^[0-9]+$'
      AND measured_app_logs_text ~ '^[0-9]+$'
      AND measured_app_logs_text::NUMERIC > app_logs_budget_text::NUMERIC THEN
    RETURN 'capacity_guard';
  END IF;

  INSERT INTO public.telemetry_ingest_counters(scope, day, count)
  VALUES (global_scope, server_usage_day, 0)
  ON CONFLICT (scope, day) DO NOTHING;

  INSERT INTO public.telemetry_ingest_counters(scope, day, count)
  VALUES (device_scope, server_usage_day, 0)
  ON CONFLICT (scope, day) DO NOTHING;

  -- Lock and evaluate in a fixed global-to-device order. Both decisions are
  -- made before either counter increments, so a rejection consumes no quota.
  SELECT count
  INTO global_count
  FROM public.telemetry_ingest_counters
  WHERE scope = global_scope AND day = server_usage_day
  FOR UPDATE;

  IF global_count >= global_daily_cap THEN
    RETURN 'quota_exceeded';
  END IF;

  SELECT count
  INTO device_count
  FROM public.telemetry_ingest_counters
  WHERE scope = device_scope AND day = server_usage_day
  FOR UPDATE;

  IF device_count >= device_daily_cap THEN
    RETURN 'quota_exceeded';
  END IF;

  INSERT INTO public.telemetry_ingest_counters(scope, day, count)
  VALUES (global_scope, server_usage_day, 1)
  ON CONFLICT (scope, day) DO UPDATE
    SET count = public.telemetry_ingest_counters.count + 1
    WHERE public.telemetry_ingest_counters.count < global_daily_cap
  RETURNING count INTO admitted_count;

  IF NOT FOUND THEN
    RETURN 'quota_exceeded';
  END IF;

  INSERT INTO public.telemetry_ingest_counters(scope, day, count)
  VALUES (device_scope, server_usage_day, 1)
  ON CONFLICT (scope, day) DO UPDATE
    SET count = public.telemetry_ingest_counters.count + 1
    WHERE public.telemetry_ingest_counters.count < device_daily_cap
  RETURNING count INTO admitted_count;

  IF NOT FOUND THEN
    UPDATE public.telemetry_ingest_counters
    SET count = pg_catalog.greatest(count - 1, 0)
    WHERE scope = global_scope AND day = server_usage_day;
    RETURN 'quota_exceeded';
  END IF;

  INSERT INTO public.app_logs (
    message,
    level,
    event,
    error_code,
    fields,
    stack_digest,
    client_row_id,
    device_id,
    device_model,
    os_version,
    app_version,
    created_at,
    error,
    stack_trace,
    extra_data
  )
  VALUES (
    p_event,
    p_level,
    p_event,
    p_error_code,
    p_fields,
    p_stack_digest,
    p_client_row_id,
    p_device_id,
    p_device_model,
    p_os_version,
    p_app_version,
    pg_catalog.statement_timestamp(),
    NULL,
    NULL,
    NULL
  )
  ON CONFLICT (client_row_id) WHERE client_row_id IS NOT NULL DO NOTHING
  RETURNING id INTO inserted_id;

  IF NOT FOUND THEN
    UPDATE public.telemetry_ingest_counters
    SET count = pg_catalog.greatest(count - 1, 0)
    WHERE scope = global_scope AND day = server_usage_day;
    UPDATE public.telemetry_ingest_counters
    SET count = pg_catalog.greatest(count - 1, 0)
    WHERE scope = device_scope AND day = server_usage_day;
    RETURN 'duplicate';
  END IF;

  RETURN 'recorded';
END;
$$;

REVOKE ALL ON FUNCTION public.record_app_log_v2(
  TEXT, TEXT, TEXT, JSONB, TEXT, TEXT, TEXT, TEXT, TEXT, UUID
) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.record_app_log_v2(
  TEXT, TEXT, TEXT, JSONB, TEXT, TEXT, TEXT, TEXT, TEXT, UUID
) TO anon, authenticated, service_role;

SELECT cron.unschedule('unboundchat-app-logs-retention-v1');

SELECT cron.schedule(
  'unboundchat-app-logs-retention-v1',
  '17 3 * * *',
  $retention$
    DELETE FROM public.app_logs
    WHERE created_at < pg_catalog.now() - INTERVAL '30 days';

    DO $capacity$
    DECLARE
      budget_bytes BIGINT;
    BEGIN
      SELECT (value #>> '{}')::BIGINT
      INTO budget_bytes
      FROM public.telemetry_runtime_state
      WHERE key = 'app_logs_budget_bytes';

      IF pg_catalog.pg_total_relation_size('public.app_logs') > budget_bytes THEN
        DELETE FROM public.app_logs
        WHERE created_at < pg_catalog.now() - INTERVAL '7 days';
      END IF;
    END;
    $capacity$;

    DELETE FROM public.telemetry_ingest_counters
    WHERE day < (
      pg_catalog.statement_timestamp() AT TIME ZONE 'UTC'
    )::DATE - 7;

    UPDATE public.telemetry_runtime_state
    SET value = pg_catalog.jsonb_build_object(
          'db_bytes', pg_catalog.pg_database_size(pg_catalog.current_database()),
          'app_logs_bytes',
            pg_catalog.pg_total_relation_size('public.app_logs'),
          'measured_at', pg_catalog.statement_timestamp()
        ),
        updated_at = pg_catalog.statement_timestamp()
    WHERE key = 'measured';
  $retention$
);

NOTIFY pgrst, 'reload schema';
COMMIT;
