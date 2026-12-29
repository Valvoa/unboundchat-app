-- SPDX-License-Identifier: MIT
-- Media authority is separate from immutable historical receipt/tombstone rows.
-- Only explicit, exact service-role qualification can bind an old generation.
BEGIN;

DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.account_deletion_receipts
    WHERE lease_token IS NOT NULL AND lease_expires_at > pg_catalog.clock_timestamp()) THEN
    RAISE EXCEPTION 'account_deletion_live_lease' USING ERRCODE='55000';
  END IF;
END; $$;

CREATE TABLE public.account_deletion_hermes_frozen_authority (
  operation_id UUID PRIMARY KEY,
  user_id UUID NOT NULL,
  account_generation UUID NOT NULL,
  target_origin TEXT NOT NULL,
  inventory_baseline_id TEXT NOT NULL,
  frozen_epoch_id UUID NOT NULL,
  qualification_id TEXT NOT NULL,
  pre_media BOOLEAN NOT NULL,
  expected_token_count BIGINT NOT NULL CHECK (expected_token_count BETWEEN 0 AND 9007199254740991),
  expected_gateway_count BIGINT NOT NULL CHECK (expected_gateway_count BETWEEN 0 AND 9007199254740991),
  started_at_ms BIGINT NOT NULL CHECK (started_at_ms BETWEEN 0 AND 9007199254740991),
  verified_at_ms BIGINT NOT NULL CHECK (verified_at_ms BETWEEN started_at_ms AND 9007199254740991),
  CHECK (target_origin ~ '^https://[^/?#@[:space:]]+$'),
  CHECK (inventory_baseline_id ~ '^[A-Za-z0-9._:-]{1,128}$'),
  CHECK (qualification_id ~ '^[A-Za-z0-9._:-]{1,200}$')
);

CREATE TABLE public.account_deletion_hermes_v2_proofs (
  operation_id UUID PRIMARY KEY,
  proof_operation_id UUID NOT NULL,
  user_id UUID NOT NULL,
  account_generation UUID,
  target_origin TEXT NOT NULL CHECK (target_origin ~ '^https://[^/?#@[:space:]]+$'),
  inventory_baseline_id TEXT NOT NULL CHECK (inventory_baseline_id ~ '^[A-Za-z0-9._:-]{1,128}$'),
  frozen_epoch_id UUID,
  qualification_id TEXT,
  state TEXT NOT NULL CHECK (state='COMPLETED'),
  verified BOOLEAN NOT NULL CHECK (verified IS TRUE),
  inventory_version INTEGER NOT NULL CHECK (inventory_version=2),
  expected_token_count BIGINT NOT NULL CHECK (expected_token_count BETWEEN 0 AND 9007199254740991),
  expected_gateway_count BIGINT NOT NULL CHECK (expected_gateway_count BETWEEN 0 AND 9007199254740991),
  started_at_ms BIGINT NOT NULL CHECK (started_at_ms BETWEEN 0 AND 9007199254740991),
  verified_at_ms BIGINT NOT NULL CHECK (verified_at_ms BETWEEN started_at_ms AND 9007199254740991),
  CHECK (account_generation IS NOT NULL OR
    (expected_token_count=0 AND expected_gateway_count=0 AND frozen_epoch_id IS NULL)),
  CHECK ((frozen_epoch_id IS NULL AND qualification_id IS NULL AND proof_operation_id=operation_id) OR
    (frozen_epoch_id IS NOT NULL AND qualification_id IS NOT NULL AND account_generation IS NOT NULL))
);

ALTER TABLE public.account_deletion_hermes_frozen_authority ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.account_deletion_hermes_v2_proofs ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.account_deletion_hermes_frozen_authority,
  public.account_deletion_hermes_v2_proofs FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.account_deletion_hermes_frozen_authority,
  public.account_deletion_hermes_v2_proofs TO service_role;

CREATE OR REPLACE FUNCTION public.reject_account_deletion_authority_mutation()
RETURNS TRIGGER LANGUAGE plpgsql SET search_path='' AS $$ BEGIN
  RAISE EXCEPTION 'account_deletion_media_authority_immutable' USING ERRCODE='55000';
END; $$;
CREATE TRIGGER frozen_media_authority_immutable BEFORE UPDATE OR DELETE
  ON public.account_deletion_hermes_frozen_authority FOR EACH ROW
  EXECUTE FUNCTION public.reject_account_deletion_authority_mutation();
CREATE TRIGGER media_v2_proof_immutable BEFORE UPDATE OR DELETE
  ON public.account_deletion_hermes_v2_proofs FOR EACH ROW
  EXECUTE FUNCTION public.reject_account_deletion_authority_mutation();

ALTER TABLE public.account_deletion_receipts
  DROP CONSTRAINT account_deletion_receipts_hermes_proof_check;
ALTER TABLE public.account_deletion_receipts
  ADD CONSTRAINT account_deletion_receipts_hermes_proof_check CHECK (
    (hermes_verified IS FALSE AND hermes_inventory_version IS NULL
      AND hermes_expected_token_count IS NULL AND hermes_expected_gateway_count IS NULL
      AND hermes_started_at_ms IS NULL AND hermes_verified_at_ms IS NULL)
    OR (hermes_verified IS TRUE AND hermes_policy='required'
      AND hermes_inventory_version IS NOT NULL AND hermes_inventory_version IN (1, 2)
      AND hermes_expected_token_count IS NOT NULL AND hermes_expected_token_count BETWEEN 0 AND 9007199254740991
      AND hermes_expected_gateway_count IS NOT NULL AND hermes_expected_gateway_count BETWEEN 0 AND 9007199254740991
      AND hermes_started_at_ms IS NOT NULL AND hermes_started_at_ms BETWEEN 0 AND 9007199254740991
      AND hermes_verified_at_ms IS NOT NULL AND hermes_verified_at_ms BETWEEN hermes_started_at_ms AND 9007199254740991)
  );
ALTER TABLE public.account_deletion_tombstones
  DROP CONSTRAINT account_deletion_tombstones_hermes_proof_check;
ALTER TABLE public.account_deletion_tombstones
  ADD CONSTRAINT account_deletion_tombstones_hermes_proof_check CHECK (
    (hermes_verified IS FALSE AND hermes_inventory_version IS NULL
      AND hermes_expected_token_count IS NULL AND hermes_expected_gateway_count IS NULL
      AND hermes_started_at_ms IS NULL AND hermes_verified_at_ms IS NULL)
    OR (hermes_verified IS TRUE AND hermes_policy='required'
      AND hermes_inventory_version IS NOT NULL AND hermes_inventory_version IN (1, 2)
      AND hermes_expected_token_count IS NOT NULL AND hermes_expected_token_count BETWEEN 0 AND 9007199254740991
      AND hermes_expected_gateway_count IS NOT NULL AND hermes_expected_gateway_count BETWEEN 0 AND 9007199254740991
      AND hermes_started_at_ms IS NOT NULL AND hermes_started_at_ms BETWEEN 0 AND 9007199254740991
      AND hermes_verified_at_ms IS NOT NULL AND hermes_verified_at_ms BETWEEN hermes_started_at_ms AND 9007199254740991)
  );

-- A single comparison is used for live old receipts and completed old tombstones.
CREATE OR REPLACE FUNCTION public.account_deletion_matches_frozen_hermes_history(
  candidate JSONB, authority public.account_deletion_hermes_frozen_authority
) RETURNS BOOLEAN LANGUAGE sql STABLE SET search_path='' AS $$
  SELECT COALESCE(candidate @> pg_catalog.jsonb_build_object(
    'operation_id',authority.operation_id,'user_id',authority.user_id,
    'hermes_policy','required','hermes_verified',TRUE,'hermes_inventory_version',1,
    'hermes_target_origin',authority.target_origin,
    'hermes_inventory_baseline_id',authority.inventory_baseline_id,
    'hermes_expected_token_count',authority.expected_token_count,
    'hermes_expected_gateway_count',authority.expected_gateway_count,
    'hermes_started_at_ms',authority.started_at_ms,
    'hermes_verified_at_ms',authority.verified_at_ms), FALSE)
$$;

CREATE OR REPLACE FUNCTION public.record_account_deletion_hermes_frozen_authority(
  p_operation_id UUID, p_target_user_id UUID, p_account_generation UUID,
  p_target_origin TEXT, p_inventory_baseline_id TEXT,
  p_frozen_epoch_id UUID, p_qualification_id TEXT, p_pre_media BOOLEAN,
  p_expected_token_count BIGINT, p_expected_gateway_count BIGINT,
  p_started_at_ms BIGINT, p_verified_at_ms BIGINT
) RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE
  proposed public.account_deletion_hermes_frozen_authority%ROWTYPE;
  existing public.account_deletion_hermes_frozen_authority%ROWTYPE;
  original JSONB;
  found_history BOOLEAN := FALSE;
BEGIN
  PERFORM public.require_account_deletion_service_role();
  IF p_operation_id IS NULL OR p_target_user_id IS NULL OR p_account_generation IS NULL
    OR p_target_origin IS NULL OR p_inventory_baseline_id IS NULL
    OR p_frozen_epoch_id IS NULL OR p_qualification_id IS NULL OR p_pre_media IS NULL
    OR p_expected_token_count IS NULL OR p_expected_gateway_count IS NULL
    OR p_started_at_ms IS NULL OR p_verified_at_ms IS NULL THEN
    RAISE EXCEPTION 'invalid_hermes_frozen_authority' USING ERRCODE='22023';
  END IF;
  proposed := ROW(p_operation_id,p_target_user_id,p_account_generation,p_target_origin,
    p_inventory_baseline_id,p_frozen_epoch_id,p_qualification_id,p_pre_media,
    p_expected_token_count,p_expected_gateway_count,p_started_at_ms,p_verified_at_ms);
  -- Lock each original without rewriting it. A supplied generation is never
  -- inferred from the subsequent revalidation request.
  FOR original IN SELECT pg_catalog.to_jsonb(r) FROM public.account_deletion_receipts r
    WHERE r.operation_id=p_operation_id FOR UPDATE LOOP
    found_history := TRUE;
    IF NOT public.account_deletion_matches_frozen_hermes_history(original,proposed) THEN
      RAISE EXCEPTION 'invalid_hermes_frozen_authority' USING ERRCODE='22023';
    END IF;
  END LOOP;
  FOR original IN SELECT pg_catalog.to_jsonb(t) FROM public.account_deletion_tombstones t
    WHERE t.operation_id=p_operation_id FOR UPDATE LOOP
    found_history := TRUE;
    IF NOT public.account_deletion_matches_frozen_hermes_history(original,proposed) THEN
      RAISE EXCEPTION 'invalid_hermes_frozen_authority' USING ERRCODE='22023';
    END IF;
  END LOOP;
  IF NOT found_history THEN
    RAISE EXCEPTION 'invalid_hermes_frozen_authority' USING ERRCODE='22023';
  END IF;
  INSERT INTO public.account_deletion_hermes_frozen_authority SELECT proposed.*
    ON CONFLICT (operation_id) DO NOTHING;
  SELECT * INTO existing FROM public.account_deletion_hermes_frozen_authority
    WHERE operation_id=p_operation_id;
  IF existing IS DISTINCT FROM proposed THEN
    RAISE EXCEPTION 'hermes_frozen_authority_conflict' USING ERRCODE='22023';
  END IF;
END; $$;

CREATE OR REPLACE FUNCTION public.record_account_deletion_hermes_v2_revalidation(
  p_operation_id UUID, p_target_user_id UUID, p_account_generation UUID,
  p_proof_operation_id UUID, p_target_origin TEXT, p_inventory_baseline_id TEXT,
  p_frozen_epoch_id UUID, p_qualification_id TEXT,
  p_state TEXT, p_verified BOOLEAN, p_inventory_version INTEGER,
  p_expected_token_count BIGINT, p_expected_gateway_count BIGINT,
  p_started_at_ms BIGINT, p_verified_at_ms BIGINT
) RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE
  frozen public.account_deletion_hermes_frozen_authority%ROWTYPE;
  proposed public.account_deletion_hermes_v2_proofs%ROWTYPE;
  existing public.account_deletion_hermes_v2_proofs%ROWTYPE;
BEGIN
  PERFORM public.require_account_deletion_service_role();
  SELECT * INTO frozen FROM public.account_deletion_hermes_frozen_authority
    WHERE operation_id=p_operation_id;
  IF frozen.operation_id IS NULL OR p_account_generation IS NULL
    OR frozen.user_id IS DISTINCT FROM p_target_user_id
    OR frozen.account_generation IS DISTINCT FROM p_account_generation
    OR frozen.target_origin IS DISTINCT FROM p_target_origin
    OR frozen.inventory_baseline_id IS DISTINCT FROM p_inventory_baseline_id
    OR frozen.frozen_epoch_id IS DISTINCT FROM p_frozen_epoch_id
    OR frozen.qualification_id IS DISTINCT FROM p_qualification_id
    OR p_proof_operation_id IS NULL OR p_state IS DISTINCT FROM 'COMPLETED'
    OR p_verified IS DISTINCT FROM TRUE OR p_inventory_version IS DISTINCT FROM 2
    OR frozen.expected_token_count IS DISTINCT FROM p_expected_token_count
    OR frozen.expected_gateway_count IS DISTINCT FROM p_expected_gateway_count
    OR p_started_at_ms IS NULL OR p_verified_at_ms IS NULL
    OR p_started_at_ms NOT BETWEEN 0 AND 9007199254740991
    OR p_verified_at_ms NOT BETWEEN p_started_at_ms AND 9007199254740991 THEN
    RAISE EXCEPTION 'invalid_hermes_v2_revalidation' USING ERRCODE='22023';
  END IF;
  proposed := ROW(p_operation_id,p_proof_operation_id,p_target_user_id,p_account_generation,
    p_target_origin,p_inventory_baseline_id,p_frozen_epoch_id,p_qualification_id,
    p_state,p_verified,p_inventory_version,p_expected_token_count,p_expected_gateway_count,
    p_started_at_ms,p_verified_at_ms);
  INSERT INTO public.account_deletion_hermes_v2_proofs SELECT proposed.*
    ON CONFLICT (operation_id) DO NOTHING;
  SELECT * INTO existing FROM public.account_deletion_hermes_v2_proofs WHERE operation_id=p_operation_id;
  IF existing IS DISTINCT FROM proposed THEN
    RAISE EXCEPTION 'hermes_v2_revalidation_conflict' USING ERRCODE='22023';
  END IF;
END; $$;

CREATE OR REPLACE FUNCTION public.account_deletion_has_hermes_auth_authority(
  candidate public.account_deletion_receipts
) RETURNS BOOLEAN LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$
SELECT COALESCE(candidate.hermes_policy='pre_hermes_not_applicable' OR (
  candidate.hermes_policy='required' AND candidate.hermes_verified IS TRUE AND (
    (candidate.hermes_inventory_version=2 AND EXISTS (
      SELECT 1 FROM public.account_deletion_hermes_v2_proofs p
      WHERE p.operation_id=candidate.operation_id AND p.proof_operation_id=candidate.operation_id
        AND p.user_id=candidate.user_id AND p.target_origin=candidate.hermes_target_origin
        AND p.inventory_baseline_id=candidate.hermes_inventory_baseline_id
        AND p.frozen_epoch_id IS NULL AND p.qualification_id IS NULL
        AND p.expected_token_count=candidate.hermes_expected_token_count
        AND p.expected_gateway_count=candidate.hermes_expected_gateway_count
        AND p.started_at_ms=candidate.hermes_started_at_ms
        AND p.verified_at_ms=candidate.hermes_verified_at_ms))
    OR (candidate.hermes_inventory_version=1 AND EXISTS (
      SELECT 1 FROM public.account_deletion_hermes_frozen_authority a
      WHERE a.operation_id=candidate.operation_id
        AND public.account_deletion_matches_frozen_hermes_history(pg_catalog.to_jsonb(candidate),a)
        AND (a.pre_media OR EXISTS (
          SELECT 1 FROM public.account_deletion_hermes_v2_proofs p
          WHERE p.operation_id=a.operation_id AND p.user_id=a.user_id
            AND p.account_generation=a.account_generation AND p.target_origin=a.target_origin
            AND p.inventory_baseline_id=a.inventory_baseline_id
            AND p.frozen_epoch_id=a.frozen_epoch_id AND p.qualification_id=a.qualification_id
            AND p.expected_token_count=a.expected_token_count AND p.expected_gateway_count=a.expected_gateway_count))))
  )),FALSE)
$$;

-- Replace the old signature, so missing generation cannot select a weak overload.
DROP FUNCTION public.checkpoint_account_deletion_hermes(UUID,UUID,UUID,UUID,TEXT,BOOLEAN,INTEGER,BIGINT,BIGINT,BIGINT,BIGINT,TEXT);
CREATE OR REPLACE FUNCTION public.checkpoint_account_deletion_hermes(
  p_operation_id UUID, p_lease_token UUID, p_proof_account_id UUID, p_proof_operation_id UUID,
  p_state TEXT, p_verified BOOLEAN, p_inventory_version INTEGER,
  p_expected_token_count BIGINT, p_expected_gateway_count BIGINT,
  p_started_at_ms BIGINT, p_verified_at_ms BIGINT, p_inventory_baseline_id TEXT,
  p_account_generation UUID DEFAULT NULL
) RETURNS SETOF public.account_deletion_receipts
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE
  updated public.account_deletion_receipts%ROWTYPE;
  proposed public.account_deletion_hermes_v2_proofs%ROWTYPE;
  existing public.account_deletion_hermes_v2_proofs%ROWTYPE;
  authority_time TIMESTAMPTZ;
BEGIN
  PERFORM public.require_account_deletion_service_role();
  SELECT * INTO updated FROM public.account_deletion_receipts WHERE operation_id=p_operation_id FOR UPDATE;
  authority_time := pg_catalog.clock_timestamp();
  IF updated.operation_id IS NULL OR p_operation_id IS NULL OR p_lease_token IS NULL
    OR updated.user_id IS DISTINCT FROM p_proof_account_id
    OR p_proof_operation_id IS DISTINCT FROM updated.operation_id
    OR updated.status IS DISTINCT FROM 'hermes' OR updated.hermes_policy IS DISTINCT FROM 'required'
    OR updated.hermes_target_origin IS NULL OR updated.hermes_inventory_baseline_id IS NULL
    OR updated.hermes_inventory_baseline_id IS DISTINCT FROM p_inventory_baseline_id
    OR updated.lease_token IS NULL OR updated.lease_token IS DISTINCT FROM p_lease_token
    OR updated.lease_expires_at IS NULL OR updated.lease_expires_at <= authority_time
    OR p_state IS DISTINCT FROM 'COMPLETED' OR p_verified IS DISTINCT FROM TRUE
    OR p_inventory_version IS DISTINCT FROM 2
    OR p_expected_token_count IS NULL OR p_expected_token_count NOT BETWEEN 0 AND 9007199254740991
    OR p_expected_gateway_count IS NULL OR p_expected_gateway_count NOT BETWEEN 0 AND 9007199254740991
    OR p_started_at_ms IS NULL OR p_started_at_ms NOT BETWEEN 0 AND 9007199254740991
    OR p_verified_at_ms IS NULL OR p_verified_at_ms NOT BETWEEN p_started_at_ms AND 9007199254740991
    OR (p_account_generation IS NULL AND (p_expected_token_count<>0 OR p_expected_gateway_count<>0)) THEN
    RAISE EXCEPTION 'invalid_hermes_purge_proof' USING ERRCODE='22023';
  END IF;
  proposed := ROW(p_operation_id,p_proof_operation_id,p_proof_account_id,p_account_generation,
    updated.hermes_target_origin,p_inventory_baseline_id,NULL,NULL,p_state,p_verified,p_inventory_version,
    p_expected_token_count,p_expected_gateway_count,p_started_at_ms,p_verified_at_ms);
  INSERT INTO public.account_deletion_hermes_v2_proofs SELECT proposed.* ON CONFLICT (operation_id) DO NOTHING;
  SELECT * INTO existing FROM public.account_deletion_hermes_v2_proofs WHERE operation_id=p_operation_id;
  IF existing IS DISTINCT FROM proposed THEN
    RAISE EXCEPTION 'hermes_v2_revalidation_conflict' USING ERRCODE='22023';
  END IF;
  UPDATE public.account_deletion_receipts SET status='auth',hermes_verified=TRUE,
    hermes_inventory_version=2,hermes_expected_token_count=p_expected_token_count,
    hermes_expected_gateway_count=p_expected_gateway_count,hermes_started_at_ms=p_started_at_ms,
    hermes_verified_at_ms=p_verified_at_ms,lease_expires_at=authority_time + INTERVAL '2 minutes',
    last_error_code=NULL,updated_at=pg_catalog.now()
  WHERE operation_id=p_operation_id RETURNING * INTO updated;
  RETURN NEXT updated;
END; $$;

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
  SELECT receipt.* INTO ready FROM public.account_deletion_receipts AS receipt
  WHERE receipt.operation_id = p_operation_id FOR UPDATE;
  authority_time := pg_catalog.clock_timestamp();
  IF ready.operation_id IS NULL OR p_lease_token IS NULL
     OR ready.lease_token IS NULL
     OR ready.lease_token IS DISTINCT FROM p_lease_token
     OR ready.lease_expires_at IS NULL
     OR ready.lease_expires_at <= authority_time
     OR ready.status NOT IN ('auth', 'verifying')
     OR NOT public.account_deletion_has_hermes_auth_authority(ready) THEN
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
  SELECT receipt.* INTO leased FROM public.account_deletion_receipts AS receipt
  WHERE receipt.operation_id = p_operation_id FOR UPDATE;
  IF NOT FOUND OR leased.status = 'completed' THEN RETURN; END IF;
  authority_time := pg_catalog.clock_timestamp();
  IF leased.lease_token IS NOT NULL AND (
       leased.lease_expires_at IS NULL OR (
         leased.lease_expires_at > authority_time
         AND leased.lease_token IS DISTINCT FROM p_lease_token
       )
     ) THEN RETURN;
  END IF;
  IF leased.status IN ('auth', 'verifying')
     AND NOT public.account_deletion_has_hermes_auth_authority(leased) THEN
    RAISE EXCEPTION 'hermes_auth_not_ready' USING ERRCODE = '55000';
  END IF;
  UPDATE public.account_deletion_receipts AS receipt
  SET lease_token = p_lease_token,
      lease_expires_at = authority_time + INTERVAL '2 minutes',
      attempt_count = receipt.attempt_count + 1,
      last_error_code = NULL, updated_at = pg_catalog.now()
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
    RAISE EXCEPTION 'deletion_lease_or_checkpoint_lost' USING ERRCODE = '40001';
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

REVOKE ALL ON FUNCTION public.reject_account_deletion_authority_mutation() FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.account_deletion_matches_frozen_hermes_history(JSONB,public.account_deletion_hermes_frozen_authority) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.account_deletion_matches_frozen_hermes_history(JSONB,public.account_deletion_hermes_frozen_authority) TO service_role;
REVOKE ALL ON FUNCTION public.record_account_deletion_hermes_frozen_authority(UUID,UUID,UUID,TEXT,TEXT,UUID,TEXT,BOOLEAN,BIGINT,BIGINT,BIGINT,BIGINT) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.record_account_deletion_hermes_frozen_authority(UUID,UUID,UUID,TEXT,TEXT,UUID,TEXT,BOOLEAN,BIGINT,BIGINT,BIGINT,BIGINT) TO service_role;
REVOKE ALL ON FUNCTION public.record_account_deletion_hermes_v2_revalidation(UUID,UUID,UUID,UUID,TEXT,TEXT,UUID,TEXT,TEXT,BOOLEAN,INTEGER,BIGINT,BIGINT,BIGINT,BIGINT) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.record_account_deletion_hermes_v2_revalidation(UUID,UUID,UUID,UUID,TEXT,TEXT,UUID,TEXT,TEXT,BOOLEAN,INTEGER,BIGINT,BIGINT,BIGINT,BIGINT) TO service_role;
REVOKE ALL ON FUNCTION public.account_deletion_has_hermes_auth_authority(public.account_deletion_receipts) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.account_deletion_has_hermes_auth_authority(public.account_deletion_receipts) TO service_role;
REVOKE ALL ON FUNCTION public.checkpoint_account_deletion_hermes(UUID,UUID,UUID,UUID,TEXT,BOOLEAN,INTEGER,BIGINT,BIGINT,BIGINT,BIGINT,TEXT,UUID) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.checkpoint_account_deletion_hermes(UUID,UUID,UUID,UUID,TEXT,BOOLEAN,INTEGER,BIGINT,BIGINT,BIGINT,BIGINT,TEXT,UUID) TO service_role;
REVOKE ALL ON FUNCTION public.assert_account_deletion_auth_ready(UUID,UUID) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.assert_account_deletion_auth_ready(UUID,UUID) TO service_role;
REVOKE ALL ON FUNCTION public.acquire_account_deletion_lease(UUID,UUID) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.acquire_account_deletion_lease(UUID,UUID) TO service_role;
REVOKE ALL ON FUNCTION public.checkpoint_account_deletion(UUID,UUID,TEXT,TEXT,JSONB) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.checkpoint_account_deletion(UUID,UUID,TEXT,TEXT,JSONB) TO service_role;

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
    'user_sync_change_heads'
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


COMMIT;
