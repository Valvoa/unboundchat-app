-- SPDX-License-Identifier: MIT
-- Add reset-only admission without enabling the reset rollout.
BEGIN;
SET LOCAL lock_timeout = '5s';

CREATE TABLE private.sync_reset_build_config (
  singleton BOOLEAN PRIMARY KEY CHECK (singleton),
  minimum_build BIGINT CHECK (minimum_build > 0)
);
ALTER TABLE private.sync_reset_build_config ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private.sync_reset_build_config
  FROM PUBLIC, anon, authenticated, service_role, authenticator;
INSERT INTO private.sync_reset_build_config (singleton) VALUES (TRUE);

CREATE FUNCTION private.sync_reset_build_allowed()
RETURNS BOOLEAN LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE
  minimum BIGINT;
  envelope JSON;
  build_header JSON;
  build TEXT;
  seen TEXT[] := ARRAY[]::TEXT[];
  header_name TEXT;
  field RECORD;
BEGIN
  SELECT minimum_build INTO minimum FROM private.sync_reset_build_config WHERE singleton;
  IF minimum IS NULL THEN
    RETURN FALSE;
  END IF;

  BEGIN
    envelope := NULLIF(pg_catalog.current_setting('request.headers', TRUE), '')::JSON;
    IF pg_catalog.json_typeof(envelope) IS DISTINCT FROM 'object' THEN
      RETURN FALSE;
    END IF;
    -- Validate all values, including decoded Unicode and JSONB numeric ranges.
    PERFORM envelope::JSONB;
    -- JSON retains repeated keys. JSONB would discard all but the last one.
    FOR field IN SELECT * FROM pg_catalog.json_each(envelope) LOOP
      header_name := pg_catalog.lower(field.key COLLATE "C");
      IF header_name = ANY(seen)
         OR pg_catalog.json_typeof(field.value) <> 'string' THEN
        RETURN FALSE;
      END IF;
      seen := pg_catalog.array_append(seen, header_name);
      IF header_name = 'x-unbound-app-build' THEN
        build_header := field.value;
      END IF;
    END LOOP;
    IF pg_catalog.json_typeof(build_header) IS DISTINCT FROM 'string' THEN
      RETURN FALSE;
    END IF;
    build := build_header #>> '{}';
  EXCEPTION
    WHEN invalid_text_representation OR untranslatable_character
      OR character_not_in_repertoire OR numeric_value_out_of_range
      OR program_limit_exceeded THEN
      RETURN FALSE;
  END;

  -- This also rejects duplicate header values joined with commas by ingress.
  IF pg_catalog.length(build) NOT BETWEEN 1 AND 19 OR build COLLATE "C" ~ '[^0-9]' THEN
    RETURN FALSE;
  END IF;
  RETURN build::NUMERIC BETWEEN minimum AND 9223372036854775807;
END;
$$;

CREATE FUNCTION private.require_sync_reset_build()
RETURNS void LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  IF NOT private.sync_reset_build_allowed() THEN
    RAISE SQLSTATE 'PT426' USING MESSAGE = 'sync_reset_update_required';
  END IF;
END;
$$;

CREATE FUNCTION private.sync_reset_deletion_admitted(owner_id UUID)
RETURNS BOOLEAN LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT EXISTS (SELECT 1 FROM public.account_deletion_receipts WHERE user_id = owner_id)
    OR EXISTS (SELECT 1 FROM public.account_deletion_tombstones WHERE user_id = owner_id)
    OR EXISTS (SELECT 1 FROM public.cloud_account_tombstones WHERE account_id = owner_id);
$$;

CREATE FUNCTION private.require_no_sync_reset_deletion(owner_id UUID)
RETURNS void LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  IF owner_id IS NOT NULL AND private.sync_reset_deletion_admitted(owner_id) THEN
    RAISE SQLSTATE 'PT423' USING MESSAGE = 'sync_reset_account_deleting';
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION private.sync_reset_build_allowed(), private.require_sync_reset_build(),
  private.sync_reset_deletion_admitted(UUID), private.require_no_sync_reset_deletion(UUID)
  FROM PUBLIC, anon, authenticated, service_role, authenticator;

-- Retain the exact reviewed relational wipe inventory and return shape.
CREATE OR REPLACE FUNCTION public.wipe_own_sync_data(
  p_reset_nonce TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
SET lock_timeout = '100ms'
AS $$
DECLARE
  current_user_id UUID := auth.uid();
  reset_nonce_bytes BYTEA;
  reset_nonce_out TEXT;
  next_reset_generation BIGINT;
  previous_reset_generation BIGINT;
  pending_reset public.sync_encryption_reset_guards%ROWTYPE;
  attachments_deleted BIGINT := 0;
  tool_data_deleted BIGINT := 0;
  agent_memories_deleted BIGINT := 0;
  agent_runs_deleted BIGINT := 0;
  agent_skills_deleted BIGINT := 0;
  agent_skill_files_deleted BIGINT := 0;
  tasks_deleted BIGINT := 0;
  workspace_files_deleted BIGINT := 0;
  cost_events_deleted BIGINT := 0;
  messages_deleted BIGINT := 0;
  conversations_deleted BIGINT := 0;
  folders_deleted BIGINT := 0;
BEGIN
  PERFORM private.require_no_sync_reset_deletion(current_user_id);
  PERFORM private.require_sync_reset_build();
  IF current_user_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated';
  END IF;

  -- Every row writer takes the same transaction-scoped owner fence.
  PERFORM private.try_sync_owner_admission(ARRAY[current_user_id]);
  PERFORM private.require_no_sync_reset_deletion(current_user_id);

  SELECT reset_guard.*
  INTO pending_reset
  FROM public.sync_encryption_reset_guards AS reset_guard
  WHERE reset_guard.user_id = current_user_id
  FOR UPDATE;

  IF FOUND THEN
    IF p_reset_nonce IS NULL THEN
      RAISE EXCEPTION 'A sync encryption reset is already pending';
    END IF;
    BEGIN
      reset_nonce_bytes := pg_catalog.decode(p_reset_nonce, 'base64');
    EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION 'Reset capability does not match the pending wipe';
    END;
    IF extensions.digest(reset_nonce_bytes, 'sha256')
       IS DISTINCT FROM pending_reset.nonce_hash THEN
      RAISE EXCEPTION 'Reset capability does not match the pending wipe';
    END IF;
    next_reset_generation := pending_reset.reset_generation;
    previous_reset_generation := next_reset_generation - 1;
    reset_nonce_out := p_reset_nonce;
  ELSE
    IF NOT public.is_current_sync_session_generation(current_user_id) THEN
      RAISE EXCEPTION 'Stale sync reset generation';
    END IF;
    IF p_reset_nonce IS NOT NULL THEN
      RAISE EXCEPTION 'No matching reset is pending';
    END IF;
    SELECT COALESCE(profile.reset_generation, 0)
    INTO previous_reset_generation
    FROM public.user_sync_profiles AS profile
    WHERE profile.id = current_user_id;
    previous_reset_generation := COALESCE(previous_reset_generation, 0);
    next_reset_generation := previous_reset_generation + 1;
    reset_nonce_bytes := extensions.gen_random_bytes(32);
    reset_nonce_out := pg_catalog.encode(reset_nonce_bytes, 'base64');

    INSERT INTO public.sync_encryption_reset_guards (
      user_id,
      reset_generation,
      nonce_hash,
      created_at
    ) VALUES (
      current_user_id,
      next_reset_generation,
      extensions.digest(reset_nonce_bytes, 'sha256'),
      pg_catalog.now()
    );

    INSERT INTO public.sync_session_reset_generations (
      session_id,
      user_id,
      reset_generation
    )
    SELECT session.id, current_user_id, previous_reset_generation
    FROM auth.sessions AS session
    WHERE session.user_id = current_user_id
    ON CONFLICT (session_id) DO NOTHING;
  END IF;

  DELETE FROM public.sync_attachments WHERE user_id = current_user_id;
  GET DIAGNOSTICS attachments_deleted = ROW_COUNT;
  DELETE FROM public.sync_tool_data WHERE user_id = current_user_id;
  GET DIAGNOSTICS tool_data_deleted = ROW_COUNT;
  DELETE FROM public.sync_agent_memories WHERE user_id = current_user_id;
  GET DIAGNOSTICS agent_memories_deleted = ROW_COUNT;
  DELETE FROM public.sync_agent_runs WHERE user_id = current_user_id;
  GET DIAGNOSTICS agent_runs_deleted = ROW_COUNT;
  DELETE FROM public.sync_agent_skill_files WHERE user_id = current_user_id;
  GET DIAGNOSTICS agent_skill_files_deleted = ROW_COUNT;
  DELETE FROM public.sync_conversation_preferences WHERE user_id = current_user_id;
  DELETE FROM public.sync_agent_skills WHERE user_id = current_user_id;
  GET DIAGNOSTICS agent_skills_deleted = ROW_COUNT;
  DELETE FROM public.sync_tasks WHERE user_id = current_user_id;
  GET DIAGNOSTICS tasks_deleted = ROW_COUNT;
  DELETE FROM public.sync_workspace_files WHERE user_id = current_user_id;
  GET DIAGNOSTICS workspace_files_deleted = ROW_COUNT;
  DELETE FROM public.sync_cost_events WHERE user_id = current_user_id;
  GET DIAGNOSTICS cost_events_deleted = ROW_COUNT;
  DELETE FROM public.sync_messages WHERE user_id = current_user_id;
  GET DIAGNOSTICS messages_deleted = ROW_COUNT;
  DELETE FROM public.sync_conversations WHERE user_id = current_user_id;
  GET DIAGNOSTICS conversations_deleted = ROW_COUNT;
  DELETE FROM public.sync_folders WHERE user_id = current_user_id;
  GET DIAGNOSTICS folders_deleted = ROW_COUNT;

  PERFORM pg_catalog.set_config(
    'unboundchat.sync_encryption_transition',
    'wipe',
    TRUE
  );

  UPDATE public.user_sync_profiles
  SET encryption_salt = 'DELETED',
      is_deleted = TRUE,
      sync_version = 0,
      reset_generation = next_reset_generation,
      failed_decryption_attempts = 0,
      verifier_ciphertext = NULL,
      verifier_nonce = NULL,
      encrypted_api_keys = NULL,
      api_keys_nonce = NULL,
      encrypted_model_settings = NULL,
      model_settings_nonce = NULL,
      encrypted_web_search_settings = NULL,
      web_search_settings_nonce = NULL,
      encrypted_title_gen_settings = NULL,
      title_gen_settings_nonce = NULL,
      encrypted_system_prompts = NULL,
      system_prompts_nonce = NULL,
      encrypted_chat_retention_settings = NULL,
      chat_retention_settings_nonce = NULL,
      last_sync_at = NULL,
      updated_at = pg_catalog.now()
  WHERE id = current_user_id;

  PERFORM pg_catalog.set_config(
    'unboundchat.sync_encryption_transition',
    '',
    TRUE
  );

  RETURN pg_catalog.jsonb_build_object(
    'attachments_deleted', attachments_deleted,
    'tool_data_deleted', tool_data_deleted,
    'agent_memories_deleted', agent_memories_deleted,
    'agent_runs_deleted', agent_runs_deleted,
    'agent_skills_deleted', agent_skills_deleted,
    'agent_skill_files_deleted', agent_skill_files_deleted,
    'tasks_deleted', tasks_deleted,
    'workspace_files_deleted', workspace_files_deleted,
    'cost_events_deleted', cost_events_deleted,
    'messages_deleted', messages_deleted,
    'conversations_deleted', conversations_deleted,
    'folders_deleted', folders_deleted,
    'reset_generation', next_reset_generation,
    'reset_nonce', reset_nonce_out
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.wipe_own_sync_data_v2(
  p_expected_generation BIGINT, p_capability TEXT
) RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' SET lock_timeout='100ms' AS $$
DECLARE owner_id UUID:=auth.uid(); secret BYTEA; generation BIGINT; profile_exists BOOLEAN;
  pending public.sync_encryption_reset_guards%ROWTYPE; result JSONB;
BEGIN
  PERFORM private.require_no_sync_reset_deletion(owner_id);
  PERFORM private.require_sync_reset_build();
  IF owner_id IS NULL OR p_expected_generation IS NULL OR p_expected_generation<0
     OR p_expected_generation=9223372036854775807
     OR p_capability IS NULL OR length(p_capability)>128 THEN
    RAISE EXCEPTION 'Reset capability does not match the pending wipe';
  END IF;
  BEGIN secret:=pg_catalog.decode(p_capability,'base64');
  EXCEPTION WHEN invalid_parameter_value THEN
    RAISE EXCEPTION 'Reset capability does not match the pending wipe';
  END;
  IF octet_length(secret)<>32 THEN
    RAISE EXCEPTION 'Reset capability does not match the pending wipe';
  END IF;
  PERFORM private.try_sync_owner_admission(ARRAY[owner_id]);
  PERFORM private.require_no_sync_reset_deletion(owner_id);
  SELECT * INTO pending FROM public.sync_encryption_reset_guards WHERE user_id=owner_id FOR UPDATE;
  IF FOUND THEN
    IF pending.reset_generation IS DISTINCT FROM p_expected_generation+1
       OR pending.nonce_hash IS DISTINCT FROM extensions.digest(secret,'sha256') THEN
      RAISE EXCEPTION 'Reset capability does not match the pending wipe';
    END IF;
    -- A receipt lookup must never repeat relational deletion or advance a session.
    RETURN jsonb_build_object('reset_generation',pending.reset_generation);
  END IF;
  SELECT reset_generation INTO generation FROM public.user_sync_profiles WHERE id=owner_id FOR UPDATE;
  profile_exists:=FOUND;
  generation:=COALESCE(generation,0);
  IF generation<>p_expected_generation THEN
    RAISE EXCEPTION 'Stale sync reset generation';
  END IF;
  IF profile_exists THEN
    IF NOT public.is_current_sync_session_generation(owner_id) THEN
      RAISE EXCEPTION 'Stale sync reset generation';
    END IF;
  ELSIF NOT EXISTS(SELECT 1 FROM auth.sessions WHERE user_id=owner_id
      AND id=public.sync_current_session_id())
      OR EXISTS(SELECT 1 FROM public.sync_session_reset_generations
        WHERE user_id=owner_id AND reset_generation<>0) THEN
    -- An account which never configured sync has no profile to fence. Only
    -- its live initial-generation session can create the first tombstone.
    RAISE EXCEPTION 'Stale sync reset generation';
  END IF;
  -- The guard below selects the old RPC's pending-reset branch, which skips
  -- its first-wipe session inventory. Freeze missing bindings here, including
  -- the caller on no-profile accounts, before either path advances generation.
  INSERT INTO public.sync_session_reset_generations(session_id,user_id,reset_generation)
    SELECT session.id,owner_id,generation FROM auth.sessions AS session
    WHERE session.user_id=owner_id ON CONFLICT(session_id) DO NOTHING;
  INSERT INTO public.sync_encryption_reset_guards(user_id,reset_generation,nonce_hash)
    VALUES(owner_id,generation+1,extensions.digest(secret,'sha256'));
  -- The original RPC's pending branch uses this guard and the same owner fence.
  -- It performs the complete reviewed relational and blob inventory.
  result:=public.wipe_own_sync_data(p_capability);
  -- Even an account that never initialized sync needs a matching tombstone.
  PERFORM set_config('unboundchat.sync_encryption_transition','wipe',TRUE);
  INSERT INTO public.user_sync_profiles(id,encryption_salt,is_deleted,reset_generation,sync_version)
    VALUES(owner_id,'DELETED',TRUE,generation+1,0) ON CONFLICT(id) DO NOTHING;
  PERFORM set_config('unboundchat.sync_encryption_transition','',TRUE);
  UPDATE public.sync_blob_upload_reservations SET claimed_at=COALESCE(claimed_at,now())
    WHERE user_id=owner_id AND settled_at IS NULL AND (reset_generation IS NULL OR reset_generation<generation+1);
  INSERT INTO public.sync_blob_cleanup_jobs(user_id,storage_key,next_attempt)
    SELECT user_id,storage_key,GREATEST(now(),put_horizon) FROM public.sync_blob_upload_reservations
    WHERE user_id=owner_id AND settled_at IS NULL AND claimed_at IS NOT NULL ON CONFLICT DO NOTHING;
  RETURN result-'reset_nonce';
END $$;

CREATE OR REPLACE FUNCTION public.erase_own_sync_data(
  p_expected_generation BIGINT,
  p_capability TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
SET lock_timeout = '100ms'
AS $$
DECLARE
  caller_id UUID := auth.uid();
  wiped JSONB;
  erased_generation BIGINT;
BEGIN
  PERFORM private.require_no_sync_reset_deletion(caller_id);
  PERFORM private.require_sync_reset_build();
  PERFORM private.refuse_sync_rollback_preference();
  IF caller_id IS NULL OR NOT private.is_sync_reset_supported(caller_id) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_reset_unavailable';
  END IF;
  wiped := public.wipe_own_sync_data_v2(p_expected_generation, p_capability);
  erased_generation := (wiped ->> 'reset_generation')::BIGINT;
  IF erased_generation IS NULL THEN
    RAISE EXCEPTION 'Stale sync reset generation';
  END IF;
  INSERT INTO public.sync_rebind_floors AS rebind_floor
    (user_id, floor_generation, raised_at)
  VALUES (caller_id, erased_generation, pg_catalog.now())
  ON CONFLICT (user_id) DO UPDATE
  SET floor_generation = GREATEST(rebind_floor.floor_generation,
        EXCLUDED.floor_generation),
      raised_at = EXCLUDED.raised_at;
  DELETE FROM public.sync_rebind_verifiers AS verifier
  WHERE verifier.user_id = caller_id;
  RETURN wiped;
END;
$$;

CREATE OR REPLACE FUNCTION public.claim_own_retired_sync_blob_cleanup(
  p_reset_generation BIGINT, p_capability TEXT, p_keys TEXT[] DEFAULT '{}'
) RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' SET lock_timeout='100ms' AS $$
DECLARE owner_id UUID:=auth.uid(); secret BYTEA; pending_guard public.sync_encryption_reset_guards%ROWTYPE;
  profile public.user_sync_profiles%ROWTYPE; key TEXT; parsed BIGINT;
  accepted TEXT[]:='{}'; legacy TEXT[]:='{}'; candidates TEXT[]; debt INT; receipts JSONB:='[]'; receipt UUID;
BEGIN
  PERFORM private.require_no_sync_reset_deletion(owner_id);
  PERFORM private.require_sync_reset_build();
  IF owner_id IS NULL OR p_capability IS NULL OR length(p_capability)>128
     OR p_keys IS NULL OR cardinality(p_keys)>1000 THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_cleanup_denied';
  END IF;
  BEGIN secret:=pg_catalog.decode(p_capability,'base64');
  EXCEPTION WHEN invalid_parameter_value THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_cleanup_denied';
  END;
  PERFORM private.try_sync_owner_admission(ARRAY[owner_id]);
  PERFORM private.require_no_sync_reset_deletion(owner_id);
  SELECT * INTO pending_guard FROM public.sync_encryption_reset_guards WHERE user_id=owner_id FOR UPDATE;
  SELECT * INTO profile FROM public.user_sync_profiles WHERE id=owner_id FOR NO KEY UPDATE NOWAIT;
  IF octet_length(secret)<>32 OR pending_guard.user_id IS NULL OR profile.id IS NULL
     OR profile.is_deleted IS DISTINCT FROM TRUE OR profile.encryption_salt IS DISTINCT FROM 'DELETED'
     OR pending_guard.reset_generation IS DISTINCT FROM p_reset_generation
     OR profile.reset_generation IS DISTINCT FROM p_reset_generation
     OR pending_guard.nonce_hash IS DISTINCT FROM extensions.digest(secret,'sha256') THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_cleanup_denied';
  END IF;
  -- SQL inventories legacy Storage, including nested directories, under the
  -- same fence. The Edge uses the service-role Storage API to remove bytes;
  -- deleting storage.objects directly would leak the backing objects.
  SELECT COALESCE(array_agg(name ORDER BY name),'{}') INTO legacy FROM (
    SELECT name FROM storage.objects WHERE bucket_id='sync-attachments'
      AND starts_with(name,owner_id::TEXT||'/') ORDER BY name LIMIT 1000
  ) inventory;
  SELECT COALESCE(array_agg(storage_key ORDER BY storage_key),'{}') INTO candidates FROM (
    SELECT storage_key FROM public.sync_blob_upload_reservations WHERE user_id=owner_id
      AND settled_at IS NULL AND (reset_generation IS NULL OR reset_generation<p_reset_generation)
      ORDER BY storage_key LIMIT 1000
  ) obligations;
  FOR key IN SELECT item FROM unnest(candidates||legacy||p_keys) WITH ORDINALITY AS inventory(item,position)
    GROUP BY item ORDER BY min(position) LIMIT 1000 LOOP
    parsed:=public.sync_blob_path_generation(key,owner_id);
    IF key IS NULL OR length(key)>1024 OR NOT starts_with(key,owner_id::TEXT||'/')
       OR key LIKE '%..%' OR (parsed IS NOT NULL AND parsed>=p_reset_generation)
       OR EXISTS(SELECT 1 FROM public.sync_blob_upload_reservations
          WHERE user_id=owner_id AND storage_key=key AND reset_generation>=p_reset_generation)
       OR EXISTS(SELECT 1 FROM public.sync_attachments WHERE user_id=owner_id AND storage_path=key AND NOT is_deleted)
       OR EXISTS(SELECT 1 FROM public.sync_workspace_files WHERE user_id=owner_id AND blob_path=key AND NOT is_deleted) THEN
      RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_cleanup_denied';
    END IF;
    -- Never supersede an in-flight delete. Its receipt alone owns this lease;
    -- replacing it could let a second delete settle while the first is active.
    IF EXISTS(SELECT 1 FROM public.sync_blob_cleanup_jobs WHERE user_id=owner_id
        AND storage_key=key AND lease_until>now()) THEN
      CONTINUE;
    END IF;
    SELECT count(*) INTO debt FROM public.sync_blob_upload_reservations WHERE user_id=owner_id AND settled_at IS NULL;
    IF debt>=4096 AND NOT EXISTS(SELECT 1 FROM public.sync_blob_upload_reservations WHERE user_id=owner_id AND storage_key=key) THEN
      RAISE EXCEPTION USING ERRCODE='PT429',MESSAGE='sync_blob_cleanup_capacity';
    END IF;
    INSERT INTO public.sync_blob_upload_reservations
      (user_id,storage_key,logical_key,reset_generation,signed_until,put_horizon,claimed_at)
      VALUES(owner_id,key,key,parsed,now(),now(),now())
      ON CONFLICT(user_id,storage_key) DO UPDATE
        SET claimed_at=COALESCE(sync_blob_upload_reservations.claimed_at,now()),
            settled_at=NULL;
    -- A bounded Edge delete may be in flight after this transaction. Lease the
    -- existing job so the worker cannot settle it and allow initialization
    -- during that delete. The worker resumes after the two-minute lease.
    receipt:=extensions.gen_random_uuid();
    INSERT INTO public.sync_blob_cleanup_jobs(user_id,storage_key,lease,lease_until)
      VALUES(owner_id,key,receipt,now()+interval '2 minutes')
      ON CONFLICT(user_id,storage_key) DO UPDATE
        SET lease=EXCLUDED.lease,lease_until=EXCLUDED.lease_until;
    accepted:=array_append(accepted,key);
    receipts:=receipts||jsonb_build_array(jsonb_build_object('user_id',owner_id,'storage_key',key,'lease',receipt,'lease_until',now()+interval '2 minutes'));
  END LOOP;
  -- Missing jobs are not deletion receipts. Count reservations themselves.
  SELECT count(*) INTO debt FROM (
    SELECT 1 FROM public.sync_blob_upload_reservations WHERE user_id=owner_id
      AND settled_at IS NULL AND (reset_generation IS NULL OR reset_generation<p_reset_generation)
      LIMIT 4097
  ) obligations;
  RETURN jsonb_build_object('keys',accepted,'legacyKeys',legacy,'pending',debt,'leases',receipts);
END $$;

-- Only capability-bearing initialization changes its lock budget.
CREATE OR REPLACE FUNCTION public.initialize_own_sync_encryption(
  p_encryption_salt TEXT,
  p_verifier_ciphertext TEXT,
  p_verifier_nonce TEXT,
  p_reset_nonce TEXT DEFAULT NULL,
  p_reset_generation BIGINT DEFAULT NULL
)
RETURNS TABLE (
  encryption_salt TEXT,
  is_deleted BOOLEAN,
  reset_generation BIGINT
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_user_id UUID := auth.uid();
  current_session_id UUID;
  decoded_salt BYTEA;
  decoded_reset_nonce BYTEA;
  pending_reset public.sync_encryption_reset_guards%ROWTYPE;
  target_generation BIGINT := 0;
  previous_lock_timeout TEXT;
BEGIN
  IF current_user_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated';
  END IF;
  IF p_reset_nonce IS NOT NULL OR p_reset_generation IS NOT NULL THEN
    previous_lock_timeout := pg_catalog.current_setting('lock_timeout');
    PERFORM pg_catalog.set_config('lock_timeout', '100ms', TRUE);
    PERFORM private.require_no_sync_reset_deletion(current_user_id);
  END IF;
  PERFORM private.try_sync_owner_admission(ARRAY[current_user_id]);
  IF previous_lock_timeout IS NOT NULL THEN
    PERFORM private.require_no_sync_reset_deletion(current_user_id);
  END IF;

  IF p_encryption_salt IS NULL
     OR pg_catalog.btrim(p_encryption_salt) = ''
     OR p_encryption_salt = 'DELETED'
     OR pg_catalog.length(p_encryption_salt) > 128 THEN
    RAISE EXCEPTION 'Invalid encryption salt';
  END IF;

  BEGIN
    decoded_salt := pg_catalog.decode(p_encryption_salt, 'base64');
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Invalid encryption salt';
  END;
  IF pg_catalog.octet_length(decoded_salt) NOT IN (16, 32) THEN
    RAISE EXCEPTION 'Invalid encryption salt';
  END IF;

  IF p_verifier_ciphertext IS NULL
     OR pg_catalog.btrim(p_verifier_ciphertext) = ''
     OR pg_catalog.length(p_verifier_ciphertext) > 8192
     OR p_verifier_nonce IS NULL
     OR pg_catalog.btrim(p_verifier_nonce) = ''
     OR pg_catalog.length(p_verifier_nonce) > 1024 THEN
    RAISE EXCEPTION 'Invalid passphrase verifier';
  END IF;

  SELECT reset_guard.*
  INTO pending_reset
  FROM public.sync_encryption_reset_guards AS reset_guard
  WHERE reset_guard.user_id = current_user_id
  FOR UPDATE;

  IF FOUND THEN
    IF p_reset_nonce IS NULL
       OR p_reset_generation IS DISTINCT FROM pending_reset.reset_generation THEN
      RAISE EXCEPTION 'Reset capability does not match the pending wipe';
    END IF;
    BEGIN
      decoded_reset_nonce := pg_catalog.decode(p_reset_nonce, 'base64');
    EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION 'Reset capability does not match the pending wipe';
    END;
    IF extensions.digest(decoded_reset_nonce, 'sha256')
       IS DISTINCT FROM pending_reset.nonce_hash THEN
      RAISE EXCEPTION 'Reset capability does not match the pending wipe';
    END IF;
    -- Legacy deletion must finish before the same physical key can be used
    -- by a new identity. Permanent claims already protect S3 publications;
    -- unresolved late PUTs remain with the worker across initialization.
    IF EXISTS(SELECT 1 FROM public.sync_blob_cleanup_jobs AS job
        WHERE job.user_id=current_user_id AND job.lease_until>now())
       OR EXISTS(SELECT 1 FROM storage.objects WHERE bucket_id='sync-attachments'
          AND starts_with(name,current_user_id::TEXT||'/')) THEN
      RAISE EXCEPTION USING ERRCODE='PT409',MESSAGE='sync_blob_cleanup_pending';
    END IF;
    target_generation := pending_reset.reset_generation;
  ELSIF p_reset_nonce IS NOT NULL OR p_reset_generation IS NOT NULL THEN
    RAISE EXCEPTION 'No matching reset is pending';
  ELSE
    SELECT profile.reset_generation
    INTO target_generation
    FROM public.user_sync_profiles AS profile
    WHERE profile.id = current_user_id;
    target_generation := COALESCE(target_generation, 0);
  END IF;

  IF pending_reset.user_id IS NOT NULL THEN
    -- Entitlement includes a format/generation check. Rebind only inside this
    -- capability-validated initialization transaction, after settled cleanup.
    -- Any later refusal rolls the binding back with identity/guard changes.
    current_session_id:=public.sync_current_session_id();
    IF current_session_id IS NULL THEN
      RAISE EXCEPTION 'Stale sync reset generation';
    END IF;
    INSERT INTO public.sync_session_reset_generations AS binding
      (session_id,user_id,reset_generation,bound_at)
      VALUES(current_session_id,current_user_id,target_generation,now())
      ON CONFLICT(session_id) DO UPDATE SET user_id=EXCLUDED.user_id,
        reset_generation=EXCLUDED.reset_generation,bound_at=EXCLUDED.bound_at;
  END IF;

  IF NOT public.can_user_sync(auth.uid()) THEN
    PERFORM 1
    FROM public.user_sync_profiles AS profile
    WHERE profile.id = current_user_id
      AND profile.encryption_salt = p_encryption_salt
      AND profile.verifier_ciphertext = p_verifier_ciphertext
      AND profile.verifier_nonce = p_verifier_nonce
      AND profile.reset_generation = target_generation
      AND COALESCE(profile.is_deleted, FALSE) = FALSE
      AND pending_reset.user_id IS NULL
    FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Sync profile creation requires an active subscription'
        USING ERRCODE = '42501', HINT = 'SYNC_SUBSCRIPTION_REQUIRED';
    END IF;
  END IF;

  PERFORM pg_catalog.set_config(
    'unboundchat.sync_encryption_transition',
    'initialize',
    TRUE
  );

  DELETE FROM public.user_sync_profiles AS profile
  WHERE profile.id = current_user_id
    AND (
      COALESCE(profile.is_deleted, FALSE) = TRUE
      OR profile.encryption_salt = 'DELETED'
    )
    AND pending_reset.user_id IS NOT NULL;

  RETURN QUERY
  INSERT INTO public.user_sync_profiles AS profile (
    id,
    encryption_salt,
    is_deleted,
    sync_version,
    failed_decryption_attempts,
    verifier_ciphertext,
    verifier_nonce,
    reset_generation,
    updated_at
  ) VALUES (
    current_user_id,
    p_encryption_salt,
    FALSE,
    1,
    0,
    p_verifier_ciphertext,
    p_verifier_nonce,
    target_generation,
    pg_catalog.now()
  )
  ON CONFLICT (id) DO UPDATE SET
    encryption_salt = EXCLUDED.encryption_salt,
    is_deleted = FALSE,
    sync_version = CASE
      WHEN profile.encryption_salt = EXCLUDED.encryption_salt
        THEN profile.sync_version
      ELSE 1
    END,
    failed_decryption_attempts = 0,
    verifier_ciphertext = EXCLUDED.verifier_ciphertext,
    verifier_nonce = EXCLUDED.verifier_nonce,
    reset_generation = EXCLUDED.reset_generation,
    updated_at = pg_catalog.now()
  WHERE (
      profile.encryption_salt = EXCLUDED.encryption_salt
      AND profile.reset_generation = EXCLUDED.reset_generation
      AND COALESCE(profile.is_deleted, FALSE) = FALSE
      AND (
        (
          NULLIF(pg_catalog.btrim(profile.verifier_ciphertext), '') IS NULL
          AND NULLIF(pg_catalog.btrim(profile.verifier_nonce), '') IS NULL
        )
        OR (
          profile.verifier_ciphertext = EXCLUDED.verifier_ciphertext
          AND profile.verifier_nonce = EXCLUDED.verifier_nonce
        )
      )
    )
    OR (
      COALESCE(profile.is_deleted, FALSE) = FALSE
      AND profile.reset_generation = EXCLUDED.reset_generation
      AND (
        profile.encryption_salt IS NULL
        OR pg_catalog.btrim(profile.encryption_salt) = ''
      )
    )
  RETURNING
    profile.encryption_salt,
    profile.is_deleted,
    profile.reset_generation;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Existing encryption salt cannot be replaced';
  END IF;

  DELETE FROM public.sync_encryption_reset_guards
  WHERE user_id = current_user_id;

  BEGIN
    current_session_id := NULLIF(auth.jwt() ->> 'session_id', '')::UUID;
  EXCEPTION WHEN OTHERS THEN
    current_session_id := NULL;
  END;
  IF current_session_id IS NOT NULL THEN
    INSERT INTO public.sync_session_reset_generations AS binding (
      session_id,
      user_id,
      reset_generation,
      bound_at
    ) VALUES (
      current_session_id,
      current_user_id,
      target_generation,
      pg_catalog.now()
    )
    ON CONFLICT (session_id) DO UPDATE
    SET user_id = EXCLUDED.user_id,
        reset_generation = EXCLUDED.reset_generation,
        bound_at = EXCLUDED.bound_at;
  END IF;

  PERFORM pg_catalog.set_config(
    'unboundchat.sync_encryption_transition',
    '',
    TRUE
  );
  IF previous_lock_timeout IS NOT NULL THEN
    PERFORM pg_catalog.set_config('lock_timeout', previous_lock_timeout, TRUE);
  END IF;
END;
$$;

CREATE FUNCTION private.initialize_sync_encryption_v2_for_request(
  p_encryption_salt TEXT,
  p_verifier_ciphertext TEXT,
  p_verifier_nonce TEXT,
  p_reset_nonce TEXT DEFAULT NULL,
  p_reset_generation BIGINT DEFAULT NULL,
  p_rebind_verifier_hash TEXT DEFAULT NULL
)
RETURNS TABLE (
  encryption_salt TEXT,
  is_deleted BOOLEAN,
  reset_generation BIGINT
)
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  caller_id UUID := auth.uid();
  caller_session UUID;
  rebind_hash BYTEA;
  bound_owner UUID;
  guard_found BOOLEAN;
  existing_profile public.user_sync_profiles%ROWTYPE;
  establishes_identity BOOLEAN;
  initialized_salt TEXT;
  initialized_deleted BOOLEAN;
  initialized_generation BIGINT;
  cleanup_hint TEXT;
  finish_capability BYTEA;
BEGIN
  PERFORM private.refuse_sync_rollback_preference();
  IF caller_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated';
  END IF;
  caller_session := public.sync_current_session_id();
  IF caller_session IS NULL THEN
    RAISE EXCEPTION 'Stale sync reset generation';
  END IF;
  IF p_rebind_verifier_hash IS NOT NULL THEN
    rebind_hash := private.sync_rebind_decode_hash(p_rebind_verifier_hash);
    IF rebind_hash IS NULL THEN
      RAISE EXCEPTION 'Invalid rebind verifier';
    END IF;
  END IF;
  -- The session lock too, as the rebind takes it, so the S10c read below
  -- cannot race a binding write for the same session id.
  PERFORM private.try_sync_owner_admission(ARRAY[caller_id], ARRAY[caller_session]);
  IF p_reset_nonce IS NOT NULL OR p_reset_generation IS NOT NULL THEN
    PERFORM private.require_no_sync_reset_deletion(caller_id);
  END IF;

  -- S10c: a session id bound to another account is never rebound here.
  SELECT binding.user_id INTO bound_owner
  FROM public.sync_session_reset_generations AS binding
  WHERE binding.session_id = caller_session;
  IF bound_owner IS NOT NULL AND bound_owner <> caller_id THEN
    RAISE EXCEPTION 'Stale sync reset generation';
  END IF;

  -- An explicit format-3 finish uses the capability for this generation.
  -- The owner fence already protects the guard-presence read. Refuse GET and
  -- HEAD before taking any row lock, including in read-only transactions.
  IF rebind_hash IS NOT NULL
     AND p_reset_generation IS NOT NULL
     AND pg_catalog.length(p_reset_nonce) <= 128
     AND pg_catalog.length(p_verifier_ciphertext) BETWEEN 4 AND 8192
     AND pg_catalog.starts_with(p_verifier_ciphertext, 'v3:')
     AND pg_catalog.length(p_verifier_nonce) <= 1024
     AND EXISTS (
       SELECT 1 FROM public.sync_encryption_reset_guards AS reset_guard
       WHERE reset_guard.user_id = caller_id
     ) THEN
    IF pg_catalog.current_setting('request.method', TRUE) IS DISTINCT FROM 'POST' THEN
      RAISE SQLSTATE 'PT405' USING MESSAGE = 'sync_reset_finish_post_required';
    END IF;

    BEGIN
      IF pg_catalog.octet_length(pg_catalog.decode(
           pg_catalog.substr(p_verifier_ciphertext, 4), 'base64')) > 16
         AND pg_catalog.octet_length(pg_catalog.decode(
           p_verifier_nonce, 'base64')) = 12 THEN
        finish_capability := pg_catalog.decode(p_reset_nonce, 'base64');
      END IF;
    EXCEPTION WHEN invalid_parameter_value THEN
      finish_capability := NULL;
    END;

    IF pg_catalog.octet_length(finish_capability) = 32 THEN
      PERFORM 1 FROM public.sync_encryption_reset_guards AS reset_guard
      WHERE reset_guard.user_id = caller_id
        AND reset_guard.reset_generation = p_reset_generation
        AND reset_guard.nonce_hash = extensions.digest(finish_capability, 'sha256')
      FOR UPDATE;
      IF FOUND THEN
        IF NOT EXISTS (
          SELECT 1 FROM public.user_sync_profiles AS profile
          WHERE profile.id = caller_id
            AND profile.reset_generation = p_reset_generation
            AND profile.is_deleted IS TRUE
            AND profile.encryption_salt = 'DELETED'
        ) THEN
          RAISE EXCEPTION 'Stale sync reset generation';
        END IF;

        -- Device sign-out locks this same user row before deleting sessions.
        -- Take that lock before querying liveness and hold it through commit.
        PERFORM 1 FROM auth.users WHERE id = caller_id FOR UPDATE;
        IF NOT public.is_own_auth_session_live() THEN
          RAISE SQLSTATE 'PT401' USING MESSAGE = 'device_session_revoked';
        END IF;

        -- Complete the wipe for this owner before publishing the new identity.
        -- A later refusal in v1 rolls these changes back with its own writes.
        DELETE FROM public.sync_agent_runs WHERE user_id = caller_id;
        DELETE FROM public.user_ssh_authority WHERE user_id = caller_id;
        DELETE FROM public.sync_session_ciphertext_capabilities WHERE user_id = caller_id;
        DELETE FROM public.sync_account_ciphertext_epochs WHERE user_id = caller_id;
        INSERT INTO public.sync_account_ciphertext_epochs
          (user_id, ciphertext_version, migration_state)
        VALUES (caller_id, 3, 'stable');
        PERFORM public.register_sync_ciphertext_capability(caller_id, 3);
      END IF;
    END IF;
  END IF;

  -- H4: the guard first, FOR UPDATE, then branch.
  PERFORM 1 FROM public.sync_encryption_reset_guards AS reset_guard
  WHERE reset_guard.user_id = caller_id
  FOR UPDATE;
  guard_found := FOUND;
  IF guard_found THEN
    establishes_identity := TRUE;
  ELSE
    SELECT profile.* INTO existing_profile
    FROM public.user_sync_profiles AS profile
    WHERE profile.id = caller_id;
    IF NOT FOUND THEN
      establishes_identity := TRUE;
    ELSE
      establishes_identity :=
        COALESCE(existing_profile.is_deleted, FALSE) = FALSE
        AND NULLIF(pg_catalog.btrim(existing_profile.encryption_salt), '') IS NULL;
      IF NOT public.is_current_sync_session_generation(caller_id) THEN
        RAISE EXCEPTION 'Stale sync reset generation';
      END IF;
    END IF;
    IF NOT establishes_identity AND rebind_hash IS NOT NULL THEN
      RAISE EXCEPTION 'Rebind verifier requires a reset or first setup';
    END IF;
  END IF;

  BEGIN
    SELECT initialized.encryption_salt, initialized.is_deleted,
      initialized.reset_generation
    INTO initialized_salt, initialized_deleted, initialized_generation
    FROM public.initialize_own_sync_encryption(
      p_encryption_salt, p_verifier_ciphertext, p_verifier_nonce,
      p_reset_nonce, p_reset_generation) AS initialized;
  EXCEPTION WHEN SQLSTATE 'PT409' THEN
    -- v1 has already validated the capability. Legacy objects need another
    -- cleanup call; leases only need time.
    cleanup_hint := CASE WHEN EXISTS (
        SELECT 1 FROM storage.objects AS legacy_object
        WHERE legacy_object.bucket_id = 'sync-attachments'
          AND pg_catalog.starts_with(legacy_object.name, caller_id::TEXT || '/'))
      THEN 'SYNC_CLEANUP_LEGACY_OBJECTS' ELSE 'SYNC_CLEANUP_LEASES' END;
    RAISE EXCEPTION USING ERRCODE = 'PT409',
      MESSAGE = 'sync_blob_cleanup_pending', HINT = cleanup_hint;
  END;

  IF establishes_identity THEN
    IF rebind_hash IS NOT NULL THEN
      INSERT INTO public.sync_rebind_verifiers AS verifier
        (user_id, reset_generation, verifier_hash, source)
      VALUES (caller_id, initialized_generation, rebind_hash, 'initialize')
      ON CONFLICT ON CONSTRAINT sync_rebind_verifiers_pkey DO UPDATE
      SET verifier_hash = EXCLUDED.verifier_hash,
          source = EXCLUDED.source,
          updated_at = pg_catalog.now();
    END IF;
    DELETE FROM public.sync_rebind_verifiers AS verifier
    WHERE verifier.user_id = caller_id
      AND verifier.reset_generation < initialized_generation;
    DELETE FROM public.sync_rebind_attempts AS attempt
    WHERE attempt.user_id = caller_id;
  END IF;

  encryption_salt := initialized_salt;
  is_deleted := initialized_deleted;
  reset_generation := initialized_generation;
  RETURN NEXT;
END;
$$;
REVOKE ALL ON FUNCTION private.initialize_sync_encryption_v2_for_request(TEXT, TEXT, TEXT, TEXT, BIGINT, TEXT)
  FROM PUBLIC, anon, authenticated, service_role, authenticator;

CREATE OR REPLACE FUNCTION public.initialize_own_sync_encryption_v2(
  p_encryption_salt TEXT, p_verifier_ciphertext TEXT, p_verifier_nonce TEXT,
  p_reset_nonce TEXT DEFAULT NULL, p_reset_generation BIGINT DEFAULT NULL,
  p_rebind_verifier_hash TEXT DEFAULT NULL
)
RETURNS TABLE (encryption_salt TEXT, is_deleted BOOLEAN, reset_generation BIGINT)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE previous_lock_timeout TEXT;
BEGIN
  IF p_reset_nonce IS NOT NULL OR p_reset_generation IS NOT NULL THEN
    previous_lock_timeout := pg_catalog.current_setting('lock_timeout');
    PERFORM pg_catalog.set_config('lock_timeout', '100ms', TRUE);
    PERFORM private.require_no_sync_reset_deletion(auth.uid());
  END IF;
  RETURN QUERY SELECT * FROM private.initialize_sync_encryption_v2_for_request(
    p_encryption_salt, p_verifier_ciphertext, p_verifier_nonce,
    p_reset_nonce, p_reset_generation, p_rebind_verifier_hash
  );
  IF previous_lock_timeout IS NOT NULL THEN
    PERFORM pg_catalog.set_config('lock_timeout', previous_lock_timeout, TRUE);
  END IF;
END;
$$;

-- PostgreSQL arms statement_timeout at statement start. Set it in the
-- separate PostgREST pre-request statement, ahead of the top-level RPC.
CREATE OR REPLACE FUNCTION public.require_live_auth_session()
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  request_path TEXT := pg_catalog.current_setting('request.path', TRUE);
  role_name TEXT := auth.role();
  bounded BOOLEAN := FALSE;
BEGIN
  IF role_name = 'authenticated' THEN
    IF request_path IN (
      '/rpc/wipe_own_sync_data', '/rpc/wipe_own_sync_data_v2', '/rpc/erase_own_sync_data',
      '/rpc/claim_own_retired_sync_blob_cleanup'
    ) THEN
      bounded := TRUE;
    END IF;
    IF bounded THEN
      PERFORM pg_catalog.set_config('lock_timeout', '100ms', TRUE);
      PERFORM private.require_no_sync_reset_deletion(auth.uid());
    END IF;
    IF request_path IS DISTINCT FROM '/rpc/is_own_auth_session_live'
       AND NOT public.is_own_auth_session_live() THEN
      RAISE SQLSTATE 'PT401' USING MESSAGE = 'device_session_revoked';
    END IF;

  END IF;
  IF bounded THEN
    PERFORM pg_catalog.set_config('statement_timeout', '250ms', TRUE);
  END IF;
  IF bounded THEN
    PERFORM pg_catalog.set_config('lock_timeout', '100ms', TRUE);
  END IF;
END;
$$;

NOTIFY pgrst, 'reload schema';
COMMIT;
