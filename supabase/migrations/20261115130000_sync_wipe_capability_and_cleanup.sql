-- SPDX-License-Identifier: MIT
-- Client-held wipe authority and a separate retired-inventory cleanup lane.
-- No tables or columns are added. Never apply this file from a worker session.
BEGIN;
SET LOCAL lock_timeout = '5s';

CREATE FUNCTION public.wipe_own_sync_data_v2(
  p_expected_generation BIGINT, p_capability TEXT
) RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE owner_id UUID:=auth.uid(); secret BYTEA; generation BIGINT; profile_exists BOOLEAN;
  pending public.sync_encryption_reset_guards%ROWTYPE; result JSONB;
BEGIN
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
REVOKE ALL ON FUNCTION public.wipe_own_sync_data_v2(BIGINT,TEXT) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.wipe_own_sync_data_v2(BIGINT,TEXT) TO authenticated;

CREATE FUNCTION public.claim_own_retired_sync_blob_cleanup(
  p_reset_generation BIGINT, p_capability TEXT, p_keys TEXT[] DEFAULT '{}'
) RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE owner_id UUID:=auth.uid(); secret BYTEA; pending_guard public.sync_encryption_reset_guards%ROWTYPE;
  profile public.user_sync_profiles%ROWTYPE; key TEXT; parsed BIGINT;
  accepted TEXT[]:='{}'; legacy TEXT[]:='{}'; candidates TEXT[]; debt INT; receipts JSONB:='[]'; receipt UUID;
BEGIN
  IF owner_id IS NULL OR p_capability IS NULL OR length(p_capability)>128
     OR p_keys IS NULL OR cardinality(p_keys)>1000 THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_cleanup_denied';
  END IF;
  BEGIN secret:=pg_catalog.decode(p_capability,'base64');
  EXCEPTION WHEN invalid_parameter_value THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_cleanup_denied';
  END;
  PERFORM private.try_sync_owner_admission(ARRAY[owner_id]);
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
REVOKE ALL ON FUNCTION public.claim_own_retired_sync_blob_cleanup(BIGINT,TEXT,TEXT[]) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.claim_own_retired_sync_blob_cleanup(BIGINT,TEXT,TEXT[]) TO authenticated;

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
BEGIN
  IF current_user_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated';
  END IF;
  PERFORM private.try_sync_owner_admission(ARRAY[current_user_id]);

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
END;
$$;
REVOKE ALL ON FUNCTION public.initialize_own_sync_encryption(TEXT,TEXT,TEXT,TEXT,BIGINT) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.initialize_own_sync_encryption(TEXT,TEXT,TEXT,TEXT,BIGINT) TO authenticated;
CREATE OR REPLACE FUNCTION public.guard_sync_profile_encryption_identity()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  transition_name TEXT := COALESCE(
    pg_catalog.current_setting(
      'unboundchat.sync_encryption_transition',
      TRUE
    ),
    ''
  );
  decoded_salt BYTEA;
  verifier_changed BOOLEAN;
  legacy_initialization_enabled BOOLEAN;
  deletion_state_changed BOOLEAN;
  settings_changed BOOLEAN;
BEGIN
  IF TG_OP='INSERT' THEN
    PERFORM private.try_sync_owner_admission(ARRAY[NEW.id]);
  ELSE
    PERFORM private.try_sync_owner_admission(ARRAY[OLD.id,NEW.id]);
  END IF;
  IF TG_OP = 'INSERT' THEN
    IF transition_name='wipe' AND NEW.is_deleted=TRUE AND NEW.encryption_salt='DELETED'
       AND EXISTS(SELECT 1 FROM public.sync_encryption_reset_guards
          WHERE user_id=NEW.id AND reset_generation=NEW.reset_generation) THEN
      RETURN NEW;
    END IF;
    IF transition_name = '' THEN
      IF EXISTS (
        SELECT 1
        FROM public.sync_encryption_reset_guards AS reset_guard
        WHERE reset_guard.user_id = NEW.id
      ) THEN
        RAISE EXCEPTION 'Explicit encryption reset initialization required';
      END IF;

      SELECT config.legacy_profile_initialization_enabled
      INTO legacy_initialization_enabled
      FROM public.sync_encryption_rollout_config AS config
      WHERE config.singleton = TRUE;
      IF COALESCE(legacy_initialization_enabled, FALSE) = FALSE THEN
        RAISE EXCEPTION 'Legacy encryption initialization is disabled';
      END IF;
    END IF;

    IF NEW.encryption_salt IS NULL
       OR pg_catalog.btrim(NEW.encryption_salt) = ''
       OR NEW.encryption_salt = 'DELETED'
       OR pg_catalog.length(NEW.encryption_salt) > 128
       OR COALESCE(NEW.is_deleted, FALSE) = TRUE THEN
      RAISE EXCEPTION 'Invalid encryption salt';
    END IF;

    BEGIN
      decoded_salt := pg_catalog.decode(NEW.encryption_salt, 'base64');
    EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION 'Invalid encryption salt';
    END;
    IF pg_catalog.octet_length(decoded_salt) NOT IN (16, 32) THEN
      RAISE EXCEPTION 'Invalid encryption salt';
    END IF;

    IF NULLIF(pg_catalog.btrim(NEW.verifier_ciphertext), '') IS NOT NULL
       OR NULLIF(pg_catalog.btrim(NEW.verifier_nonce), '') IS NOT NULL THEN
      IF NEW.verifier_ciphertext IS NULL
         OR pg_catalog.btrim(NEW.verifier_ciphertext) = ''
         OR pg_catalog.length(NEW.verifier_ciphertext) > 8192
         OR NEW.verifier_nonce IS NULL
         OR pg_catalog.btrim(NEW.verifier_nonce) = ''
         OR pg_catalog.length(NEW.verifier_nonce) > 1024 THEN
        RAISE EXCEPTION 'Invalid passphrase verifier';
      END IF;
    END IF;
    RETURN NEW;
  END IF;

  verifier_changed :=
    NEW.verifier_ciphertext IS DISTINCT FROM OLD.verifier_ciphertext
    OR NEW.verifier_nonce IS DISTINCT FROM OLD.verifier_nonce;
  deletion_state_changed :=
    COALESCE(NEW.is_deleted, FALSE)
    IS DISTINCT FROM COALESCE(OLD.is_deleted, FALSE);
  settings_changed :=
    NEW.encrypted_api_keys IS DISTINCT FROM OLD.encrypted_api_keys
    OR NEW.api_keys_nonce IS DISTINCT FROM OLD.api_keys_nonce
    OR NEW.encrypted_model_settings IS DISTINCT FROM OLD.encrypted_model_settings
    OR NEW.model_settings_nonce IS DISTINCT FROM OLD.model_settings_nonce
    OR NEW.encrypted_web_search_settings
       IS DISTINCT FROM OLD.encrypted_web_search_settings
    OR NEW.web_search_settings_nonce
       IS DISTINCT FROM OLD.web_search_settings_nonce
    OR NEW.encrypted_title_gen_settings
       IS DISTINCT FROM OLD.encrypted_title_gen_settings
    OR NEW.title_gen_settings_nonce IS DISTINCT FROM OLD.title_gen_settings_nonce
    OR NEW.encrypted_system_prompts
       IS DISTINCT FROM OLD.encrypted_system_prompts
    OR NEW.system_prompts_nonce IS DISTINCT FROM OLD.system_prompts_nonce
    OR NEW.encrypted_chat_retention_settings
       IS DISTINCT FROM OLD.encrypted_chat_retention_settings
    OR NEW.chat_retention_settings_nonce
       IS DISTINCT FROM OLD.chat_retention_settings_nonce;

  -- Released clients wipe by writing the direct tombstone. Preserve that
  -- protocol during rollout, but turn the write into the same atomic boundary
  -- as the RPC. Its nonce is deliberately never disclosed, so it can retire
  -- data but cannot reinitialize the encryption identity.
  IF transition_name = ''
     AND COALESCE(OLD.is_deleted, FALSE) = FALSE
     AND COALESCE(NEW.is_deleted, FALSE) = TRUE
     AND NEW.encryption_salt IS NOT DISTINCT FROM 'DELETED'
     AND NEW.sync_version IS NOT DISTINCT FROM 0 THEN
    IF NOT public.is_current_sync_session_generation(OLD.id) THEN
      RAISE EXCEPTION 'Stale sync reset generation';
    END IF;

    -- Match the RPC inventory under the existing account-scoped fence.

    DELETE FROM public.sync_attachments WHERE user_id = OLD.id;
    DELETE FROM public.sync_tool_data WHERE user_id = OLD.id;
    DELETE FROM public.sync_agent_memories WHERE user_id = OLD.id;
    DELETE FROM public.sync_agent_runs WHERE user_id = OLD.id;
    DELETE FROM public.sync_agent_skill_files WHERE user_id = OLD.id;
    DELETE FROM public.sync_conversation_preferences WHERE user_id = OLD.id;
    DELETE FROM public.sync_agent_skills WHERE user_id = OLD.id;
    DELETE FROM public.sync_tasks WHERE user_id = OLD.id;
    DELETE FROM public.sync_workspace_files WHERE user_id = OLD.id;
    DELETE FROM public.sync_cost_events WHERE user_id = OLD.id;
    DELETE FROM public.sync_messages WHERE user_id = OLD.id;
    DELETE FROM public.sync_conversations WHERE user_id = OLD.id;
    DELETE FROM public.sync_folders WHERE user_id = OLD.id;

    INSERT INTO public.sync_encryption_reset_guards AS reset_guard (
      user_id,
      reset_generation,
      nonce_hash,
      created_at
    ) VALUES (
      OLD.id,
      OLD.reset_generation + 1,
      extensions.digest(extensions.gen_random_bytes(32), 'sha256'),
      pg_catalog.now()
    )
    ON CONFLICT (user_id) DO NOTHING;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'A sync encryption reset is already pending';
    END IF;

    INSERT INTO public.sync_session_reset_generations (
      session_id,
      user_id,
      reset_generation
    )
    SELECT session.id, OLD.id, OLD.reset_generation
    FROM auth.sessions AS session
    WHERE session.user_id = OLD.id
    ON CONFLICT (session_id) DO NOTHING;

    NEW.reset_generation := OLD.reset_generation + 1;
    NEW.failed_decryption_attempts := 0;
    NEW.verifier_ciphertext := NULL;
    NEW.verifier_nonce := NULL;
    NEW.encrypted_api_keys := NULL;
    NEW.api_keys_nonce := NULL;
    NEW.encrypted_model_settings := NULL;
    NEW.model_settings_nonce := NULL;
    NEW.encrypted_web_search_settings := NULL;
    NEW.web_search_settings_nonce := NULL;
    NEW.encrypted_title_gen_settings := NULL;
    NEW.title_gen_settings_nonce := NULL;
    NEW.encrypted_system_prompts := NULL;
    NEW.system_prompts_nonce := NULL;
    NEW.encrypted_chat_retention_settings := NULL;
    NEW.chat_retention_settings_nonce := NULL;
    NEW.last_sync_at := NULL;
    NEW.updated_at := pg_catalog.now();
    RETURN NEW;
  END IF;

  IF transition_name = 'wipe' THEN
    IF COALESCE(NEW.is_deleted, FALSE) = FALSE
       OR NEW.encryption_salt IS DISTINCT FROM 'DELETED'
       OR NEW.sync_version IS DISTINCT FROM 0
       OR NEW.verifier_ciphertext IS NOT NULL
       OR NEW.verifier_nonce IS NOT NULL THEN
      RAISE EXCEPTION 'Invalid encryption identity wipe tombstone';
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.reset_generation IS DISTINCT FROM OLD.reset_generation THEN
    RAISE EXCEPTION 'Reset generation cannot be changed directly';
  END IF;

  IF settings_changed
     AND OLD.reset_generation > 0
     AND NOT public.is_current_sync_session_generation(OLD.id) THEN
    RAISE EXCEPTION 'Stale sync reset generation';
  END IF;

  IF NEW.encryption_salt IS NOT DISTINCT FROM OLD.encryption_salt
     AND NOT verifier_changed
     AND NOT deletion_state_changed
     AND NOT settings_changed THEN
    RETURN NEW;
  END IF;



  IF transition_name = '' AND deletion_state_changed THEN
    RAISE EXCEPTION 'Encryption identity deletion state cannot be changed';
  END IF;
  IF transition_name = 'initialize' THEN
    IF COALESCE(OLD.is_deleted, FALSE) = TRUE
       OR OLD.encryption_salt = 'DELETED' THEN
      RAISE EXCEPTION 'Deleted encryption identity cannot be reactivated';
    END IF;
    IF OLD.encryption_salt IS NOT NULL
       AND pg_catalog.btrim(OLD.encryption_salt) <> ''
       AND OLD.encryption_salt <> 'DELETED'
       AND (
         NEW.encryption_salt IS DISTINCT FROM OLD.encryption_salt
         OR NOT (
           (
             NULLIF(pg_catalog.btrim(OLD.verifier_ciphertext), '') IS NULL
             AND NULLIF(pg_catalog.btrim(OLD.verifier_nonce), '') IS NULL
           )
           OR (
             NEW.verifier_ciphertext IS NOT DISTINCT FROM OLD.verifier_ciphertext
             AND NEW.verifier_nonce IS NOT DISTINCT FROM OLD.verifier_nonce
           )
         )
       ) THEN
      RAISE EXCEPTION 'Existing encryption identity cannot be replaced';
    END IF;
  ELSIF transition_name = 'migrate' THEN
    IF NEW.encryption_salt IS DISTINCT FROM OLD.encryption_salt
       OR deletion_state_changed THEN
      RAISE EXCEPTION 'Encryption migration cannot replace identity ownership';
    END IF;
  ELSE
    IF NEW.encryption_salt IS DISTINCT FROM OLD.encryption_salt
       AND COALESCE(OLD.is_deleted, FALSE) = FALSE
       AND (
         OLD.encryption_salt IS NULL
         OR pg_catalog.btrim(OLD.encryption_salt) = ''
       ) THEN
      SELECT config.legacy_profile_initialization_enabled
      INTO legacy_initialization_enabled
      FROM public.sync_encryption_rollout_config AS config
      WHERE config.singleton = TRUE;

      IF COALESCE(legacy_initialization_enabled, FALSE) = FALSE THEN
        RAISE EXCEPTION 'Legacy encryption initialization is disabled';
      END IF;
    END IF;
    IF NEW.encryption_salt IS DISTINCT FROM OLD.encryption_salt
       AND NOT (
         COALESCE(OLD.is_deleted, FALSE) = FALSE
         AND (
           OLD.encryption_salt IS NULL
           OR pg_catalog.btrim(OLD.encryption_salt) = ''
         )
       ) THEN
      RAISE EXCEPTION 'Existing encryption identity cannot be replaced';
    END IF;

    IF verifier_changed
       AND NOT (
         NULLIF(pg_catalog.btrim(OLD.verifier_ciphertext), '') IS NULL
         AND NULLIF(pg_catalog.btrim(OLD.verifier_nonce), '') IS NULL
       ) THEN
      RAISE EXCEPTION 'Existing encryption identity cannot be replaced';
    END IF;
  END IF;

  IF NEW.encryption_salt IS NULL
     OR pg_catalog.btrim(NEW.encryption_salt) = ''
     OR NEW.encryption_salt = 'DELETED'
     OR pg_catalog.length(NEW.encryption_salt) > 128
     OR COALESCE(NEW.is_deleted, FALSE) = TRUE THEN
    RAISE EXCEPTION 'Invalid encryption salt';
  END IF;

  BEGIN
    decoded_salt := pg_catalog.decode(NEW.encryption_salt, 'base64');
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Invalid encryption salt';
  END;

  IF pg_catalog.octet_length(decoded_salt) NOT IN (16, 32) THEN
    RAISE EXCEPTION 'Invalid encryption salt';
  END IF;

  IF transition_name = 'initialize' OR verifier_changed THEN
    IF NEW.verifier_ciphertext IS NULL
       OR pg_catalog.btrim(NEW.verifier_ciphertext) = ''
       OR pg_catalog.length(NEW.verifier_ciphertext) > 8192
       OR NEW.verifier_nonce IS NULL
       OR pg_catalog.btrim(NEW.verifier_nonce) = ''
       OR pg_catalog.length(NEW.verifier_nonce) > 1024 THEN
      RAISE EXCEPTION 'Invalid passphrase verifier';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.guard_sync_profile_encryption_identity() FROM PUBLIC,anon,authenticated,service_role;
COMMIT;
