-- SPDX-License-Identifier: MIT
-- Record reset origin independently of the reset build floor.
BEGIN;
SET LOCAL lock_timeout = '5s';

-- Serialize the entry check with changes to the singleton build floor.
LOCK TABLE private.sync_reset_build_config IN SHARE MODE;
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM private.sync_reset_build_config
    WHERE singleton AND minimum_build IS NULL
  ) THEN
    RAISE EXCEPTION 'sync_guard_provenance_requires_dark_build_floor';
  END IF;
END;
$$;

ALTER TABLE public.sync_encryption_reset_guards
  ADD COLUMN origin text NOT NULL DEFAULT 'unknown'
  CHECK (origin IN ('unknown', 'legacy', 'v1', 'v2'));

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
      created_at,
      origin
    ) VALUES (
      current_user_id,
      next_reset_generation,
      extensions.digest(reset_nonce_bytes, 'sha256'),
      pg_catalog.now(),
      'v1'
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
  INSERT INTO public.sync_encryption_reset_guards(user_id,reset_generation,nonce_hash,origin)
    VALUES(owner_id,generation+1,extensions.digest(secret,'sha256'),'v2');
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
      created_at,
      origin
    ) VALUES (
      OLD.id,
      OLD.reset_generation + 1,
      extensions.digest(extensions.gen_random_bytes(32), 'sha256'),
      pg_catalog.now(),
      'legacy'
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

-- Remove both table-wide grants and any narrower grants retained on columns.
REVOKE ALL ON TABLE public.sync_encryption_reset_guards
  FROM PUBLIC, anon, authenticated, service_role, authenticator;

DO $$
DECLARE
  guard_table CONSTANT regclass := 'public.sync_encryption_reset_guards'::regclass;
  guard_columns text;
  api_role text;
BEGIN
  SELECT pg_catalog.string_agg(pg_catalog.quote_ident(attname), ', ' ORDER BY attnum)
  INTO guard_columns
  FROM pg_catalog.pg_attribute
  WHERE attrelid = guard_table AND attnum > 0 AND NOT attisdropped;

  EXECUTE pg_catalog.format(
    'REVOKE ALL (%s) ON TABLE public.sync_encryption_reset_guards
       FROM PUBLIC, anon, authenticated, service_role, authenticator',
    guard_columns
  );

  FOREACH api_role IN ARRAY ARRAY['anon', 'authenticated', 'service_role', 'authenticator']
  LOOP
    IF pg_catalog.has_table_privilege(
         api_role, guard_table, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER'
       ) OR pg_catalog.has_any_column_privilege(
         api_role, guard_table, 'SELECT, INSERT, UPDATE, REFERENCES'
       ) THEN
      RAISE EXCEPTION 'sync_guard_api_privileges_remain: %', api_role;
    END IF;
  END LOOP;
END;
$$;

CREATE FUNCTION public.get_own_sync_wipe_state()
RETURNS text LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  owner_id uuid := auth.uid();
  sid uuid := public.sync_current_session_id();
BEGIN
  IF owner_id IS NULL OR auth.role() IS DISTINCT FROM 'authenticated' THEN
    RAISE SQLSTATE '42501' USING MESSAGE = 'sync_wipe_state_denied';
  END IF;
  IF sid IS NULL OR NOT public.is_own_auth_session_live() THEN
    RAISE SQLSTATE 'PT401' USING MESSAGE = 'device_session_revoked';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.sync_session_reset_generations AS binding
    WHERE binding.session_id = sid AND binding.user_id <> owner_id
  ) THEN
    RAISE SQLSTATE '42501' USING MESSAGE = 'sync_wipe_state_denied';
  END IF;

  IF private.sync_reset_deletion_admitted(owner_id) THEN
    RETURN 'other';
  END IF;

  RETURN (
    SELECT CASE
      WHEN p.id IS NOT NULL AND g.user_id IS NOT NULL
        AND p.reset_generation = g.reset_generation AND p.reset_generation > 0
        AND p.is_deleted IS TRUE AND p.encryption_salt = 'DELETED'
        AND p.sync_version = 0 AND p.failed_decryption_attempts = 0
        AND p.last_sync_at IS NULL
        AND p.verifier_ciphertext IS NULL AND p.verifier_nonce IS NULL
        AND p.encrypted_api_keys IS NULL AND p.api_keys_nonce IS NULL
        AND p.encrypted_model_settings IS NULL AND p.model_settings_nonce IS NULL
        AND p.encrypted_web_search_settings IS NULL AND p.web_search_settings_nonce IS NULL
        AND p.encrypted_title_gen_settings IS NULL AND p.title_gen_settings_nonce IS NULL
        AND p.encrypted_system_prompts IS NULL AND p.system_prompts_nonce IS NULL
        AND p.encrypted_chat_retention_settings IS NULL AND p.chat_retention_settings_nonce IS NULL
      THEN CASE g.origin
        WHEN 'legacy' THEN 'old_wipe'
        WHEN 'v2' THEN 'fresh_reset_pending'
        ELSE 'other'
      END
      WHEN p.id IS NOT NULL AND g.user_id IS NULL AND p.is_deleted IS FALSE
        AND pg_catalog.btrim(p.encryption_salt) <> ''
        AND pg_catalog.btrim(p.encryption_salt) <> 'DELETED'
      THEN 'active'
      ELSE 'other'
    END
    FROM (VALUES (owner_id)) AS caller(id)
    LEFT JOIN public.user_sync_profiles AS p ON p.id = caller.id
    LEFT JOIN public.sync_encryption_reset_guards AS g ON g.user_id = caller.id
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_own_sync_wipe_state()
  FROM PUBLIC, anon, service_role, authenticator;
GRANT EXECUTE ON FUNCTION public.get_own_sync_wipe_state() TO authenticated;

NOTIFY pgrst, 'reload schema';
COMMIT;
