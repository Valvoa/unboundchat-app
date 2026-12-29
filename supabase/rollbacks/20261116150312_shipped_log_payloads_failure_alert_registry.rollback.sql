-- SPDX-License-Identifier: MIT
-- Restore the preceding RPC exactly. Registry snapshot is unchanged.
BEGIN;
SET LOCAL lock_timeout = '5s';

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
      OR p_event !~ '^(?:[a-z]{2,16}|add_auto)\.[a-z][a-z0-9_]{0,63}\.[a-z][a-z0-9_]{0,23}$' THEN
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
    ) > CASE WHEN p_event = 'settings.snapshot.observed'
      AND p_fields - ARRAY['sshTargetsConfigured', 'googleConnectorLinked', 'mcpServersConfigured', 'schedulesActive', 'userSkillsPresent', 'memoryNotesPresent', 'browserSignedInSites', 'tasksOpen', 'projectsPresent', 'syncEnabled', 'appLockEnabled', 'appLockMode', 'lockOnBackground', 'analyticsEnabled', 'backupConfigured', 'scheduledBackupEnabled', 'agentNotificationsEnabled', 'agentSemanticMemoryEnabled', 'themeMode', 'dynamicColorEnabled', 'plan', 'trail']::TEXT[] = '{}'::JSONB
      THEN 22 ELSE 16 END
    OR EXISTS (
      SELECT 1
      FROM pg_catalog.jsonb_each(p_fields) AS field(field_key, field_value)
      WHERE field.field_key !~ '^[a-z][A-Za-z0-9]{0,31}$'
        OR field.field_key IN ('event', 'errorType')
        OR CASE pg_catalog.jsonb_typeof(field.field_value)
          WHEN 'string' THEN
            CASE
              WHEN p_event = 'chat.turn.first_token' AND field.field_key = 'firstTokenMs' THEN
                (field.field_value #>> '{}') NOT IN ('<1s', '1-2s', '2-4s', '4-8s', '>8s')
              WHEN p_event = 'chat.turn.first_token' AND field.field_key = 'promptTokens' THEN
                (field.field_value #>> '{}') NOT IN ('<1k', '1-4k', '4-16k', '>16k')
              WHEN field.field_key = 'model' THEN
                (field.field_value #>> '{}') !~
                  '^[~A-Za-z0-9][A-Za-z0-9_./:+~-]{0,159}$'
              WHEN field.field_key = 'trail' THEN
                pg_catalog.char_length(field.field_value #>> '{}')
                  NOT BETWEEN 1 AND 1024
                OR (field.field_value #>> '{}') !~ '^[A-Za-z0-9_.+-]+$'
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

  IF p_event = 'settings.snapshot.observed' AND p_fields IS NOT NULL AND (
    p_fields - ARRAY['sshTargetsConfigured', 'googleConnectorLinked', 'mcpServersConfigured', 'schedulesActive', 'userSkillsPresent', 'memoryNotesPresent', 'browserSignedInSites', 'tasksOpen', 'projectsPresent', 'syncEnabled', 'appLockEnabled', 'appLockMode', 'lockOnBackground', 'analyticsEnabled', 'backupConfigured', 'scheduledBackupEnabled', 'agentNotificationsEnabled', 'agentSemanticMemoryEnabled', 'themeMode', 'dynamicColorEnabled', 'plan', 'trail']::TEXT[] <> '{}'::JSONB
    OR EXISTS (SELECT 1 FROM pg_catalog.jsonb_each(p_fields) AS f(k,v)
      WHERE k IN ('sshTargetsConfigured', 'googleConnectorLinked', 'mcpServersConfigured', 'schedulesActive', 'userSkillsPresent', 'memoryNotesPresent', 'browserSignedInSites', 'tasksOpen', 'projectsPresent')
        AND v NOT IN ('true'::JSONB, 'false'::JSONB, '"true"'::JSONB, '"false"'::JSONB))
  ) THEN
    RAISE EXCEPTION 'Invalid settings snapshot fields' USING ERRCODE = '22023';
  END IF;
  IF p_event = 'chat.turn.first_token' AND NOT COALESCE((
    p_fields - ARRAY['route', 'provider', 'firstTokenMs', 'promptTokens', 'toolCalls', 'trail']::TEXT[] = '{}'::JSONB
    AND p_fields ->> 'route' IN ('plain', 'agent')
    AND p_fields ->> 'provider' IN ('free', 'openrouter', 'openai', 'google', 'chatgpt', 'self_hosted')
    AND p_fields ->> 'firstTokenMs' IN ('<1s', '1-2s', '2-4s', '4-8s', '>8s')
    AND p_fields ->> 'promptTokens' IN ('<1k', '1-4k', '4-16k', '>16k')
    AND p_fields ->> 'toolCalls' IN ('0', '1', '2+')
  ), false) THEN
    RAISE EXCEPTION 'Invalid first token fields' USING ERRCODE = '22023';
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

  LOCK TABLE public.app_logs IN ROW EXCLUSIVE MODE;
  PERFORM pg_catalog.pg_advisory_xact_lock(71007010000);
  IF p_client_row_id IS NOT NULL THEN
    PERFORM pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended(p_client_row_id::TEXT, 0)
    );
    IF EXISTS (
      SELECT 1
      FROM public.app_log_receipts
      WHERE client_row_id = p_client_row_id
        AND received_at >= pg_catalog.statement_timestamp()-INTERVAL '31 days'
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
    received_at,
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
    pg_catalog.statement_timestamp(),
    NULL,
    NULL,
    NULL
  )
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

NOTIFY pgrst, 'reload schema';

COMMIT;
