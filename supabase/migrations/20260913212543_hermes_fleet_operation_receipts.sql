-- SPDX-License-Identifier: MIT
-- Outside relay PITR. Records operator evidence only; no provider actions.
BEGIN;
CREATE FUNCTION public.hermes_fleet_checkpoint_valid(value JSONB)
RETURNS BOOLEAN LANGUAGE plpgsql IMMUTABLE SET search_path=pg_catalog AS $$
DECLARE item RECORD; subject TEXT; previous TEXT := ''; outcome TEXT; code TEXT; unresolved NUMERIC;
BEGIN
  IF value IS NULL OR jsonb_typeof(value)<>'object' OR NOT value ?& ARRAY['version','outcome','code','subjects','counts']
    OR value-ARRAY['version','outcome','code','subjects','counts']<>'{}'::jsonb
    OR value->'version'<>'1'::jsonb OR jsonb_typeof(value->'outcome')<>'string'
    OR value->>'outcome' NOT IN ('not_started','in_progress','unknown','confirmed')
    OR jsonb_typeof(value->'counts')<>'object' OR jsonb_typeof(value->'subjects')<>'array'
    OR NOT (value->'counts') ? 'unresolved_work' THEN RETURN FALSE; END IF;
  outcome:=value->>'outcome'; code:=value->>'code';
  IF jsonb_typeof(value->'code') NOT IN ('null','string') OR (code IS NOT NULL AND code NOT IN
    ('operation_interrupted','provider_outcome_unknown','provider_request_failed','provider_rejected','drain_incomplete',
     'inventory_incomplete','qualification_failed','source_incompatible','target_mismatch','checkpoint_invalid')) THEN RETURN FALSE; END IF;
  IF jsonb_array_length(value->'subjects')>64 OR (SELECT count(*) FROM jsonb_object_keys(value->'counts'))>64 THEN RETURN FALSE; END IF;
  FOR item IN SELECT * FROM jsonb_each(value->'counts') LOOP
    IF item.key !~ '^[a-z][a-z0-9_]{0,31}$' OR item.key IN ('constructor','prototype','__proto__')
      OR jsonb_typeof(item.value)<>'number' THEN RETURN FALSE; END IF;
    IF (item.value::text)::numeric<0 OR (item.value::text)::numeric>9007199254740991
      OR trunc((item.value::text)::numeric)<>(item.value::text)::numeric THEN RETURN FALSE; END IF;
  END LOOP;
  FOR item IN SELECT * FROM jsonb_array_elements(value->'subjects') LOOP
    IF jsonb_typeof(item.value)<>'string' THEN RETURN FALSE; END IF;
    subject:=item.value#>>'{}';
    IF subject !~ '^[a-z][a-z0-9_]{0,31}:[0-9a-f]{64}$' OR subject COLLATE "C" <= previous COLLATE "C" THEN RETURN FALSE; END IF;
    previous:=subject;
  END LOOP;
  unresolved:=(value->'counts'->>'unresolved_work')::numeric;
  IF (outcome='unknown' AND (unresolved<1 OR code IS NULL))
    OR (outcome='confirmed' AND unresolved<>0)
    OR (outcome='not_started' AND (unresolved<>0 OR code IS NOT NULL OR value->'subjects'<>'[]'::jsonb OR value->'counts'<>'{"unresolved_work":0}'::jsonb))
    OR (outcome='in_progress' AND code IS NOT NULL)
    OR (code='provider_rejected' AND outcome<>'confirmed')
    OR (code='provider_outcome_unknown' AND outcome<>'unknown') THEN RETURN FALSE; END IF;
  -- All accepted strings above have an ASCII, space-free grammar.
  RETURN octet_length(replace(value::text,' ',''))<=16384;
EXCEPTION WHEN OTHERS THEN RETURN FALSE;
END;
$$;
CREATE FUNCTION public.hermes_fleet_seal_valid(version INTEGER, nonce TEXT, ciphertext TEXT, hash TEXT)
RETURNS BOOLEAN LANGUAGE plpgsql IMMUTABLE SET search_path=pg_catalog AS $$
DECLARE bytes BYTEA; iv BYTEA;
BEGIN
  IF version IS NULL OR version<1 OR nonce IS NULL OR nonce !~ '^[A-Za-z0-9_-]{16}$'
    OR ciphertext IS NULL OR length(ciphertext)>43691 OR ciphertext !~ '^[A-Za-z0-9_-]+$'
    OR hash IS NULL OR hash !~ '^[0-9a-f]{64}$' THEN RETURN FALSE; END IF;
  iv:=decode(translate(nonce,'-_','+/'),'base64');
  bytes:=decode(translate(ciphertext,'-_','+/')||repeat('=',(4-length(ciphertext)%4)%4),'base64');
  RETURN octet_length(iv)=12 AND octet_length(bytes) BETWEEN 17 AND 32768
    AND translate(replace(rtrim(encode(bytes,'base64'),'='),E'\n',''),'+/','-_')=ciphertext
    AND encode(sha256(bytes),'hex')=hash;
EXCEPTION WHEN OTHERS THEN RETURN FALSE;
END;
$$;
CREATE FUNCTION public.hermes_fleet_begin_intent(checkpoint JSONB, version INTEGER, nonce TEXT, ciphertext TEXT, hash TEXT)
RETURNS TEXT LANGUAGE plpgsql IMMUTABLE SET search_path=pg_catalog AS $$
DECLARE pairs JSONB; preimage JSONB;
BEGIN
  IF NOT public.hermes_fleet_checkpoint_valid(checkpoint) OR NOT public.hermes_fleet_seal_valid(version,nonce,ciphertext,hash)
    THEN RAISE EXCEPTION 'fleet_checkpoint_invalid'; END IF;
  SELECT COALESCE(jsonb_agg(jsonb_build_array(key,(value::text)::numeric::bigint) ORDER BY key COLLATE "C"),'[]'::jsonb)
    INTO pairs FROM jsonb_each(checkpoint->'counts');
  preimage:=jsonb_build_array('unbound-hermes-fleet-begin-intent:v1',1,checkpoint->>'outcome',checkpoint->>'code',
    checkpoint->'subjects',pairs,version,nonce,ciphertext,hash);
  RETURN encode(sha256(convert_to(replace(preimage::text,' ',''),'UTF8')),'hex');
END;
$$;
CREATE TABLE public.hermes_fleet_operation_receipts (
  operation_id UUID PRIMARY KEY,
  kind TEXT NOT NULL CHECK(kind IN ('namespace_baseline','namespace_retirement','relay_recovery','data_key_rotation','control_key_cutover','fcm_credential_cutover','apns_credential_cutover')),
  target_binding_hash TEXT NOT NULL CHECK(target_binding_hash~'^[0-9a-f]{64}$'),
  plan_hash TEXT NOT NULL CHECK(plan_hash~'^[0-9a-f]{64}$'),
  operator_ref_hash TEXT NOT NULL CHECK(operator_ref_hash~'^[0-9a-f]{64}$'),
  status TEXT NOT NULL CHECK(status IN ('active','blocked','completed')),
  stage TEXT NOT NULL CHECK(stage IN ('planned','paused','drained','inventoried','applied','qualified','completed')),
  revision BIGINT NOT NULL CHECK(revision BETWEEN 1 AND 9007199254740991),
  lease_hash TEXT CHECK(lease_hash~'^[0-9a-f]{64}$'), lease_expires_at TIMESTAMPTZ,
  public_checkpoint JSONB NOT NULL CHECK(public.hermes_fleet_checkpoint_valid(public_checkpoint)),
  seal_key_version INTEGER NOT NULL, sealed_nonce TEXT NOT NULL, sealed_checkpoint TEXT NOT NULL, sealed_checkpoint_hash TEXT NOT NULL,
  begin_intent_hash TEXT NOT NULL CHECK(begin_intent_hash~'^[0-9a-f]{64}$'),
  last_error_code TEXT, created_at TIMESTAMPTZ NOT NULL, updated_at TIMESTAMPTZ NOT NULL, completed_at TIMESTAMPTZ,
  CHECK(public.hermes_fleet_seal_valid(seal_key_version,sealed_nonce,sealed_checkpoint,sealed_checkpoint_hash)),
  CHECK((lease_hash IS NULL)=(lease_expires_at IS NULL)),
  CHECK((status='completed')=(stage='completed') AND (status='completed')=(completed_at IS NOT NULL)),
  CHECK(last_error_code IS NOT DISTINCT FROM public_checkpoint->>'code'),
  CHECK(last_error_code IS NULL OR status='blocked'),
  CHECK(status<>'completed' OR (lease_hash IS NULL AND last_error_code IS NULL AND public_checkpoint->>'outcome'='confirmed'))
);
ALTER TABLE public.hermes_fleet_operation_receipts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.hermes_fleet_operation_receipts FROM PUBLIC,anon,authenticated,service_role;
CREATE FUNCTION public.hermes_fleet_operation_immutable()
RETURNS TRIGGER LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
  IF ROW(NEW.operation_id,NEW.kind,NEW.target_binding_hash,NEW.plan_hash,NEW.operator_ref_hash,NEW.created_at,NEW.begin_intent_hash)
    IS DISTINCT FROM ROW(OLD.operation_id,OLD.kind,OLD.target_binding_hash,OLD.plan_hash,OLD.operator_ref_hash,OLD.created_at,OLD.begin_intent_hash)
    THEN RAISE EXCEPTION 'fleet_immutable_binding'; END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER hermes_fleet_operation_immutable BEFORE UPDATE ON public.hermes_fleet_operation_receipts FOR EACH ROW EXECUTE FUNCTION public.hermes_fleet_operation_immutable();
CREATE FUNCTION public.begin_hermes_fleet_operation(p_operation_id UUID,p_target_binding_hash TEXT,p_plan_hash TEXT,p_kind TEXT,p_operator_ref_hash TEXT,
  p_public_checkpoint JSONB,p_seal_key_version INTEGER,p_sealed_nonce TEXT,p_sealed_checkpoint TEXT,p_sealed_checkpoint_hash TEXT)
RETURNS public.hermes_fleet_operation_receipts LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE saved public.hermes_fleet_operation_receipts; intent TEXT; inserted_at TIMESTAMPTZ;
BEGIN
  intent:=public.hermes_fleet_begin_intent(p_public_checkpoint,p_seal_key_version,p_sealed_nonce,p_sealed_checkpoint,p_sealed_checkpoint_hash);
  IF p_public_checkpoint->>'outcome'<>'not_started' THEN RAISE EXCEPTION 'fleet_checkpoint_invalid'; END IF;
  inserted_at:=clock_timestamp();
  INSERT INTO public.hermes_fleet_operation_receipts(operation_id,kind,target_binding_hash,plan_hash,operator_ref_hash,status,stage,revision,public_checkpoint,
    seal_key_version,sealed_nonce,sealed_checkpoint,sealed_checkpoint_hash,begin_intent_hash,created_at,updated_at)
  VALUES(p_operation_id,p_kind,p_target_binding_hash,p_plan_hash,p_operator_ref_hash,'active','planned',1,p_public_checkpoint,
    p_seal_key_version,p_sealed_nonce,p_sealed_checkpoint,p_sealed_checkpoint_hash,intent,inserted_at,inserted_at)
  ON CONFLICT(operation_id) DO NOTHING;
  SELECT * INTO saved FROM public.hermes_fleet_operation_receipts WHERE operation_id=p_operation_id FOR UPDATE;
  IF ROW(saved.kind,saved.target_binding_hash,saved.plan_hash,saved.operator_ref_hash,saved.begin_intent_hash)
    IS DISTINCT FROM ROW(p_kind,p_target_binding_hash,p_plan_hash,p_operator_ref_hash,intent) THEN RAISE EXCEPTION 'fleet_operation_conflict'; END IF;
  RETURN saved;
END;
$$;
CREATE FUNCTION public.read_hermes_fleet_operation(p_operation_id UUID,p_target_binding_hash TEXT,p_plan_hash TEXT)
RETURNS public.hermes_fleet_operation_receipts LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE saved public.hermes_fleet_operation_receipts;
BEGIN
  IF p_operation_id IS NULL OR p_target_binding_hash IS NULL OR p_plan_hash IS NULL OR p_target_binding_hash!~'^[0-9a-f]{64}$' OR p_plan_hash!~'^[0-9a-f]{64}$' THEN RAISE EXCEPTION 'fleet_identity_invalid'; END IF;
  SELECT * INTO saved FROM public.hermes_fleet_operation_receipts WHERE operation_id=p_operation_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'fleet_operation_not_found'; END IF;
  IF saved.target_binding_hash<>p_target_binding_hash OR saved.plan_hash<>p_plan_hash THEN RAISE EXCEPTION 'fleet_identity_mismatch'; END IF;
  RETURN saved;
END;
$$;
CREATE FUNCTION public.hermes_fleet_operation_transition(p_action TEXT,p_operation_id UUID,p_target_binding_hash TEXT,p_plan_hash TEXT,
  p_lease_hash TEXT,p_expected_revision BIGINT,p_expected_stage TEXT,p_next_stage TEXT DEFAULT NULL,p_public_checkpoint JSONB DEFAULT NULL,
  p_seal_key_version INTEGER DEFAULT NULL,p_sealed_nonce TEXT DEFAULT NULL,p_sealed_checkpoint TEXT DEFAULT NULL,p_sealed_checkpoint_hash TEXT DEFAULT NULL)
RETURNS public.hermes_fleet_operation_receipts LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE saved public.hermes_fleet_operation_receipts; checked_at TIMESTAMPTZ; live BOOLEAN; incoming TEXT; old_outcome TEXT;
  stages CONSTANT TEXT[]:=ARRAY['planned','paused','drained','inventoried','applied','qualified','completed'];
BEGIN
  SELECT * INTO saved FROM public.hermes_fleet_operation_receipts WHERE operation_id=p_operation_id FOR UPDATE;
  -- Authority time is sampled only AFTER the row-lock wait.
  checked_at:=clock_timestamp();
  IF NOT FOUND THEN RAISE EXCEPTION 'fleet_operation_not_found'; END IF;
  IF saved.target_binding_hash IS DISTINCT FROM p_target_binding_hash OR saved.plan_hash IS DISTINCT FROM p_plan_hash THEN RAISE EXCEPTION 'fleet_identity_mismatch'; END IF;
  IF saved.revision IS DISTINCT FROM p_expected_revision OR saved.stage IS DISTINCT FROM p_expected_stage THEN RAISE EXCEPTION 'fleet_stale_revision_or_stage'; END IF;
  IF saved.revision=9007199254740991 THEN RAISE EXCEPTION 'fleet_revision_overflow'; END IF;
  IF saved.status='completed' THEN RAISE EXCEPTION 'fleet_already_completed'; END IF;
  IF p_lease_hash IS NULL OR p_lease_hash!~'^[0-9a-f]{64}$' THEN RAISE EXCEPTION 'fleet_invalid_lease'; END IF;
  live:=saved.lease_expires_at IS NOT NULL AND saved.lease_expires_at>checked_at;
  old_outcome:=saved.public_checkpoint->>'outcome';
  IF p_action='acquire' THEN
    IF live AND saved.lease_hash<>p_lease_hash THEN RAISE EXCEPTION 'fleet_lease_busy'; END IF;
    saved.lease_hash:=p_lease_hash; saved.lease_expires_at:=checked_at+INTERVAL '2 minutes';
  ELSE
    IF saved.lease_hash IS DISTINCT FROM p_lease_hash THEN RAISE EXCEPTION 'fleet_lease_expired_or_wrong'; END IF;
    IF NOT live AND p_action<>'block' THEN RAISE EXCEPTION 'fleet_lease_expired_or_wrong'; END IF;
    IF p_action IN ('checkpoint','block') THEN
      IF NOT public.hermes_fleet_checkpoint_valid(p_public_checkpoint) OR NOT public.hermes_fleet_seal_valid(p_seal_key_version,p_sealed_nonce,p_sealed_checkpoint,p_sealed_checkpoint_hash)
        OR p_public_checkpoint->>'outcome'='not_started' THEN RAISE EXCEPTION 'fleet_checkpoint_invalid'; END IF;
      incoming:=p_public_checkpoint->>'outcome';
    END IF;
    CASE p_action
      WHEN 'renew' THEN saved.lease_expires_at:=checked_at+INTERVAL '2 minutes';
      WHEN 'release' THEN saved.lease_hash:=NULL; saved.lease_expires_at:=NULL;
      WHEN 'checkpoint' THEN
        IF p_next_stage IS NULL OR p_next_stage='completed' OR array_position(stages,p_next_stage) IS NULL THEN RAISE EXCEPTION 'fleet_invalid_stage'; END IF;
        IF saved.status='blocked' THEN
          IF p_next_stage<>saved.stage OR (old_outcome='confirmed' AND p_public_checkpoint IS DISTINCT FROM saved.public_checkpoint)
            OR old_outcome NOT IN ('unknown','in_progress','confirmed') THEN RAISE EXCEPTION 'fleet_blocked'; END IF;
        ELSE
          IF incoming='confirmed' AND p_public_checkpoint->>'code' IS NOT NULL THEN RAISE EXCEPTION 'fleet_use_block'; END IF;
          IF p_next_stage<>saved.stage AND (array_position(stages,p_next_stage)<>array_position(stages,saved.stage)+1 OR old_outcome<>'confirmed'
            OR saved.last_error_code IS NOT NULL OR incoming<>'confirmed' OR p_public_checkpoint->>'code' IS NOT NULL) THEN RAISE EXCEPTION 'fleet_invalid_stage'; END IF;
          IF incoming='unknown' THEN saved.status:='blocked'; END IF;
        END IF;
        saved.stage:=p_next_stage;
      WHEN 'block' THEN
        IF NOT ((saved.status='active' AND old_outcome='in_progress') OR (saved.status='blocked' AND old_outcome IN ('unknown','in_progress')))
          OR incoming NOT IN ('unknown','confirmed') OR p_public_checkpoint->>'code' IS NULL
          OR (NOT live AND incoming<>'unknown') THEN RAISE EXCEPTION 'fleet_invalid_block'; END IF;
        saved.status:='blocked'; saved.lease_hash:=NULL; saved.lease_expires_at:=NULL;
      WHEN 'resume' THEN
        IF saved.status<>'blocked' OR old_outcome<>'confirmed' OR saved.last_error_code IS NOT NULL THEN RAISE EXCEPTION 'fleet_not_reconciled'; END IF;
        saved.status:='active';
      WHEN 'complete' THEN
        IF saved.status<>'active' OR saved.stage<>'qualified' OR old_outcome<>'confirmed' OR saved.last_error_code IS NOT NULL THEN RAISE EXCEPTION 'fleet_not_qualified'; END IF;
        saved.status:='completed'; saved.stage:='completed'; saved.completed_at:=checked_at; saved.lease_hash:=NULL; saved.lease_expires_at:=NULL;
      ELSE RAISE EXCEPTION 'fleet_invalid_action';
    END CASE;
    IF p_action IN ('checkpoint','block') THEN
      saved.public_checkpoint:=p_public_checkpoint; saved.last_error_code:=p_public_checkpoint->>'code';
      saved.seal_key_version:=p_seal_key_version; saved.sealed_nonce:=p_sealed_nonce;
      saved.sealed_checkpoint:=p_sealed_checkpoint; saved.sealed_checkpoint_hash:=p_sealed_checkpoint_hash;
    END IF;
  END IF;
  UPDATE public.hermes_fleet_operation_receipts SET status=saved.status,stage=saved.stage,revision=saved.revision+1,lease_hash=saved.lease_hash,
    lease_expires_at=saved.lease_expires_at,public_checkpoint=saved.public_checkpoint,seal_key_version=saved.seal_key_version,sealed_nonce=saved.sealed_nonce,
    sealed_checkpoint=saved.sealed_checkpoint,sealed_checkpoint_hash=saved.sealed_checkpoint_hash,last_error_code=saved.last_error_code,
    updated_at=checked_at,completed_at=saved.completed_at WHERE operation_id=p_operation_id RETURNING * INTO saved;
  RETURN saved;
END;
$$;

CREATE FUNCTION public.acquire_hermes_fleet_operation_lease(p_operation_id UUID,p_target_binding_hash TEXT,p_plan_hash TEXT,p_lease_hash TEXT,p_expected_revision BIGINT,p_expected_stage TEXT)
RETURNS public.hermes_fleet_operation_receipts LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog AS $$
  SELECT public.hermes_fleet_operation_transition('acquire',p_operation_id,p_target_binding_hash,p_plan_hash,p_lease_hash,p_expected_revision,p_expected_stage);
$$;

CREATE FUNCTION public.renew_hermes_fleet_operation_lease(p_operation_id UUID,p_target_binding_hash TEXT,p_plan_hash TEXT,p_lease_hash TEXT,p_expected_revision BIGINT,p_expected_stage TEXT)
RETURNS public.hermes_fleet_operation_receipts LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog AS $$
  SELECT public.hermes_fleet_operation_transition('renew',p_operation_id,p_target_binding_hash,p_plan_hash,p_lease_hash,p_expected_revision,p_expected_stage);
$$;

CREATE FUNCTION public.release_hermes_fleet_operation_lease(p_operation_id UUID,p_target_binding_hash TEXT,p_plan_hash TEXT,p_lease_hash TEXT,p_expected_revision BIGINT,p_expected_stage TEXT)
RETURNS public.hermes_fleet_operation_receipts LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog AS $$
  SELECT public.hermes_fleet_operation_transition('release',p_operation_id,p_target_binding_hash,p_plan_hash,p_lease_hash,p_expected_revision,p_expected_stage);
$$;

CREATE FUNCTION public.checkpoint_hermes_fleet_operation(p_operation_id UUID,p_target_binding_hash TEXT,p_plan_hash TEXT,p_lease_hash TEXT,p_expected_revision BIGINT,p_expected_stage TEXT,p_next_stage TEXT,p_public_checkpoint JSONB,p_seal_key_version INTEGER,p_sealed_nonce TEXT,p_sealed_checkpoint TEXT,p_sealed_checkpoint_hash TEXT)
RETURNS public.hermes_fleet_operation_receipts LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog AS $$
  SELECT public.hermes_fleet_operation_transition('checkpoint',p_operation_id,p_target_binding_hash,p_plan_hash,p_lease_hash,p_expected_revision,p_expected_stage,p_next_stage,p_public_checkpoint,p_seal_key_version,p_sealed_nonce,p_sealed_checkpoint,p_sealed_checkpoint_hash);
$$;

CREATE FUNCTION public.block_hermes_fleet_operation(p_operation_id UUID,p_target_binding_hash TEXT,p_plan_hash TEXT,p_lease_hash TEXT,p_expected_revision BIGINT,p_expected_stage TEXT,p_public_checkpoint JSONB,p_seal_key_version INTEGER,p_sealed_nonce TEXT,p_sealed_checkpoint TEXT,p_sealed_checkpoint_hash TEXT)
RETURNS public.hermes_fleet_operation_receipts LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog AS $$
  SELECT public.hermes_fleet_operation_transition('block',p_operation_id,p_target_binding_hash,p_plan_hash,p_lease_hash,p_expected_revision,p_expected_stage,NULL,p_public_checkpoint,p_seal_key_version,p_sealed_nonce,p_sealed_checkpoint,p_sealed_checkpoint_hash);
$$;

CREATE FUNCTION public.resume_hermes_fleet_operation(p_operation_id UUID,p_target_binding_hash TEXT,p_plan_hash TEXT,p_lease_hash TEXT,p_expected_revision BIGINT,p_expected_stage TEXT)
RETURNS public.hermes_fleet_operation_receipts LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog AS $$
  SELECT public.hermes_fleet_operation_transition('resume',p_operation_id,p_target_binding_hash,p_plan_hash,p_lease_hash,p_expected_revision,p_expected_stage);
$$;

CREATE FUNCTION public.complete_hermes_fleet_operation(p_operation_id UUID,p_target_binding_hash TEXT,p_plan_hash TEXT,p_lease_hash TEXT,p_expected_revision BIGINT,p_expected_stage TEXT)
RETURNS public.hermes_fleet_operation_receipts LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog AS $$
  SELECT public.hermes_fleet_operation_transition('complete',p_operation_id,p_target_binding_hash,p_plan_hash,p_lease_hash,p_expected_revision,p_expected_stage);
$$;
REVOKE ALL ON FUNCTION public.hermes_fleet_checkpoint_valid(JSONB) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.hermes_fleet_seal_valid(INTEGER,TEXT,TEXT,TEXT) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.hermes_fleet_begin_intent(JSONB,INTEGER,TEXT,TEXT,TEXT) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.hermes_fleet_operation_immutable() FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.hermes_fleet_operation_transition(TEXT,UUID,TEXT,TEXT,TEXT,BIGINT,TEXT,TEXT,JSONB,INTEGER,TEXT,TEXT,TEXT) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.begin_hermes_fleet_operation(UUID,TEXT,TEXT,TEXT,TEXT,JSONB,INTEGER,TEXT,TEXT,TEXT) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.begin_hermes_fleet_operation(UUID,TEXT,TEXT,TEXT,TEXT,JSONB,INTEGER,TEXT,TEXT,TEXT) TO service_role;
REVOKE ALL ON FUNCTION public.read_hermes_fleet_operation(UUID,TEXT,TEXT) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.read_hermes_fleet_operation(UUID,TEXT,TEXT) TO service_role;
REVOKE ALL ON FUNCTION public.acquire_hermes_fleet_operation_lease(UUID,TEXT,TEXT,TEXT,BIGINT,TEXT) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.acquire_hermes_fleet_operation_lease(UUID,TEXT,TEXT,TEXT,BIGINT,TEXT) TO service_role;
REVOKE ALL ON FUNCTION public.renew_hermes_fleet_operation_lease(UUID,TEXT,TEXT,TEXT,BIGINT,TEXT) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.renew_hermes_fleet_operation_lease(UUID,TEXT,TEXT,TEXT,BIGINT,TEXT) TO service_role;
REVOKE ALL ON FUNCTION public.release_hermes_fleet_operation_lease(UUID,TEXT,TEXT,TEXT,BIGINT,TEXT) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.release_hermes_fleet_operation_lease(UUID,TEXT,TEXT,TEXT,BIGINT,TEXT) TO service_role;
REVOKE ALL ON FUNCTION public.checkpoint_hermes_fleet_operation(UUID,TEXT,TEXT,TEXT,BIGINT,TEXT,TEXT,JSONB,INTEGER,TEXT,TEXT,TEXT) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.checkpoint_hermes_fleet_operation(UUID,TEXT,TEXT,TEXT,BIGINT,TEXT,TEXT,JSONB,INTEGER,TEXT,TEXT,TEXT) TO service_role;
REVOKE ALL ON FUNCTION public.block_hermes_fleet_operation(UUID,TEXT,TEXT,TEXT,BIGINT,TEXT,JSONB,INTEGER,TEXT,TEXT,TEXT) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.block_hermes_fleet_operation(UUID,TEXT,TEXT,TEXT,BIGINT,TEXT,JSONB,INTEGER,TEXT,TEXT,TEXT) TO service_role;
REVOKE ALL ON FUNCTION public.resume_hermes_fleet_operation(UUID,TEXT,TEXT,TEXT,BIGINT,TEXT) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.resume_hermes_fleet_operation(UUID,TEXT,TEXT,TEXT,BIGINT,TEXT) TO service_role;
REVOKE ALL ON FUNCTION public.complete_hermes_fleet_operation(UUID,TEXT,TEXT,TEXT,BIGINT,TEXT) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.complete_hermes_fleet_operation(UUID,TEXT,TEXT,TEXT,BIGINT,TEXT) TO service_role;
COMMIT;
