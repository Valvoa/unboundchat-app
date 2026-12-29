-- SPDX-License-Identifier: MIT
-- Permanent deletion authority conflicts must reach the saga, not be retried
-- indefinitely by PostgREST's serialization-failure transaction loop. The next
-- saga attempt reacquires the lease and reloads the current checkpoint.
-- Keep messages, fencing, row locks, checkpoint validation and RPC ACLs intact.
-- CREATE OR REPLACE preserves each existing function's service-only grants.
BEGIN;


-- Retains 20260910051751_hermes_media_terminal_proof.sql; only the conflict SQLSTATE changes.
CREATE OR REPLACE FUNCTION public.checkpoint_account_deletion(
  p_operation_id UUID,
  p_lease_token UUID,
  p_expected_status TEXT,
  p_next_status TEXT,
  p_progress JSONB DEFAULT '{}'::JSONB
)
RETURNS SETOF public.account_deletion_receipts
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  updated public.account_deletion_receipts%ROWTYPE;
  authority_time TIMESTAMPTZ;
BEGIN
  PERFORM public.require_account_deletion_service_role();
  IF pg_catalog.jsonb_typeof(COALESCE(p_progress, '{}'::JSONB)) <> 'object'
     OR NOT (
       (p_expected_status = 'quiescing' AND p_next_status = 'external_storage') OR
       (p_expected_status = 'external_storage' AND p_next_status = 'revenuecat') OR
       (p_expected_status = 'revenuecat' AND p_next_status = 'relational') OR
       (p_expected_status = 'relational' AND p_next_status = 'hermes') OR
       (p_expected_status = 'relational' AND p_next_status = 'auth') OR
       (p_expected_status = 'auth' AND p_next_status = 'verifying') OR
       (p_expected_status = 'verifying' AND p_next_status = 'completed')
     ) THEN
    RAISE EXCEPTION 'invalid_deletion_checkpoint' USING ERRCODE = '22023';
  END IF;
  SELECT receipt.* INTO updated FROM public.account_deletion_receipts AS receipt
  WHERE receipt.operation_id = p_operation_id FOR UPDATE;
  authority_time := pg_catalog.clock_timestamp();
  IF updated.operation_id IS NULL
     OR updated.status IS DISTINCT FROM p_expected_status
     OR p_lease_token IS NULL OR updated.lease_token IS NULL
     OR updated.lease_token IS DISTINCT FROM p_lease_token
     OR updated.lease_expires_at IS NULL
     OR updated.lease_expires_at <= authority_time
     OR (p_expected_status = 'relational' AND p_next_status = 'auth'
       AND updated.hermes_policy IS DISTINCT FROM 'pre_hermes_not_applicable')
     OR (p_expected_status IN ('auth', 'verifying')
       AND NOT public.account_deletion_has_hermes_auth_authority(updated))
     OR (p_next_status = 'completed' AND NOT COALESCE((
       updated.hermes_policy IN ('pre_hermes_not_applicable', 'historical_unknown')
       OR public.account_deletion_has_hermes_auth_authority(updated)
     ), FALSE)) THEN
    RAISE EXCEPTION 'deletion_lease_or_checkpoint_lost' USING ERRCODE = 'PT409';
  END IF;
  UPDATE public.account_deletion_receipts AS receipt
  SET status = p_next_status,
      progress = receipt.progress || COALESCE(p_progress, '{}'::JSONB),
      completed_at = CASE WHEN p_next_status = 'completed'
        THEN pg_catalog.now() ELSE receipt.completed_at END,
      expires_at = CASE WHEN p_next_status = 'completed'
        THEN pg_catalog.now() + INTERVAL '30 days' ELSE NULL END,
      lease_token = CASE WHEN p_next_status = 'completed'
        THEN NULL ELSE receipt.lease_token END,
      lease_expires_at = CASE WHEN p_next_status = 'completed'
        THEN NULL ELSE authority_time + INTERVAL '2 minutes' END,
      last_error_code = NULL, updated_at = pg_catalog.now()
  WHERE receipt.operation_id = p_operation_id
  RETURNING receipt.* INTO updated;
  IF p_next_status = 'completed' THEN
    INSERT INTO public.account_deletion_tombstones (
      user_id, operation_id, capability_hash, caller_kind, actor_user_id,
      deleted_at, hermes_policy, hermes_target_origin,
      hermes_inventory_baseline_id, hermes_verified,
      hermes_inventory_version, hermes_expected_token_count,
      hermes_expected_gateway_count, hermes_started_at_ms,
      hermes_verified_at_ms
    ) VALUES (
      updated.user_id, updated.operation_id, updated.capability_hash,
      updated.caller_kind, updated.actor_user_id, updated.completed_at,
      updated.hermes_policy, updated.hermes_target_origin,
      updated.hermes_inventory_baseline_id, updated.hermes_verified,
      updated.hermes_inventory_version, updated.hermes_expected_token_count,
      updated.hermes_expected_gateway_count, updated.hermes_started_at_ms,
      updated.hermes_verified_at_ms
    ) ON CONFLICT (user_id) DO NOTHING;
    IF NOT EXISTS (SELECT 1 FROM public.account_deletion_tombstones t
      WHERE t.user_id=updated.user_id AND t.operation_id=updated.operation_id
        AND t.capability_hash=updated.capability_hash
        AND t.hermes_policy=updated.hermes_policy
        AND t.hermes_target_origin IS NOT DISTINCT FROM updated.hermes_target_origin
        AND t.hermes_inventory_baseline_id IS NOT DISTINCT FROM updated.hermes_inventory_baseline_id
        AND t.hermes_verified IS NOT DISTINCT FROM updated.hermes_verified
        AND t.hermes_inventory_version IS NOT DISTINCT FROM updated.hermes_inventory_version
        AND t.hermes_expected_token_count IS NOT DISTINCT FROM updated.hermes_expected_token_count
        AND t.hermes_expected_gateway_count IS NOT DISTINCT FROM updated.hermes_expected_gateway_count
        AND t.hermes_started_at_ms IS NOT DISTINCT FROM updated.hermes_started_at_ms
        AND t.hermes_verified_at_ms IS NOT DISTINCT FROM updated.hermes_verified_at_ms) THEN
      RAISE EXCEPTION 'account_deletion_history_conflict' USING ERRCODE='22023';
    END IF;
  END IF;
  IF p_next_status = 'completed' AND updated.caller_kind = 'admin'
     AND NOT EXISTS (
       SELECT 1 FROM public.admin_operation_events AS event
       WHERE event.operation_id = updated.operation_id
         AND event.action = 'user.delete' AND event.stage = 'succeeded'
     ) THEN
    INSERT INTO public.admin_operation_events (
      operation_id, actor_user_id, action, stage, target_user_id, metadata
    ) VALUES (
      updated.operation_id, updated.actor_user_id, 'user.delete', 'succeeded',
      updated.user_id, '{"source":"delete-user-saga"}'::JSONB
    );
  END IF;
  RETURN NEXT updated;
END;
$$;

-- Retains 20260907000716_hermes_account_deletion_stage.sql; only the conflict SQLSTATE changes.
CREATE OR REPLACE FUNCTION public.persist_account_deletion_progress(
  p_operation_id UUID,
  p_lease_token UUID,
  p_progress JSONB
)
RETURNS SETOF public.account_deletion_receipts
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  updated public.account_deletion_receipts%ROWTYPE;
  authority_time TIMESTAMPTZ;
BEGIN
  PERFORM public.require_account_deletion_service_role();
  IF pg_catalog.jsonb_typeof(COALESCE(p_progress, '{}'::JSONB)) <> 'object' THEN
    RAISE EXCEPTION 'invalid_deletion_progress' USING ERRCODE = '22023';
  END IF;
  SELECT receipt.* INTO updated
  FROM public.account_deletion_receipts AS receipt
  WHERE receipt.operation_id = p_operation_id
  FOR UPDATE;
  authority_time := pg_catalog.clock_timestamp();
  IF updated.operation_id IS NULL OR updated.status = 'completed'
     OR p_lease_token IS NULL OR updated.lease_token IS NULL
     OR updated.lease_token IS DISTINCT FROM p_lease_token
     OR updated.lease_expires_at IS NULL
     OR updated.lease_expires_at <= authority_time THEN
    RAISE EXCEPTION 'deletion_lease_lost' USING ERRCODE = 'PT409';
  END IF;
  UPDATE public.account_deletion_receipts AS receipt
  SET progress = receipt.progress || COALESCE(p_progress, '{}'::JSONB),
      lease_expires_at = authority_time + INTERVAL '2 minutes',
      updated_at = pg_catalog.now()
  WHERE receipt.operation_id = p_operation_id
  RETURNING receipt.* INTO updated;
  RETURN NEXT updated;
END;
$$;

-- Retains 20260907000716_hermes_account_deletion_stage.sql; only the conflict SQLSTATE changes.
CREATE OR REPLACE FUNCTION public.snapshot_account_deletion_revenuecat_ids(
  p_operation_id UUID,
  p_lease_token UUID,
  p_customer_ids TEXT[]
)
RETURNS SETOF public.account_deletion_receipts
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  updated public.account_deletion_receipts%ROWTYPE;
  authority_time TIMESTAMPTZ;
BEGIN
  PERFORM public.require_account_deletion_service_role();
  IF p_customer_ids IS NULL OR pg_catalog.cardinality(p_customer_ids) < 1
     OR pg_catalog.cardinality(p_customer_ids) > 64
     OR EXISTS (
       SELECT 1 FROM pg_catalog.unnest(p_customer_ids) AS value
       WHERE value IS NULL OR pg_catalog.btrim(value) = ''
          OR pg_catalog.length(value) > 512
     ) THEN
    RAISE EXCEPTION 'invalid_revenuecat_snapshot' USING ERRCODE = '22023';
  END IF;
  SELECT receipt.* INTO updated
  FROM public.account_deletion_receipts AS receipt
  WHERE receipt.operation_id = p_operation_id
  FOR UPDATE;
  authority_time := pg_catalog.clock_timestamp();
  IF updated.operation_id IS NULL OR updated.status <> 'revenuecat'
     OR p_lease_token IS NULL OR updated.lease_token IS NULL
     OR updated.lease_token IS DISTINCT FROM p_lease_token
     OR updated.lease_expires_at IS NULL
     OR updated.lease_expires_at <= authority_time THEN
    RAISE EXCEPTION 'deletion_lease_lost' USING ERRCODE = 'PT409';
  END IF;
  IF updated.revenuecat_customer_ids IS NULL THEN
    UPDATE public.account_deletion_receipts AS receipt
    SET revenuecat_customer_ids = pg_catalog.to_jsonb(p_customer_ids),
        lease_expires_at = authority_time + INTERVAL '2 minutes',
        updated_at = pg_catalog.now()
    WHERE receipt.operation_id = p_operation_id
    RETURNING receipt.* INTO updated;
  END IF;
  RETURN NEXT updated;
END;
$$;

-- Retains 20261103184244_hermes_binding_migrations.sql; only the conflict SQLSTATE changes.
CREATE OR REPLACE FUNCTION public.delete_account_relational_data(
  p_operation_id UUID,
  p_lease_token UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  deletion public.account_deletion_receipts%ROWTYPE;
  target_user_id UUID;
  current_table TEXT;
  owner_column TEXT;
  deleted_count BIGINT;
  residual_count BIGINT;
  authority_time TIMESTAMPTZ;
  batch_size CONSTANT INTEGER := 500;
  complete BOOLEAN := TRUE;
  counts JSONB := '{}'::JSONB;
  residuals JSONB := '{}'::JSONB;
BEGIN
  PERFORM public.require_account_deletion_service_role();
  PERFORM public.assert_account_deletion_catalog_allowlist();
  SELECT receipt.* INTO deletion
  FROM public.account_deletion_receipts AS receipt
  WHERE receipt.operation_id = p_operation_id
  FOR UPDATE;
  authority_time := pg_catalog.clock_timestamp();
  IF deletion.operation_id IS NULL
     OR deletion.status NOT IN ('relational', 'verifying')
     OR p_lease_token IS NULL OR deletion.lease_token IS NULL
     OR deletion.lease_token IS DISTINCT FROM p_lease_token
     OR deletion.lease_expires_at IS NULL
     OR deletion.lease_expires_at <= authority_time THEN
    RAISE EXCEPTION 'deletion_lease_lost' USING ERRCODE = 'PT409';
  END IF;
  target_user_id := deletion.user_id;
  PERFORM private.try_sync_owner_admission(ARRAY[target_user_id]);

  FOREACH current_table IN ARRAY ARRAY[
    'sync_attachments', 'sync_tool_data', 'sync_agent_memories',
    'sync_agent_runs',
    'sync_agent_skills', 'sync_conversation_preferences', 'sync_agent_skill_files', 'sync_tasks', 'sync_workspace_files',
    'sync_messages', 'sync_conversations', 'sync_folders', 'sync_cost_events',
    'revenuecat_webhook_events', 'user_subscriptions', 'user_devices',
    'sync_session_reset_generations', 'sync_session_ciphertext_capabilities',
    'sync_encryption_reset_guards', 'sync_account_ciphertext_epochs',
    'ai_content_reports', 'developer_contacts', 'app_logs',
    -- Cursor v2's per-user head. Its auth.users FK is ON DELETE CASCADE, so
    -- the row would eventually go anyway, but the sweep deletes and then
    -- residual-verifies every allowlisted table, and a table it never visits
    -- can never be proven empty. The to_regclass guard below skips it
    -- harmlessly while cursor v2 is still undeployed.
    'user_sync_change_heads', 'sync_version_increment_ledger',
    'sync_subscription_refresh_allowances', 'user_ssh_authority',
    'hermes_binding_migrations',
    'user_sync_profiles', 'profiles'
  ] LOOP
    IF pg_catalog.to_regclass('public.' || current_table) IS NULL THEN
      counts := counts || pg_catalog.jsonb_build_object(current_table, 0);
      residuals := residuals || pg_catalog.jsonb_build_object(current_table, 0);
      CONTINUE;
    END IF;
    owner_column := CASE WHEN current_table IN ('user_sync_profiles', 'profiles')
      THEN 'id' ELSE 'user_id' END;
    IF NOT EXISTS (
      SELECT 1 FROM information_schema.columns AS column_info
      WHERE column_info.table_schema = 'public'
        AND column_info.table_name = current_table
        AND column_info.column_name = owner_column
    ) THEN
      IF current_table = 'app_logs' THEN
        counts := counts || pg_catalog.jsonb_build_object(current_table, 0);
        residuals := residuals || pg_catalog.jsonb_build_object(current_table, 0);
        CONTINUE;
      END IF;
      RAISE EXCEPTION 'deletion_owner_column_missing'
        USING ERRCODE = 'P0001', DETAIL = current_table;
    END IF;
    IF current_table = 'app_logs' THEN
      EXECUTE pg_catalog.format(
        'WITH deletion_batch AS ('
        '  SELECT ctid FROM public.%I WHERE %I = $1::TEXT LIMIT $2'
        '), deleted AS ('
        '  DELETE FROM public.%I AS target USING deletion_batch '
        '  WHERE target.ctid = deletion_batch.ctid RETURNING 1'
        ') SELECT count(*) FROM deleted',
        current_table, owner_column, current_table
      ) INTO deleted_count USING target_user_id, batch_size;
      EXECUTE pg_catalog.format(
        'SELECT count(*) FROM ('
        '  SELECT 1 FROM public.%I WHERE %I = $1::TEXT LIMIT 1'
        ') AS bounded_residual',
        current_table, owner_column
      ) INTO residual_count USING target_user_id;
    ELSE
      EXECUTE pg_catalog.format(
        'WITH deletion_batch AS ('
        '  SELECT ctid FROM public.%I WHERE %I = $1 LIMIT $2'
        '), deleted AS ('
        '  DELETE FROM public.%I AS target USING deletion_batch '
        '  WHERE target.ctid = deletion_batch.ctid RETURNING 1'
        ') SELECT count(*) FROM deleted',
        current_table, owner_column, current_table
      ) INTO deleted_count USING target_user_id, batch_size;
      EXECUTE pg_catalog.format(
        'SELECT count(*) FROM ('
        '  SELECT 1 FROM public.%I WHERE %I = $1 LIMIT 1'
        ') AS bounded_residual',
        current_table, owner_column
      ) INTO residual_count USING target_user_id;
    END IF;
    counts := counts || pg_catalog.jsonb_build_object(current_table, deleted_count);
    residuals := residuals
      || pg_catalog.jsonb_build_object(current_table, residual_count);
    complete := complete AND residual_count = 0;
  END LOOP;
  RETURN pg_catalog.jsonb_build_object(
    'complete', complete,
    'deleted', counts,
    'residuals', residuals
  );
END;
$$;

-- Retains 20260907000716_hermes_account_deletion_stage.sql; only the conflict SQLSTATE changes.
CREATE OR REPLACE FUNCTION public.bind_account_deletion_hermes_required(
  p_operation_id UUID,
  p_target_user_id UUID,
  p_caller_kind TEXT,
  p_actor_user_id UUID,
  p_lease_token UUID,
  p_target_origin TEXT,
  p_inventory_baseline_id TEXT
)
RETURNS SETOF public.account_deletion_receipts
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  bound public.account_deletion_receipts%ROWTYPE;
  authority_time TIMESTAMPTZ;
BEGIN
  PERFORM public.require_account_deletion_service_role();
  IF p_operation_id IS NULL OR p_target_user_id IS NULL
     OR p_caller_kind IS NULL OR p_actor_user_id IS NULL THEN
    RAISE EXCEPTION 'invalid_operation_binding' USING ERRCODE = '22023';
  END IF;
  IF NOT public.is_account_deletion_hermes_origin(p_target_origin)
     OR p_inventory_baseline_id IS NULL
     OR pg_catalog.length(p_inventory_baseline_id) NOT BETWEEN 1 AND 128
     OR p_inventory_baseline_id !~ '^[A-Za-z0-9._:-]+$' THEN
    RAISE EXCEPTION 'invalid_hermes_target' USING ERRCODE = '22023';
  END IF;
  SELECT receipt.* INTO bound
  FROM public.account_deletion_receipts AS receipt
  WHERE receipt.operation_id = p_operation_id
  FOR UPDATE;
  IF NOT FOUND OR bound.user_id IS DISTINCT FROM p_target_user_id
     OR bound.caller_kind IS DISTINCT FROM p_caller_kind
     OR bound.actor_user_id IS DISTINCT FROM p_actor_user_id THEN
    RAISE EXCEPTION 'invalid_operation_binding' USING ERRCODE = '22023';
  END IF;
  IF bound.hermes_policy = 'required' THEN
    IF bound.hermes_target_origin IS DISTINCT FROM p_target_origin
       OR bound.hermes_inventory_baseline_id
         IS DISTINCT FROM p_inventory_baseline_id THEN
      RAISE EXCEPTION 'HERMES_TARGET_MISMATCH' USING ERRCODE = 'P0001';
    END IF;
  ELSIF bound.hermes_policy IS DISTINCT FROM 'historical_unknown'
     OR bound.hermes_target_origin IS NOT NULL
     OR bound.hermes_inventory_baseline_id IS NOT NULL THEN
    RAISE EXCEPTION 'HERMES_TARGET_MISMATCH' USING ERRCODE = 'P0001';
  END IF;
  authority_time := pg_catalog.clock_timestamp();
  IF bound.status IS DISTINCT FROM 'hermes' OR p_lease_token IS NULL
     OR bound.lease_token IS NULL
     OR bound.lease_token IS DISTINCT FROM p_lease_token
     OR bound.lease_expires_at IS NULL
     OR bound.lease_expires_at <= authority_time THEN
    RAISE EXCEPTION 'deletion_lease_lost' USING ERRCODE = 'PT409';
  END IF;
  IF bound.hermes_policy = 'required' THEN
    RETURN NEXT bound;
    RETURN;
  END IF;
  UPDATE public.account_deletion_receipts AS receipt
  SET hermes_policy = 'required',
      hermes_target_origin = p_target_origin,
      hermes_inventory_baseline_id = p_inventory_baseline_id,
      updated_at = pg_catalog.now()
  WHERE receipt.operation_id = p_operation_id
  RETURNING receipt.* INTO bound;
  RETURN NEXT bound;
END;
$$;

-- Encrypted run reads share the same reset-generation/format/migration-owner
-- fence as conversations. Compatible reads remain independent of entitlement.
ALTER POLICY "Users can select own agent runs" ON public.sync_agent_runs
  USING (
    (SELECT auth.uid()) = user_id
    AND public.is_sync_read_format_compatible((SELECT auth.uid()))
  );

COMMIT;
