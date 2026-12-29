-- SPDX-License-Identifier: MIT
-- Permit the bounded event trail to accompany telemetry v2 failures without
-- widening any other field value. Key count and total payload limits remain
-- unchanged. Drop and recreate the sole function signature so PostgREST sees
-- one unambiguous RPC and existing grants remain explicit.

BEGIN;

ALTER TABLE public.app_logs
  ADD COLUMN IF NOT EXISTS session_id TEXT;

DROP FUNCTION IF EXISTS public.record_app_log_v2(
  TEXT, TEXT, TEXT, JSONB, TEXT, TEXT, TEXT, TEXT, TEXT, UUID, TEXT
);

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
  p_client_row_id UUID DEFAULT NULL,
  p_session_id TEXT DEFAULT NULL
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
            CASE
              WHEN field.field_key = 'trail' THEN
                (field.field_value #>> '{}') !~
                  '^[A-Za-z0-9_.+-]{1,1024}$'
              ELSE
                (field.field_value #>> '{}') !~
                  '^[A-Za-z0-9_.+-]{1,80}$'
            END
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
  IF p_session_id IS NOT NULL
      AND p_session_id !~ '^[a-z0-9]{1,32}$' THEN
    RAISE EXCEPTION 'Invalid session id' USING ERRCODE = '22023';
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
    session_id,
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
    p_session_id,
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
  TEXT, TEXT, TEXT, JSONB, TEXT, TEXT, TEXT, TEXT, TEXT, UUID, TEXT
) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.record_app_log_v2(
  TEXT, TEXT, TEXT, JSONB, TEXT, TEXT, TEXT, TEXT, TEXT, UUID, TEXT
) TO anon, authenticated, service_role;

NOTIFY pgrst, 'reload schema';
COMMIT;
