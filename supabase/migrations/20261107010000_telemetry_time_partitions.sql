-- SPDX-License-Identifier: MIT
-- Daily partitions bound pressure-retention loss to one day (20k/day cap).
-- A request id is deduplicated for 31 days; older replays are admitted as new
-- rows within the normal budget. This covers retries, not malicious replay.
BEGIN;
SET LOCAL lock_timeout = '5s';
LOCK TABLE public.app_logs IN ACCESS EXCLUSIVE MODE;

CREATE TEMP TABLE telemetry_views ON COMMIT DROP AS
SELECT DISTINCT c.oid, n.nspname, c.relname, pg_get_viewdef(c.oid) AS definition
FROM pg_depend d JOIN pg_rewrite r ON r.oid=d.objid
JOIN pg_class c ON c.oid=r.ev_class JOIN pg_namespace n ON n.oid=c.relnamespace
WHERE d.refobjid='public.app_logs'::regclass AND c.relkind='v';
-- Reparse name-based readers/writers too (legacy RPC, analytics, deletion).
-- Keep signatures, security modes, settings and grants from the deployed catalog.
CREATE TEMP TABLE telemetry_functions ON COMMIT DROP AS
SELECT pg_get_functiondef(p.oid) AS definition FROM pg_proc p
JOIN pg_namespace n ON n.oid=p.pronamespace
WHERE n.nspname='public' AND p.prokind='f' AND p.prosrc ILIKE '%app_logs%';
CREATE TEMP TABLE telemetry_indexes ON COMMIT DROP AS
SELECT indexrelid, pg_get_indexdef(indexrelid) AS definition,
       (SELECT relname FROM pg_class WHERE oid=indexrelid) AS name
FROM pg_index WHERE indrelid='public.app_logs'::regclass;
CREATE TEMP TABLE telemetry_triggers ON COMMIT DROP AS
SELECT pg_get_triggerdef(oid) AS definition FROM pg_trigger
WHERE tgrelid='public.app_logs'::regclass AND NOT tgisinternal;
CREATE TEMP TABLE telemetry_policies ON COMMIT DROP AS
SELECT * FROM pg_policies WHERE schemaname='public' AND tablename='app_logs';
CREATE TEMP TABLE telemetry_acl ON COMMIT DROP AS
SELECT a.* FROM pg_class c,
LATERAL aclexplode(coalesce(c.relacl,acldefault('r',c.relowner))) a
WHERE c.oid='public.app_logs'::regclass;

ALTER TABLE public.app_logs RENAME TO app_logs_unpartitioned;
CREATE TABLE public.app_logs
  (LIKE public.app_logs_unpartitioned INCLUDING DEFAULTS INCLUDING CONSTRAINTS
    INCLUDING STORAGE INCLUDING COMMENTS,
    received_at TIMESTAMPTZ DEFAULT pg_catalog.statement_timestamp())
  PARTITION BY RANGE (received_at);
-- Event time stays in created_at for all existing analytics. Receive time is
-- assigned before routing, never rewritten by a BEFORE ROW trigger. Historical
-- receive times are unknown: seed them from event time to preserve retention.
ALTER TABLE public.app_logs ALTER COLUMN created_at SET DEFAULT pg_catalog.statement_timestamp();
ALTER TABLE public.app_logs ENABLE ROW LEVEL SECURITY;
CREATE TABLE public.app_logs_default PARTITION OF public.app_logs DEFAULT;
ALTER TABLE public.app_logs_default ENABLE ROW LEVEL SECURITY;
CREATE POLICY live_device_session ON public.app_logs_default
  AS RESTRICTIVE FOR ALL TO authenticated
  USING ((SELECT public.is_own_auth_session_live()))
  WITH CHECK ((SELECT public.is_own_auth_session_live()));
REVOKE ALL ON public.app_logs_default FROM PUBLIC, anon, authenticated, service_role;

CREATE TABLE public.app_log_receipts (
  id UUID PRIMARY KEY,
  client_row_id UUID UNIQUE,
  received_at TIMESTAMPTZ NOT NULL DEFAULT statement_timestamp()
);
ALTER TABLE public.app_log_receipts ENABLE ROW LEVEL SECURITY;
CREATE POLICY live_device_session ON public.app_log_receipts
  AS RESTRICTIVE FOR ALL TO authenticated
  USING ((SELECT public.is_own_auth_session_live()))
  WITH CHECK ((SELECT public.is_own_auth_session_live()));
REVOKE ALL ON public.app_log_receipts FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON TABLE public.app_log_receipts IS
  'A request id is deduplicated for 31 days; older replays are admitted as new rows within the normal budget. Retry idempotency, not a security control. Pruned daily with log retention.';
CREATE INDEX app_log_receipts_received_at_idx ON public.app_log_receipts(received_at);
INSERT INTO public.app_log_receipts(id,client_row_id,received_at)
SELECT id,client_row_id,
  CASE WHEN pg_catalog.isfinite(created_at) THEN
    LEAST(created_at,pg_catalog.statement_timestamp())
       ELSE pg_catalog.statement_timestamp() END
FROM public.app_logs_unpartitioned;

-- No triggers during the backfill: preserve every column and charge no quota.
INSERT INTO public.app_logs SELECT *,created_at FROM public.app_logs_unpartitioned;
DO $$ DECLARE item RECORD; role_name TEXT; BEGIN
  FOR item IN SELECT * FROM telemetry_indexes LOOP
    EXECUTE format('ALTER INDEX public.%I RENAME TO %I',item.name,item.name||'_old');
    -- Global uniqueness lives in receipts; retain the original lookup indexes.
    EXECUTE replace(item.definition,'CREATE UNIQUE INDEX','CREATE INDEX');
  END LOOP;
  FOR item IN SELECT * FROM telemetry_policies LOOP
    SELECT string_agg(CASE WHEN x='public' THEN 'PUBLIC' ELSE quote_ident(x) END,',')
      INTO role_name FROM unnest(item.roles) x;
    EXECUTE format('CREATE POLICY %I ON public.app_logs AS %s FOR %s TO %s%s%s',
      item.policyname,item.permissive,item.cmd,role_name,
      CASE WHEN item.qual IS NULL THEN '' ELSE ' USING ('||item.qual||')' END,
      CASE WHEN item.with_check IS NULL THEN '' ELSE ' WITH CHECK ('||item.with_check||')' END);
  END LOOP;
  REVOKE ALL ON public.app_logs FROM PUBLIC, anon, authenticated, service_role;
  FOR item IN SELECT * FROM telemetry_acl LOOP
    role_name:=CASE WHEN item.grantee=0 THEN 'PUBLIC' ELSE quote_ident(pg_get_userbyid(item.grantee)) END;
    EXECUTE format('GRANT %s ON public.app_logs TO %s%s',item.privilege_type,role_name,
      CASE WHEN item.is_grantable THEN ' WITH GRANT OPTION' ELSE '' END);
  END LOOP;
  FOR item IN SELECT * FROM telemetry_views LOOP
    -- CREATE OR REPLACE keeps view OIDs, grants, options and downstream readers.
    EXECUTE format('CREATE OR REPLACE VIEW %I.%I AS %s',item.nspname,item.relname,
      replace(item.definition,'public.app_logs_unpartitioned','public.app_logs'));
  END LOOP;
  FOR item IN SELECT * FROM telemetry_functions LOOP
    EXECUTE item.definition;
  END LOOP;
  FOR item IN SELECT * FROM telemetry_triggers LOOP
    EXECUTE replace(item.definition,'public.app_logs_unpartitioned','public.app_logs');
  END LOOP;
END $$;
DROP TABLE public.app_logs_unpartitioned;

CREATE FUNCTION public.app_logs_storage_bytes() RETURNS BIGINT
LANGUAGE sql VOLATILE SECURITY DEFINER SET search_path='' AS $$
  SELECT coalesce(sum(pg_catalog.pg_total_relation_size(relid)),0)::BIGINT
  FROM pg_catalog.pg_partition_tree('public.app_logs'::regclass) WHERE isleaf
$$;

CREATE FUNCTION public.ensure_app_logs_day(p_day DATE) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE part TEXT := 'app_logs_d'||pg_catalog.to_char(p_day,'YYYYMMDD');
BEGIN
  PERFORM pg_catalog.pg_advisory_xact_lock(71007010000);
  IF pg_catalog.to_regclass('public.'||part) IS NULL THEN
    EXECUTE pg_catalog.format('CREATE TABLE public.%I PARTITION OF public.app_logs FOR VALUES FROM (%L) TO (%L)',
      part,p_day::TEXT||' 00:00:00+00',(p_day+1)::TEXT||' 00:00:00+00');
    EXECUTE pg_catalog.format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY',part);
    -- Partition policies are not inherited for direct access. Keep the same
    -- restrictive boundary on every day created by migration or future cron.
    EXECUTE pg_catalog.format('CREATE POLICY live_device_session ON public.%I AS RESTRICTIVE FOR ALL TO authenticated USING ((SELECT public.is_own_auth_session_live())) WITH CHECK ((SELECT public.is_own_auth_session_live()))',part);
    EXECUTE pg_catalog.format('REVOKE ALL ON public.%I FROM PUBLIC, anon, authenticated, service_role',part);
  END IF;
END $$;

CREATE FUNCTION public.retain_app_logs() RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE item RECORD; day DATE; cutoff DATE; budget BIGINT; removed INT:=0;
BEGIN
  -- Relation lock first, like INSERT and both RPCs: a direct writer must not
  -- hold RowExclusive while maintenance holds the advisory lock waiting on it.
  LOCK TABLE public.app_logs IN ACCESS EXCLUSIVE MODE;
  PERFORM pg_catalog.pg_advisory_xact_lock(71007010000);
  -- DEFAULT covers missed precreation. Discard legacy invalid/expired rows
  -- before routing: no timestamp can remain here indefinitely. Repacking
  -- physically removes allocation even when all pending rows are discarded.
  ALTER TABLE public.app_logs DETACH PARTITION public.app_logs_default;
  ALTER TABLE public.app_logs_default RENAME TO app_logs_pending;
  DELETE FROM public.app_logs_pending
    WHERE received_at IS NULL OR NOT pg_catalog.isfinite(received_at)
      OR received_at < pg_catalog.statement_timestamp()-INTERVAL '30 days'
      OR received_at > pg_catalog.statement_timestamp();
  FOR day IN SELECT DISTINCT (received_at AT TIME ZONE 'UTC')::DATE
    FROM public.app_logs_pending WHERE pg_catalog.isfinite(received_at)
  LOOP
    PERFORM public.ensure_app_logs_day(day);
  END LOOP;
  CREATE TABLE public.app_logs_default PARTITION OF public.app_logs DEFAULT;
  ALTER TABLE public.app_logs_default ENABLE ROW LEVEL SECURITY;
  CREATE POLICY live_device_session ON public.app_logs_default
    AS RESTRICTIVE FOR ALL TO authenticated
    USING ((SELECT public.is_own_auth_session_live()))
    WITH CHECK ((SELECT public.is_own_auth_session_live()));
  REVOKE ALL ON public.app_logs_default FROM PUBLIC, anon, authenticated, service_role;
  -- Existing receipts must not fire again during physical relocation.
  ALTER TABLE public.app_logs DISABLE TRIGGER USER;
  INSERT INTO public.app_logs SELECT * FROM public.app_logs_pending;
  ALTER TABLE public.app_logs ENABLE TRIGGER USER;
  DROP TABLE public.app_logs_pending;
  FOR day IN SELECT ((pg_catalog.statement_timestamp() AT TIME ZONE 'UTC')::DATE+i)
    FROM pg_catalog.generate_series(0,7) i
  LOOP PERFORM public.ensure_app_logs_day(day); END LOOP;
  SELECT (value #>> '{}')::BIGINT INTO budget FROM public.telemetry_runtime_state
    WHERE key='app_logs_budget_bytes';
  -- Retain at least seven days even under pressure. Day boundaries never
  -- remove a row newer than the original rolling cutoff.
  cutoff := (pg_catalog.statement_timestamp() AT TIME ZONE 'UTC')::DATE - 30;
  FOR item IN SELECT c.relname FROM pg_catalog.pg_inherits i
    JOIN pg_catalog.pg_class c ON c.oid=i.inhrelid
    WHERE i.inhparent='public.app_logs'::regclass AND c.relname ~ '^app_logs_d[0-9]{8}$'
    ORDER BY c.relname
  LOOP
    day:=pg_catalog.to_date(pg_catalog.substr(item.relname,11),'YYYYMMDD');
    IF day+1 <= cutoff OR (day+1 <= (pg_catalog.statement_timestamp() AT TIME ZONE 'UTC')::DATE-7
        AND public.app_logs_storage_bytes()>budget) THEN
      EXECUTE pg_catalog.format('DROP TABLE public.%I',item.relname);
      removed:=removed+1;
    END IF;
  END LOOP;
  -- Reusable ledger pages plateau at the bounded retry window rather than
  -- growing with lifetime request volume. Logs need physical partition drops;
  -- this small indexed UUID ledger can reuse its deleted slots.
  DELETE FROM public.app_log_receipts
    WHERE received_at < pg_catalog.statement_timestamp()-INTERVAL '31 days';
  DELETE FROM public.telemetry_ingest_counters
    WHERE telemetry_ingest_counters.day < (pg_catalog.statement_timestamp() AT TIME ZONE 'UTC')::DATE-7;
  UPDATE public.telemetry_runtime_state SET value=pg_catalog.jsonb_build_object(
    'db_bytes',pg_catalog.pg_database_size(pg_catalog.current_database()),
    'app_logs_bytes',public.app_logs_storage_bytes(),'measured_at',pg_catalog.statement_timestamp()),
    updated_at=pg_catalog.statement_timestamp() WHERE key='measured';
  RAISE LOG 'storage.telemetry_retention.observed partitions_removed=%',removed;
END $$;

-- Validate event time without changing either timestamp after partition routing.
-- Client roles cannot insert directly (the preserved cutover ACL/RLS). RPCs
-- explicitly stamp received_at; privileged maintenance can supply historical
-- receive times only with triggers disabled.
CREATE FUNCTION public.receive_app_log() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
  IF TG_OP='UPDATE' THEN
    IF NEW.created_at IS DISTINCT FROM OLD.created_at
        OR NEW.received_at IS DISTINCT FROM OLD.received_at THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='app_log_timestamp_immutable';
    END IF;
    RETURN NEW;
  END IF;
  IF NEW.created_at IS NULL OR NOT pg_catalog.isfinite(NEW.created_at)
      OR NEW.created_at < pg_catalog.statement_timestamp()-INTERVAL '30 days'
      OR NEW.created_at > pg_catalog.statement_timestamp()+INTERVAL '5 minutes'
      OR NEW.received_at IS DISTINCT FROM pg_catalog.statement_timestamp() THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='app_log_timestamp_invalid';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER aa_receive_app_log BEFORE INSERT OR UPDATE OF created_at,received_at ON public.app_logs
FOR EACH ROW EXECUTE FUNCTION public.receive_app_log();

CREATE FUNCTION public.remember_app_log() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
  PERFORM pg_catalog.pg_advisory_xact_lock(71007010000);
  -- Logs are append-only identities. Maintenance may edit other columns but
  -- cannot move an identity around the retry ledger.
  IF TG_OP='UPDATE' THEN
    IF NEW.id IS DISTINCT FROM OLD.id OR NEW.client_row_id IS DISTINCT FROM OLD.client_row_id THEN
      RAISE EXCEPTION USING ERRCODE='23505', MESSAGE='app_log_identity_immutable';
    END IF;
    RETURN NEW;
  END IF;
  DELETE FROM public.app_log_receipts
    WHERE received_at < pg_catalog.statement_timestamp()-INTERVAL '31 days'
      AND (id=NEW.id OR client_row_id=NEW.client_row_id);
  INSERT INTO public.app_log_receipts(id,client_row_id) VALUES (NEW.id,NEW.client_row_id);
  RETURN NEW;
END $$;
CREATE TRIGGER zz_remember_app_log BEFORE INSERT OR UPDATE OF id,client_row_id ON public.app_logs
FOR EACH ROW EXECUTE FUNCTION public.remember_app_log();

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
  LOCK TABLE public.app_logs IN ROW EXCLUSIVE MODE;
  PERFORM pg_catalog.pg_advisory_xact_lock(71007010000);
  device_scope := 'device:' || p_device_id;
  SELECT value #>> '{}'
  INTO app_logs_budget_text
  FROM public.telemetry_runtime_state
  WHERE key = 'app_logs_budget_bytes';

  measured_app_logs_text := public.app_logs_storage_bytes()::TEXT;

  IF app_logs_budget_text ~ '^[0-9]+$'
      AND measured_app_logs_text ~ '^[0-9]+$'
      AND measured_app_logs_text::NUMERIC > app_logs_budget_text::NUMERIC THEN
    RETURN 'capacity_guard';
  END IF;

  INSERT INTO public.telemetry_ingest_counters(scope, day, count)
  VALUES (global_scope, server_usage_day, 0)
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

  -- Refused anonymous identities never allocate a device row. The fixed
  -- global row is locked before both allocation and the device lock.
  INSERT INTO public.telemetry_ingest_counters(scope, day, count)
  VALUES (device_scope, server_usage_day, 0)
  ON CONFLICT (scope, day) DO NOTHING;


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


-- Preserve the deployed legacy validation/signature/ACL, adding receive time
-- explicitly to its INSERT alongside the existing server event-time value.
DO $$ DECLARE definition TEXT; BEGIN
  SELECT t.definition INTO STRICT definition FROM telemetry_functions t
    WHERE t.definition LIKE 'CREATE OR REPLACE FUNCTION public.record_app_log(%';
  definition := replace(definition, '    created_at', '    created_at, received_at');
  definition := replace(definition, '    pg_catalog.statement_timestamp()',
    '    pg_catalog.statement_timestamp(), pg_catalog.statement_timestamp()');
  EXECUTE definition;
END $$;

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


REVOKE ALL ON FUNCTION public.app_logs_storage_bytes(),public.ensure_app_logs_day(DATE),
 public.retain_app_logs(),public.remember_app_log(),public.receive_app_log() FROM PUBLIC,anon,authenticated,service_role;
-- Lay out all historical days without applying retention inside the migration:
-- every preexisting row must survive the schema conversion.
DO $$ DECLARE day DATE; BEGIN
  ALTER TABLE public.app_logs DETACH PARTITION public.app_logs_default;
  ALTER TABLE public.app_logs_default RENAME TO app_logs_pending;
  FOR day IN SELECT DISTINCT (received_at AT TIME ZONE 'UTC')::DATE
    FROM public.app_logs_pending WHERE pg_catalog.isfinite(received_at)
  LOOP PERFORM public.ensure_app_logs_day(day); END LOOP;
  FOR day IN SELECT (pg_catalog.statement_timestamp() AT TIME ZONE 'UTC')::DATE+i
    FROM pg_catalog.generate_series(0,7) i
  LOOP PERFORM public.ensure_app_logs_day(day); END LOOP;
  CREATE TABLE public.app_logs_default PARTITION OF public.app_logs DEFAULT;
  ALTER TABLE public.app_logs_default ENABLE ROW LEVEL SECURITY;
  CREATE POLICY live_device_session ON public.app_logs_default
    AS RESTRICTIVE FOR ALL TO authenticated
    USING ((SELECT public.is_own_auth_session_live()))
    WITH CHECK ((SELECT public.is_own_auth_session_live()));
  REVOKE ALL ON public.app_logs_default FROM PUBLIC,anon,authenticated,service_role;
  ALTER TABLE public.app_logs DISABLE TRIGGER USER;
  INSERT INTO public.app_logs SELECT * FROM public.app_logs_pending;
  ALTER TABLE public.app_logs ENABLE TRIGGER USER;
  DROP TABLE public.app_logs_pending;
END $$;
SELECT cron.unschedule('unboundchat-app-logs-retention-v1');
SELECT cron.schedule('unboundchat-app-logs-retention-v1','17 3 * * *',
  'SELECT public.retain_app_logs();');
NOTIFY pgrst,'reload schema';
COMMIT;
