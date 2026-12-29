-- SPDX-License-Identifier: MIT
-- Preserve legacy clients while enforcing v2 storage and ingestion budgets.
BEGIN;

-- Every log entry point spends from the same transaction-safe budget.
CREATE OR REPLACE FUNCTION public.admit_app_log(p_device_id TEXT)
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
BEGIN
  IF p_device_id IS NULL OR pg_catalog.char_length(p_device_id) NOT BETWEEN 1 AND 128 THEN
    RAISE EXCEPTION 'Invalid device id' USING ERRCODE = '22023';
  END IF;
  device_scope := 'device:' || p_device_id;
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
    SET count = GREATEST(count - 1, 0)
    WHERE scope = global_scope AND day = server_usage_day;
    RETURN 'quota_exceeded';
  END IF;

  RETURN 'admitted';
END;
$$;
REVOKE ALL ON FUNCTION public.admit_app_log(TEXT) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.record_app_log(
  p_level TEXT,
  p_message TEXT,
  p_error TEXT DEFAULT NULL,
  p_device_id TEXT DEFAULT NULL,
  p_device_model TEXT DEFAULT NULL,
  p_os_version TEXT DEFAULT NULL,
  p_app_version TEXT DEFAULT NULL,
  p_extra_data JSONB DEFAULT NULL
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF p_level IS NULL
      OR p_level NOT IN ('debug', 'info', 'warning', 'error', 'fatal') THEN
    RAISE EXCEPTION 'Invalid log level' USING ERRCODE = '22023';
  END IF;

  IF p_message IS NULL OR p_message NOT IN (
    'analytics_enabled',
    'api_call',
    'app_log_error',
    'app_log_warning',
    'app_started',
    'flutter_error',
    'model_used',
    'platform_error',
    'streaming_completed',
    'zone_error'
  ) THEN
    RAISE EXCEPTION 'Invalid log event' USING ERRCODE = '22023';
  END IF;

  IF p_error IS NOT NULL AND (
    pg_catalog.char_length(p_error) > 80
    OR p_error !~ '^_?[A-Za-z][A-Za-z0-9_.$<>]{0,79}$'
  ) THEN
    RAISE EXCEPTION 'Invalid error type' USING ERRCODE = '22023';
  END IF;

  IF p_device_id IS NOT NULL
      AND pg_catalog.char_length(p_device_id) NOT BETWEEN 1 AND 128 THEN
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

  IF p_extra_data IS NOT NULL AND (
    pg_catalog.jsonb_typeof(p_extra_data) <> 'object'
    OR pg_catalog.octet_length(p_extra_data::TEXT) > 1024
  ) THEN
    RAISE EXCEPTION 'Invalid log metadata' USING ERRCODE = '22023';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM pg_catalog.jsonb_object_keys(COALESCE(p_extra_data, '{}'::JSONB))
      AS metadata_key
    WHERE CASE p_message
      WHEN 'api_call' THEN metadata_key NOT IN ('duration_ms', 'status_code')
      WHEN 'app_log_error' THEN metadata_key <> 'category'
      WHEN 'app_log_warning' THEN metadata_key <> 'category'
      WHEN 'streaming_completed' THEN
        metadata_key NOT IN ('duration_ms', 'total_tokens')
      ELSE TRUE
    END
  ) THEN
    RAISE EXCEPTION 'Invalid log metadata key' USING ERRCODE = '22023';
  END IF;

  IF p_extra_data ? 'category' AND (
    pg_catalog.jsonb_typeof(p_extra_data -> 'category') <> 'string'
    OR p_extra_data ->> 'category' NOT IN (
      'agent', 'api', 'auth', 'backup', 'chat', 'general', 'model',
      'performance', 'storage', 'sync', 'tools', 'ui'
    )
  ) THEN
    RAISE EXCEPTION 'Invalid log category' USING ERRCODE = '22023';
  END IF;

  IF p_extra_data ? 'status_code' AND (
    pg_catalog.jsonb_typeof(p_extra_data -> 'status_code') <> 'number'
    OR (p_extra_data ->> 'status_code') !~ '^[0-9]{1,3}$'
    OR (p_extra_data ->> 'status_code')::INTEGER > 999
  ) THEN
    RAISE EXCEPTION 'Invalid status code' USING ERRCODE = '22023';
  END IF;

  IF p_extra_data ? 'duration_ms' AND (
    pg_catalog.jsonb_typeof(p_extra_data -> 'duration_ms') <> 'number'
    OR (p_extra_data ->> 'duration_ms') !~ '^[0-9]{1,8}$'
    OR (p_extra_data ->> 'duration_ms')::INTEGER > 86400000
  ) THEN
    RAISE EXCEPTION 'Invalid duration' USING ERRCODE = '22023';
  END IF;

  IF p_extra_data ? 'total_tokens' AND (
    pg_catalog.jsonb_typeof(p_extra_data -> 'total_tokens') <> 'number'
    OR (p_extra_data ->> 'total_tokens') !~ '^[0-9]{1,8}$'
    OR (p_extra_data ->> 'total_tokens')::INTEGER > 10000000
  ) THEN
    RAISE EXCEPTION 'Invalid token count' USING ERRCODE = '22023';
  END IF;

  -- Old clients may omit an installation id; share one bounded legacy bucket.
  IF public.admit_app_log(COALESCE(p_device_id, 'legacy-unknown')) <> 'admitted' THEN
    RETURN;
  END IF;

  INSERT INTO public.app_logs (
    level,
    message,
    error,
    device_id,
    device_model,
    os_version,
    app_version,
    extra_data,
    created_at
  )
  VALUES (
    p_level,
    p_message,
    p_error,
    p_device_id,
    p_device_model,
    p_os_version,
    p_app_version,
    p_extra_data,
    pg_catalog.statement_timestamp()
  );
END;
$$;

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
  admission TEXT;
  inserted_id UUID;
  global_scope CONSTANT TEXT := 'global';
  server_usage_day CONSTANT DATE :=
    (pg_catalog.statement_timestamp() AT TIME ZONE 'UTC')::DATE;
  device_scope TEXT;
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

  device_scope := 'device:' || p_device_id;
  admission := public.admit_app_log(p_device_id);
  IF admission <> 'admitted' THEN
    RETURN admission;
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
    SET count = GREATEST(count - 1, 0)
    WHERE scope = global_scope AND day = server_usage_day;
    UPDATE public.telemetry_ingest_counters
    SET count = GREATEST(count - 1, 0)
    WHERE scope = device_scope AND day = server_usage_day;
    RETURN 'duplicate';
  END IF;

  RETURN 'recorded';
END;
$$;

COMMIT;
