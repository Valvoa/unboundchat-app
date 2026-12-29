-- SPDX-License-Identifier: MIT
-- Additive audit repairs; existing rows, epochs and rollout switches remain intact.
BEGIN;
SET LOCAL lock_timeout = '5s';

-- DELETE is an ordinary ciphertext mutation, independent of paid entitlement.
DO $$
DECLARE entity TEXT;
BEGIN
  FOREACH entity IN ARRAY ARRAY[
    'sync_agent_skills', 'sync_agent_skill_files', 'sync_tasks', 'sync_workspace_files'
  ] LOOP
    EXECUTE pg_catalog.format(
      'ALTER POLICY %I ON public.%I USING '
      || '(user_id = (SELECT auth.uid()) '
      || 'AND (SELECT public.is_sync_read_format_compatible((SELECT auth.uid()))) '
      || 'AND (SELECT public.is_current_sync_session_generation((SELECT auth.uid()))) '
      || 'AND (SELECT public.is_sync_write_format_compatible((SELECT auth.uid()))))',
      entity || '_delete', entity);
  END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION public.claim_own_sync_blob_deletion(p_keys TEXT[])
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE owner UUID:=auth.uid(); generation BIGINT; key TEXT; accepted TEXT[]:='{}'; pending INT:=0; debt BIGINT;
BEGIN
  IF owner IS NULL OR p_keys IS NULL OR cardinality(p_keys)>1000 THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_cleanup_denied';
  END IF;
  LOCK TABLE public.sync_session_reset_generations IN SHARE ROW EXCLUSIVE MODE NOWAIT;
  -- Metadata writers obtain this same lock with NOWAIT before consulting the
  -- ledger. They either commit first (and are protected below), or see our
  -- permanent claim and cannot publish the key after selection.
  SELECT reset_generation INTO generation FROM public.user_sync_profiles WHERE id=owner FOR NO KEY UPDATE NOWAIT;
  IF NOT public.is_sync_read_format_compatible(owner)
     OR NOT public.is_current_sync_session_generation(owner)
     OR NOT public.is_sync_write_format_compatible(owner) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_cleanup_denied';
  END IF;
  FOR key IN SELECT DISTINCT unnest(p_keys) LOOP
    IF key IS NULL OR length(key)>1024 OR NOT starts_with(key,owner::TEXT||'/') OR key LIKE '%..%' THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='sync_blob_key_invalid';
    END IF;
    IF EXISTS(SELECT 1 FROM public.sync_attachments WHERE user_id=owner AND storage_path=key AND NOT is_deleted)
       OR EXISTS(SELECT 1 FROM public.sync_workspace_files WHERE user_id=owner AND blob_path=key AND NOT is_deleted) THEN
      -- The known current object is not a requested cleanup obligation.
      CONTINUE;
    END IF;
    IF EXISTS(SELECT 1 FROM public.sync_blob_upload_reservations WHERE user_id=owner AND storage_key=key
                 AND claimed_at IS NULL AND put_horizon>now()) THEN
      pending:=pending+1; CONTINUE;
    END IF;
    SELECT count(*) INTO debt FROM public.sync_blob_upload_reservations WHERE user_id=owner;
    IF debt>=4096 AND NOT EXISTS(SELECT 1 FROM public.sync_blob_upload_reservations WHERE user_id=owner AND storage_key=key) THEN
      RAISE EXCEPTION USING ERRCODE='PT429',MESSAGE='sync_blob_cleanup_capacity';
    END IF;
    INSERT INTO public.sync_blob_upload_reservations
    (user_id,storage_key,logical_key,reset_generation,signed_until,put_horizon,claimed_at)
    VALUES(owner,key,key,public.sync_blob_path_generation(key,owner),now(),now(),now())
    ON CONFLICT(user_id,storage_key) DO UPDATE SET claimed_at=COALESCE(sync_blob_upload_reservations.claimed_at,now());
    INSERT INTO public.sync_blob_cleanup_jobs(user_id,storage_key) VALUES(owner,key) ON CONFLICT DO NOTHING;
    accepted:=array_append(accepted,key);
  END LOOP;
  -- Claimed jobs remain unknown even after an observed successful deletion.
  RETURN jsonb_build_object('keys',to_jsonb(accepted),'pending',pending+cardinality(accepted));
END $$;

-- Shared v1/v2 admission retains one global-to-device order and exact refunds.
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

  -- Rejected traffic must not manufacture one row per untrusted installation
  -- ID. A fixed reason namespace retains observable refusal and existing
  -- daily retention without unbounded attacker-controlled cardinality.
  INSERT INTO public.telemetry_ingest_counters(scope, day, count)
  VALUES (
    'dropped:' || CASE admission
      WHEN 'quota_exceeded' THEN 'quota_exceeded'
      WHEN 'capacity_guard' THEN 'capacity_guard'
      WHEN 'invalid_device_id' THEN 'invalid_device_id'
      ELSE 'refused' END,
    server_usage_day,
    1
  )
  ON CONFLICT (scope, day) DO UPDATE
    SET count = public.telemetry_ingest_counters.count + 1;

  RETURN NULL;
END;
$$;

-- Begin-deletion locks these authority tables before creating a receipt.
-- Keep that same order and hold the compatible writer lock until commit:
-- an SSH write finishes before quiescence, or observes the committed receipt.
CREATE OR REPLACE FUNCTION public.lock_ssh_account_deletion_authority()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  LOCK TABLE public.account_deletion_receipts,
    public.account_deletion_tombstones IN ROW EXCLUSIVE MODE;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.lock_ssh_account_deletion_authority()
  FROM PUBLIC, anon, authenticated, service_role;
DROP TRIGGER IF EXISTS aa_lock_account_deletion_authority ON public.user_ssh_authority;
CREATE TRIGGER aa_lock_account_deletion_authority
  BEFORE INSERT OR UPDATE ON public.user_ssh_authority
  FOR EACH ROW EXECUTE FUNCTION public.lock_ssh_account_deletion_authority();
DROP TRIGGER IF EXISTS reject_account_deletion_writes ON public.user_ssh_authority;
CREATE TRIGGER reject_account_deletion_writes
  BEFORE INSERT OR UPDATE ON public.user_ssh_authority
  FOR EACH ROW EXECUTE FUNCTION public.reject_sync_write_during_account_deletion();

CREATE OR REPLACE FUNCTION public.apply_revenuecat_subscription_snapshot(
  p_user_id UUID,
  p_revenuecat_app_user_id TEXT,
  p_plan_id TEXT,
  p_is_pro BOOLEAN,
  p_status TEXT,
  p_started_at TIMESTAMPTZ,
  p_expires_at TIMESTAMPTZ,
  p_auto_renew BOOLEAN,
  p_store TEXT,
  p_verified_at TIMESTAMPTZ,
  p_product_id TEXT,
  p_entitlement_id TEXT,
  p_environment TEXT,
  p_app_id TEXT,
  p_observed_at_ms BIGINT,
  p_event_id TEXT DEFAULT NULL,
  p_event_timestamp_ms BIGINT DEFAULT NULL,
  p_event_type TEXT DEFAULT NULL
)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  existing_observed_at_ms BIGINT;
  existing_event_at_ms BIGINT;
  inserted_events INTEGER := 0;
  write_outcome TEXT := 'applied';
BEGIN
  IF p_user_id IS NULL OR p_revenuecat_app_user_id IS NULL OR
     length(trim(p_revenuecat_app_user_id)) = 0 THEN
    RAISE EXCEPTION 'Invalid RevenueCat customer identity';
  END IF;
  IF p_observed_at_ms IS NULL OR p_observed_at_ms <= 0 THEN
    RAISE EXCEPTION 'Invalid RevenueCat observation timestamp';
  END IF;
  IF p_plan_id IS NULL OR
     p_plan_id NOT IN ('free', 'pro_monthly', 'pro_yearly') OR
     p_status IS NULL OR
     p_status NOT IN ('none', 'active', 'cancelled', 'expired', 'grace_period') OR
     p_is_pro IS NULL OR
     p_auto_renew IS NULL THEN
    RAISE EXCEPTION 'Invalid subscription snapshot';
  END IF;
  IF p_environment IS DISTINCT FROM 'production' THEN
    RAISE EXCEPTION 'Non-production RevenueCat snapshot rejected';
  END IF;
  IF p_product_id IS NOT NULL AND
     p_product_id NOT IN (
       'pro_subscription:monthly-plan',
       'pro_subscription:yearly-plan',
       'pro_yearly_web'
     ) THEN
    RAISE EXCEPTION 'Unexpected RevenueCat product';
  END IF;
  IF p_entitlement_id IS NOT NULL AND
     p_entitlement_id IS DISTINCT FROM 'UnboundChat Pro' THEN
    RAISE EXCEPTION 'Unexpected RevenueCat entitlement';
  END IF;
  IF (p_product_id IS NULL) <> (p_entitlement_id IS NULL) THEN
    RAISE EXCEPTION 'Incomplete RevenueCat product provenance';
  END IF;
  IF p_product_id IS NOT NULL AND NOT (
    (
      p_product_id IN (
        'pro_subscription:monthly-plan',
        'pro_subscription:yearly-plan'
      ) AND
      p_store = 'play_store'
    ) OR (
      p_product_id = 'pro_yearly_web' AND
      p_store = 'rc_billing'
    )
  ) THEN
    RAISE EXCEPTION 'RevenueCat product/store mismatch';
  END IF;
  IF p_is_pro AND NOT (
    (
      p_plan_id = 'pro_monthly' AND
      p_product_id = 'pro_subscription:monthly-plan'
    ) OR (
      p_plan_id = 'pro_yearly' AND
      p_product_id IN (
        'pro_subscription:yearly-plan',
        'pro_yearly_web'
      )
    )
  ) THEN
    RAISE EXCEPTION 'RevenueCat product/plan mismatch';
  END IF;
  IF p_is_pro AND (
    p_entitlement_id IS DISTINCT FROM 'UnboundChat Pro' OR
    p_expires_at IS NULL OR
    p_expires_at <= pg_catalog.now() OR
    p_status NOT IN ('active', 'cancelled', 'grace_period')
  ) THEN
    RAISE EXCEPTION 'Unverified RevenueCat Pro grant rejected';
  END IF;
  IF NOT p_is_pro AND p_product_id IS NOT NULL AND (
    p_plan_id <> 'free' OR
    p_status <> 'expired' OR
    p_entitlement_id IS DISTINCT FROM 'UnboundChat Pro' OR
    p_expires_at IS NULL OR
    p_expires_at > pg_catalog.now() OR
    p_auto_renew
  ) THEN
    RAISE EXCEPTION 'Invalid expired RevenueCat snapshot';
  END IF;
  IF (p_event_id IS NULL) <> (p_event_timestamp_ms IS NULL) OR
     (p_event_id IS NULL) <> (p_event_type IS NULL) OR
     (p_event_id IS NULL) <> (p_app_id IS NULL) THEN
    RAISE EXCEPTION 'Incomplete RevenueCat webhook metadata';
  END IF;

  IF p_event_id IS NOT NULL THEN
    IF length(p_event_id) NOT BETWEEN 1 AND 200 OR
       p_event_timestamp_ms <= 0 OR
       length(p_event_type) NOT BETWEEN 1 AND 100 OR
       length(p_app_id) NOT BETWEEN 1 AND 200 THEN
      RAISE EXCEPTION 'Invalid RevenueCat webhook metadata';
    END IF;
  END IF;

  -- Order against begin_account_deletion before account/subscription locks.
  -- Privileged purge DELETEs remain available; delayed valid webhooks cannot
  -- recreate private rows after a receipt or terminal tombstone exists.
  LOCK TABLE public.account_deletion_receipts,
    public.account_deletion_tombstones IN ROW EXCLUSIVE MODE;

  -- A row lock cannot protect the first write, when no subscription exists.
  -- Use one transaction lock per account before event dedupe and state reads.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('revenuecat-account:' || p_user_id::TEXT, 0)
  );

  -- Protect a live auth row against its final DELETE through this write.
  -- Missing or deletion-owned accounts are explicit terminal outcomes, never
  -- inferred from a caught FK error or a provider failure.
  PERFORM 1 FROM auth.users WHERE id = p_user_id FOR KEY SHARE;
  IF NOT FOUND OR EXISTS (
    SELECT 1 FROM public.account_deletion_receipts WHERE user_id = p_user_id
    UNION ALL
    SELECT 1 FROM public.account_deletion_tombstones WHERE user_id = p_user_id
  ) THEN
    RETURN 'account_retired';
  END IF;

  IF p_event_id IS NOT NULL THEN

    INSERT INTO public.revenuecat_webhook_events (
      event_id,
      event_timestamp_ms,
      user_id,
      app_id,
      event_type
    ) VALUES (
      p_event_id,
      p_event_timestamp_ms,
      p_user_id,
      p_app_id,
      p_event_type
    )
    ON CONFLICT (event_id) DO NOTHING;
    GET DIAGNOSTICS inserted_events = ROW_COUNT;
    IF inserted_events = 0 THEN
      RETURN 'duplicate';
    END IF;
  END IF;

  SELECT
    revenuecat_observed_at_ms,
    revenuecat_last_event_at_ms
  INTO existing_observed_at_ms, existing_event_at_ms
  FROM public.user_subscriptions
  WHERE user_id = p_user_id
  FOR UPDATE;

  IF existing_observed_at_ms IS NOT NULL AND
     existing_observed_at_ms > p_observed_at_ms THEN
    write_outcome := 'stale';
  END IF;
  IF p_event_timestamp_ms IS NOT NULL AND
     existing_event_at_ms IS NOT NULL AND
     existing_event_at_ms >= p_event_timestamp_ms THEN
    write_outcome := 'stale';
  END IF;

  IF write_outcome = 'applied' THEN
    INSERT INTO public.user_subscriptions (
      user_id,
      revenuecat_app_user_id,
      plan_id,
      is_pro,
      status,
      subscription_started_at,
      subscription_expires_at,
      auto_renew_enabled,
      original_purchase_platform,
      current_store,
      billing_source,
      billing_verified_at,
      revenuecat_product_id,
      revenuecat_entitlement_id,
      revenuecat_environment,
      revenuecat_app_id,
      revenuecat_observed_at_ms,
      revenuecat_last_event_id,
      revenuecat_last_event_at_ms,
      updated_at
    ) VALUES (
      p_user_id,
      p_revenuecat_app_user_id,
      p_plan_id,
      p_is_pro,
      p_status,
      p_started_at,
      p_expires_at,
      p_auto_renew,
      p_store,
      p_store,
      'revenuecat',
      p_verified_at,
      p_product_id,
      p_entitlement_id,
      p_environment,
      p_app_id,
      p_observed_at_ms,
      p_event_id,
      p_event_timestamp_ms,
      pg_catalog.now()
    )
    ON CONFLICT (user_id) DO UPDATE SET
      revenuecat_app_user_id = EXCLUDED.revenuecat_app_user_id,
      plan_id = EXCLUDED.plan_id,
      is_pro = EXCLUDED.is_pro,
      status = EXCLUDED.status,
      subscription_started_at = EXCLUDED.subscription_started_at,
      subscription_expires_at = EXCLUDED.subscription_expires_at,
      auto_renew_enabled = EXCLUDED.auto_renew_enabled,
      original_purchase_platform = EXCLUDED.original_purchase_platform,
      current_store = EXCLUDED.current_store,
      billing_source = EXCLUDED.billing_source,
      billing_verified_at = EXCLUDED.billing_verified_at,
      revenuecat_product_id = EXCLUDED.revenuecat_product_id,
      revenuecat_entitlement_id = EXCLUDED.revenuecat_entitlement_id,
      revenuecat_environment = EXCLUDED.revenuecat_environment,
      revenuecat_app_id = COALESCE(EXCLUDED.revenuecat_app_id, public.user_subscriptions.revenuecat_app_id),
      revenuecat_observed_at_ms = EXCLUDED.revenuecat_observed_at_ms,
      revenuecat_last_event_id = COALESCE(EXCLUDED.revenuecat_last_event_id, public.user_subscriptions.revenuecat_last_event_id),
      revenuecat_last_event_at_ms = COALESCE(EXCLUDED.revenuecat_last_event_at_ms, public.user_subscriptions.revenuecat_last_event_at_ms),
      updated_at = pg_catalog.now();
  END IF;

  IF p_event_id IS NOT NULL THEN
    UPDATE public.revenuecat_webhook_events
    SET outcome = write_outcome,
        processed_at = pg_catalog.now()
    WHERE event_id = p_event_id;
  END IF;

  RETURN write_outcome;
END;
$$;

NOTIFY pgrst, 'reload schema';
COMMIT;
