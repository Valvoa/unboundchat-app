-- SPDX-License-Identifier: MIT
-- Add the owner-bound identity endpoint before the client release.
-- Initial application preserves the legacy profile flag and both legacy RPC ACLs.
-- Reapply to lift either operational pause. If cutoff is still active, direct
-- initialization stays closed. Previously revoked legacy RPCs stay revoked.
--
-- Stage order: apply this endpoint, then apply cutoff at the release boundary.
-- The endpoint rollback pauses the current stage, including additive alone.
-- The cutoff rollback restores the pre-cutoff flag under a pause. To resume
-- with direct initialization governed by that flag, reapply this endpoint.
-- To resume with cutoff in force, reapply cutoff before reapplying this endpoint.
BEGIN;
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '5s';

-- All four stage scripts take this transaction lock before changing admission.
SELECT pg_catalog.pg_advisory_xact_lock(
  pg_catalog.hashtextextended('unboundchat.sync_identity_rollout', 0)
);

CREATE TABLE IF NOT EXISTS private.sync_identity_rollout_state (
  singleton BOOLEAN PRIMARY KEY DEFAULT TRUE CHECK (singleton),
  -- NULL means cutoff is inactive. FALSE is a captured value.
  legacy_flag_before_cutoff BOOLEAN,
  -- NULL means initialization is unpaused. FALSE is a captured value.
  legacy_flag_on_resume BOOLEAN
);
REVOKE ALL ON TABLE private.sync_identity_rollout_state
  FROM PUBLIC, anon, authenticated, service_role, authenticator;
INSERT INTO private.sync_identity_rollout_state (singleton) VALUES (TRUE)
  ON CONFLICT (singleton) DO NOTHING;

CREATE OR REPLACE FUNCTION private.guard_direct_sync_profile_initialization()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  admission_closed BOOLEAN;
BEGIN
  -- Serialize direct initialization with stage changes. Concurrent direct
  -- initializers use compatible locks and named transitions skip this trigger.
  SELECT legacy_flag_before_cutoff IS NOT NULL OR legacy_flag_on_resume IS NOT NULL
  INTO STRICT admission_closed
  FROM private.sync_identity_rollout_state
  WHERE singleton
  FOR SHARE;
  IF admission_closed THEN
    RAISE EXCEPTION 'Legacy encryption initialization is disabled';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.guard_direct_sync_profile_initialization()
  FROM PUBLIC, anon, authenticated, service_role, authenticator;

DO $$
BEGIN
  -- Install together once. Resuming a pause requires no profile table DDL.
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_trigger
    WHERE tgrelid = 'public.user_sync_profiles'::regclass
      AND tgname = 'admit_direct_sync_profile_insert'
  ) THEN
    -- WHEN sees the writing role before the trigger's SECURITY DEFINER switch.
    -- API roles cannot use a session setting to skip the admission gate.
    CREATE TRIGGER admit_direct_sync_profile_insert
    BEFORE INSERT ON public.user_sync_profiles
    FOR EACH ROW WHEN (
      CURRENT_USER IN ('anon', 'authenticated', 'service_role', 'authenticator')
      OR COALESCE(pg_catalog.current_setting('unboundchat.sync_encryption_transition', TRUE), '')
         NOT IN ('initialize', 'wipe')
    )
    EXECUTE FUNCTION private.guard_direct_sync_profile_initialization();

    CREATE TRIGGER admit_direct_sync_profile_salt_update
    BEFORE UPDATE OF encryption_salt ON public.user_sync_profiles
    FOR EACH ROW WHEN (
      NULLIF(pg_catalog.btrim(OLD.encryption_salt), '') IS NULL
      AND NULLIF(pg_catalog.btrim(NEW.encryption_salt), '') IS NOT NULL
      -- The existing identity guard handles and validates the legacy wipe.
      AND NOT (NEW.encryption_salt = 'DELETED' AND NEW.is_deleted IS TRUE)
      AND (
        CURRENT_USER IN ('anon', 'authenticated', 'service_role', 'authenticator')
        OR COALESCE(pg_catalog.current_setting('unboundchat.sync_encryption_transition', TRUE), '')
           <> 'initialize'
      )
    )
    EXECUTE FUNCTION private.guard_direct_sync_profile_initialization();
  END IF;
END;
$$;

DO $$
DECLARE
  rollout private.sync_identity_rollout_state%ROWTYPE;
BEGIN
  SELECT * INTO STRICT rollout FROM private.sync_identity_rollout_state WHERE singleton;
  IF rollout.legacy_flag_on_resume IS NOT NULL THEN
    UPDATE public.sync_encryption_rollout_config
    SET legacy_profile_initialization_enabled = CASE
      WHEN rollout.legacy_flag_before_cutoff IS NOT NULL THEN FALSE
      ELSE rollout.legacy_flag_on_resume
    END
    WHERE singleton;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Missing sync encryption rollout config';
    END IF;

    UPDATE private.sync_identity_rollout_state SET legacy_flag_on_resume = NULL WHERE singleton;
  END IF;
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
  owner_session UUID;
  guard_generation BIGINT;
  profile public.user_sync_profiles%ROWTYPE;
  previous_lock_timeout TEXT;
  resetting CONSTANT BOOLEAN := p_reset_nonce IS NOT NULL OR p_reset_generation IS NOT NULL;
BEGIN
  IF owner_id IS NULL OR owner_id IS DISTINCT FROM p_expected_owner THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_identity_owner_mismatch';
  END IF;
  IF p_expected_generation IS NULL OR p_expected_generation < 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'sync_identity_generation_required';
  END IF;
  IF resetting THEN
    previous_lock_timeout := pg_catalog.current_setting('lock_timeout');
    PERFORM pg_catalog.set_config('lock_timeout', '100ms', TRUE);
    PERFORM private.require_no_sync_reset_deletion(owner_id);
    IF p_reset_nonce IS NOT NULL AND p_reset_generation IS NOT NULL
       AND p_rebind_verifier_hash IS NOT NULL
       AND pg_catalog.starts_with(p_verifier_ciphertext, 'v3:') THEN
      PERFORM private.require_sync_reset_build();
    END IF;
  END IF;

  PERFORM private.refuse_sync_rollback_preference();
  owner_session := public.sync_current_session_id();
  IF owner_session IS NULL THEN
    RAISE EXCEPTION 'Stale sync reset generation';
  END IF;
  IF p_rebind_verifier_hash IS NOT NULL
     AND private.sync_rebind_decode_hash(p_rebind_verifier_hash) IS NULL THEN
    RAISE EXCEPTION 'Invalid rebind verifier';
  END IF;
  PERFORM private.try_sync_owner_admission(ARRAY[owner_id], ARRAY[owner_session]);
  IF resetting THEN
    PERFORM private.require_no_sync_reset_deletion(owner_id);
  END IF;

  SELECT guard.reset_generation INTO guard_generation
  FROM public.sync_encryption_reset_guards AS guard WHERE guard.user_id = owner_id;
  SELECT current_profile.* INTO profile
  FROM public.user_sync_profiles AS current_profile WHERE current_profile.id = owner_id;
  IF p_expected_generation IS DISTINCT FROM COALESCE(guard_generation, profile.reset_generation, 0) THEN
    RAISE EXCEPTION USING ERRCODE = 'PT409', MESSAGE = 'sync_identity_generation_changed';
  END IF;

  -- Consumed reset guards retain their existing refusal. Clients can confirm
  -- a lost reply using an authenticated read of the exact committed tuple.
  RETURN QUERY SELECT * FROM private.initialize_sync_encryption_v2_for_request(
    p_encryption_salt, p_verifier_ciphertext, p_verifier_nonce,
    p_reset_nonce, p_reset_generation, p_rebind_verifier_hash
  );
  IF previous_lock_timeout IS NOT NULL THEN
    PERFORM pg_catalog.set_config('lock_timeout', previous_lock_timeout, TRUE);
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.initialize_own_sync_encryption_v3(UUID, BIGINT, TEXT, TEXT, TEXT, TEXT, BIGINT, TEXT)
  FROM PUBLIC, anon, authenticated, service_role, authenticator;
GRANT EXECUTE ON FUNCTION public.initialize_own_sync_encryption_v3(UUID, BIGINT, TEXT, TEXT, TEXT, TEXT, BIGINT, TEXT) TO authenticated;

NOTIFY pgrst, 'reload schema';
COMMIT;
