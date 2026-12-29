-- SPDX-License-Identifier: MIT
-- Require a build proof before the format-3 finish takes its locks.
BEGIN;
SET LOCAL lock_timeout = '5s';

CREATE OR REPLACE FUNCTION public.initialize_own_sync_encryption_v2(
  p_encryption_salt TEXT, p_verifier_ciphertext TEXT, p_verifier_nonce TEXT,
  p_reset_nonce TEXT DEFAULT NULL, p_reset_generation BIGINT DEFAULT NULL,
  p_rebind_verifier_hash TEXT DEFAULT NULL
)
RETURNS TABLE (encryption_salt TEXT, is_deleted BOOLEAN, reset_generation BIGINT)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE previous_lock_timeout TEXT;
BEGIN
  IF p_reset_nonce IS NOT NULL OR p_reset_generation IS NOT NULL THEN
    previous_lock_timeout := pg_catalog.current_setting('lock_timeout');
    PERFORM pg_catalog.set_config('lock_timeout', '100ms', TRUE);
    PERFORM private.require_no_sync_reset_deletion(auth.uid());
  END IF;
  -- Only the explicit format-3 finish can replace the prior epoch.
  IF p_reset_nonce IS NOT NULL AND p_reset_generation IS NOT NULL
     AND p_rebind_verifier_hash IS NOT NULL
     AND pg_catalog.starts_with(p_verifier_ciphertext, 'v3:') THEN
    PERFORM private.require_sync_reset_build();
  END IF;
  RETURN QUERY SELECT * FROM private.initialize_sync_encryption_v2_for_request(
    p_encryption_salt, p_verifier_ciphertext, p_verifier_nonce,
    p_reset_nonce, p_reset_generation, p_rebind_verifier_hash
  );
  IF previous_lock_timeout IS NOT NULL THEN
    PERFORM pg_catalog.set_config('lock_timeout', previous_lock_timeout, TRUE);
  END IF;
END;
$$;

NOTIFY pgrst, 'reload schema';
COMMIT;
