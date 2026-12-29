-- SPDX-License-Identifier: MIT
-- Public support ingestion has no direct table privilege or privileged key.
BEGIN;

CREATE OR REPLACE FUNCTION public.record_developer_contact(
  p_reason TEXT,
  p_user_note TEXT,
  p_device_id TEXT DEFAULT NULL,
  p_session_id TEXT DEFAULT NULL,
  p_app_version TEXT DEFAULT NULL,
  p_platform TEXT DEFAULT NULL,
  p_os_version TEXT DEFAULT NULL,
  p_locale TEXT DEFAULT NULL,
  p_provider TEXT DEFAULT NULL,
  p_model_id TEXT DEFAULT NULL,
  p_message_role TEXT DEFAULT NULL,
  p_message_status TEXT DEFAULT NULL
)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  global_daily_cap CONSTANT INTEGER := 5000;
  device_daily_cap CONSTANT INTEGER := 50;
  server_usage_day CONSTANT DATE :=
    (pg_catalog.statement_timestamp() AT TIME ZONE 'UTC')::DATE;
  global_scope CONSTANT TEXT := 'developer_contacts:global';
  device_scope TEXT;
  global_count INTEGER;
  device_count INTEGER;
BEGIN
  IF p_reason IS NULL OR
      pg_catalog.char_length(p_reason) NOT BETWEEN 1 AND 64 THEN
    RAISE EXCEPTION 'Invalid reason' USING ERRCODE = '22023';
  END IF;
  IF p_user_note IS NULL OR
      pg_catalog.char_length(p_user_note) NOT BETWEEN 1 AND 30000 THEN
    RAISE EXCEPTION 'Invalid user_note' USING ERRCODE = '22023';
  END IF;
  IF p_device_id IS NOT NULL AND
      pg_catalog.char_length(p_device_id) NOT BETWEEN 1 AND 128 THEN
    RAISE EXCEPTION 'Invalid device_id' USING ERRCODE = '22023';
  END IF;
  IF p_session_id IS NOT NULL AND
      pg_catalog.char_length(p_session_id) NOT BETWEEN 1 AND 128 THEN
    RAISE EXCEPTION 'Invalid session_id' USING ERRCODE = '22023';
  END IF;
  IF p_app_version IS NOT NULL AND
      pg_catalog.char_length(p_app_version) NOT BETWEEN 1 AND 64 THEN
    RAISE EXCEPTION 'Invalid app_version' USING ERRCODE = '22023';
  END IF;
  IF p_platform IS NOT NULL AND
      pg_catalog.char_length(p_platform) NOT BETWEEN 1 AND 64 THEN
    RAISE EXCEPTION 'Invalid platform' USING ERRCODE = '22023';
  END IF;
  IF p_os_version IS NOT NULL AND
      pg_catalog.char_length(p_os_version) NOT BETWEEN 1 AND 200 THEN
    RAISE EXCEPTION 'Invalid os_version' USING ERRCODE = '22023';
  END IF;
  IF p_locale IS NOT NULL AND
      pg_catalog.char_length(p_locale) NOT BETWEEN 1 AND 32 THEN
    RAISE EXCEPTION 'Invalid locale' USING ERRCODE = '22023';
  END IF;
  IF p_provider IS NOT NULL AND
      pg_catalog.char_length(p_provider) NOT BETWEEN 1 AND 120 THEN
    RAISE EXCEPTION 'Invalid provider' USING ERRCODE = '22023';
  END IF;
  IF p_model_id IS NOT NULL AND
      pg_catalog.char_length(p_model_id) NOT BETWEEN 1 AND 200 THEN
    RAISE EXCEPTION 'Invalid model_id' USING ERRCODE = '22023';
  END IF;
  IF p_message_role IS NOT NULL AND
      pg_catalog.char_length(p_message_role) NOT BETWEEN 1 AND 32 THEN
    RAISE EXCEPTION 'Invalid message_role' USING ERRCODE = '22023';
  END IF;
  IF p_message_status IS NOT NULL AND
      pg_catalog.char_length(p_message_status) NOT BETWEEN 1 AND 32 THEN
    RAISE EXCEPTION 'Invalid message_status' USING ERRCODE = '22023';
  END IF;

  INSERT INTO public.telemetry_ingest_counters(scope, day, count)
  VALUES (global_scope, server_usage_day, 0)
  ON CONFLICT (scope, day) DO NOTHING;

  -- Lock global before device, and decide both limits before spending either.
  -- All callers share this row, including callers with no device id.
  SELECT count INTO global_count
  FROM public.telemetry_ingest_counters
  WHERE scope = global_scope AND day = server_usage_day
  FOR UPDATE;

  IF global_count >= global_daily_cap THEN
    RETURN 'quota_exceeded';
  END IF;

  IF p_device_id IS NOT NULL THEN
    device_scope := 'developer_contacts:device:' || p_device_id;
    INSERT INTO public.telemetry_ingest_counters(scope, day, count)
    VALUES (device_scope, server_usage_day, 0)
    ON CONFLICT (scope, day) DO NOTHING;

    SELECT count INTO device_count
    FROM public.telemetry_ingest_counters
    WHERE scope = device_scope AND day = server_usage_day
    FOR UPDATE;

    IF device_count >= device_daily_cap THEN
      RETURN 'quota_exceeded';
    END IF;
  END IF;

  -- The locks remain held through the contact insert and transaction commit.
  UPDATE public.telemetry_ingest_counters
  SET count = count + 1
  WHERE scope = global_scope AND day = server_usage_day;

  IF p_device_id IS NOT NULL THEN
    UPDATE public.telemetry_ingest_counters
    SET count = count + 1
    WHERE scope = device_scope AND day = server_usage_day;
  END IF;

  INSERT INTO public.developer_contacts (
    reason, user_note, device_id, session_id, app_version, platform,
    os_version, locale, provider, model_id, message_role, message_status,
    created_at
  ) VALUES (
    p_reason, p_user_note, p_device_id, p_session_id, p_app_version, p_platform,
    p_os_version, p_locale, p_provider, p_model_id, p_message_role, p_message_status,
    pg_catalog.statement_timestamp()
  );
  RETURN 'recorded';
END;
$$;

REVOKE ALL ON FUNCTION public.record_developer_contact(TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.record_developer_contact(TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT) TO anon, authenticated, service_role;

COMMIT;
