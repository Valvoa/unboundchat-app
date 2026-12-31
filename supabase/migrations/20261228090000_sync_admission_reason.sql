-- SPDX-License-Identifier: MIT
-- Keep the v3 lock order, format capability and lease boundary. Only the
-- decision code leaves the function, never the session or account state.
BEGIN;
SET LOCAL lock_timeout = '5s';

CREATE OR REPLACE FUNCTION public.bootstrap_sync_ciphertext_session_v4()
RETURNS TEXT
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_user_id UUID := auth.uid();
  current_session_id UUID;
  profile_exists BOOLEAN;
  epoch public.sync_account_ciphertext_epochs%ROWTYPE;
BEGIN
  IF current_user_id IS NULL THEN RETURN 'no_uid'; END IF;
  profile_exists := public.lock_sync_ciphertext_account(current_user_id);
  -- Both the generation check and registration reject a missing or
  -- malformed session, including when there is no profile yet.
  IF public.sync_current_session_id() IS NULL THEN RETURN 'invalid_session'; END IF;
  IF profile_exists
     AND NOT public.is_current_sync_session_generation(current_user_id) THEN
    RETURN 'stale_generation';
  END IF;
  current_session_id := public.register_sync_ciphertext_capability(
    current_user_id, 3
  );
  IF current_session_id IS NULL THEN RETURN 'capability_missing'; END IF;

  SELECT * INTO epoch
  FROM public.sync_account_ciphertext_epochs
  WHERE user_id = current_user_id
  FOR UPDATE;
  IF NOT FOUND OR epoch.migration_state = 'stable'
     OR epoch.migration_session_id = current_session_id THEN
    RETURN 'ok';
  END IF;
  IF epoch.migration_started_at < pg_catalog.now() - INTERVAL '30 minutes' THEN
    IF public.sync_session_supports_ciphertext_format(
      current_user_id, epoch.ciphertext_version + 1
    ) THEN
      UPDATE public.sync_account_ciphertext_epochs
      SET migration_session_id = current_session_id,
          migration_started_at = pg_catalog.now(),
          updated_at = pg_catalog.now()
      WHERE user_id = current_user_id;
      RETURN 'ok';
    END IF;
    RETURN 'expired_unsupported';
  END IF;
  IF epoch.migration_started_at > pg_catalog.now() THEN RETURN 'lease_future'; END IF;
  RETURN 'lease_busy';
END;
$$;

REVOKE ALL ON FUNCTION public.bootstrap_sync_ciphertext_session_v4()
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.bootstrap_sync_ciphertext_session_v4()
  TO authenticated;

-- Released clients still receive exactly one boolean decision.
CREATE OR REPLACE FUNCTION public.bootstrap_sync_ciphertext_session_v3()
RETURNS BOOLEAN
LANGUAGE sql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT public.bootstrap_sync_ciphertext_session_v4() = 'ok';
$$;

NOTIFY pgrst, 'reload schema';
COMMIT;
