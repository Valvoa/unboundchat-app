-- SPDX-License-Identifier: MIT
-- Rolls back chatapp-td8zd F (20261122121000_sync_reset_finish_format) and its
-- prerequisite agent-run write-policy migration after a committed apply.
-- Never applied automatically; only on the operator's announced rollback.
--
-- Order, all in one transaction:
--   1. drop the format fingerprint;
--   2. restore S1's initializer and execute grants;
--   3. remove F's tombstone INSERT trigger;
--   4. restore the shipped agent-run write policies.
-- Completed resets and deleted data are permanent. Verify PostgREST schema
-- cache reload after commit.
BEGIN;
SET LOCAL lock_timeout = '5s';

-- 1.
DROP FUNCTION public.get_sync_reset_finish_format();

-- 2.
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

REVOKE ALL ON FUNCTION
  public.initialize_own_sync_encryption_v2(TEXT, TEXT, TEXT, TEXT, BIGINT, TEXT)
  FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION
  public.initialize_own_sync_encryption_v2(TEXT, TEXT, TEXT, TEXT, BIGINT, TEXT)
  TO authenticated;

-- 3.
DROP TRIGGER clear_sync_ciphertext_epoch_on_tombstone_insert ON public.user_sync_profiles;

-- 4.
DROP POLICY "Users can insert own agent runs" ON public.sync_agent_runs;
CREATE POLICY "Users can insert own agent runs" ON public.sync_agent_runs
  FOR INSERT
  TO authenticated
  WITH CHECK (
    auth.uid() = user_id
    AND (SELECT public.can_user_sync((SELECT auth.uid())))
  );

DROP POLICY "Users can update own agent runs" ON public.sync_agent_runs;
CREATE POLICY "Users can update own agent runs" ON public.sync_agent_runs
  FOR UPDATE
  TO authenticated
  USING (auth.uid() = user_id)
  WITH CHECK (
    auth.uid() = user_id
    AND (SELECT public.can_user_sync((SELECT auth.uid())))
  );

NOTIFY pgrst, 'reload schema';
COMMIT;
