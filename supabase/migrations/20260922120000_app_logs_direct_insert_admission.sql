-- SPDX-License-Identifier: MIT
-- Direct INSERTs into public.app_logs spent no ingest quota, so a client that
-- still holds the pre-cutover table grant could write past the 500/device/day
-- and 20000/day caps that both record_app_log RPCs share. A BEFORE INSERT
-- trigger now runs the same admission helper for client-role writes. Refusal
-- must stay silent: apps that predate the RPC cutover surface an INSERT error
-- to the user and retry it, so a refused row is dropped and counted instead
-- under a 'dropped:device:<id>' ingest counter scope.
BEGIN;

-- One admission buys exactly one row, and only inside the statement that
-- bought it. Both RPCs insert right after admitting, but keying the credit to
-- the statement means an admission whose INSERT never runs still cannot pay
-- for a direct INSERT issued later in the same transaction.
CREATE OR REPLACE FUNCTION public.app_log_admission_credit()
RETURNS TEXT
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  SELECT pg_catalog.date_part(
    'epoch',
    pg_catalog.statement_timestamp()
  )::TEXT
$$;
REVOKE ALL ON FUNCTION public.app_log_admission_credit()
  FROM PUBLIC, anon, authenticated;

-- Unchanged admission decision; it now hands the caller the credit its INSERT
-- spends, so an RPC call is charged once rather than once per entry point.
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

  PERFORM pg_catalog.set_config(
    'app.app_log_admitted',
    public.app_log_admission_credit(),
    TRUE
  );
  RETURN 'admitted';
END;
$$;
REVOKE ALL ON FUNCTION public.admit_app_log(TEXT) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.enforce_app_log_insert_budget()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  -- SECURITY DEFINER rewrites current_user, but the role GUC still names the
  -- role PostgREST switched into for this request.
  request_role CONSTANT TEXT :=
    COALESCE(pg_catalog.current_setting('role', TRUE), 'none');
  server_usage_day CONSTANT DATE :=
    (pg_catalog.statement_timestamp() AT TIME ZONE 'UTC')::DATE;
  -- Old clients may omit an installation id; share one bounded legacy bucket,
  -- exactly as record_app_log does.
  device_key CONSTANT TEXT :=
    COALESCE(NULLIF(NEW.device_id, ''), 'legacy-unknown');
  granted_credit CONSTANT TEXT :=
    pg_catalog.current_setting('app.app_log_admitted', TRUE);
  admission TEXT;
BEGIN
  IF granted_credit IS NOT NULL
      AND granted_credit = public.app_log_admission_credit() THEN
    PERFORM pg_catalog.set_config('app.app_log_admitted', '', TRUE);
    RETURN NEW;
  END IF;

  IF request_role NOT IN ('anon', 'authenticated') THEN
    -- Retention, backfills and service_role maintenance are not client
    -- traffic and have never been part of the ingest budget.
    RETURN NEW;
  END IF;

  IF pg_catalog.char_length(device_key) > 128 THEN
    -- admit_app_log would raise here; a raise is exactly what old clients
    -- must not see, so treat it as a refusal.
    admission := 'invalid_device_id';
  ELSE
    admission := public.admit_app_log(device_key);
  END IF;

  IF admission = 'admitted' THEN
    -- Spend the credit this call just granted; the row is going in now.
    PERFORM pg_catalog.set_config('app.app_log_admitted', '', TRUE);
    RETURN NEW;
  END IF;

  -- The refused row is discarded, so this counter is the only evidence that a
  -- client is over budget. It lives beside the ingest counters so the
  -- existing retention job expires it with them.
  INSERT INTO public.telemetry_ingest_counters(scope, day, count)
  VALUES (
    'dropped:device:' || pg_catalog.left(device_key, 128),
    server_usage_day,
    1
  )
  ON CONFLICT (scope, day) DO UPDATE
    SET count = public.telemetry_ingest_counters.count + 1;

  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION public.enforce_app_log_insert_budget()
  FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS enforce_app_log_insert_budget ON public.app_logs;
CREATE TRIGGER enforce_app_log_insert_budget
  BEFORE INSERT ON public.app_logs
  FOR EACH ROW
  EXECUTE FUNCTION public.enforce_app_log_insert_budget();

COMMENT ON FUNCTION public.enforce_app_log_insert_budget() IS
  'Charges direct app_logs INSERTs to the shared ingest budget and silently '
  'drops refused rows so pre-cutover clients see no error.';

NOTIFY pgrst, 'reload schema';

COMMIT;
