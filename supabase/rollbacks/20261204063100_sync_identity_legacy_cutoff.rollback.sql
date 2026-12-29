-- SPDX-License-Identifier: MIT
-- Undo the current cutoff's flag change under an operational pause. The
-- restored flag takes effect for direct initialization on endpoint reapply.
-- To resume at cutoff, apply cutoff again while paused, then reapply the
-- endpoint. Both legacy RPC grants remain closed in either sequence.
BEGIN;
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '5s';

SELECT pg_catalog.pg_advisory_xact_lock(
  pg_catalog.hashtextextended('unboundchat.sync_identity_rollout', 0)
);

DO $$
DECLARE
  stored_flag BOOLEAN;
  rollout private.sync_identity_rollout_state%ROWTYPE;
BEGIN
  SELECT legacy_profile_initialization_enabled INTO STRICT stored_flag
  FROM public.sync_encryption_rollout_config WHERE singleton FOR UPDATE;
  SELECT * INTO STRICT rollout FROM private.sync_identity_rollout_state WHERE singleton;

  IF rollout.legacy_flag_before_cutoff IS NOT NULL THEN
    UPDATE public.sync_encryption_rollout_config
    SET legacy_profile_initialization_enabled = rollout.legacy_flag_before_cutoff
    WHERE singleton;
  END IF;

  UPDATE private.sync_identity_rollout_state
  SET legacy_flag_before_cutoff = NULL,
      legacy_flag_on_resume = COALESCE(
        rollout.legacy_flag_before_cutoff, rollout.legacy_flag_on_resume, stored_flag
      )
  WHERE singleton;
END;
$$;

CREATE OR REPLACE FUNCTION public.initialize_own_sync_encryption_v3(
  p_expected_owner UUID,
  p_expected_generation BIGINT,
  p_encryption_salt TEXT,
  p_verifier_ciphertext TEXT,
  p_verifier_nonce TEXT,
  p_reset_nonce TEXT DEFAULT NULL,
  p_reset_generation BIGINT DEFAULT NULL,
  p_rebind_verifier_hash TEXT DEFAULT NULL
)
RETURNS TABLE (encryption_salt TEXT, is_deleted BOOLEAN, reset_generation BIGINT)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  owner_id CONSTANT UUID := auth.uid();
BEGIN
  IF owner_id IS NULL OR owner_id IS DISTINCT FROM p_expected_owner THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_identity_owner_mismatch';
  END IF;
  RAISE EXCEPTION USING ERRCODE = 'PT503', MESSAGE = 'sync_identity_initialization_paused';
END;
$$;

REVOKE ALL ON FUNCTION public.initialize_own_sync_encryption_v3(UUID, BIGINT, TEXT, TEXT, TEXT, TEXT, BIGINT, TEXT)
  FROM PUBLIC, anon, authenticated, service_role, authenticator;
GRANT EXECUTE ON FUNCTION public.initialize_own_sync_encryption_v3(UUID, BIGINT, TEXT, TEXT, TEXT, TEXT, BIGINT, TEXT) TO authenticated;

REVOKE ALL ON FUNCTION public.initialize_own_sync_encryption(TEXT, TEXT, TEXT, TEXT, BIGINT)
  FROM PUBLIC, anon, authenticated, service_role, authenticator;
REVOKE ALL ON FUNCTION public.initialize_own_sync_encryption_v2(TEXT, TEXT, TEXT, TEXT, BIGINT, TEXT)
  FROM PUBLIC, anon, authenticated, service_role, authenticator;

NOTIFY pgrst, 'reload schema';
COMMIT;
