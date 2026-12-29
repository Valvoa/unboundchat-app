-- SPDX-License-Identifier: MIT
-- Durable, resumable account deletion. This is deliberately forward-only: the
-- capability hashes and rows created by 20260719210000 are evolved in place.
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;

ALTER TABLE public.account_deletion_receipts
  DROP CONSTRAINT IF EXISTS account_deletion_receipts_status_check;

ALTER TABLE public.account_deletion_receipts
  ADD COLUMN IF NOT EXISTS operation_id UUID DEFAULT extensions.gen_random_uuid(),
  ADD COLUMN IF NOT EXISTS caller_kind TEXT,
  ADD COLUMN IF NOT EXISTS actor_user_id UUID,
  ADD COLUMN IF NOT EXISTS quiesce_until TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS attempt_count INTEGER NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS last_error_code TEXT,
  ADD COLUMN IF NOT EXISTS lease_token UUID,
  ADD COLUMN IF NOT EXISTS lease_expires_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS revenuecat_customer_ids JSONB,
  ADD COLUMN IF NOT EXISTS progress JSONB NOT NULL DEFAULT '{}'::JSONB,
  ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now();

ALTER TABLE public.account_deletion_receipts
  ALTER COLUMN expires_at DROP NOT NULL,
  ALTER COLUMN expires_at DROP DEFAULT;

UPDATE public.account_deletion_receipts
SET operation_id = COALESCE(operation_id, extensions.gen_random_uuid()),
    caller_kind = COALESCE(caller_kind, 'self'),
    actor_user_id = COALESCE(actor_user_id, user_id),
    -- Legacy "completed" receipts predate exhaustive storage/alias verification,
    -- so they must resume at cleanup rather than being trusted as terminal.
    status = CASE status
      WHEN 'prepared' THEN 'quiescing'
      WHEN 'completed' THEN 'external_storage'
      ELSE status
    END,
    quiesce_until = COALESCE(
      quiesce_until,
      CASE
        WHEN status = 'completed' THEN created_at
        ELSE GREATEST(
          created_at + INTERVAL '18 minutes',
          pg_catalog.now() + INTERVAL '18 minutes'
        )
      END
    ),
    completed_at = NULL,
    expires_at = NULL,
    updated_at = pg_catalog.now();

ALTER TABLE public.account_deletion_receipts
  ALTER COLUMN operation_id SET NOT NULL,
  ALTER COLUMN operation_id SET DEFAULT extensions.gen_random_uuid(),
  ALTER COLUMN caller_kind SET NOT NULL,
  ALTER COLUMN actor_user_id SET NOT NULL,
  ALTER COLUMN quiesce_until SET NOT NULL;

ALTER TABLE public.account_deletion_receipts
  ADD CONSTRAINT account_deletion_receipts_caller_kind_check
    CHECK (caller_kind IN ('self', 'admin')),
  ADD CONSTRAINT account_deletion_receipts_status_check
    CHECK (status IN (
      'quiescing', 'external_storage', 'revenuecat', 'relational',
      'auth', 'verifying', 'completed'
    )),
  ADD CONSTRAINT account_deletion_receipts_attempt_count_check
    CHECK (attempt_count >= 0),
  ADD CONSTRAINT account_deletion_receipts_error_code_check
    CHECK (
      last_error_code IS NULL OR
      last_error_code ~ '^[A-Z][A-Z0-9_]{0,63}$'
    ),
  ADD CONSTRAINT account_deletion_receipts_progress_check
    CHECK (pg_catalog.jsonb_typeof(progress) = 'object'),
  ADD CONSTRAINT account_deletion_receipts_customer_ids_check
    CHECK (
      revenuecat_customer_ids IS NULL OR
      pg_catalog.jsonb_typeof(revenuecat_customer_ids) = 'array'
    ),
  ADD CONSTRAINT account_deletion_receipts_completion_check
    CHECK (
      (status = 'completed' AND completed_at IS NOT NULL AND expires_at IS NOT NULL)
      OR
      (status <> 'completed' AND completed_at IS NULL AND expires_at IS NULL)
    );

-- Receipts carry detailed resumable state for 30 days. The non-cascading
-- tombstone retains only the completed operation binding afterward: delayed
-- writers stay blocked forever and a device returning after the retention
-- window can still prove terminal deletion with its 256-bit capability.
CREATE TABLE IF NOT EXISTS public.account_deletion_tombstones (
  user_id UUID PRIMARY KEY,
  operation_id UUID NOT NULL UNIQUE,
  capability_hash TEXT NOT NULL UNIQUE,
  caller_kind TEXT NOT NULL CHECK (caller_kind IN ('self', 'admin')),
  actor_user_id UUID NOT NULL,
  deleted_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);
ALTER TABLE public.account_deletion_tombstones ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.account_deletion_tombstones
  FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.account_deletion_tombstones
  TO service_role;

-- The non-cascading report/contact tables and legacy text-owned app logs need
-- indexed account probes so bounded deletion and terminal verification do not
-- degrade into full-table scans for large installations.
CREATE INDEX IF NOT EXISTS ai_content_reports_user_id_deletion_idx
  ON public.ai_content_reports (user_id) WHERE user_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS developer_contacts_user_id_deletion_idx
  ON public.developer_contacts (user_id) WHERE user_id IS NOT NULL;
DO $$
BEGIN
  IF pg_catalog.to_regclass('public.app_logs') IS NOT NULL
     AND EXISTS (
       SELECT 1 FROM information_schema.columns AS column_info
       WHERE column_info.table_schema = 'public'
         AND column_info.table_name = 'app_logs'
         AND column_info.column_name = 'user_id'
     ) THEN
    CREATE INDEX IF NOT EXISTS app_logs_user_id_deletion_idx
      ON public.app_logs (user_id) WHERE user_id IS NOT NULL;
  END IF;
END;
$$;

CREATE UNIQUE INDEX IF NOT EXISTS account_deletion_receipts_operation_id_idx
  ON public.account_deletion_receipts (operation_id);
DROP INDEX IF EXISTS public.account_deletion_receipts_capability_hash_idx;
DROP INDEX IF EXISTS public.account_deletion_receipts_expires_at_idx;
CREATE INDEX account_deletion_completed_retention_idx
  ON public.account_deletion_receipts (expires_at)
  WHERE status = 'completed';

ALTER TABLE public.account_deletion_receipts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.account_deletion_receipts
  FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.account_deletion_receipts
  TO service_role;

CREATE OR REPLACE FUNCTION public.require_account_deletion_service_role()
RETURNS VOID
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
BEGIN
  IF COALESCE(auth.role(), pg_catalog.current_setting('request.jwt.claim.role', TRUE), '')
      <> 'service_role' THEN
    RAISE EXCEPTION 'service_role_required' USING ERRCODE = '42501';
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.require_account_deletion_service_role()
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.require_account_deletion_service_role()
  TO service_role;

CREATE OR REPLACE FUNCTION public.begin_account_deletion(
  p_target_user_id UUID,
  p_capability_hash TEXT,
  p_caller_kind TEXT,
  p_actor_user_id UUID
)
RETURNS SETOF public.account_deletion_receipts
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  existing public.account_deletion_receipts%ROWTYPE;
  existing_tombstone public.account_deletion_tombstones%ROWTYPE;
  inserted public.account_deletion_receipts%ROWTYPE;
BEGIN
  PERFORM public.require_account_deletion_service_role();
  PERFORM public.assert_account_deletion_catalog_allowlist();
  IF p_target_user_id IS NULL OR p_actor_user_id IS NULL
     OR p_caller_kind NOT IN ('self', 'admin')
     OR p_capability_hash !~ '^[0-9a-f]{64}$'
     OR (p_caller_kind = 'self' AND p_actor_user_id <> p_target_user_id)
     OR (p_caller_kind = 'admin' AND p_actor_user_id = p_target_user_id) THEN
    RAISE EXCEPTION 'invalid_operation_binding' USING ERRCODE = '22023';
  END IF;

  LOCK TABLE public.account_deletion_receipts,
    public.account_deletion_tombstones IN SHARE ROW EXCLUSIVE MODE;
  SELECT tombstone.* INTO existing_tombstone
  FROM public.account_deletion_tombstones AS tombstone
  WHERE tombstone.user_id = p_target_user_id
     OR tombstone.capability_hash = p_capability_hash
  LIMIT 1
  FOR UPDATE;
  IF FOUND THEN
    -- The edge handler resolves an exact completed binding before calling
    -- this RPC. Direct or racing callers must never recreate a receipt after
    -- the permanent writer tombstone has been established.
    RAISE EXCEPTION 'operation_binding_mismatch' USING ERRCODE = 'P0001';
  END IF;

  SELECT receipt.* INTO existing
  FROM public.account_deletion_receipts AS receipt
  WHERE receipt.user_id = p_target_user_id
     OR receipt.capability_hash = p_capability_hash
  ORDER BY (receipt.user_id = p_target_user_id) DESC
  LIMIT 1
  FOR UPDATE;

  IF FOUND THEN
    IF existing.user_id <> p_target_user_id
       OR existing.capability_hash <> p_capability_hash
       OR existing.caller_kind <> p_caller_kind
       OR existing.actor_user_id <> p_actor_user_id THEN
      RAISE EXCEPTION 'operation_binding_mismatch' USING ERRCODE = 'P0001';
    END IF;
    RETURN NEXT existing;
    RETURN;
  END IF;

  INSERT INTO public.account_deletion_receipts (
    user_id, capability_hash, caller_kind, actor_user_id, status,
    quiesce_until, expires_at
  ) VALUES (
    p_target_user_id, p_capability_hash, p_caller_kind, p_actor_user_id,
    'quiescing', pg_catalog.now() + INTERVAL '18 minutes', NULL
  ) RETURNING * INTO inserted;

  IF p_caller_kind = 'admin' THEN
    INSERT INTO public.admin_operation_events (
      operation_id, actor_user_id, action, stage, target_user_id, metadata
    ) VALUES (
      inserted.operation_id, p_actor_user_id, 'user.delete', 'attempted',
      p_target_user_id, '{"source":"delete-user-saga"}'::JSONB
    );
  END IF;
  RETURN NEXT inserted;
END;
$$;

CREATE OR REPLACE FUNCTION public.acquire_account_deletion_lease(
  p_operation_id UUID,
  p_lease_token UUID
)
RETURNS SETOF public.account_deletion_receipts
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE leased public.account_deletion_receipts%ROWTYPE;
BEGIN
  PERFORM public.require_account_deletion_service_role();
  UPDATE public.account_deletion_receipts AS receipt
  SET lease_token = p_lease_token,
      lease_expires_at = pg_catalog.now() + INTERVAL '2 minutes',
      attempt_count = receipt.attempt_count + 1,
      last_error_code = NULL,
      updated_at = pg_catalog.now()
  WHERE receipt.operation_id = p_operation_id
    AND receipt.status <> 'completed'
    AND (
      receipt.lease_token IS NULL
      OR receipt.lease_expires_at <= pg_catalog.now()
      OR receipt.lease_token = p_lease_token
    )
  RETURNING receipt.* INTO leased;
  IF FOUND THEN RETURN NEXT leased; END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.renew_account_deletion_lease(
  p_operation_id UUID,
  p_lease_token UUID
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM public.require_account_deletion_service_role();
  UPDATE public.account_deletion_receipts
  SET lease_expires_at = pg_catalog.now() + INTERVAL '2 minutes',
      updated_at = pg_catalog.now()
  WHERE operation_id = p_operation_id
    AND lease_token = p_lease_token
    AND lease_expires_at > pg_catalog.now()
    AND status <> 'completed';
  RETURN FOUND;
END;
$$;

CREATE OR REPLACE FUNCTION public.release_account_deletion_lease(
  p_operation_id UUID,
  p_lease_token UUID
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM public.require_account_deletion_service_role();
  UPDATE public.account_deletion_receipts
  SET lease_token = NULL, lease_expires_at = NULL, updated_at = pg_catalog.now()
  WHERE operation_id = p_operation_id AND lease_token = p_lease_token;
END;
$$;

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
DECLARE updated public.account_deletion_receipts%ROWTYPE;
BEGIN
  PERFORM public.require_account_deletion_service_role();
  IF pg_catalog.jsonb_typeof(COALESCE(p_progress, '{}'::JSONB)) <> 'object'
     OR NOT (
       (p_expected_status = 'quiescing' AND p_next_status = 'external_storage') OR
       (p_expected_status = 'external_storage' AND p_next_status = 'revenuecat') OR
       (p_expected_status = 'revenuecat' AND p_next_status = 'relational') OR
       (p_expected_status = 'relational' AND p_next_status = 'auth') OR
       (p_expected_status = 'auth' AND p_next_status = 'verifying') OR
       (p_expected_status = 'verifying' AND p_next_status = 'completed')
     ) THEN
    RAISE EXCEPTION 'invalid_deletion_checkpoint' USING ERRCODE = '22023';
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
        THEN NULL ELSE pg_catalog.now() + INTERVAL '2 minutes' END,
      last_error_code = NULL,
      updated_at = pg_catalog.now()
  WHERE receipt.operation_id = p_operation_id
    AND receipt.status = p_expected_status
    AND receipt.lease_token = p_lease_token
    AND receipt.lease_expires_at > pg_catalog.now()
  RETURNING receipt.* INTO updated;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'deletion_lease_or_checkpoint_lost' USING ERRCODE = '40001';
  END IF;

  IF p_next_status = 'completed' THEN
    INSERT INTO public.account_deletion_tombstones (
      user_id, operation_id, capability_hash, caller_kind, actor_user_id,
      deleted_at
    ) VALUES (
      updated.user_id, updated.operation_id, updated.capability_hash,
      updated.caller_kind, updated.actor_user_id, updated.completed_at
    )
    ON CONFLICT (user_id) DO UPDATE
    SET operation_id = EXCLUDED.operation_id,
        capability_hash = EXCLUDED.capability_hash,
        caller_kind = EXCLUDED.caller_kind,
        actor_user_id = EXCLUDED.actor_user_id,
        deleted_at = LEAST(
          public.account_deletion_tombstones.deleted_at,
          EXCLUDED.deleted_at
        );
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
DECLARE updated public.account_deletion_receipts%ROWTYPE;
BEGIN
  PERFORM public.require_account_deletion_service_role();
  IF pg_catalog.jsonb_typeof(COALESCE(p_progress, '{}'::JSONB)) <> 'object' THEN
    RAISE EXCEPTION 'invalid_deletion_progress' USING ERRCODE = '22023';
  END IF;
  UPDATE public.account_deletion_receipts AS receipt
  SET progress = receipt.progress || COALESCE(p_progress, '{}'::JSONB),
      lease_expires_at = pg_catalog.now() + INTERVAL '2 minutes',
      updated_at = pg_catalog.now()
  WHERE receipt.operation_id = p_operation_id
    AND receipt.status <> 'completed'
    AND receipt.lease_token = p_lease_token
    AND receipt.lease_expires_at > pg_catalog.now()
  RETURNING receipt.* INTO updated;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'deletion_lease_lost' USING ERRCODE = '40001';
  END IF;
  RETURN NEXT updated;
END;
$$;

CREATE OR REPLACE FUNCTION public.purge_expired_account_deletion_receipts()
RETURNS BIGINT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE purged BIGINT;
BEGIN
  PERFORM public.require_account_deletion_service_role();
  WITH expired_batch AS (
    SELECT receipt.ctid
    FROM public.account_deletion_receipts AS receipt
    WHERE receipt.status = 'completed'
      AND receipt.expires_at <= pg_catalog.now()
      AND EXISTS (
        SELECT 1 FROM public.account_deletion_tombstones AS tombstone
        WHERE tombstone.user_id = receipt.user_id
          AND tombstone.operation_id = receipt.operation_id
          AND tombstone.capability_hash = receipt.capability_hash
      )
    ORDER BY receipt.expires_at
    LIMIT 500
  )
  DELETE FROM public.account_deletion_receipts AS receipt
  USING expired_batch
  WHERE receipt.ctid = expired_batch.ctid;
  GET DIAGNOSTICS purged = ROW_COUNT;
  RETURN purged;
END;
$$;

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
DECLARE updated public.account_deletion_receipts%ROWTYPE;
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
  UPDATE public.account_deletion_receipts AS receipt
  SET revenuecat_customer_ids = pg_catalog.to_jsonb(p_customer_ids),
      lease_expires_at = pg_catalog.now() + INTERVAL '2 minutes',
      updated_at = pg_catalog.now()
  WHERE receipt.operation_id = p_operation_id
    AND receipt.status = 'revenuecat'
    AND receipt.revenuecat_customer_ids IS NULL
    AND receipt.lease_token = p_lease_token
    AND receipt.lease_expires_at > pg_catalog.now()
  RETURNING receipt.* INTO updated;
  IF NOT FOUND THEN
    SELECT receipt.* INTO updated
    FROM public.account_deletion_receipts AS receipt
    WHERE receipt.operation_id = p_operation_id
      AND receipt.status = 'revenuecat'
      AND receipt.lease_token = p_lease_token
      AND receipt.lease_expires_at > pg_catalog.now();
  END IF;
  IF updated.operation_id IS NULL THEN
    RAISE EXCEPTION 'deletion_lease_lost' USING ERRCODE = '40001';
  END IF;
  RETURN NEXT updated;
END;
$$;

CREATE OR REPLACE FUNCTION public.record_account_deletion_failure(
  p_operation_id UUID,
  p_lease_token UUID,
  p_error_code TEXT
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE failed public.account_deletion_receipts%ROWTYPE;
BEGIN
  PERFORM public.require_account_deletion_service_role();
  IF p_error_code !~ '^[A-Z][A-Z0-9_]{0,63}$' THEN
    RAISE EXCEPTION 'invalid_error_code' USING ERRCODE = '22023';
  END IF;
  UPDATE public.account_deletion_receipts AS receipt
  SET last_error_code = p_error_code,
      lease_token = NULL,
      lease_expires_at = NULL,
      updated_at = pg_catalog.now()
  WHERE receipt.operation_id = p_operation_id
    AND receipt.lease_token = p_lease_token
    AND receipt.lease_expires_at > pg_catalog.now()
    AND receipt.status <> 'completed'
  RETURNING receipt.* INTO failed;
  IF FOUND AND failed.caller_kind = 'admin' THEN
    INSERT INTO public.admin_operation_events (
      operation_id, actor_user_id, action, stage, target_user_id, error_code,
      metadata
    ) VALUES (
      failed.operation_id, failed.actor_user_id, 'user.delete', 'failed',
      failed.user_id, p_error_code, '{"source":"delete-user-saga"}'::JSONB
    );
  END IF;
END;
$$;

-- Fail closed if a future UUID user-owner table is added without being added
-- to the deletion inventory. Saga and admin-audit rows are intentional
-- survivors. Device-only analytics are not inferred to belong to an account.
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
    'sync_agent_memories', 'sync_cost_events', 'user_subscriptions',
    'user_devices', 'sync_encryption_reset_guards',
    'sync_session_reset_generations', 'sync_session_ciphertext_capabilities',
    'sync_account_ciphertext_epochs', 'revenuecat_webhook_events',
    'ai_content_reports', 'developer_contacts', 'app_logs',
    -- Created by 20260724140000 (cursor v2). It carries user_id and an
    -- auth.users FK, so omitting it makes this assertion raise
    -- `unallowlisted_user_table` and every account deletion fails before it
    -- starts. Listing it here is safe whether or not cursor v2 has deployed:
    -- the assertion only inspects tables that actually exist.
    'user_sync_change_heads'
  ];
  survivor_tables CONSTANT TEXT[] := ARRAY[
    'account_deletion_receipts', 'account_deletion_tombstones',
    'admin_operation_events'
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
  target_user_id UUID;
  current_table TEXT;
  owner_column TEXT;
  deleted_count BIGINT;
  residual_count BIGINT;
  batch_size CONSTANT INTEGER := 500;
  complete BOOLEAN := TRUE;
  counts JSONB := '{}'::JSONB;
  residuals JSONB := '{}'::JSONB;
BEGIN
  PERFORM public.require_account_deletion_service_role();
  PERFORM public.assert_account_deletion_catalog_allowlist();
  SELECT receipt.user_id INTO target_user_id
  FROM public.account_deletion_receipts AS receipt
  WHERE receipt.operation_id = p_operation_id
    AND receipt.status = 'relational'
    AND receipt.lease_token = p_lease_token
    AND receipt.lease_expires_at > pg_catalog.now()
  FOR UPDATE;
  IF target_user_id IS NULL THEN
    RAISE EXCEPTION 'deletion_lease_lost' USING ERRCODE = '40001';
  END IF;

  FOREACH current_table IN ARRAY ARRAY[
    'sync_attachments', 'sync_tool_data', 'sync_agent_memories',
    'sync_messages', 'sync_conversations', 'sync_folders', 'sync_cost_events',
    'revenuecat_webhook_events', 'user_subscriptions', 'user_devices',
    'sync_session_reset_generations', 'sync_session_ciphertext_capabilities',
    'sync_encryption_reset_guards', 'sync_account_ciphertext_epochs',
    'ai_content_reports', 'developer_contacts', 'app_logs',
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
    'sync_messages', 'sync_conversations', 'sync_folders', 'sync_cost_events',
    'revenuecat_webhook_events', 'user_subscriptions', 'user_devices',
    'sync_session_reset_generations', 'sync_session_ciphertext_capabilities',
    'sync_encryption_reset_guards', 'sync_account_ciphertext_epochs',
    'ai_content_reports', 'developer_contacts', 'app_logs',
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

-- Existing RLS and sync-blob-storage already call this predicate. Adding the
-- saga check therefore blocks database writers and new signed uploads without
-- changing sync-blob-storage source.
CREATE OR REPLACE FUNCTION public.is_sync_profile_active(check_user_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF auth.uid() IS NULL OR auth.uid() <> check_user_id THEN
    RETURN FALSE;
  END IF;
  -- A receipt blocks in-progress operations; the permanent minimal tombstone
  -- keeps the guard closed after resumable receipt state is purged.
  IF EXISTS (
    SELECT 1 FROM public.account_deletion_receipts AS deletion
    WHERE deletion.user_id = check_user_id
    UNION ALL
    SELECT 1 FROM public.account_deletion_tombstones AS tombstone
    WHERE tombstone.user_id = check_user_id
  ) THEN
    RETURN FALSE;
  END IF;
  IF NOT public.is_current_sync_session_generation(check_user_id) THEN
    RETURN FALSE;
  END IF;
  RETURN EXISTS (
    SELECT 1 FROM public.user_sync_profiles AS profile
    WHERE profile.id = check_user_id
      AND COALESCE(profile.is_deleted, FALSE) = FALSE
      AND profile.encryption_salt IS NOT NULL
      AND pg_catalog.btrim(profile.encryption_salt) <> ''
      AND profile.encryption_salt <> 'DELETED'
  );
END;
$$;
REVOKE ALL ON FUNCTION public.is_sync_profile_active(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_sync_profile_active(UUID) TO authenticated;

CREATE OR REPLACE FUNCTION public.reject_sync_write_during_account_deletion()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  new_target_user_id UUID;
  old_target_user_id UUID;
BEGIN
  new_target_user_id := CASE
    WHEN NULLIF(
      CASE WHEN TG_TABLE_NAME IN ('user_sync_profiles', 'profiles')
        THEN pg_catalog.to_jsonb(NEW) ->> 'id'
        ELSE pg_catalog.to_jsonb(NEW) ->> 'user_id'
      END,
      ''
    ) ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
    THEN NULLIF(
      CASE WHEN TG_TABLE_NAME IN ('user_sync_profiles', 'profiles')
        THEN pg_catalog.to_jsonb(NEW) ->> 'id'
        ELSE pg_catalog.to_jsonb(NEW) ->> 'user_id'
      END,
      ''
    )::UUID
    ELSE NULL
  END;
  IF TG_OP = 'UPDATE' THEN
    old_target_user_id := CASE
      WHEN NULLIF(
        CASE WHEN TG_TABLE_NAME IN ('user_sync_profiles', 'profiles')
          THEN pg_catalog.to_jsonb(OLD) ->> 'id'
          ELSE pg_catalog.to_jsonb(OLD) ->> 'user_id'
        END,
        ''
      ) ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
      THEN NULLIF(
        CASE WHEN TG_TABLE_NAME IN ('user_sync_profiles', 'profiles')
          THEN pg_catalog.to_jsonb(OLD) ->> 'id'
          ELSE pg_catalog.to_jsonb(OLD) ->> 'user_id'
        END,
        ''
      )::UUID
      ELSE NULL
    END;
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.account_deletion_receipts AS deletion
    WHERE deletion.user_id IN (new_target_user_id, old_target_user_id)
    UNION ALL
    SELECT 1 FROM public.account_deletion_tombstones AS tombstone
    WHERE tombstone.user_id IN (new_target_user_id, old_target_user_id)
  ) THEN
    RAISE EXCEPTION 'account_deletion_in_progress' USING ERRCODE = '55000';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.reject_sync_write_during_account_deletion()
  FROM PUBLIC, anon, authenticated;

DO $$
DECLARE
  current_table TEXT;
  owner_column TEXT;
BEGIN
  FOREACH current_table IN ARRAY ARRAY[
    'profiles', 'user_sync_profiles', 'sync_folders', 'sync_conversations',
    'sync_messages', 'sync_attachments', 'sync_tool_data',
    'sync_agent_memories', 'sync_cost_events', 'user_subscriptions',
    'user_devices', 'sync_encryption_reset_guards',
    'sync_session_reset_generations', 'sync_session_ciphertext_capabilities',
    'sync_account_ciphertext_epochs', 'revenuecat_webhook_events',
    'ai_content_reports', 'developer_contacts', 'app_logs'
  ] LOOP
    owner_column := CASE WHEN current_table IN ('user_sync_profiles', 'profiles')
      THEN 'id' ELSE 'user_id' END;
    IF pg_catalog.to_regclass('public.' || current_table) IS NOT NULL
       AND EXISTS (
         SELECT 1 FROM information_schema.columns AS column_info
         WHERE column_info.table_schema = 'public'
           AND column_info.table_name = current_table
           AND column_info.column_name = owner_column
       ) THEN
      EXECUTE pg_catalog.format(
        'DROP TRIGGER IF EXISTS reject_account_deletion_writes ON public.%I',
        current_table
      );
      EXECUTE pg_catalog.format(
        'CREATE TRIGGER reject_account_deletion_writes '
        'BEFORE INSERT OR UPDATE ON public.%I FOR EACH ROW '
        'EXECUTE FUNCTION public.reject_sync_write_during_account_deletion()',
        current_table
      );
    END IF;
  END LOOP;
END;
$$;

DO $$
DECLARE function_signature TEXT;
BEGIN
  FOREACH function_signature IN ARRAY ARRAY[
    'public.begin_account_deletion(uuid,text,text,uuid)',
    'public.acquire_account_deletion_lease(uuid,uuid)',
    'public.renew_account_deletion_lease(uuid,uuid)',
    'public.release_account_deletion_lease(uuid,uuid)',
    'public.checkpoint_account_deletion(uuid,uuid,text,text,jsonb)',
    'public.persist_account_deletion_progress(uuid,uuid,jsonb)',
    'public.purge_expired_account_deletion_receipts()',
    'public.snapshot_account_deletion_revenuecat_ids(uuid,uuid,text[])',
    'public.record_account_deletion_failure(uuid,uuid,text)',
    'public.assert_account_deletion_catalog_allowlist()',
    'public.delete_account_relational_data(uuid,uuid)',
    'public.account_deletion_relational_residuals(uuid)'
  ] LOOP
    EXECUTE pg_catalog.format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated',
      function_signature);
    EXECUTE pg_catalog.format('GRANT EXECUTE ON FUNCTION %s TO service_role',
      function_signature);
  END LOOP;
END;
$$;
