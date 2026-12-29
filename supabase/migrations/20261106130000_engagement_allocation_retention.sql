-- SPDX-License-Identifier: MIT
-- Bound anonymous engagement allocation without creating per-device budgets.
-- Raw engagement stays available for 210 UTC days; the existing date indexes
-- support bounded cleanup. No content or caller-controlled scope is persisted.
-- Stable PT429/PT503 refusals propagate to the existing engagement RPC caller,
-- whose local-only degraded event owns failure reporting (no recursive ingest).
BEGIN;

CREATE OR REPLACE FUNCTION public.admit_engagement_allocation()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  server_day CONSTANT DATE :=
    (pg_catalog.statement_timestamp() AT TIME ZONE 'UTC')::DATE;
BEGIN
  -- The three RPCs hold the same transaction lock before checking row identity.
  -- Missing/stale proof fails closed, so a stopped cron cannot grow storage
  -- indefinitely. Updates of existing identities never enter this admission.
  IF NOT EXISTS (
    SELECT 1 FROM public.telemetry_runtime_state
    WHERE key = 'engagement_retention'
      AND value -> 'complete' = 'true'::JSONB
      AND updated_at >= pg_catalog.clock_timestamp() - INTERVAL '30 minutes'
      AND updated_at <= pg_catalog.clock_timestamp()
  ) THEN
    RAISE EXCEPTION USING ERRCODE = 'PT503',
      MESSAGE = 'engagement_retention_overdue';
  END IF;

  INSERT INTO public.telemetry_ingest_counters(scope, day, count)
  VALUES ('engagement_allocations', server_day, 1)
  ON CONFLICT (scope, day) DO UPDATE
    SET count = public.telemetry_ingest_counters.count + 1
    WHERE public.telemetry_ingest_counters.count < 20000;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'PT429',
      MESSAGE = 'engagement_allocation_capacity';
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.admit_engagement_allocation()
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.retain_engagement_metrics()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  cutoff_day CONSTANT DATE :=
    (pg_catalog.statement_timestamp() AT TIME ZONE 'UTC')::DATE - 210;
  cutoff_time CONSTANT TIMESTAMPTZ := cutoff_day::TIMESTAMP AT TIME ZONE 'UTC';
  milestone_rows INTEGER;
  daily_rows INTEGER;
  feature_rows INTEGER;
  complete BOOLEAN;
BEGIN
  -- One lock serializes retention with identity checks and new-row admission,
  -- including across UTC midnight. Never infer completion from a partial batch.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('unboundchat-engagement-allocations-v1', 0)
  );
  DELETE FROM public.user_milestones WHERE id IN (
    SELECT id FROM public.user_milestones WHERE reached_at < cutoff_time
    ORDER BY reached_at LIMIT 10000
  );
  GET DIAGNOSTICS milestone_rows = ROW_COUNT;
  DELETE FROM public.daily_active_users WHERE id IN (
    SELECT id FROM public.daily_active_users WHERE active_date < cutoff_day
    ORDER BY active_date LIMIT 10000
  );
  GET DIAGNOSTICS daily_rows = ROW_COUNT;
  DELETE FROM public.feature_usage WHERE id IN (
    SELECT id FROM public.feature_usage WHERE usage_date < cutoff_day
    ORDER BY usage_date LIMIT 10000
  );
  GET DIAGNOSTICS feature_rows = ROW_COUNT;

  complete := NOT (
    EXISTS (SELECT 1 FROM public.user_milestones WHERE reached_at < cutoff_time)
    OR EXISTS (SELECT 1 FROM public.daily_active_users WHERE active_date < cutoff_day)
    OR EXISTS (SELECT 1 FROM public.feature_usage WHERE usage_date < cutoff_day)
  );
  INSERT INTO public.telemetry_runtime_state(key, value, updated_at)
  VALUES ('engagement_retention', pg_catalog.jsonb_build_object(
    'complete', complete, 'cutoff_day', cutoff_day,
    'milestone_rows', milestone_rows, 'daily_rows', daily_rows,
    'feature_rows', feature_rows
  ), pg_catalog.clock_timestamp())
  ON CONFLICT (key) DO UPDATE SET
    value = EXCLUDED.value, updated_at = EXCLUDED.updated_at;
  RAISE LOG 'engagement.retention.observed complete=% milestone_rows=% daily_rows=% feature_rows=%',
    complete, milestone_rows, daily_rows, feature_rows;
END;
$$;
REVOKE ALL ON FUNCTION public.retain_engagement_metrics()
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.retain_engagement_metrics() TO service_role;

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
    'install', 'api_key_added', 'first_message', 'first_conversation',
    'hermes_pair_started', 'hermes_paired', 'hermes_first_message'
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

  -- Serialize the identity check with allocation and cleanup. Retries/updates
  -- keep their existing idempotency and remain available at capacity.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('unboundchat-engagement-allocations-v1', 0)
  );
  IF NOT EXISTS (
    SELECT 1 FROM public.user_milestones
    WHERE device_id = p_device_id AND milestone = p_milestone
  ) THEN
    PERFORM public.admit_engagement_allocation();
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

  -- Serialize the identity check with allocation and cleanup. Retries/updates
  -- keep their existing idempotency and remain available at capacity.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('unboundchat-engagement-allocations-v1', 0)
  );
  IF NOT EXISTS (
    SELECT 1 FROM public.daily_active_users
    WHERE device_id = p_device_id AND active_date = server_active_date
  ) THEN
    PERFORM public.admit_engagement_allocation();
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
    'hermes_message',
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

  -- Serialize the identity check with allocation and cleanup. Retries/updates
  -- keep their existing idempotency and remain available at capacity.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('unboundchat-engagement-allocations-v1', 0)
  );
  IF NOT EXISTS (
    SELECT 1 FROM public.feature_usage
    WHERE device_id = p_device_id AND feature_name = p_feature_name
      AND usage_date = server_usage_date
  ) THEN
    PERFORM public.admit_engagement_allocation();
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

-- Establish real completion proof immediately (or leave admission closed
-- while the scheduled bounded batches drain a historical backlog).
SELECT public.retain_engagement_metrics();
SELECT cron.schedule(
  'unboundchat-engagement-retention-v1',
  '*/15 * * * *',
  'SELECT public.retain_engagement_metrics();'
);

NOTIFY pgrst, 'reload schema';
COMMIT;
