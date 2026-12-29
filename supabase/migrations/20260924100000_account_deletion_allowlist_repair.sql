-- SPDX-License-Identifier: MIT
-- Two newer user-owned tables were missing from the deletion catalog, so its
-- fail-closed check stopped every deletion before cleanup began. Any future
-- public table with user_id or an auth.users FK must be added to this catalog
-- and the cleanup inventories; the full-chain PGlite test enforces the check.

BEGIN;

CREATE OR REPLACE FUNCTION public.assert_account_deletion_catalog_allowlist()
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  unknown_table TEXT;
  allowed_tables CONSTANT TEXT[] := ARRAY[
    'profiles', 'user_sync_profiles', 'sync_folders', 'sync_conversations',
    'sync_messages', 'sync_attachments', 'sync_tool_data',
    'sync_agent_memories', 'sync_agent_runs', 'sync_cost_events',
    'user_subscriptions',
    'user_devices', 'sync_encryption_reset_guards',
    'sync_session_reset_generations', 'sync_session_ciphertext_capabilities',
    'sync_account_ciphertext_epochs', 'revenuecat_webhook_events',
    'ai_content_reports', 'developer_contacts', 'app_logs',
    -- Created by 20260724140000 (cursor v2). It carries user_id and an
    -- auth.users FK, so omitting it makes this assertion raise
    -- `unallowlisted_user_table` and every account deletion fails before it
    -- starts. Listing it here is safe whether or not cursor v2 has deployed:
    -- the assertion only inspects tables that actually exist.
    'user_sync_change_heads',
    'sync_version_increment_ledger',
    'sync_subscription_refresh_allowances'
  ];
  survivor_tables CONSTANT TEXT[] := ARRAY[
    'account_deletion_receipts', 'account_deletion_tombstones',
    'admin_operation_events',
    'account_deletion_hermes_frozen_authority', 'account_deletion_hermes_v2_proofs'
  ];
BEGIN
  PERFORM public.require_account_deletion_service_role();
  SELECT column_info.table_name INTO unknown_table
  FROM information_schema.columns AS column_info
  JOIN information_schema.tables AS table_info
    ON table_info.table_schema = column_info.table_schema
   AND table_info.table_name = column_info.table_name
  WHERE column_info.table_schema = 'public'
    AND table_info.table_type = 'BASE TABLE'
    AND column_info.column_name = 'user_id'
    AND NOT (column_info.table_name = ANY(allowed_tables || survivor_tables))
  ORDER BY column_info.table_name
  LIMIT 1;
  IF unknown_table IS NOT NULL THEN
    RAISE EXCEPTION 'unallowlisted_user_table'
      USING ERRCODE = 'P0001', DETAIL = unknown_table;
  END IF;

  SELECT relation.relname INTO unknown_table
  FROM pg_catalog.pg_constraint AS constraint_info
  JOIN pg_catalog.pg_class AS relation
    ON relation.oid = constraint_info.conrelid
  JOIN pg_catalog.pg_namespace AS namespace
    ON namespace.oid = relation.relnamespace
  WHERE constraint_info.contype = 'f'
    AND constraint_info.confrelid = 'auth.users'::pg_catalog.regclass
    AND namespace.nspname = 'public'
    AND NOT (relation.relname = ANY(allowed_tables || survivor_tables))
  ORDER BY relation.relname
  LIMIT 1;
  IF unknown_table IS NOT NULL THEN
    RAISE EXCEPTION 'unallowlisted_auth_user_table'
      USING ERRCODE = 'P0001', DETAIL = unknown_table;
  END IF;
END;
$$;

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
    RAISE EXCEPTION 'deletion_lease_lost' USING ERRCODE = '40001';
  END IF;
  target_user_id := deletion.user_id;

  FOREACH current_table IN ARRAY ARRAY[
    'sync_attachments', 'sync_tool_data', 'sync_agent_memories',
    'sync_agent_runs',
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
    'sync_subscription_refresh_allowances',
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

CREATE OR REPLACE FUNCTION public.account_deletion_relational_residuals(
  p_operation_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target_user_id UUID;
  current_table TEXT;
  owner_column TEXT;
  residual_count BIGINT;
  counts JSONB := '{}'::JSONB;
BEGIN
  PERFORM public.require_account_deletion_service_role();
  PERFORM public.assert_account_deletion_catalog_allowlist();
  SELECT user_id INTO target_user_id
  FROM public.account_deletion_receipts
  WHERE operation_id = p_operation_id;
  IF target_user_id IS NULL THEN
    RAISE EXCEPTION 'deletion_operation_missing' USING ERRCODE = '22023';
  END IF;
  FOREACH current_table IN ARRAY ARRAY[
    'sync_attachments', 'sync_tool_data', 'sync_agent_memories',
    'sync_agent_runs',
    'sync_messages', 'sync_conversations', 'sync_folders', 'sync_cost_events',
    'revenuecat_webhook_events', 'user_subscriptions', 'user_devices',
    'sync_session_reset_generations', 'sync_session_ciphertext_capabilities',
    'sync_encryption_reset_guards', 'sync_account_ciphertext_epochs',
    'ai_content_reports', 'developer_contacts', 'app_logs',
    'user_sync_change_heads', 'sync_version_increment_ledger',
    'sync_subscription_refresh_allowances',
    'user_sync_profiles', 'profiles'
  ] LOOP
    IF pg_catalog.to_regclass('public.' || current_table) IS NULL THEN
      counts := counts || pg_catalog.jsonb_build_object(current_table, 0);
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
        CONTINUE;
      END IF;
      RAISE EXCEPTION 'deletion_owner_column_missing'
        USING ERRCODE = 'P0001', DETAIL = current_table;
    END IF;
    IF current_table = 'app_logs' THEN
      EXECUTE pg_catalog.format(
        'SELECT count(*) FROM ('
        '  SELECT 1 FROM public.%I WHERE %I = $1::TEXT LIMIT 1'
        ') AS bounded_residual',
        current_table, owner_column
      ) INTO residual_count USING target_user_id;
    ELSE
      EXECUTE pg_catalog.format(
        'SELECT count(*) FROM ('
        '  SELECT 1 FROM public.%I WHERE %I = $1 LIMIT 1'
        ') AS bounded_residual',
        current_table, owner_column
      ) INTO residual_count USING target_user_id;
    END IF;
    counts := counts || pg_catalog.jsonb_build_object(current_table, residual_count);
  END LOOP;
  RETURN counts;
END;
$$;


REVOKE ALL ON FUNCTION public.assert_account_deletion_catalog_allowlist()
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.assert_account_deletion_catalog_allowlist()
  TO service_role;
REVOKE ALL ON FUNCTION public.delete_account_relational_data(UUID, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.delete_account_relational_data(UUID, UUID)
  TO service_role;
REVOKE ALL ON FUNCTION public.account_deletion_relational_residuals(UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.account_deletion_relational_residuals(UUID)
  TO service_role;

COMMIT;
