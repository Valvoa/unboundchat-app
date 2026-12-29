-- SPDX-License-Identifier: MIT
-- Expand anonymous telemetry behind bounded SECURITY DEFINER RPCs.
--
-- This migration is safe to deploy before the client update: the legacy
-- app_logs and user_milestones INSERT policies remain temporarily available.
-- The companion telemetry_direct_write_cutover migration contracts those
-- privileges only after target-client adoption has been measured.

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

CREATE OR REPLACE FUNCTION public.record_user_milestone(
  p_device_id TEXT,
  p_milestone TEXT,
  p_app_version TEXT DEFAULT NULL,
  p_platform TEXT DEFAULT NULL,
  p_os_version TEXT DEFAULT NULL,
  p_locale TEXT DEFAULT NULL,
  p_extra_data JSONB DEFAULT NULL
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF p_device_id IS NULL
      OR pg_catalog.char_length(p_device_id) NOT BETWEEN 1 AND 128 THEN
    RAISE EXCEPTION 'Invalid device id' USING ERRCODE = '22023';
  END IF;
  IF p_milestone IS NULL OR p_milestone NOT IN (
    'install', 'api_key_added', 'first_message', 'first_conversation'
  ) THEN
    RAISE EXCEPTION 'Invalid milestone' USING ERRCODE = '22023';
  END IF;
  IF p_app_version IS NOT NULL
      AND pg_catalog.char_length(p_app_version) NOT BETWEEN 1 AND 64 THEN
    RAISE EXCEPTION 'Invalid app version' USING ERRCODE = '22023';
  END IF;
  IF p_platform IS NOT NULL AND p_platform NOT IN (
    'android', 'ios', 'windows', 'macos', 'linux', 'unknown'
  ) THEN
    RAISE EXCEPTION 'Invalid platform' USING ERRCODE = '22023';
  END IF;
  IF p_os_version IS NOT NULL
      AND pg_catalog.char_length(p_os_version) NOT BETWEEN 1 AND 200 THEN
    RAISE EXCEPTION 'Invalid OS version' USING ERRCODE = '22023';
  END IF;
  IF p_locale IS NOT NULL
      AND pg_catalog.char_length(p_locale) NOT BETWEEN 1 AND 32 THEN
    RAISE EXCEPTION 'Invalid locale' USING ERRCODE = '22023';
  END IF;
  IF p_extra_data IS NOT NULL AND (
    pg_catalog.jsonb_typeof(p_extra_data) <> 'object'
    OR pg_catalog.octet_length(p_extra_data::TEXT) > 256
    OR p_milestone <> 'api_key_added'
    OR p_extra_data - 'provider' <> '{}'::JSONB
    OR pg_catalog.jsonb_typeof(p_extra_data -> 'provider') <> 'string'
    OR p_extra_data ->> 'provider' NOT IN ('google', 'openAi', 'openRouter')
  ) THEN
    RAISE EXCEPTION 'Invalid milestone metadata' USING ERRCODE = '22023';
  END IF;

  INSERT INTO public.user_milestones (
    device_id,
    milestone,
    reached_at,
    app_version,
    platform,
    os_version,
    locale,
    extra_data
  )
  VALUES (
    p_device_id,
    p_milestone,
    pg_catalog.statement_timestamp(),
    p_app_version,
    p_platform,
    p_os_version,
    p_locale,
    p_extra_data
  )
  ON CONFLICT (device_id, milestone) DO UPDATE SET
    app_version = COALESCE(
      EXCLUDED.app_version,
      public.user_milestones.app_version
    ),
    platform = COALESCE(
      EXCLUDED.platform,
      public.user_milestones.platform
    ),
    os_version = COALESCE(
      EXCLUDED.os_version,
      public.user_milestones.os_version
    ),
    locale = COALESCE(
      EXCLUDED.locale,
      public.user_milestones.locale
    ),
    extra_data = COALESCE(
      EXCLUDED.extra_data,
      public.user_milestones.extra_data
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.upsert_daily_metric(
  p_device_id TEXT,
  p_active_date DATE DEFAULT NULL,
  p_field TEXT DEFAULT NULL,
  p_increment INTEGER DEFAULT 1,
  p_app_version TEXT DEFAULT NULL
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  server_active_date CONSTANT DATE :=
    (pg_catalog.statement_timestamp() AT TIME ZONE 'UTC')::DATE;
  per_call_cap INTEGER;
  daily_cap INTEGER;
BEGIN
  -- p_active_date is retained only for released-client compatibility. Caller
  -- dates are never authoritative; all writes use the server's UTC date.
  IF p_device_id IS NULL
      OR pg_catalog.char_length(p_device_id) NOT BETWEEN 1 AND 128 THEN
    RAISE EXCEPTION 'Invalid device id' USING ERRCODE = '22023';
  END IF;
  IF p_app_version IS NOT NULL
      AND pg_catalog.char_length(p_app_version) NOT BETWEEN 1 AND 64 THEN
    RAISE EXCEPTION 'Invalid app version' USING ERRCODE = '22023';
  END IF;

  CASE p_field
    WHEN 'session_count' THEN
      per_call_cap := 1;
      daily_cap := 10000;
    WHEN 'messages_sent' THEN
      per_call_cap := 1000;
      daily_cap := 1000000;
    WHEN 'total_duration_seconds' THEN
      per_call_cap := 86400;
      daily_cap := 86400;
    ELSE
      RAISE EXCEPTION 'Invalid daily metric field' USING ERRCODE = '22023';
  END CASE;

  IF p_increment IS NULL OR p_increment < 1 OR p_increment > per_call_cap THEN
    RAISE EXCEPTION 'Invalid increment' USING ERRCODE = '22023';
  END IF;

  IF p_field = 'session_count' THEN
    INSERT INTO public.daily_active_users (
      device_id, active_date, session_count, app_version, updated_at
    ) VALUES (
      p_device_id, server_active_date, p_increment, p_app_version,
      pg_catalog.statement_timestamp()
    )
    ON CONFLICT (device_id, active_date) DO UPDATE SET
      session_count = LEAST(
        public.daily_active_users.session_count::BIGINT + p_increment,
        daily_cap
      )::INTEGER,
      app_version = COALESCE(
        EXCLUDED.app_version,
        public.daily_active_users.app_version
      ),
      updated_at = pg_catalog.statement_timestamp();
  ELSIF p_field = 'messages_sent' THEN
    INSERT INTO public.daily_active_users (
      device_id, active_date, messages_sent, app_version, updated_at
    ) VALUES (
      p_device_id, server_active_date, p_increment, p_app_version,
      pg_catalog.statement_timestamp()
    )
    ON CONFLICT (device_id, active_date) DO UPDATE SET
      messages_sent = LEAST(
        public.daily_active_users.messages_sent::BIGINT + p_increment,
        daily_cap
      )::INTEGER,
      app_version = COALESCE(
        EXCLUDED.app_version,
        public.daily_active_users.app_version
      ),
      updated_at = pg_catalog.statement_timestamp();
  ELSE
    INSERT INTO public.daily_active_users (
      device_id, active_date, total_duration_seconds, app_version, updated_at
    ) VALUES (
      p_device_id, server_active_date, p_increment, p_app_version,
      pg_catalog.statement_timestamp()
    )
    ON CONFLICT (device_id, active_date) DO UPDATE SET
      total_duration_seconds = LEAST(
        public.daily_active_users.total_duration_seconds::BIGINT + p_increment,
        daily_cap
      )::INTEGER,
      app_version = COALESCE(
        EXCLUDED.app_version,
        public.daily_active_users.app_version
      ),
      updated_at = pg_catalog.statement_timestamp();
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.upsert_feature_usage(
  p_device_id TEXT,
  p_feature_name TEXT,
  p_usage_date DATE DEFAULT NULL,
  p_increment INTEGER DEFAULT 1
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  server_usage_date CONSTANT DATE :=
    (pg_catalog.statement_timestamp() AT TIME ZONE 'UTC')::DATE;
BEGIN
  -- p_usage_date is retained only for released-client compatibility.
  IF p_device_id IS NULL
      OR pg_catalog.char_length(p_device_id) NOT BETWEEN 1 AND 128 THEN
    RAISE EXCEPTION 'Invalid device id' USING ERRCODE = '22023';
  END IF;
  IF p_feature_name IS NULL OR p_feature_name NOT IN (
    'agent_mode',
    'backup_create',
    'chat_export',
    'document_attachment',
    'folder_create',
    'image_attachment',
    'sync_enable',
    'voice_input',
    'voice_output',
    'web_search'
  ) THEN
    RAISE EXCEPTION 'Invalid feature name' USING ERRCODE = '22023';
  END IF;
  IF p_increment IS NULL OR p_increment < 1 OR p_increment > 1000 THEN
    RAISE EXCEPTION 'Invalid increment' USING ERRCODE = '22023';
  END IF;

  INSERT INTO public.feature_usage (
    device_id, feature_name, usage_date, usage_count
  ) VALUES (
    p_device_id, p_feature_name, server_usage_date, p_increment
  )
  ON CONFLICT (device_id, feature_name, usage_date) DO UPDATE SET
    usage_count = LEAST(
      public.feature_usage.usage_count::BIGINT + p_increment,
      1000000
    )::INTEGER;
END;
$$;

REVOKE ALL ON FUNCTION public.record_app_log(
  TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, JSONB
) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.record_user_milestone(
  TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, JSONB
) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.upsert_daily_metric(
  TEXT, DATE, TEXT, INTEGER, TEXT
) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.upsert_feature_usage(
  TEXT, TEXT, DATE, INTEGER
) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.record_app_log(
  TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, JSONB
) TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.record_user_milestone(
  TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, JSONB
) TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.upsert_daily_metric(
  TEXT, DATE, TEXT, INTEGER, TEXT
) TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.upsert_feature_usage(
  TEXT, TEXT, DATE, INTEGER
) TO anon, authenticated, service_role;

-- These historical write-only tables are no longer used by the shipped app;
-- support submissions use the bounded support Worker instead.
DROP POLICY IF EXISTS "anon_insert_ai_content_reports"
  ON public.ai_content_reports;
DROP POLICY IF EXISTS "auth_insert_ai_content_reports"
  ON public.ai_content_reports;
DROP POLICY IF EXISTS "anon_insert_developer_contacts"
  ON public.developer_contacts;
DROP POLICY IF EXISTS "auth_insert_developer_contacts"
  ON public.developer_contacts;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE
  ON public.ai_content_reports, public.developer_contacts
  FROM anon, authenticated;
