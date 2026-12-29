-- SPDX-License-Identifier: MIT
-- Add the absent-only first identity endpoint. It writes the first sync
-- encryption identity only when the owner has neither a profile row nor a
-- reset guard row, and otherwise reports that without changing anything.
-- initialize_own_sync_encryption_v3 keeps its behavior; no client calls this
-- endpoint until the recovery chain adopts it.
--
-- Any profile row counts as present, including a legacy row whose salt is
-- NULL or blank. v3 would treat such a row as a first setup; this endpoint
-- returns 'already_exists' for it and leaves the recovery to the v3 path.
--
-- An overlapping call for the same owner waits for the first one to commit,
-- then reports 'already_exists'. It waits at most 2s; past that it is refused
-- as busy (55P03) like any other owner writer.
--
-- The endpoint and cutoff rollbacks pause initialization. This endpoint reads
-- that pause itself, so it stays closed until the v3 endpoint is reapplied.
BEGIN;
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '5s';

-- The identity stage scripts take this transaction lock before changing admission.
SELECT pg_catalog.pg_advisory_xact_lock(
  pg_catalog.hashtextextended('unboundchat.sync_identity_rollout', 0)
);

CREATE OR REPLACE FUNCTION public.admit_first_sync_encryption_identity(
  p_expected_owner UUID,
  p_encryption_salt TEXT,
  p_verifier_ciphertext TEXT,
  p_verifier_nonce TEXT
)
RETURNS TEXT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  owner_id CONSTANT UUID := auth.uid();
  owner_session UUID;
  paused BOOLEAN;
  previous_lock_timeout TEXT;
BEGIN
  IF owner_id IS NULL OR owner_id IS DISTINCT FROM p_expected_owner THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_identity_owner_mismatch';
  END IF;
  -- Serialize with stage changes as direct initialization does. A pause
  -- replaces the v3 body; this endpoint has to refuse on the recorded pause.
  SELECT rollout.legacy_flag_on_resume IS NOT NULL INTO STRICT paused
  FROM private.sync_identity_rollout_state AS rollout
  WHERE rollout.singleton
  FOR SHARE;
  IF paused THEN
    RAISE EXCEPTION USING ERRCODE = 'PT503', MESSAGE = 'sync_identity_initialization_paused';
  END IF;

  PERFORM private.refuse_sync_rollback_preference();
  owner_session := public.sync_current_session_id();
  IF owner_session IS NULL THEN
    RAISE EXCEPTION 'Stale sync reset generation';
  END IF;
  -- Every profile and reset guard writer for this owner takes the same owner
  -- key, including the direct profile trigger, so the absence read below
  -- holds until commit. A second caller of this endpoint waits for that key
  -- (bounded) instead of being refused, then sees the committed row. The key
  -- text is the one in private.try_sync_owner_admission
  -- (20261001130000_audit_sync_owner_admission.sql); the call after it
  -- re-takes the same key and adds the session key.
  previous_lock_timeout := pg_catalog.current_setting('lock_timeout');
  PERFORM pg_catalog.set_config('lock_timeout', '2s', TRUE);
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'unboundchat.sync-owner-admission-v1:owner:' || owner_id::TEXT, 0));
  PERFORM pg_catalog.set_config('lock_timeout', previous_lock_timeout, TRUE);
  PERFORM private.try_sync_owner_admission(ARRAY[owner_id], ARRAY[owner_session]);

  IF EXISTS (
       SELECT 1 FROM public.sync_encryption_reset_guards AS guard
       WHERE guard.user_id = owner_id
     )
     OR EXISTS (
       SELECT 1 FROM public.user_sync_profiles AS current_profile
       WHERE current_profile.id = owner_id
     ) THEN
    RETURN 'already_exists';
  END IF;

  -- The first identity uses the v3 request path without reset arguments, so
  -- validation, entitlement, session binding and the stored row stay the same.
  PERFORM 1 FROM private.initialize_sync_encryption_v2_for_request(
    p_encryption_salt, p_verifier_ciphertext, p_verifier_nonce
  );
  RETURN 'admitted';
END;
$$;

REVOKE ALL ON FUNCTION public.admit_first_sync_encryption_identity(UUID, TEXT, TEXT, TEXT)
  FROM PUBLIC, anon, authenticated, service_role, authenticator;
GRANT EXECUTE ON FUNCTION public.admit_first_sync_encryption_identity(UUID, TEXT, TEXT, TEXT) TO authenticated;

NOTIFY pgrst, 'reload schema';
COMMIT;
