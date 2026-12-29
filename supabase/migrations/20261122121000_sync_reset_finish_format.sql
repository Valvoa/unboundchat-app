-- SPDX-License-Identifier: MIT
-- Finish a capability-owned reset with an explicit V3 verifier tuple.
-- CREATE OR REPLACE preserves S1's function owner and execute grants.
BEGIN;
SET LOCAL lock_timeout = '5s';

-- Refuse a misordered apply rather than creating a function with default ACLs.
DO $$
BEGIN
  IF pg_catalog.to_regprocedure(
    'public.initialize_own_sync_encryption_v2(text,text,text,text,bigint,text)'
  ) IS NULL THEN
    RAISE EXCEPTION 'Sync reset finish format requires S1 first';
  END IF;
END;
$$;

-- The existing retirement function covers tombstone updates. The profile
-- insert already holds the owner fence, including on the no-profile wipe path.
CREATE TRIGGER clear_sync_ciphertext_epoch_on_tombstone_insert
AFTER INSERT ON public.user_sync_profiles
FOR EACH ROW
WHEN (NEW.is_deleted IS TRUE AND NEW.encryption_salt = 'DELETED')
EXECUTE FUNCTION public.clear_sync_ciphertext_epoch_on_profile_reset();

CREATE OR REPLACE FUNCTION public.initialize_own_sync_encryption_v2(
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
SECURITY DEFINER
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

CREATE FUNCTION public.get_sync_reset_finish_format()
RETURNS INTEGER
LANGUAGE sql
IMMUTABLE
SET search_path = ''
AS $$
  SELECT 3;
$$;

REVOKE ALL ON FUNCTION public.get_sync_reset_finish_format()
  FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.get_sync_reset_finish_format()
  TO authenticated;

COMMIT;
