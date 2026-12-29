-- SPDX-License-Identifier: MIT
-- Content-free agent funnel additions to the existing engagement RPCs.
BEGIN;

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

REVOKE ALL ON FUNCTION public.record_user_milestone(
  TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, JSONB
) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.upsert_feature_usage(
  TEXT, TEXT, DATE, INTEGER
) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.record_user_milestone(
  TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, JSONB
) TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.upsert_feature_usage(
  TEXT, TEXT, DATE, INTEGER
) TO anon, authenticated, service_role;

-- Pairing cohorts start on the UTC date of this installation's first code.
-- Return visits are measured from its actual paired date, never a rolling week;
-- a cohort counts once its day 7 or day 30 has fully passed.
CREATE VIEW public.hermes_funnel_daily
WITH (security_barrier = true) AS
WITH devices AS (
  SELECT started.device_id,
         (started.reached_at AT TIME ZONE 'UTC')::date AS pairing_date,
         (paired.reached_at AT TIME ZONE 'UTC')::date AS paired_date,
         paired.device_id IS NOT NULL AS paired,
         first_message.device_id IS NOT NULL AS first_message
  FROM public.user_milestones started
  LEFT JOIN public.user_milestones paired
    ON paired.device_id = started.device_id
   AND paired.milestone = 'hermes_paired'
   AND paired.reached_at >= started.reached_at
  LEFT JOIN public.user_milestones first_message
    ON first_message.device_id = started.device_id
   AND first_message.milestone = 'hermes_first_message'
  WHERE started.milestone = 'hermes_pair_started'
), visits AS (
  SELECT devices.*,
         paired_date + 7 < (pg_catalog.statement_timestamp() AT TIME ZONE 'UTC')::date
           AS d7_eligible,
         paired_date + 30 < (pg_catalog.statement_timestamp() AT TIME ZONE 'UTC')::date
           AS d30_eligible,
         EXISTS (
           SELECT 1 FROM public.feature_usage usage
           WHERE usage.device_id = devices.device_id
             AND usage.feature_name = 'hermes_message'
             AND usage.usage_date = devices.paired_date + 7
         ) AS d7_active,
         EXISTS (
           SELECT 1 FROM public.feature_usage usage
           WHERE usage.device_id = devices.device_id
             AND usage.feature_name = 'hermes_message'
             AND usage.usage_date = devices.paired_date + 30
         ) AS d30_active
  FROM devices
)
SELECT pairing_date,
       count(*) AS pair_started_devices,
       count(*) FILTER (WHERE paired) AS paired_devices,
       count(*) FILTER (WHERE first_message) AS first_message_devices,
       count(*) FILTER (WHERE paired AND d7_eligible) AS d7_eligible_devices,
       count(*) FILTER (WHERE paired AND d7_eligible AND d7_active) AS d7_active_devices,
       count(*) FILTER (WHERE paired AND d30_eligible) AS d30_eligible_devices,
       count(*) FILTER (WHERE paired AND d30_eligible AND d30_active) AS d30_active_devices
FROM visits
GROUP BY pairing_date;
REVOKE ALL ON public.hermes_funnel_daily FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.hermes_funnel_daily TO service_role;

NOTIFY pgrst, 'reload schema';
COMMIT;
