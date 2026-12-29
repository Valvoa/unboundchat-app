-- SPDX-License-Identifier: MIT
-- Hermes terminal cleanup becomes part of the durable account-deletion proof.
-- Production rollout must stop and drain old delete-user requests as well as
-- leases before applying this migration. SQL can prove only the lease half.
BEGIN;

DO $$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM public.account_deletion_receipts AS receipt
    WHERE receipt.lease_token IS NOT NULL
      AND receipt.lease_expires_at > pg_catalog.now()
  ) THEN
    RAISE EXCEPTION 'account_deletion_live_lease'
      USING ERRCODE = '55000';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.is_account_deletion_hermes_origin(
  candidate TEXT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
IMMUTABLE
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  authority TEXT;
  host TEXT;
  port_text TEXT;
BEGIN
  IF candidate IS NULL
     OR candidate <> pg_catalog.btrim(candidate)
     OR pg_catalog.length(candidate) > 2048
     OR candidate !~ '^https://[a-z0-9.-]+(:[1-9][0-9]{0,4})?$' THEN
    RETURN FALSE;
  END IF;
  authority := pg_catalog.substr(candidate, 9);
  host := pg_catalog.split_part(authority, ':', 1);
  IF host = '' OR host LIKE '.%' OR host LIKE '%.' OR host LIKE '%..%'
     OR EXISTS (
       SELECT 1
       FROM pg_catalog.unnest(pg_catalog.string_to_array(host, '.')) AS label
       WHERE label = '' OR pg_catalog.length(label) > 63
          OR label LIKE '-%' OR label LIKE '%-'
     ) THEN
    RETURN FALSE;
  END IF;
  IF pg_catalog.strpos(authority, ':') > 0 THEN
    port_text := pg_catalog.split_part(authority, ':', 2);
    -- URL.origin removes the default HTTPS port, so retaining :443 would not
    -- be the same canonical spelling enforced by the relay client.
    IF port_text::INTEGER = 443 OR port_text::INTEGER > 65535 THEN
      RETURN FALSE;
    END IF;
  END IF;
  RETURN TRUE;
EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
  RETURN FALSE;
END;
$$;

ALTER TABLE public.account_deletion_receipts
  DROP CONSTRAINT IF EXISTS account_deletion_receipts_status_check;

ALTER TABLE public.account_deletion_receipts
  ADD COLUMN IF NOT EXISTS hermes_policy TEXT NOT NULL
    DEFAULT 'historical_unknown',
  ADD COLUMN IF NOT EXISTS hermes_target_origin TEXT,
  ADD COLUMN IF NOT EXISTS hermes_inventory_baseline_id TEXT,
  ADD COLUMN IF NOT EXISTS hermes_verified BOOLEAN NOT NULL DEFAULT FALSE,
  ADD COLUMN IF NOT EXISTS hermes_inventory_version INTEGER,
  ADD COLUMN IF NOT EXISTS hermes_expected_token_count BIGINT,
  ADD COLUMN IF NOT EXISTS hermes_expected_gateway_count BIGINT,
  ADD COLUMN IF NOT EXISTS hermes_started_at_ms BIGINT,
  ADD COLUMN IF NOT EXISTS hermes_verified_at_ms BIGINT;

ALTER TABLE public.account_deletion_tombstones
  ADD COLUMN IF NOT EXISTS hermes_policy TEXT NOT NULL
    DEFAULT 'historical_unknown',
  ADD COLUMN IF NOT EXISTS hermes_target_origin TEXT,
  ADD COLUMN IF NOT EXISTS hermes_inventory_baseline_id TEXT,
  ADD COLUMN IF NOT EXISTS hermes_verified BOOLEAN NOT NULL DEFAULT FALSE,
  ADD COLUMN IF NOT EXISTS hermes_inventory_version INTEGER,
  ADD COLUMN IF NOT EXISTS hermes_expected_token_count BIGINT,
  ADD COLUMN IF NOT EXISTS hermes_expected_gateway_count BIGINT,
  ADD COLUMN IF NOT EXISTS hermes_started_at_ms BIGINT,
  ADD COLUMN IF NOT EXISTS hermes_verified_at_ms BIGINT;

-- With requests drained, unfinished old Auth work is safe to move backward.
-- The prior state and migration time remain in progress for operator audit.
UPDATE public.account_deletion_receipts AS receipt
SET status = 'hermes',
    progress = receipt.progress || pg_catalog.jsonb_build_object(
      'hermes_original_status', receipt.status,
      'hermes_migrated_at', pg_catalog.now()
    ),
    lease_token = NULL,
    lease_expires_at = NULL,
    updated_at = pg_catalog.now()
WHERE receipt.status IN ('auth', 'verifying')
  AND receipt.hermes_verified = FALSE;

ALTER TABLE public.account_deletion_receipts
  ADD CONSTRAINT account_deletion_receipts_status_check
    CHECK (status IN (
      'quiescing', 'external_storage', 'revenuecat', 'relational',
      'hermes', 'auth', 'verifying', 'completed'
    )),
  ADD CONSTRAINT account_deletion_receipts_hermes_policy_check
    CHECK (hermes_policy IN (
      'required', 'pre_hermes_not_applicable', 'historical_unknown'
    )),
  ADD CONSTRAINT account_deletion_receipts_hermes_binding_check
    CHECK (
      (hermes_policy = 'required'
        AND public.is_account_deletion_hermes_origin(hermes_target_origin)
        AND hermes_inventory_baseline_id IS NOT NULL
        AND pg_catalog.length(hermes_inventory_baseline_id) BETWEEN 1 AND 128
        AND hermes_inventory_baseline_id ~ '^[A-Za-z0-9._:-]+$')
      OR
      (hermes_policy IN ('pre_hermes_not_applicable', 'historical_unknown')
        AND hermes_target_origin IS NULL
        AND hermes_inventory_baseline_id IS NULL)
    ),
  ADD CONSTRAINT account_deletion_receipts_hermes_proof_check
    CHECK (
      (hermes_verified = FALSE
        AND hermes_inventory_version IS NULL
        AND hermes_expected_token_count IS NULL
        AND hermes_expected_gateway_count IS NULL
        AND hermes_started_at_ms IS NULL
        AND hermes_verified_at_ms IS NULL)
      OR
      (hermes_verified = TRUE
        AND hermes_policy = 'required'
        AND hermes_inventory_version = 1
        AND hermes_expected_token_count IS NOT NULL
        AND hermes_expected_token_count BETWEEN 0 AND 9007199254740991
        AND hermes_expected_gateway_count IS NOT NULL
        AND hermes_expected_gateway_count BETWEEN 0 AND 9007199254740991
        AND hermes_started_at_ms IS NOT NULL
        AND hermes_started_at_ms BETWEEN 0 AND 9007199254740991
        AND hermes_verified_at_ms IS NOT NULL
        AND hermes_verified_at_ms BETWEEN hermes_started_at_ms
          AND 9007199254740991)
    ),
  ADD CONSTRAINT account_deletion_receipts_hermes_stage_check
    CHECK (
      (hermes_verified = FALSE OR status IN ('auth', 'verifying', 'completed'))
      AND
      (status NOT IN ('auth', 'verifying')
        OR hermes_policy = 'pre_hermes_not_applicable'
        OR (hermes_policy = 'required' AND hermes_verified = TRUE))
      AND
      (status <> 'completed'
        OR hermes_policy IN ('historical_unknown', 'pre_hermes_not_applicable')
        OR (hermes_policy = 'required' AND hermes_verified = TRUE))
    );

ALTER TABLE public.account_deletion_tombstones
  ADD CONSTRAINT account_deletion_tombstones_hermes_policy_check
    CHECK (hermes_policy IN (
      'required', 'pre_hermes_not_applicable', 'historical_unknown'
    )),
  ADD CONSTRAINT account_deletion_tombstones_hermes_binding_check
    CHECK (
      (hermes_policy = 'required'
        AND public.is_account_deletion_hermes_origin(hermes_target_origin)
        AND hermes_inventory_baseline_id IS NOT NULL
        AND pg_catalog.length(hermes_inventory_baseline_id) BETWEEN 1 AND 128
        AND hermes_inventory_baseline_id ~ '^[A-Za-z0-9._:-]+$')
      OR
      (hermes_policy IN ('pre_hermes_not_applicable', 'historical_unknown')
        AND hermes_target_origin IS NULL
        AND hermes_inventory_baseline_id IS NULL)
    ),
  ADD CONSTRAINT account_deletion_tombstones_hermes_proof_check
    CHECK (
      (hermes_policy IN ('historical_unknown', 'pre_hermes_not_applicable')
        AND hermes_verified = FALSE
        AND hermes_inventory_version IS NULL
        AND hermes_expected_token_count IS NULL
        AND hermes_expected_gateway_count IS NULL
        AND hermes_started_at_ms IS NULL
        AND hermes_verified_at_ms IS NULL)
      OR
      (hermes_policy = 'required'
        AND hermes_verified = TRUE
        AND hermes_inventory_version = 1
        AND hermes_expected_token_count IS NOT NULL
        AND hermes_expected_token_count BETWEEN 0 AND 9007199254740991
        AND hermes_expected_gateway_count IS NOT NULL
        AND hermes_expected_gateway_count BETWEEN 0 AND 9007199254740991
        AND hermes_started_at_ms IS NOT NULL
        AND hermes_started_at_ms BETWEEN 0 AND 9007199254740991
        AND hermes_verified_at_ms IS NOT NULL
        AND hermes_verified_at_ms BETWEEN hermes_started_at_ms
          AND 9007199254740991)
    );

CREATE OR REPLACE FUNCTION public.enforce_account_deletion_hermes_immutability()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE authority_time TIMESTAMPTZ;
BEGIN
  IF TG_TABLE_NAME = 'account_deletion_tombstones'
     AND (
       NEW.hermes_policy IS DISTINCT FROM OLD.hermes_policy
       OR NEW.hermes_target_origin IS DISTINCT FROM OLD.hermes_target_origin
       OR NEW.hermes_inventory_baseline_id
         IS DISTINCT FROM OLD.hermes_inventory_baseline_id
       OR NEW.hermes_verified IS DISTINCT FROM OLD.hermes_verified
       OR NEW.hermes_inventory_version IS DISTINCT FROM OLD.hermes_inventory_version
       OR NEW.hermes_expected_token_count
         IS DISTINCT FROM OLD.hermes_expected_token_count
       OR NEW.hermes_expected_gateway_count
         IS DISTINCT FROM OLD.hermes_expected_gateway_count
       OR NEW.hermes_started_at_ms IS DISTINCT FROM OLD.hermes_started_at_ms
       OR NEW.hermes_verified_at_ms IS DISTINCT FROM OLD.hermes_verified_at_ms
     ) THEN
    RAISE EXCEPTION 'account_deletion_hermes_binding_immutable'
      USING ERRCODE = '55000';
  END IF;
  IF NEW.hermes_policy IS NOT DISTINCT FROM OLD.hermes_policy
     AND NEW.hermes_target_origin IS NOT DISTINCT FROM OLD.hermes_target_origin
     AND NEW.hermes_inventory_baseline_id
       IS NOT DISTINCT FROM OLD.hermes_inventory_baseline_id THEN
    RETURN NEW;
  END IF;
  IF TG_TABLE_NAME = 'account_deletion_receipts'
     AND OLD.status = 'hermes' AND NEW.status = 'hermes'
     AND OLD.hermes_policy = 'historical_unknown'
     AND OLD.hermes_target_origin IS NULL
     AND OLD.hermes_inventory_baseline_id IS NULL
     AND NEW.hermes_policy = 'required'
     AND public.is_account_deletion_hermes_origin(NEW.hermes_target_origin)
     AND NEW.hermes_inventory_baseline_id IS NOT NULL
     AND pg_catalog.length(NEW.hermes_inventory_baseline_id) BETWEEN 1 AND 128
     AND NEW.hermes_inventory_baseline_id ~ '^[A-Za-z0-9._:-]+$'
     AND OLD.lease_token IS NOT NULL
     AND NEW.lease_token IS NOT DISTINCT FROM OLD.lease_token
     AND OLD.lease_expires_at IS NOT NULL THEN
    -- PostgreSQL holds the row lock before a BEFORE ROW trigger runs. Read the
    -- wall clock only now so time spent waiting for that lock cannot revive an
    -- expired binding authority.
    authority_time := pg_catalog.clock_timestamp();
    IF OLD.lease_expires_at > authority_time THEN
      RETURN NEW;
    END IF;
  END IF;
  RAISE EXCEPTION 'account_deletion_hermes_binding_immutable'
    USING ERRCODE = '55000';
END;
$$;

DROP TRIGGER IF EXISTS account_deletion_hermes_binding_immutable
  ON public.account_deletion_receipts;
CREATE TRIGGER account_deletion_hermes_binding_immutable
BEFORE UPDATE OF hermes_policy, hermes_target_origin,
  hermes_inventory_baseline_id ON public.account_deletion_receipts
FOR EACH ROW EXECUTE FUNCTION
  public.enforce_account_deletion_hermes_immutability();

DROP TRIGGER IF EXISTS account_deletion_tombstone_hermes_binding_immutable
  ON public.account_deletion_tombstones;
CREATE TRIGGER account_deletion_tombstone_hermes_binding_immutable
BEFORE UPDATE OF hermes_policy, hermes_target_origin,
  hermes_inventory_baseline_id, hermes_verified, hermes_inventory_version,
  hermes_expected_token_count, hermes_expected_gateway_count,
  hermes_started_at_ms, hermes_verified_at_ms
  ON public.account_deletion_tombstones
FOR EACH ROW EXECUTE FUNCTION
  public.enforce_account_deletion_hermes_immutability();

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
DECLARE existing public.account_deletion_receipts%ROWTYPE;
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
  SELECT receipt.* INTO existing
  FROM public.account_deletion_receipts AS receipt
  WHERE receipt.user_id = p_target_user_id
     OR receipt.capability_hash = p_capability_hash
  ORDER BY (receipt.user_id = p_target_user_id) DESC
  LIMIT 1 FOR UPDATE;
  IF FOUND AND existing.user_id = p_target_user_id
     AND existing.capability_hash = p_capability_hash
     AND existing.caller_kind = p_caller_kind
     AND existing.actor_user_id = p_actor_user_id THEN
    RETURN NEXT existing;
    RETURN;
  END IF;
  IF FOUND OR EXISTS (
    SELECT 1 FROM public.account_deletion_tombstones AS tombstone
    WHERE tombstone.user_id = p_target_user_id
       OR tombstone.capability_hash = p_capability_hash
  ) THEN
    RAISE EXCEPTION 'operation_binding_mismatch' USING ERRCODE = 'P0001';
  END IF;
  RAISE EXCEPTION 'hermes_configuration_required' USING ERRCODE = '55000';
END;
$$;

CREATE OR REPLACE FUNCTION public.begin_account_deletion(
  p_target_user_id UUID,
  p_capability_hash TEXT,
  p_caller_kind TEXT,
  p_actor_user_id UUID,
  p_hermes_policy TEXT,
  p_target_origin TEXT,
  p_inventory_baseline_id TEXT
)
RETURNS SETOF public.account_deletion_receipts
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  existing public.account_deletion_receipts%ROWTYPE;
  inserted public.account_deletion_receipts%ROWTYPE;
BEGIN
  PERFORM public.require_account_deletion_service_role();
  PERFORM public.assert_account_deletion_catalog_allowlist();
  IF p_target_user_id IS NULL OR p_actor_user_id IS NULL
     OR p_caller_kind NOT IN ('self', 'admin')
     OR p_capability_hash !~ '^[0-9a-f]{64}$'
     OR (p_caller_kind = 'self' AND p_actor_user_id <> p_target_user_id)
     OR (p_caller_kind = 'admin' AND p_actor_user_id = p_target_user_id)
     OR p_hermes_policy <> 'required'
     OR NOT public.is_account_deletion_hermes_origin(p_target_origin)
     OR p_inventory_baseline_id IS NULL
     OR pg_catalog.length(p_inventory_baseline_id) NOT BETWEEN 1 AND 128
     OR p_inventory_baseline_id !~ '^[A-Za-z0-9._:-]+$' THEN
    RAISE EXCEPTION 'invalid_operation_binding' USING ERRCODE = '22023';
  END IF;

  LOCK TABLE public.account_deletion_receipts,
    public.account_deletion_tombstones IN SHARE ROW EXCLUSIVE MODE;
  IF EXISTS (
    SELECT 1 FROM public.account_deletion_tombstones AS tombstone
    WHERE tombstone.user_id = p_target_user_id
       OR tombstone.capability_hash = p_capability_hash
  ) THEN
    RAISE EXCEPTION 'operation_binding_mismatch' USING ERRCODE = 'P0001';
  END IF;
  SELECT receipt.* INTO existing
  FROM public.account_deletion_receipts AS receipt
  WHERE receipt.user_id = p_target_user_id
     OR receipt.capability_hash = p_capability_hash
  ORDER BY (receipt.user_id = p_target_user_id) DESC
  LIMIT 1 FOR UPDATE;
  IF FOUND THEN
    IF existing.user_id <> p_target_user_id
       OR existing.capability_hash <> p_capability_hash
       OR existing.caller_kind <> p_caller_kind
       OR existing.actor_user_id <> p_actor_user_id THEN
      RAISE EXCEPTION 'operation_binding_mismatch' USING ERRCODE = 'P0001';
    END IF;
    IF existing.hermes_policy = 'required'
       AND (existing.hermes_target_origin <> p_target_origin
         OR existing.hermes_inventory_baseline_id <> p_inventory_baseline_id)
    THEN
      RAISE EXCEPTION 'HERMES_TARGET_MISMATCH' USING ERRCODE = 'P0001';
    END IF;
    RETURN NEXT existing;
    RETURN;
  END IF;

  INSERT INTO public.account_deletion_receipts (
    user_id, capability_hash, caller_kind, actor_user_id, status,
    quiesce_until, expires_at, hermes_policy, hermes_target_origin,
    hermes_inventory_baseline_id
  ) VALUES (
    p_target_user_id, p_capability_hash, p_caller_kind, p_actor_user_id,
    'quiescing', pg_catalog.now() + INTERVAL '18 minutes', NULL,
    'required', p_target_origin, p_inventory_baseline_id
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
    RAISE EXCEPTION 'deletion_lease_lost' USING ERRCODE = '40001';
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

CREATE OR REPLACE FUNCTION public.checkpoint_account_deletion_hermes(
  p_operation_id UUID,
  p_lease_token UUID,
  p_proof_account_id UUID,
  p_proof_operation_id UUID,
  p_state TEXT,
  p_verified BOOLEAN,
  p_inventory_version INTEGER,
  p_expected_token_count BIGINT,
  p_expected_gateway_count BIGINT,
  p_started_at_ms BIGINT,
  p_verified_at_ms BIGINT,
  p_inventory_baseline_id TEXT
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
  SELECT receipt.* INTO updated
  FROM public.account_deletion_receipts AS receipt
  WHERE receipt.operation_id = p_operation_id
  FOR UPDATE;
  authority_time := pg_catalog.clock_timestamp();
  IF updated.operation_id IS NULL OR p_operation_id IS NULL
     OR p_lease_token IS NULL
     OR updated.user_id IS DISTINCT FROM p_proof_account_id
     OR p_proof_operation_id IS DISTINCT FROM updated.operation_id
     OR updated.status IS DISTINCT FROM 'hermes'
     OR updated.hermes_policy IS DISTINCT FROM 'required'
     OR updated.hermes_target_origin IS NULL
     OR updated.hermes_inventory_baseline_id
       IS DISTINCT FROM p_inventory_baseline_id
     OR updated.lease_token IS NULL
     OR updated.lease_token IS DISTINCT FROM p_lease_token
     OR updated.lease_expires_at IS NULL
     OR updated.lease_expires_at <= authority_time
     OR p_state IS DISTINCT FROM 'COMPLETED'
     OR p_verified IS DISTINCT FROM TRUE
     OR p_inventory_version IS DISTINCT FROM 1
     OR p_expected_token_count IS NULL
     OR p_expected_token_count NOT BETWEEN 0 AND 9007199254740991
     OR p_expected_gateway_count IS NULL
     OR p_expected_gateway_count NOT BETWEEN 0 AND 9007199254740991
     OR p_started_at_ms IS NULL
     OR p_started_at_ms NOT BETWEEN 0 AND 9007199254740991
     OR p_verified_at_ms IS NULL
     OR p_verified_at_ms NOT BETWEEN p_started_at_ms AND 9007199254740991
  THEN
    RAISE EXCEPTION 'invalid_hermes_purge_proof' USING ERRCODE = '22023';
  END IF;
  UPDATE public.account_deletion_receipts AS receipt
  SET status = 'auth',
      hermes_verified = TRUE,
      hermes_inventory_version = p_inventory_version,
      hermes_expected_token_count = p_expected_token_count,
      hermes_expected_gateway_count = p_expected_gateway_count,
      hermes_started_at_ms = p_started_at_ms,
      hermes_verified_at_ms = p_verified_at_ms,
      lease_expires_at = authority_time + INTERVAL '2 minutes',
      last_error_code = NULL,
      updated_at = pg_catalog.now()
  WHERE receipt.operation_id = p_operation_id
  RETURNING receipt.* INTO updated;
  RETURN NEXT updated;
END;
$$;

CREATE OR REPLACE FUNCTION public.assert_account_deletion_auth_ready(
  p_operation_id UUID,
  p_lease_token UUID
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  ready public.account_deletion_receipts%ROWTYPE;
  authority_time TIMESTAMPTZ;
BEGIN
  PERFORM public.require_account_deletion_service_role();
  SELECT receipt.* INTO ready
  FROM public.account_deletion_receipts AS receipt
  WHERE receipt.operation_id = p_operation_id
  FOR UPDATE;
  authority_time := pg_catalog.clock_timestamp();
  IF ready.operation_id IS NULL OR p_lease_token IS NULL
     OR ready.lease_token IS NULL
     OR ready.lease_token IS DISTINCT FROM p_lease_token
     OR ready.lease_expires_at IS NULL
     OR ready.lease_expires_at <= authority_time
     OR ready.status NOT IN ('auth', 'verifying')
     OR NOT COALESCE((
       ready.hermes_policy = 'pre_hermes_not_applicable'
       OR (
         ready.hermes_policy = 'required'
         AND ready.hermes_verified = TRUE
         AND ready.hermes_inventory_version = 1
         AND ready.hermes_target_origin IS NOT NULL
         AND ready.hermes_inventory_baseline_id IS NOT NULL
         AND ready.hermes_expected_token_count
           BETWEEN 0 AND 9007199254740991
         AND ready.hermes_expected_gateway_count
           BETWEEN 0 AND 9007199254740991
         AND ready.hermes_started_at_ms BETWEEN 0 AND 9007199254740991
         AND ready.hermes_verified_at_ms BETWEEN ready.hermes_started_at_ms
           AND 9007199254740991
       )
     ), FALSE) THEN
    RAISE EXCEPTION 'hermes_auth_not_ready' USING ERRCODE = '55000';
  END IF;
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
DECLARE
  leased public.account_deletion_receipts%ROWTYPE;
  authority_time TIMESTAMPTZ;
BEGIN
  PERFORM public.require_account_deletion_service_role();
  IF p_operation_id IS NULL OR p_lease_token IS NULL THEN RETURN; END IF;
  SELECT receipt.* INTO leased
  FROM public.account_deletion_receipts AS receipt
  WHERE receipt.operation_id = p_operation_id
  FOR UPDATE;
  IF NOT FOUND OR leased.status = 'completed' THEN RETURN; END IF;
  authority_time := pg_catalog.clock_timestamp();
  IF leased.lease_token IS NOT NULL
     AND (
       leased.lease_expires_at IS NULL
       OR (
         leased.lease_expires_at > authority_time
         AND leased.lease_token IS DISTINCT FROM p_lease_token
       )
     ) THEN
    RETURN;
  END IF;
  IF leased.status IN ('auth', 'verifying') AND NOT COALESCE((
    leased.hermes_policy = 'pre_hermes_not_applicable'
    OR (
      leased.hermes_policy = 'required'
      AND leased.hermes_verified = TRUE
      AND leased.hermes_inventory_version = 1
      AND leased.hermes_target_origin IS NOT NULL
      AND leased.hermes_inventory_baseline_id IS NOT NULL
      AND leased.hermes_expected_token_count BETWEEN 0 AND 9007199254740991
      AND leased.hermes_expected_gateway_count BETWEEN 0 AND 9007199254740991
      AND leased.hermes_started_at_ms BETWEEN 0 AND 9007199254740991
      AND leased.hermes_verified_at_ms BETWEEN leased.hermes_started_at_ms
        AND 9007199254740991
    )
  ), FALSE) THEN
    RAISE EXCEPTION 'hermes_auth_not_ready' USING ERRCODE = '55000';
  END IF;
  UPDATE public.account_deletion_receipts AS receipt
  SET lease_token = p_lease_token,
      lease_expires_at = authority_time + INTERVAL '2 minutes',
      attempt_count = receipt.attempt_count + 1,
      last_error_code = NULL,
      updated_at = pg_catalog.now()
  WHERE receipt.operation_id = p_operation_id
  RETURNING receipt.* INTO leased;
  RETURN NEXT leased;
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
  SELECT receipt.* INTO updated
  FROM public.account_deletion_receipts AS receipt
  WHERE receipt.operation_id = p_operation_id
  FOR UPDATE;
  authority_time := pg_catalog.clock_timestamp();
  IF updated.operation_id IS NULL
     OR updated.status IS DISTINCT FROM p_expected_status
     OR p_lease_token IS NULL OR updated.lease_token IS NULL
     OR updated.lease_token IS DISTINCT FROM p_lease_token
     OR updated.lease_expires_at IS NULL
     OR updated.lease_expires_at <= authority_time
     OR (
       p_expected_status = 'relational' AND p_next_status = 'auth'
       AND updated.hermes_policy IS DISTINCT FROM 'pre_hermes_not_applicable'
     )
     OR (
       p_next_status = 'completed'
       AND NOT COALESCE((
         updated.hermes_policy IN (
           'pre_hermes_not_applicable', 'historical_unknown'
         )
         OR (
           updated.hermes_policy = 'required'
           AND updated.hermes_verified = TRUE
         )
       ), FALSE)
     ) THEN
    RAISE EXCEPTION 'deletion_lease_or_checkpoint_lost'
      USING ERRCODE = '40001';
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
      last_error_code = NULL,
      updated_at = pg_catalog.now()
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
    )
    ON CONFLICT (user_id) DO UPDATE
    SET operation_id = EXCLUDED.operation_id,
        capability_hash = EXCLUDED.capability_hash,
        caller_kind = EXCLUDED.caller_kind,
        actor_user_id = EXCLUDED.actor_user_id,
        deleted_at = LEAST(
          public.account_deletion_tombstones.deleted_at,
          EXCLUDED.deleted_at
        ),
        hermes_policy = EXCLUDED.hermes_policy,
        hermes_target_origin = EXCLUDED.hermes_target_origin,
        hermes_inventory_baseline_id = EXCLUDED.hermes_inventory_baseline_id,
        hermes_verified = EXCLUDED.hermes_verified,
        hermes_inventory_version = EXCLUDED.hermes_inventory_version,
        hermes_expected_token_count = EXCLUDED.hermes_expected_token_count,
        hermes_expected_gateway_count = EXCLUDED.hermes_expected_gateway_count,
        hermes_started_at_ms = EXCLUDED.hermes_started_at_ms,
        hermes_verified_at_ms = EXCLUDED.hermes_verified_at_ms;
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

-- These helpers also extend or consume lease authority. Replace their latest
-- shipped bodies here so no older path can revive a lease after a lock wait.
CREATE OR REPLACE FUNCTION public.renew_account_deletion_lease(
  p_operation_id UUID,
  p_lease_token UUID
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  leased public.account_deletion_receipts%ROWTYPE;
  authority_time TIMESTAMPTZ;
BEGIN
  PERFORM public.require_account_deletion_service_role();
  IF p_operation_id IS NULL OR p_lease_token IS NULL THEN RETURN FALSE; END IF;
  SELECT receipt.* INTO leased
  FROM public.account_deletion_receipts AS receipt
  WHERE receipt.operation_id = p_operation_id
  FOR UPDATE;
  authority_time := pg_catalog.clock_timestamp();
  IF leased.operation_id IS NULL OR leased.status = 'completed'
     OR leased.lease_token IS NULL
     OR leased.lease_token IS DISTINCT FROM p_lease_token
     OR leased.lease_expires_at IS NULL
     OR leased.lease_expires_at <= authority_time THEN
    RETURN FALSE;
  END IF;
  UPDATE public.account_deletion_receipts AS receipt
  SET lease_expires_at = authority_time + INTERVAL '2 minutes',
      updated_at = pg_catalog.now()
  WHERE receipt.operation_id = p_operation_id;
  RETURN TRUE;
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
    RAISE EXCEPTION 'deletion_lease_lost' USING ERRCODE = '40001';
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
    RAISE EXCEPTION 'deletion_lease_lost' USING ERRCODE = '40001';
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
DECLARE
  failed public.account_deletion_receipts%ROWTYPE;
  authority_time TIMESTAMPTZ;
BEGIN
  PERFORM public.require_account_deletion_service_role();
  IF p_error_code IS NULL OR p_error_code !~ '^[A-Z][A-Z0-9_]{0,63}$' THEN
    RAISE EXCEPTION 'invalid_error_code' USING ERRCODE = '22023';
  END IF;
  SELECT receipt.* INTO failed
  FROM public.account_deletion_receipts AS receipt
  WHERE receipt.operation_id = p_operation_id
  FOR UPDATE;
  authority_time := pg_catalog.clock_timestamp();
  IF failed.operation_id IS NULL OR failed.status = 'completed'
     OR p_lease_token IS NULL OR failed.lease_token IS NULL
     OR failed.lease_token IS DISTINCT FROM p_lease_token
     OR failed.lease_expires_at IS NULL
     OR failed.lease_expires_at <= authority_time THEN
    RETURN;
  END IF;
  UPDATE public.account_deletion_receipts AS receipt
  SET last_error_code = p_error_code,
      lease_token = NULL,
      lease_expires_at = NULL,
      updated_at = pg_catalog.now()
  WHERE receipt.operation_id = p_operation_id
  RETURNING receipt.* INTO failed;
  IF failed.caller_kind = 'admin' THEN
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
    'user_sync_change_heads',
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

REVOKE ALL ON FUNCTION public.is_account_deletion_hermes_origin(TEXT)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.is_account_deletion_hermes_origin(TEXT)
  TO service_role;
REVOKE ALL ON FUNCTION public.enforce_account_deletion_hermes_immutability()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.begin_account_deletion(UUID, TEXT, TEXT, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.begin_account_deletion(UUID, TEXT, TEXT, UUID)
  TO service_role;
REVOKE ALL ON FUNCTION public.begin_account_deletion(
  UUID, TEXT, TEXT, UUID, TEXT, TEXT, TEXT
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.begin_account_deletion(
  UUID, TEXT, TEXT, UUID, TEXT, TEXT, TEXT
) TO service_role;
REVOKE ALL ON FUNCTION public.bind_account_deletion_hermes_required(
  UUID, UUID, TEXT, UUID, UUID, TEXT, TEXT
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.bind_account_deletion_hermes_required(
  UUID, UUID, TEXT, UUID, UUID, TEXT, TEXT
) TO service_role;
REVOKE ALL ON FUNCTION public.checkpoint_account_deletion_hermes(
  UUID, UUID, UUID, UUID, TEXT, BOOLEAN, INTEGER, BIGINT, BIGINT, BIGINT,
  BIGINT, TEXT
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.checkpoint_account_deletion_hermes(
  UUID, UUID, UUID, UUID, TEXT, BOOLEAN, INTEGER, BIGINT, BIGINT, BIGINT,
  BIGINT, TEXT
) TO service_role;
REVOKE ALL ON FUNCTION public.assert_account_deletion_auth_ready(UUID, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.assert_account_deletion_auth_ready(UUID, UUID)
  TO service_role;
REVOKE ALL ON FUNCTION public.acquire_account_deletion_lease(UUID, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.acquire_account_deletion_lease(UUID, UUID)
  TO service_role;
REVOKE ALL ON FUNCTION public.checkpoint_account_deletion(
  UUID, UUID, TEXT, TEXT, JSONB
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.checkpoint_account_deletion(
  UUID, UUID, TEXT, TEXT, JSONB
) TO service_role;
REVOKE ALL ON FUNCTION public.renew_account_deletion_lease(UUID, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.renew_account_deletion_lease(UUID, UUID)
  TO service_role;
REVOKE ALL ON FUNCTION public.persist_account_deletion_progress(
  UUID, UUID, JSONB
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.persist_account_deletion_progress(
  UUID, UUID, JSONB
) TO service_role;
REVOKE ALL ON FUNCTION public.snapshot_account_deletion_revenuecat_ids(
  UUID, UUID, TEXT[]
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.snapshot_account_deletion_revenuecat_ids(
  UUID, UUID, TEXT[]
) TO service_role;
REVOKE ALL ON FUNCTION public.record_account_deletion_failure(
  UUID, UUID, TEXT
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_account_deletion_failure(
  UUID, UUID, TEXT
) TO service_role;
REVOKE ALL ON FUNCTION public.delete_account_relational_data(UUID, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.delete_account_relational_data(UUID, UUID)
  TO service_role;

COMMIT;
