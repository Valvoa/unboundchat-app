-- SPDX-License-Identifier: MIT
-- Fix engagement analytics aggregate RPC security.
--
-- The 20260528 hardening migration made the DAU/feature aggregate RPCs run
-- with caller privileges. Those RPCs then execute as anon/authenticated users
-- and can fail RLS checks during ON CONFLICT upserts. Keep anonymous telemetry
-- write access scoped to validated definer RPCs instead of direct table writes.

CREATE OR REPLACE FUNCTION public.upsert_daily_metric(
  p_device_id TEXT,
  p_active_date DATE,
  p_field TEXT,
  p_increment INTEGER,
  p_app_version TEXT DEFAULT NULL
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF p_device_id IS NULL
      OR pg_catalog.char_length(p_device_id) < 1
      OR pg_catalog.char_length(p_device_id) > 128 THEN
    RAISE EXCEPTION 'Invalid device id' USING ERRCODE = '22023';
  END IF;

  IF p_active_date IS NULL THEN
    RAISE EXCEPTION 'Invalid active date' USING ERRCODE = '22023';
  END IF;

  IF p_increment IS NULL OR p_increment < 0 OR p_increment > 1000000 THEN
    RAISE EXCEPTION 'Invalid increment' USING ERRCODE = '22023';
  END IF;

  IF p_field = 'session_count' THEN
    INSERT INTO public.daily_active_users (
      device_id,
      active_date,
      session_count,
      app_version,
      updated_at
    )
    VALUES (
      p_device_id,
      p_active_date,
      p_increment,
      p_app_version,
      pg_catalog.now()
    )
    ON CONFLICT (device_id, active_date) DO UPDATE SET
      session_count = public.daily_active_users.session_count + p_increment,
      app_version = COALESCE(
        p_app_version,
        public.daily_active_users.app_version
      ),
      updated_at = pg_catalog.now();
  ELSIF p_field = 'total_duration_seconds' THEN
    INSERT INTO public.daily_active_users (
      device_id,
      active_date,
      total_duration_seconds,
      app_version,
      updated_at
    )
    VALUES (
      p_device_id,
      p_active_date,
      p_increment,
      p_app_version,
      pg_catalog.now()
    )
    ON CONFLICT (device_id, active_date) DO UPDATE SET
      total_duration_seconds =
        public.daily_active_users.total_duration_seconds + p_increment,
      updated_at = pg_catalog.now();
  ELSIF p_field = 'messages_sent' THEN
    INSERT INTO public.daily_active_users (
      device_id,
      active_date,
      messages_sent,
      app_version,
      updated_at
    )
    VALUES (
      p_device_id,
      p_active_date,
      p_increment,
      p_app_version,
      pg_catalog.now()
    )
    ON CONFLICT (device_id, active_date) DO UPDATE SET
      messages_sent = public.daily_active_users.messages_sent + p_increment,
      updated_at = pg_catalog.now();
  ELSE
    RAISE EXCEPTION 'Invalid daily metric field' USING ERRCODE = '22023';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.upsert_feature_usage(
  p_device_id TEXT,
  p_feature_name TEXT,
  p_usage_date DATE,
  p_increment INTEGER DEFAULT 1
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF p_device_id IS NULL
      OR pg_catalog.char_length(p_device_id) < 1
      OR pg_catalog.char_length(p_device_id) > 128 THEN
    RAISE EXCEPTION 'Invalid device id' USING ERRCODE = '22023';
  END IF;

  IF p_feature_name IS NULL
      OR p_feature_name !~ '^[a-z0-9_:-]{1,128}$' THEN
    RAISE EXCEPTION 'Invalid feature name' USING ERRCODE = '22023';
  END IF;

  IF p_usage_date IS NULL THEN
    RAISE EXCEPTION 'Invalid usage date' USING ERRCODE = '22023';
  END IF;

  IF p_increment IS NULL OR p_increment < 0 OR p_increment > 1000000 THEN
    RAISE EXCEPTION 'Invalid increment' USING ERRCODE = '22023';
  END IF;

  INSERT INTO public.feature_usage (
    device_id,
    feature_name,
    usage_date,
    usage_count
  )
  VALUES (p_device_id, p_feature_name, p_usage_date, p_increment)
  ON CONFLICT (device_id, feature_name, usage_date) DO UPDATE SET
    usage_count = public.feature_usage.usage_count + p_increment;
END;
$$;

REVOKE ALL ON FUNCTION public.upsert_daily_metric(
  TEXT,
  DATE,
  TEXT,
  INTEGER,
  TEXT
) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.upsert_daily_metric(
  TEXT,
  DATE,
  TEXT,
  INTEGER,
  TEXT
) FROM anon;
REVOKE ALL ON FUNCTION public.upsert_daily_metric(
  TEXT,
  DATE,
  TEXT,
  INTEGER,
  TEXT
) FROM authenticated;
REVOKE ALL ON FUNCTION public.upsert_feature_usage(
  TEXT,
  TEXT,
  DATE,
  INTEGER
) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.upsert_feature_usage(
  TEXT,
  TEXT,
  DATE,
  INTEGER
) FROM anon;
REVOKE ALL ON FUNCTION public.upsert_feature_usage(
  TEXT,
  TEXT,
  DATE,
  INTEGER
) FROM authenticated;

GRANT EXECUTE ON FUNCTION public.upsert_daily_metric(
  TEXT,
  DATE,
  TEXT,
  INTEGER,
  TEXT
) TO anon;
GRANT EXECUTE ON FUNCTION public.upsert_daily_metric(
  TEXT,
  DATE,
  TEXT,
  INTEGER,
  TEXT
) TO authenticated;
GRANT EXECUTE ON FUNCTION public.upsert_feature_usage(
  TEXT,
  TEXT,
  DATE,
  INTEGER
) TO anon;
GRANT EXECUTE ON FUNCTION public.upsert_feature_usage(
  TEXT,
  TEXT,
  DATE,
  INTEGER
) TO authenticated;

ALTER TABLE public.daily_active_users ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.feature_usage ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "anon_insert_dau" ON public.daily_active_users;
DROP POLICY IF EXISTS "auth_insert_dau" ON public.daily_active_users;
DROP POLICY IF EXISTS "anon_update_dau" ON public.daily_active_users;
DROP POLICY IF EXISTS "auth_update_dau" ON public.daily_active_users;
DROP POLICY IF EXISTS "Service role manages daily active users"
  ON public.daily_active_users;
CREATE POLICY "Service role manages daily active users"
  ON public.daily_active_users
  FOR ALL TO service_role
  USING (true)
  WITH CHECK (true);

DROP POLICY IF EXISTS "anon_insert_feature" ON public.feature_usage;
DROP POLICY IF EXISTS "auth_insert_feature" ON public.feature_usage;
DROP POLICY IF EXISTS "anon_update_feature" ON public.feature_usage;
DROP POLICY IF EXISTS "auth_update_feature" ON public.feature_usage;
DROP POLICY IF EXISTS "Service role manages feature usage"
  ON public.feature_usage;
CREATE POLICY "Service role manages feature usage"
  ON public.feature_usage
  FOR ALL TO service_role
  USING (true)
  WITH CHECK (true);
