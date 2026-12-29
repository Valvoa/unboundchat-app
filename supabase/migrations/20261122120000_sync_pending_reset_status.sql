-- SPDX-License-Identifier: MIT
BEGIN;
SET LOCAL lock_timeout = '5s';

-- A successful probe is a snapshot. Initialization still validates the reset
-- capability and cleanup state under its own transaction.
CREATE FUNCTION public.get_own_sync_pending_reset_status(json)
RETURNS TEXT
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  caller_id UUID := auth.uid();
  request_method TEXT;
  generation_text TEXT;
  requested_generation BIGINT;
  capability TEXT;
  secret BYTEA;
BEGIN
  IF caller_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_pending_reset_denied';
  END IF;
  IF NOT public.is_own_auth_session_live() THEN
    RAISE SQLSTATE 'PT401' USING MESSAGE = 'device_session_revoked';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.sync_session_reset_generations AS binding
    WHERE binding.session_id = public.sync_current_session_id()
      AND binding.user_id <> caller_id
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_pending_reset_denied';
  END IF;

  -- PostgREST sets request.method, including on read-only GET and HEAD.
  -- Enforce POST before inspecting the arguments. Direct SQL has no HTTP method.
  request_method := NULLIF(pg_catalog.current_setting('request.method', TRUE), '');
  IF request_method IS NOT NULL AND request_method <> 'POST' THEN
    RAISE SQLSTATE 'PT405' USING MESSAGE = 'sync_pending_reset_post_required';
  END IF;

  -- Keep the unnamed PostgREST body intact until the caller checks pass.
  BEGIN
    IF pg_catalog.json_typeof($1) IS DISTINCT FROM 'object'
       OR pg_catalog.json_typeof($1 -> 'p_reset_generation') IS DISTINCT FROM 'number'
       OR pg_catalog.json_typeof($1 -> 'p_capability') IS DISTINCT FROM 'string' THEN
      RETURN 'no_match';
    END IF;
    generation_text := $1 ->> 'p_reset_generation';
    capability := $1 ->> 'p_capability';
    IF generation_text !~ '^-?[0-9]+$' OR pg_catalog.length(capability) > 128 THEN
      RETURN 'no_match';
    END IF;
    requested_generation := generation_text::BIGINT;
    secret := pg_catalog.decode(capability, 'base64');
  EXCEPTION WHEN data_exception THEN
    RETURN 'no_match';
  END;
  IF pg_catalog.octet_length(secret) <> 32 THEN
    RETURN 'no_match';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.sync_encryption_reset_guards AS reset_guard
    JOIN public.user_sync_profiles AS profile
      ON profile.id = reset_guard.user_id
     AND profile.reset_generation = reset_guard.reset_generation
    WHERE reset_guard.user_id = caller_id
      AND reset_guard.reset_generation = requested_generation
      AND reset_guard.nonce_hash = extensions.digest(secret, 'sha256')
      AND profile.is_deleted IS TRUE
      AND profile.encryption_salt = 'DELETED'
  ) THEN
    RETURN 'owned_pending';
  END IF;
  RETURN 'no_match';
END;
$$;

REVOKE ALL ON FUNCTION public.get_own_sync_pending_reset_status(json)
  FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.get_own_sync_pending_reset_status(json)
  TO authenticated;

COMMIT;
