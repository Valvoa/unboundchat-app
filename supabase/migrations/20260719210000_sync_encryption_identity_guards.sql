-- SPDX-License-Identifier: MIT
-- Fail-closed sync encryption identity transitions.
-- Existing active identities allow exact idempotent initialization retries,
-- but cannot be replaced. The atomic wipe RPC is the sole recovery path that
-- may retire an identity before a new salt is initialized.
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;

ALTER TABLE public.user_sync_profiles
  ADD COLUMN IF NOT EXISTS reset_generation BIGINT NOT NULL DEFAULT 0
  CHECK (reset_generation >= 0);

-- Temporary mixed-version rollout gate. Authenticated clients receive no
-- privileges on this table; only the SECURITY DEFINER identity trigger reads
-- it. Emergency kill:
--   UPDATE public.sync_encryption_rollout_config
--   SET legacy_profile_initialization_enabled = FALSE WHERE singleton = TRUE;
-- Bounded rollback (re-enables only NULL/blank -> first-salt initialization;
-- replacement and tombstone reactivation remain blocked):
--   UPDATE public.sync_encryption_rollout_config
--   SET legacy_profile_initialization_enabled = TRUE WHERE singleton = TRUE;
CREATE TABLE IF NOT EXISTS public.sync_encryption_rollout_config (
  singleton BOOLEAN PRIMARY KEY DEFAULT TRUE CHECK (singleton),
  legacy_profile_initialization_enabled BOOLEAN NOT NULL DEFAULT TRUE,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

INSERT INTO public.sync_encryption_rollout_config (
  singleton,
  legacy_profile_initialization_enabled
) VALUES (TRUE, TRUE)
ON CONFLICT (singleton) DO NOTHING;

ALTER TABLE public.sync_encryption_rollout_config ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.sync_encryption_rollout_config
  FROM PUBLIC, anon, authenticated;

CREATE TABLE IF NOT EXISTS public.sync_encryption_reset_guards (
  user_id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);
ALTER TABLE public.sync_encryption_reset_guards
  ADD COLUMN IF NOT EXISTS reset_generation BIGINT,
  ADD COLUMN IF NOT EXISTS nonce_hash BYTEA;

UPDATE public.sync_encryption_reset_guards AS reset_guard
SET reset_generation = COALESCE(profile.reset_generation, 0) + 1,
    nonce_hash = extensions.digest(extensions.gen_random_bytes(32), 'sha256')
FROM public.user_sync_profiles AS profile
WHERE profile.id = reset_guard.user_id
  AND (
    reset_guard.reset_generation IS NULL
    OR reset_guard.nonce_hash IS NULL
  );

UPDATE public.sync_encryption_reset_guards
SET reset_generation = 1,
    nonce_hash = extensions.digest(extensions.gen_random_bytes(32), 'sha256')
WHERE reset_generation IS NULL OR nonce_hash IS NULL;

ALTER TABLE public.sync_encryption_reset_guards
  ALTER COLUMN reset_generation SET NOT NULL,
  ALTER COLUMN nonce_hash SET NOT NULL;

CREATE TABLE IF NOT EXISTS public.sync_session_reset_generations (
  session_id UUID PRIMARY KEY,
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  reset_generation BIGINT NOT NULL CHECK (reset_generation >= 0),
  bound_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

CREATE INDEX IF NOT EXISTS sync_session_reset_generations_user_id_idx
  ON public.sync_session_reset_generations (user_id);

ALTER TABLE public.sync_session_reset_generations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.sync_session_reset_generations
  FROM PUBLIC, anon, authenticated;

-- Idempotency receipt for account deletion. It intentionally survives the
-- auth.users cascade so a client that loses the final HTTP response can prove
-- the same deletion request and finish local erasure after restart.
CREATE TABLE IF NOT EXISTS public.account_deletion_receipts (
  user_id UUID PRIMARY KEY,
  capability_hash TEXT NOT NULL
    CHECK (capability_hash ~ '^[0-9a-f]{64}$'),
  status TEXT NOT NULL DEFAULT 'prepared'
    CHECK (status IN ('prepared', 'completed')),
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  completed_at TIMESTAMPTZ,
  expires_at TIMESTAMPTZ NOT NULL
    DEFAULT (pg_catalog.now() + INTERVAL '30 days')
);

CREATE INDEX IF NOT EXISTS account_deletion_receipts_expires_at_idx
  ON public.account_deletion_receipts (expires_at);

ALTER TABLE public.account_deletion_receipts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.account_deletion_receipts
  FROM PUBLIC, anon, authenticated;

ALTER TABLE public.sync_encryption_reset_guards ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.sync_encryption_reset_guards
  FROM PUBLIC, anon, authenticated;

-- Distinguishes a genuinely new account from the deliberately absent profile
-- left by older wipe implementations. The reset guard is not client-readable,
-- so expose only the current caller's boolean state.
CREATE OR REPLACE FUNCTION public.is_own_sync_encryption_reset_pending()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT auth.uid() IS NOT NULL
    AND EXISTS (
      SELECT 1
      FROM public.sync_encryption_reset_guards AS reset_guard
      WHERE reset_guard.user_id = auth.uid()
    );
$$;

REVOKE ALL ON FUNCTION public.is_own_sync_encryption_reset_pending()
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_own_sync_encryption_reset_pending()
  TO authenticated;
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

REVOKE ALL ON FUNCTION public.is_current_sync_session_generation(UUID)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_current_sync_session_generation(UUID)
  TO authenticated;


DROP FUNCTION IF EXISTS public.initialize_own_sync_encryption(TEXT);
DROP FUNCTION IF EXISTS public.initialize_own_sync_encryption(
  TEXT,
  TEXT,
  TEXT
);
DROP FUNCTION IF EXISTS public.initialize_own_sync_encryption(
  TEXT,
  TEXT,
  TEXT,
  TEXT,
  BIGINT
);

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

DROP TRIGGER IF EXISTS enforce_sync_profile_encryption_identity_insert
  ON public.user_sync_profiles;
CREATE TRIGGER enforce_sync_profile_encryption_identity_insert
BEFORE INSERT ON public.user_sync_profiles
FOR EACH ROW
EXECUTE FUNCTION public.guard_sync_profile_encryption_identity();

DROP TRIGGER IF EXISTS enforce_sync_profile_encryption_identity
  ON public.user_sync_profiles;
CREATE TRIGGER enforce_sync_profile_encryption_identity
BEFORE UPDATE OF
  encryption_salt, verifier_ciphertext, verifier_nonce, is_deleted,
  reset_generation,
  encrypted_api_keys, api_keys_nonce,
  encrypted_model_settings, model_settings_nonce,
  encrypted_web_search_settings, web_search_settings_nonce,
  encrypted_title_gen_settings, title_gen_settings_nonce,
  encrypted_system_prompts, system_prompts_nonce,
  encrypted_chat_retention_settings, chat_retention_settings_nonce
ON public.user_sync_profiles
FOR EACH ROW
EXECUTE FUNCTION public.guard_sync_profile_encryption_identity();

-- This function is referenced by the existing sync-table and Storage RLS
-- policies. Require a complete active identity, not merely a non-DELETED value:
-- a NULL or blank salt must never authorize encrypted writes.
CREATE OR REPLACE FUNCTION public.is_sync_profile_active(check_user_id UUID)
RETURNS BOOLEAN
LANGUAGE sql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT auth.uid() IS NOT NULL
    AND auth.uid() = check_user_id
    AND public.is_current_sync_session_generation(check_user_id)
    AND EXISTS (
      SELECT 1
      FROM public.user_sync_profiles AS profile
      WHERE profile.id = check_user_id
        AND COALESCE(profile.is_deleted, FALSE) = FALSE
        AND profile.encryption_salt IS NOT NULL
        AND pg_catalog.btrim(profile.encryption_salt) <> ''
        AND profile.encryption_salt <> 'DELETED'
    );
$$;

REVOKE ALL ON FUNCTION public.is_sync_profile_active(UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_sync_profile_active(UUID) TO authenticated;

-- Agent-memory sync was added after the original active-profile policies.
-- Bring it behind the same server-side identity boundary.
DROP POLICY IF EXISTS "Users can insert own agent memories"
  ON public.sync_agent_memories;
CREATE POLICY "Users can insert own agent memories"
  ON public.sync_agent_memories
  FOR INSERT
  TO authenticated
  WITH CHECK (
    auth.uid() = user_id
    AND public.can_user_sync(auth.uid())
    AND public.is_sync_profile_active(auth.uid())
  );

DROP POLICY IF EXISTS "Users can update own agent memories"
  ON public.sync_agent_memories;
CREATE POLICY "Users can update own agent memories"
  ON public.sync_agent_memories
  FOR UPDATE
  TO authenticated
  USING (
    auth.uid() = user_id
    AND public.is_sync_profile_active(auth.uid())
  )
  WITH CHECK (
    auth.uid() = user_id
    AND public.can_user_sync(auth.uid())
    AND public.is_sync_profile_active(auth.uid())
  );



-- Delete the complete relational sync workspace and reset the profile in one
-- transaction. A no-client-access reset guard prevents released direct-upsert
-- clients from racing the explicit initialize RPC. Blob storage is cleaned
-- separately and may retry this idempotent function.
DROP FUNCTION IF EXISTS public.wipe_own_sync_data();
DROP FUNCTION IF EXISTS public.wipe_own_sync_data(TEXT);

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
  cost_events_deleted BIGINT := 0;
  messages_deleted BIGINT := 0;
  conversations_deleted BIGINT := 0;
  folders_deleted BIGINT := 0;
BEGIN
  IF current_user_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated';
  END IF;

  LOCK TABLE
    public.sync_attachments,
    public.sync_tool_data,
    public.sync_agent_memories,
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
    'cost_events_deleted', cost_events_deleted,
    'messages_deleted', messages_deleted,
    'conversations_deleted', conversations_deleted,
    'folders_deleted', folders_deleted,
    'reset_generation', next_reset_generation,
    'reset_nonce', reset_nonce_out
  );
END;
$$;

REVOKE ALL ON FUNCTION public.initialize_own_sync_encryption(
  TEXT,
  TEXT,
  TEXT,
  TEXT,
  BIGINT
) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.guard_sync_profile_encryption_identity()
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.initialize_own_sync_encryption(
  TEXT,
  TEXT,
  TEXT,
  TEXT,
  BIGINT
) TO authenticated;
REVOKE ALL ON FUNCTION public.wipe_own_sync_data(TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.wipe_own_sync_data(TEXT) TO authenticated;
