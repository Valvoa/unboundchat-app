-- SPDX-License-Identifier: MIT
-- Account-scoped generation admission. Busy ownership is retryable 55P03;
-- it is never a successful authorization and never waits for a second owner.
-- The binding trigger covers absent rows and unique-index conflicts, including
-- initialization, direct profile transitions, RPC wipes, and privileged purge.
-- Session keys protect uniqueness independently of the owner key. All keys in
-- one call are acquired in owner UUID order followed by session UUID order.
-- Existing profile NOWAIT, ciphertext/wipe table locks, permanent publication
-- claims and indefinite unknown issued-PUT cleanup debt remain authoritative.
BEGIN;

CREATE FUNCTION private.try_sync_owner_admission(
  p_owner_ids UUID[], p_session_ids UUID[] DEFAULT '{}'::UUID[]
) RETURNS VOID LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $$
DECLARE owner_id UUID; session_id UUID;
BEGIN
  FOR owner_id IN SELECT DISTINCT id FROM unnest(p_owner_ids) AS keys(id)
    WHERE id IS NOT NULL ORDER BY id
  LOOP
    IF NOT pg_catalog.pg_try_advisory_xact_lock(pg_catalog.hashtextextended(
      'unboundchat.sync-owner-admission-v1:owner:' || owner_id::TEXT, 0)) THEN
      RAISE EXCEPTION USING ERRCODE='55P03', MESSAGE='sync_owner_busy';
    END IF;
  END LOOP;
  FOR session_id IN SELECT DISTINCT id FROM unnest(p_session_ids) AS keys(id)
    WHERE id IS NOT NULL ORDER BY id
  LOOP
    IF NOT pg_catalog.pg_try_advisory_xact_lock(pg_catalog.hashtextextended(
      'unboundchat.sync-owner-admission-v1:session:' || session_id::TEXT, 0)) THEN
      RAISE EXCEPTION USING ERRCODE='55P03', MESSAGE='sync_owner_busy';
    END IF;
  END LOOP;
END $$;
REVOKE ALL ON FUNCTION private.try_sync_owner_admission(UUID[],UUID[])
 FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION private.guard_sync_binding_admission()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
  IF TG_OP='INSERT' THEN
    PERFORM private.try_sync_owner_admission(ARRAY[NEW.user_id],ARRAY[NEW.session_id]);
    RETURN NEW;
  ELSIF TG_OP='DELETE' THEN
    PERFORM private.try_sync_owner_admission(ARRAY[OLD.user_id],ARRAY[OLD.session_id]);
    RETURN OLD;
  ELSE
    PERFORM private.try_sync_owner_admission(
      ARRAY[OLD.user_id,NEW.user_id],ARRAY[OLD.session_id,NEW.session_id]);
    RETURN NEW;
  END IF;
END $$;
REVOKE ALL ON FUNCTION private.guard_sync_binding_admission()
 FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER aa_sync_binding_owner_admission
 BEFORE INSERT OR UPDATE OR DELETE ON public.sync_session_reset_generations
 FOR EACH ROW EXECUTE FUNCTION private.guard_sync_binding_admission();

-- Retains authorize_own_sync_blob_upload from 20260920010000_sync_blob_upload_reset_generation.sql; admission only.
CREATE OR REPLACE FUNCTION public.authorize_own_sync_blob_upload(p_reset_generation BIGINT)
RETURNS TEXT
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_user_id UUID := auth.uid();
  current_generation BIGINT;
BEGIN
  -- Lock order: nonblocking owner admission, then the profile NOWAIT.
  -- See 20260719210000_sync_encryption_identity_guards.sql:880 (binding
  -- INSERT) and :912 (profile UPDATE). Direct tombstones already hold the
  -- profile before their :542 binding INSERT, so NOWAIT is essential too.
  IF current_user_id IS NULL OR p_reset_generation IS NULL
     OR p_reset_generation < 0 THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_write_denied';
  END IF;

  -- Owner admission precedes the profile. Binding INSERT/UPDATE/DELETE
  -- uses the same owner/session protocol, including absence/unique conflicts.
  PERFORM private.try_sync_owner_admission(ARRAY[current_user_id]);

  -- RPC wipe locks attachment tables before the profile. The released direct
  -- profile tombstone already holds the profile before locking those tables.
  -- Attachment writers hold their table/row first, so NEVER wait for this row:
  -- NOWAIT (55P03) fails closed and lets the caller retry a busy profile instead
  -- of adding a profile/table or profile/ciphertext lock-order cycle.
  -- NO KEY UPDATE also avoids FK key-share conflicts and lock upgrades later
  -- in the transaction. This lock is held until the attachment commit.
  SELECT profile.reset_generation INTO current_generation
  FROM public.user_sync_profiles AS profile
  WHERE profile.id = current_user_id
  FOR NO KEY UPDATE NOWAIT;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_write_denied';
  END IF;
  -- Compare first so an old session also gets the stable reset-conflict code.
  -- This reveals only whether the caller's own supplied generation is stale;
  -- every success still requires all existing write gates below.
  IF current_generation <> p_reset_generation THEN
    RAISE EXCEPTION USING ERRCODE = 'PT409', MESSAGE = 'stale_reset_generation';
  END IF;
  IF NOT public.can_user_sync(current_user_id) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_write_denied';
  END IF;
  IF NOT public.is_sync_profile_active(current_user_id)
     OR public.is_own_sync_encryption_reset_pending() THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_write_denied';
  END IF;
  -- TEXT preserves all BIGINT digits over PostgREST/JavaScript.
  RETURN current_generation::TEXT;
END;
$$;

-- Retains claim_own_sync_blob_deletion from 20261001120000_audit_cloud_admission.sql; admission only.
CREATE OR REPLACE FUNCTION public.claim_own_sync_blob_deletion(p_keys TEXT[])
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE owner UUID:=auth.uid(); generation BIGINT; key TEXT; accepted TEXT[]:='{}'; pending INT:=0; debt BIGINT;
BEGIN
  IF owner IS NULL OR p_keys IS NULL OR cardinality(p_keys)>1000 THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_cleanup_denied';
  END IF;
  PERFORM private.try_sync_owner_admission(ARRAY[owner]);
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

-- Retains get_own_sync_blob_cleanup_status from 20261001010000_sync_blob_ownership_and_cleanup.sql; admission only.
CREATE OR REPLACE FUNCTION public.get_own_sync_blob_cleanup_status()
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE owner UUID:=auth.uid(); pending INT;
BEGIN
 IF owner IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_cleanup_denied'; END IF;
 PERFORM private.try_sync_owner_admission(ARRAY[owner]);
 PERFORM 1 FROM public.user_sync_profiles WHERE id=owner FOR SHARE NOWAIT;
 IF NOT public.is_sync_read_format_compatible(owner) OR NOT public.is_current_sync_session_generation(owner) THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_cleanup_denied';
 END IF;
 SELECT count(*) INTO pending FROM (
  SELECT 1 FROM public.sync_blob_cleanup_jobs jobs
   JOIN public.sync_blob_upload_reservations reservations
    ON reservations.user_id=jobs.user_id AND reservations.storage_key=jobs.storage_key
   WHERE jobs.user_id=owner AND (reservations.claimed_at IS NOT NULL OR reservations.published_at IS NULL)
   AND NOT EXISTS(SELECT 1 FROM public.sync_attachments WHERE user_id=owner AND storage_path=jobs.storage_key AND NOT is_deleted)
   AND NOT EXISTS(SELECT 1 FROM public.sync_workspace_files WHERE user_id=owner AND blob_path=jobs.storage_key AND NOT is_deleted)
  LIMIT 4097
 ) bounded;
 RETURN jsonb_build_object('pending',pending);
END $$;

-- Retains is_current_sync_session_generation from 20260719210000_sync_encryption_identity_guards.sql; admission only.
CREATE OR REPLACE FUNCTION public.is_current_sync_session_generation(
  check_user_id UUID
)
RETURNS BOOLEAN
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_session_id UUID;
  profile_generation BIGINT;
  bound_generation BIGINT;
BEGIN
  IF auth.uid() IS NULL OR auth.uid() <> check_user_id THEN
    RETURN FALSE;
  END IF;

  BEGIN
    current_session_id := NULLIF(auth.jwt() ->> 'session_id', '')::UUID;
  EXCEPTION WHEN OTHERS THEN
    RETURN FALSE;
  END;
  IF current_session_id IS NULL THEN
    RETURN FALSE;
  END IF;

  PERFORM private.try_sync_owner_admission(ARRAY[check_user_id],ARRAY[current_session_id]);
  SELECT profile.reset_generation
  INTO profile_generation
  FROM public.user_sync_profiles AS profile
  WHERE profile.id = check_user_id;
  IF profile_generation IS NULL THEN
    RETURN FALSE;
  END IF;

  INSERT INTO public.sync_session_reset_generations AS binding (
    session_id,
    user_id,
    reset_generation
  ) VALUES (
    current_session_id,
    check_user_id,
    profile_generation
  )
  ON CONFLICT (session_id) DO NOTHING;

  SELECT binding.reset_generation
  INTO bound_generation
  FROM public.sync_session_reset_generations AS binding
  WHERE binding.session_id = current_session_id
    AND binding.user_id = check_user_id;

  RETURN bound_generation = profile_generation;
END;
$$;

-- Retains initialize_own_sync_encryption from 20260731110000_sync_profile_creation_entitlement.sql; admission only.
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
        USING ERRCODE = '42501';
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

-- Retains wipe_own_sync_data from 20260928010000_agent_runtime_v2_sync.sql; admission only.
CREATE OR REPLACE FUNCTION public.wipe_own_sync_data(
  p_reset_nonce TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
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
  IF current_user_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated';
  END IF;
  PERFORM private.try_sync_owner_admission(ARRAY[current_user_id]);

  LOCK TABLE
    public.sync_attachments,
    public.sync_tool_data,
    public.sync_agent_memories,
    public.sync_agent_runs,
    public.sync_agent_skills,
    public.sync_agent_skill_files,
    public.sync_tasks,
    public.sync_workspace_files,
    public.sync_cost_events,
    public.sync_messages,
    public.sync_conversations,
    public.sync_folders,
    public.user_sync_profiles
  IN SHARE ROW EXCLUSIVE MODE;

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

-- Retains guard_sync_profile_encryption_identity from 20260719210000_sync_encryption_identity_guards.sql; admission only.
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

    LOCK TABLE
      public.sync_attachments,
      public.sync_tool_data,
      public.sync_agent_memories,
      public.sync_cost_events,
      public.sync_messages,
      public.sync_conversations,
      public.sync_folders
    IN SHARE ROW EXCLUSIVE MODE;

    DELETE FROM public.sync_attachments WHERE user_id = OLD.id;
    DELETE FROM public.sync_tool_data WHERE user_id = OLD.id;
    DELETE FROM public.sync_agent_memories WHERE user_id = OLD.id;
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

-- Retains lock_sync_ciphertext_account from 20260721120000_argon2id_sync_write_rollout.sql; admission only.
CREATE OR REPLACE FUNCTION public.lock_sync_ciphertext_account(
  check_user_id UUID
)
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
  PERFORM private.try_sync_owner_admission(ARRAY[check_user_id]);
  LOCK TABLE public.user_sync_profiles IN ROW EXCLUSIVE MODE;
  PERFORM 1
  FROM public.user_sync_profiles
  WHERE id = check_user_id
  FOR SHARE;
  RETURN FOUND;
END;
$$;

-- Retains lock_sync_ciphertext_activation from 20260928010000_agent_runtime_v2_sync.sql; admission only.
CREATE OR REPLACE FUNCTION public.lock_sync_ciphertext_activation(
  check_user_id UUID
)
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
  PERFORM private.try_sync_owner_admission(ARRAY[check_user_id]);
  LOCK TABLE
    public.sync_attachments,
    public.sync_tool_data,
    public.sync_agent_memories,
    public.sync_agent_runs,
    public.sync_agent_skills,
    public.sync_agent_skill_files,
    public.sync_tasks,
    public.sync_workspace_files,
    public.sync_messages,
    public.sync_conversations,
    public.sync_folders,
    public.user_sync_profiles
  IN SHARE MODE;
  RETURN EXISTS (
    SELECT 1
    FROM public.user_sync_profiles
    WHERE id = check_user_id
  );
END;
$$;

-- Retains complete_argon2id_sync_ciphertext_migration from 20261001010000_sync_blob_ownership_and_cleanup.sql; admission only.
CREATE OR REPLACE FUNCTION public.complete_argon2id_sync_ciphertext_migration(
  p_verifier_ciphertext TEXT,
  p_verifier_nonce TEXT,
  p_profile_updated_at TIMESTAMPTZ,
  p_encrypted_api_keys TEXT,
  p_api_keys_nonce TEXT,
  p_encrypted_model_settings TEXT,
  p_model_settings_nonce TEXT,
  p_encrypted_web_search_settings TEXT,
  p_web_search_settings_nonce TEXT,
  p_encrypted_title_gen_settings TEXT,
  p_title_gen_settings_nonce TEXT,
  p_encrypted_system_prompts TEXT,
  p_system_prompts_nonce TEXT,
  p_encrypted_chat_retention_settings TEXT,
  p_chat_retention_settings_nonce TEXT,
  p_legacy_blob_count INTEGER
)
RETURNS BOOLEAN
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_user_id UUID := auth.uid();
  current_session_id UUID := public.sync_current_session_id();
  epoch public.sync_account_ciphertext_epochs%ROWTYPE;
  table_name TEXT;
  ciphertext_column TEXT;
  has_legacy BOOLEAN;
  value TEXT;
BEGIN
  IF current_user_id IS NULL OR current_session_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;
  PERFORM private.try_sync_owner_admission(ARRAY[current_user_id],ARRAY[current_session_id]);
  LOCK TABLE
    public.sync_attachments,
    public.sync_tool_data,
    public.sync_agent_memories,
    public.sync_agent_runs,
    public.sync_agent_skills,
    public.sync_agent_skill_files,
    public.sync_tasks,
    public.sync_workspace_files,
    public.sync_messages,
    public.sync_conversations,
    public.sync_folders
  IN SHARE ROW EXCLUSIVE MODE;
  PERFORM public.lock_sync_ciphertext_account(current_user_id);
  IF NOT public.is_sync_ciphertext_generation_bound_current(current_user_id) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;

  SELECT * INTO epoch
  FROM public.sync_account_ciphertext_epochs
  WHERE user_id = current_user_id
  FOR UPDATE;
  IF NOT FOUND
     OR epoch.migration_state <> 'migrating'
     OR epoch.migration_session_id <> current_session_id
     OR NOT public.sync_session_supports_ciphertext_format(current_user_id, 2) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;

  IF p_legacy_blob_count IS DISTINCT FROM 0 THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514',
      MESSAGE = 'LEGACY_SYNC_BLOB_REMAINS';
  END IF;


  FOREACH table_name IN ARRAY ARRAY[
    'sync_folders',
    'sync_conversations',
    'sync_messages',
    'sync_tool_data',
    'sync_agent_memories',
    'sync_agent_runs',
    'sync_agent_skills',
    'sync_agent_skill_files',
    'sync_tasks',
    'sync_workspace_files',
    'sync_attachments'
  ] LOOP
    ciphertext_column := CASE
      WHEN table_name = 'sync_attachments' THEN 'encrypted_metadata'
      ELSE 'encrypted_data'
    END;
    EXECUTE pg_catalog.format(
      'SELECT EXISTS ('
      'SELECT 1 FROM public.%I '
      'WHERE user_id = $1 AND (%I IS NULL OR %I NOT LIKE ''v2:%%'')'
      ')',
      table_name,
      ciphertext_column,
      ciphertext_column
    ) INTO has_legacy USING current_user_id;
    IF has_legacy THEN
      RAISE EXCEPTION USING
        ERRCODE = '23514',
        MESSAGE = 'LEGACY_SYNC_CIPHERTEXT_REMAINS',
        DETAIL = pg_catalog.format('table=%s', table_name);
    END IF;
  END LOOP;

  IF EXISTS (
    SELECT 1
    FROM public.sync_attachments
    WHERE user_id = current_user_id
      AND storage_path IS NOT NULL
      AND storage_path NOT LIKE current_user_id::TEXT || '/%/v2/file.bin'
  ) THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514',
      MESSAGE = 'LEGACY_SYNC_BLOB_PATH_REMAINS';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.sync_workspace_files
    WHERE user_id = current_user_id AND blob_path IS NOT NULL
      AND (NOT public.is_owned_sync_workspace_blob_path(blob_path,current_user_id)
           OR blob_path NOT LIKE '%/v2/file.bin')
  ) THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514', MESSAGE = 'LEGACY_SYNC_BLOB_PATH_REMAINS';
  END IF;

  FOREACH value IN ARRAY ARRAY[
    p_verifier_ciphertext,
    p_encrypted_api_keys,
    p_encrypted_model_settings,
    p_encrypted_web_search_settings,
    p_encrypted_title_gen_settings,
    p_encrypted_system_prompts,
    p_encrypted_chat_retention_settings
  ] LOOP
    IF value IS NOT NULL AND value NOT LIKE 'v2:%' THEN
      RAISE EXCEPTION USING
        ERRCODE = '23514',
        MESSAGE = 'LEGACY_SYNC_PROFILE_CIPHERTEXT_REMAINS';
    END IF;
  END LOOP;

  IF p_verifier_ciphertext IS NULL OR p_verifier_nonce IS NULL THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514',
      MESSAGE = 'SYNC_MIGRATION_VERIFIER_REQUIRED';
  END IF;

  IF (p_encrypted_api_keys IS NULL) <> (p_api_keys_nonce IS NULL)
     OR (p_encrypted_model_settings IS NULL) <> (p_model_settings_nonce IS NULL)
     OR (p_encrypted_web_search_settings IS NULL) <> (p_web_search_settings_nonce IS NULL)
     OR (p_encrypted_title_gen_settings IS NULL) <> (p_title_gen_settings_nonce IS NULL)
     OR (p_encrypted_system_prompts IS NULL) <> (p_system_prompts_nonce IS NULL)
     OR (p_encrypted_chat_retention_settings IS NULL) <>
        (p_chat_retention_settings_nonce IS NULL) THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514',
      MESSAGE = 'SYNC_MIGRATION_PROFILE_PAIR_INVALID';
  END IF;

  PERFORM pg_catalog.set_config(
    'unboundchat.sync_encryption_transition',
    'migrate',
    TRUE
  );

  UPDATE public.user_sync_profiles
  SET verifier_ciphertext = p_verifier_ciphertext,
      verifier_nonce = p_verifier_nonce,
      encrypted_api_keys = p_encrypted_api_keys,
      api_keys_nonce = p_api_keys_nonce,
      encrypted_model_settings = p_encrypted_model_settings,
      model_settings_nonce = p_model_settings_nonce,
      encrypted_web_search_settings = p_encrypted_web_search_settings,
      web_search_settings_nonce = p_web_search_settings_nonce,
      encrypted_title_gen_settings = p_encrypted_title_gen_settings,
      title_gen_settings_nonce = p_title_gen_settings_nonce,
      encrypted_system_prompts = p_encrypted_system_prompts,
      system_prompts_nonce = p_system_prompts_nonce,
      encrypted_chat_retention_settings = p_encrypted_chat_retention_settings,
      chat_retention_settings_nonce = p_chat_retention_settings_nonce,
      updated_at = pg_catalog.now()
  WHERE id = current_user_id
    AND COALESCE(is_deleted, FALSE) = FALSE
    AND updated_at = p_profile_updated_at;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514',
      MESSAGE = 'SYNC_MIGRATION_PROFILE_REQUIRED';
  END IF;

  UPDATE public.sync_account_ciphertext_epochs
  SET ciphertext_version = 2,
      migration_state = 'stable',
      migration_session_id = NULL,
      migration_started_at = NULL,
      updated_at = pg_catalog.now()
  WHERE user_id = current_user_id;

  PERFORM pg_catalog.set_config(
    'unboundchat.sync_encryption_transition',
    '',
    TRUE
  );
  RETURN TRUE;
END;
$$;

-- Retains complete_aad_sync_ciphertext_migration from 20261001010000_sync_blob_ownership_and_cleanup.sql; admission only.
CREATE OR REPLACE FUNCTION public.complete_aad_sync_ciphertext_migration(
  p_verifier_ciphertext TEXT,
  p_verifier_nonce TEXT,
  p_profile_updated_at TIMESTAMPTZ,
  p_encrypted_api_keys TEXT,
  p_api_keys_nonce TEXT,
  p_encrypted_model_settings TEXT,
  p_model_settings_nonce TEXT,
  p_encrypted_web_search_settings TEXT,
  p_web_search_settings_nonce TEXT,
  p_encrypted_title_gen_settings TEXT,
  p_title_gen_settings_nonce TEXT,
  p_encrypted_system_prompts TEXT,
  p_system_prompts_nonce TEXT,
  p_encrypted_chat_retention_settings TEXT,
  p_chat_retention_settings_nonce TEXT,
  p_legacy_blob_count INTEGER
)
RETURNS BOOLEAN
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_user_id UUID := auth.uid();
  current_session_id UUID := public.sync_current_session_id();
  epoch public.sync_account_ciphertext_epochs%ROWTYPE;
  table_name TEXT;
  ciphertext_column TEXT;
  has_legacy BOOLEAN;
  value TEXT;
BEGIN
  IF current_user_id IS NULL OR current_session_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;
  PERFORM private.try_sync_owner_admission(ARRAY[current_user_id],ARRAY[current_session_id]);
  LOCK TABLE
    public.sync_attachments,
    public.sync_tool_data,
    public.sync_agent_memories,
    public.sync_agent_runs,
    public.sync_agent_skills,
    public.sync_agent_skill_files,
    public.sync_tasks,
    public.sync_workspace_files,
    public.sync_messages,
    public.sync_conversations,
    public.sync_folders
  IN SHARE ROW EXCLUSIVE MODE;
  PERFORM public.lock_sync_ciphertext_account(current_user_id);
  IF NOT public.is_sync_ciphertext_generation_bound_current(current_user_id) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;
  SELECT * INTO epoch
  FROM public.sync_account_ciphertext_epochs
  WHERE user_id = current_user_id
  FOR UPDATE;
  IF NOT FOUND OR epoch.ciphertext_version <> 2
     OR epoch.migration_state <> 'migrating'
     OR epoch.migration_session_id <> current_session_id
     OR NOT public.sync_session_supports_ciphertext_format(current_user_id, 3)
  THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;
  IF p_legacy_blob_count IS DISTINCT FROM 0 THEN
    RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'LEGACY_SYNC_BLOB_REMAINS';
  END IF;

  FOREACH table_name IN ARRAY ARRAY[
    'sync_folders', 'sync_conversations', 'sync_messages',
    'sync_tool_data', 'sync_agent_memories', 'sync_agent_runs',
    'sync_agent_skills',
    'sync_agent_skill_files',
    'sync_tasks',
    'sync_workspace_files',
    'sync_attachments'
  ] LOOP
    ciphertext_column := CASE WHEN table_name = 'sync_attachments'
      THEN 'encrypted_metadata' ELSE 'encrypted_data' END;
    EXECUTE pg_catalog.format(
      'SELECT EXISTS (SELECT 1 FROM public.%I WHERE user_id = $1 '
      'AND (%I IS NULL OR %I NOT LIKE ''v3:%%''))',
      table_name, ciphertext_column, ciphertext_column
    ) INTO has_legacy USING current_user_id;
    IF has_legacy THEN
      RAISE EXCEPTION USING
        ERRCODE = '23514',
        MESSAGE = 'LEGACY_SYNC_CIPHERTEXT_REMAINS',
        DETAIL = pg_catalog.format('table=%s', table_name);
    END IF;
  END LOOP;
  IF EXISTS (
    SELECT 1 FROM public.sync_attachments
    WHERE user_id = current_user_id AND storage_path IS NOT NULL
      AND storage_path NOT LIKE current_user_id::TEXT || '/%/v3/file.bin'
  ) THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514', MESSAGE = 'LEGACY_SYNC_BLOB_PATH_REMAINS';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.sync_workspace_files
    WHERE user_id = current_user_id AND blob_path IS NOT NULL
      AND (NOT public.is_owned_sync_workspace_blob_path(blob_path,current_user_id)
           OR blob_path NOT LIKE '%/v3/file.bin')
  ) THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514', MESSAGE = 'LEGACY_SYNC_BLOB_PATH_REMAINS';
  END IF;
  FOREACH value IN ARRAY ARRAY[
    p_verifier_ciphertext,
    p_encrypted_api_keys,
    p_encrypted_model_settings,
    p_encrypted_web_search_settings,
    p_encrypted_title_gen_settings,
    p_encrypted_system_prompts,
    p_encrypted_chat_retention_settings
  ] LOOP
    IF value IS NOT NULL AND value NOT LIKE 'v3:%' THEN
      RAISE EXCEPTION USING
        ERRCODE = '23514', MESSAGE = 'LEGACY_SYNC_PROFILE_CIPHERTEXT_REMAINS';
    END IF;
  END LOOP;
  IF p_verifier_ciphertext IS NULL OR p_verifier_nonce IS NULL THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514', MESSAGE = 'SYNC_MIGRATION_VERIFIER_REQUIRED';
  END IF;
  IF (p_encrypted_api_keys IS NULL) <> (p_api_keys_nonce IS NULL)
     OR (p_encrypted_model_settings IS NULL) <> (p_model_settings_nonce IS NULL)
     OR (p_encrypted_web_search_settings IS NULL) <>
        (p_web_search_settings_nonce IS NULL)
     OR (p_encrypted_title_gen_settings IS NULL) <>
        (p_title_gen_settings_nonce IS NULL)
     OR (p_encrypted_system_prompts IS NULL) <>
        (p_system_prompts_nonce IS NULL)
     OR (p_encrypted_chat_retention_settings IS NULL) <>
        (p_chat_retention_settings_nonce IS NULL) THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514', MESSAGE = 'SYNC_MIGRATION_PROFILE_PAIR_INVALID';
  END IF;

  PERFORM pg_catalog.set_config(
    'unboundchat.sync_encryption_transition', 'migrate', TRUE
  );
  UPDATE public.user_sync_profiles
  SET verifier_ciphertext = p_verifier_ciphertext,
      verifier_nonce = p_verifier_nonce,
      encrypted_api_keys = p_encrypted_api_keys,
      api_keys_nonce = p_api_keys_nonce,
      encrypted_model_settings = p_encrypted_model_settings,
      model_settings_nonce = p_model_settings_nonce,
      encrypted_web_search_settings = p_encrypted_web_search_settings,
      web_search_settings_nonce = p_web_search_settings_nonce,
      encrypted_title_gen_settings = p_encrypted_title_gen_settings,
      title_gen_settings_nonce = p_title_gen_settings_nonce,
      encrypted_system_prompts = p_encrypted_system_prompts,
      system_prompts_nonce = p_system_prompts_nonce,
      encrypted_chat_retention_settings = p_encrypted_chat_retention_settings,
      chat_retention_settings_nonce = p_chat_retention_settings_nonce,
      updated_at = pg_catalog.now()
  WHERE id = current_user_id
    AND COALESCE(is_deleted, FALSE) = FALSE
    AND updated_at = p_profile_updated_at;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514', MESSAGE = 'SYNC_MIGRATION_PROFILE_REQUIRED';
  END IF;
  UPDATE public.sync_account_ciphertext_epochs
  SET ciphertext_version = 3,
      migration_state = 'stable',
      migration_session_id = NULL,
      migration_started_at = NULL,
      updated_at = pg_catalog.now()
  WHERE user_id = current_user_id
    AND ciphertext_version = 2
    AND migration_state = 'migrating'
    AND migration_session_id = current_session_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;
  PERFORM pg_catalog.set_config(
    'unboundchat.sync_encryption_transition', '', TRUE
  );
  RETURN TRUE;
END;
$$;

-- Retains delete_account_relational_data from 20260928010000_agent_runtime_v2_sync.sql; admission only.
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
  PERFORM private.try_sync_owner_admission(ARRAY[target_user_id]);

  FOREACH current_table IN ARRAY ARRAY[
    'sync_attachments', 'sync_tool_data', 'sync_agent_memories',
    'sync_agent_runs',
    'sync_agent_skills', 'sync_agent_skill_files', 'sync_tasks', 'sync_workspace_files',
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

-- Retains claim_sync_blob_cleanup_jobs from 20261001010000_sync_blob_ownership_and_cleanup.sql; admission only.
CREATE OR REPLACE FUNCTION public.claim_sync_blob_cleanup_jobs(p_limit INT DEFAULT 100)
RETURNS TABLE(user_id UUID,storage_key TEXT,lease UUID)
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE job public.sync_blob_cleanup_jobs%ROWTYPE; reservation public.sync_blob_upload_reservations%ROWTYPE;
        next_lease UUID;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' OR p_limit NOT BETWEEN 1 AND 100 THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_worker_denied';
  END IF;
  FOR job IN SELECT jobs.* FROM public.sync_blob_cleanup_jobs jobs
    WHERE jobs.next_attempt<=now() AND (jobs.lease_until IS NULL OR jobs.lease_until<now())
    ORDER BY jobs.next_attempt,jobs.user_id,jobs.storage_key LIMIT p_limit FOR UPDATE SKIP LOCKED
  LOOP
    BEGIN
      PERFORM private.try_sync_owner_admission(ARRAY[job.user_id]);
      SELECT * INTO reservation FROM public.sync_blob_upload_reservations
      WHERE sync_blob_upload_reservations.user_id=job.user_id AND sync_blob_upload_reservations.storage_key=job.storage_key;
      IF NOT FOUND THEN RAISE EXCEPTION 'sync_blob_cleanup_owner_missing'; END IF;
      IF reservation.claimed_at IS NULL THEN
        -- Never wait for a concurrent metadata/reset transaction. Missing
        -- retired profiles are safe: no user FK permits new metadata there.
        PERFORM 1 FROM public.user_sync_profiles WHERE id=job.user_id FOR NO KEY UPDATE NOWAIT;
        IF reservation.published_at IS NOT NULL OR reservation.put_horizon>now()
           OR EXISTS(SELECT 1 FROM public.sync_attachments WHERE sync_attachments.user_id=job.user_id
                     AND storage_path=job.storage_key AND NOT is_deleted)
           OR EXISTS(SELECT 1 FROM public.sync_workspace_files WHERE sync_workspace_files.user_id=job.user_id
                     AND blob_path=job.storage_key AND NOT is_deleted) THEN
          UPDATE public.sync_blob_cleanup_jobs SET next_attempt=now()+INTERVAL '15 minutes'
          WHERE sync_blob_cleanup_jobs.user_id=job.user_id AND sync_blob_cleanup_jobs.storage_key=job.storage_key;
          CONTINUE;
        END IF;
        UPDATE public.sync_blob_upload_reservations SET claimed_at=now()
        WHERE sync_blob_upload_reservations.user_id=job.user_id AND sync_blob_upload_reservations.storage_key=job.storage_key;
      END IF;
      next_lease:=gen_random_uuid();
      UPDATE public.sync_blob_cleanup_jobs SET lease=next_lease,lease_until=now()+INTERVAL '2 minutes'
      WHERE sync_blob_cleanup_jobs.user_id=job.user_id AND sync_blob_cleanup_jobs.storage_key=job.storage_key;
      user_id:=job.user_id; storage_key:=job.storage_key; lease:=next_lease; RETURN NEXT;
    EXCEPTION WHEN lock_not_available THEN
      UPDATE public.sync_blob_cleanup_jobs SET next_attempt=now()+INTERVAL '1 minute'
      WHERE sync_blob_cleanup_jobs.user_id=job.user_id AND sync_blob_cleanup_jobs.storage_key=job.storage_key;
    END;
  END LOOP;
END $$;

-- Retains queue_retired_sync_blob_capabilities from 20261001010000_sync_blob_ownership_and_cleanup.sql; admission only.
CREATE OR REPLACE FUNCTION public.queue_retired_sync_blob_capabilities()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE owner UUID; generation BIGINT;
BEGIN
  IF TG_TABLE_NAME='users' THEN owner:=OLD.id; generation:=NULL;
  ELSE owner:=NEW.id; generation:=NEW.reset_generation;
    IF NEW.reset_generation IS NOT DISTINCT FROM OLD.reset_generation THEN RETURN NEW; END IF;
  END IF;
  PERFORM private.try_sync_owner_admission(ARRAY[owner]);
  UPDATE public.sync_blob_upload_reservations SET claimed_at=COALESCE(claimed_at,now())
    WHERE user_id=owner AND (generation IS NULL OR reset_generation IS NULL OR reset_generation<generation);
  INSERT INTO public.sync_blob_cleanup_jobs(user_id,storage_key,next_attempt)
    SELECT user_id,storage_key,GREATEST(now(),put_horizon) FROM public.sync_blob_upload_reservations
    WHERE user_id=owner AND claimed_at IS NOT NULL ON CONFLICT DO NOTHING;
  IF TG_TABLE_NAME='users' THEN RETURN OLD; ELSE RETURN NEW; END IF;
END $$;

COMMIT;
