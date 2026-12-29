-- SPDX-License-Identifier: MIT
-- Counted tool faults reuse v2 admission, idempotency and retention.
BEGIN;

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
              WHEN field.field_key = 'model' THEN
                (field.field_value #>> '{}') !~
                  '^[~A-Za-z0-9][A-Za-z0-9_./:+~-]{0,159}$'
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


-- Uses app_logs' existing 30-day retention and anonymous installation id.
-- No write grant or content-bearing column is added.
CREATE VIEW public.agent_tool_fault_daily
WITH (security_barrier = true) AS
SELECT (created_at AT TIME ZONE 'UTC')::date AS day,
       app_version,
       fields->>'tool' AS tool,
       error_code AS code,
       fields->>'stage' AS stage,
       fields->>'model' AS model,
       sum(CASE WHEN fields->>'count' ~ '^[0-9]{1,15}$'
                THEN (fields->>'count')::bigint ELSE 0 END) AS faults,
       count(DISTINCT device_id) AS devices,
       sum(CASE WHEN fields->>'recoveredCount' ~ '^[0-9]{1,15}$'
                THEN (fields->>'recoveredCount')::bigint ELSE 0 END) AS recovered
FROM public.app_logs
WHERE event = 'agent.tool_fault.failed'
GROUP BY 1, 2, 3, 4, 5, 6;
REVOKE ALL ON public.agent_tool_fault_daily FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.agent_tool_fault_daily TO service_role;

COMMIT;
