-- SPDX-License-Identifier: MIT
-- NEW RELEASE: Apply after the updated client and its version lock are live.
-- Apply the endpoint migration first. Reapplying cutoff preserves its first
-- captured flag. Applying cutoff during a pause keeps v3 paused.
-- The security-definer endpoint retains access to the shared initializer.
BEGIN;
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '5s';

SELECT pg_catalog.pg_advisory_xact_lock(
  pg_catalog.hashtextextended('unboundchat.sync_identity_rollout', 0)
);

DO $$
DECLARE
  prior_flag BOOLEAN;
BEGIN
  SELECT legacy_profile_initialization_enabled INTO STRICT prior_flag
  FROM public.sync_encryption_rollout_config WHERE singleton FOR UPDATE;

  UPDATE private.sync_identity_rollout_state
  SET legacy_flag_before_cutoff = COALESCE(legacy_flag_before_cutoff, prior_flag)
  WHERE singleton;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Missing sync identity rollout state';
  END IF;

  UPDATE public.sync_encryption_rollout_config
  SET legacy_profile_initialization_enabled = FALSE
  WHERE singleton;
END;
$$;

REVOKE ALL ON FUNCTION public.initialize_own_sync_encryption(TEXT, TEXT, TEXT, TEXT, BIGINT)
  FROM PUBLIC, anon, authenticated, service_role, authenticator;
REVOKE ALL ON FUNCTION public.initialize_own_sync_encryption_v2(TEXT, TEXT, TEXT, TEXT, BIGINT, TEXT)
  FROM PUBLIC, anon, authenticated, service_role, authenticator;

NOTIFY pgrst, 'reload schema';
COMMIT;
