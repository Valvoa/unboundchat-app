-- SPDX-License-Identifier: MIT
-- chatapp-td8zd S1: a pinned session that proves it knows the new sync
-- passphrase can rebind itself to the current reset generation.
--
-- Plan: td8zd v4.1 with its addenda (log guard, slow-path guard, narrowed
-- scope N4-N9); v4.1 wins over v4, the latest addendum wins over both.
-- S1 travels alone, after S0 (20261115100941 then 20261115130000).
-- Rollback: supabase/rollbacks/20261120115403_sync_session_passphrase_rebind.rollback.sql
--
-- RUNBOOK (hand apply, never from a worker session):
--   1. Log guard: read the role statement_timeout of authenticated and
--      authenticator, and auto_explain.log_min_duration. Stop when a role
--      timeout is not below the threshold; that is a server setting.
--      The second DO block below re-reads both and refuses to apply.
--   2. C1: stop if production's ACL on
--      initialize_own_sync_encryption(text,text,text,text,bigint) is wider
--      than the fixture's {owner=X, authenticated=X}. The first DO block
--      below refuses to apply in that case.
--   3. Never run `supabase db push` after the hand apply.
--
-- What S1 never touches: initialize_own_sync_encryption (v1 stays byte-equal
-- for builds 238-243), wipe_own_sync_data, wipe_own_sync_data_v2, the reset
-- guard, failed_decryption_attempts and its two RPCs, bootstrap_*_v3.
--
-- R (the rebind proof) is a client secret. No function here puts R, or
-- anything derived from R, into a RAISE message, NOTICE, DETAIL, HINT or a
-- returned value. Every refusal uses a fixed message.
BEGIN;
SET LOCAL lock_timeout = '5s';

-- S0 must be applied as packaged, and C1 must hold.
-- guard:s0-c1:begin
DO $$
DECLARE
  initialize_oid OID := pg_catalog.to_regprocedure(
    'public.initialize_own_sync_encryption(text,text,text,text,bigint)');
BEGIN
  IF pg_catalog.to_regprocedure('public.wipe_own_sync_data_v2(bigint,text)') IS NULL
     OR pg_catalog.to_regprocedure(
       'public.claim_own_retired_sync_blob_cleanup(bigint,text,text[])') IS NULL
     OR initialize_oid IS NULL
     OR pg_catalog.strpos(pg_catalog.pg_get_functiondef(initialize_oid),
          'sync_blob_cleanup_pending') = 0
     OR pg_catalog.strpos(pg_catalog.pg_get_functiondef(initialize_oid),
          'SYNC_SUBSCRIPTION_REQUIRED') = 0 THEN
    RAISE EXCEPTION 'S1 requires S0 (20261115100941 and 20261115130000) first';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM pg_catalog.pg_proc AS routine,
      LATERAL pg_catalog.aclexplode(COALESCE(routine.proacl,
        pg_catalog.acldefault('f', routine.proowner))) AS entry
    WHERE routine.oid = initialize_oid
      AND entry.privilege_type = 'EXECUTE'
      AND entry.grantee <> routine.proowner
      AND entry.grantee IS DISTINCT FROM (
        SELECT role.oid FROM pg_catalog.pg_roles AS role
        WHERE role.rolname = 'authenticated')
  ) THEN
    RAISE EXCEPTION 'C1: initialize_own_sync_encryption is executable beyond its owner and authenticated; stop';
  END IF;
END $$;
-- guard:s0-c1:end

-- Log guard: a client RPC must be cancelled by its role timeout before
-- auto_explain could log it with its bind parameters.
-- guard:log:begin
DO $$
DECLARE
  threshold_ms BIGINT;
  role_name TEXT;
  role_timeout_ms BIGINT;
  candidate TEXT;
  parsed TEXT[];
  value_ms BIGINT;
BEGIN
  FOR candidate IN
    SELECT pg_catalog.current_setting('auto_explain.log_min_duration', TRUE)
    UNION ALL
    SELECT pg_catalog.substr(setting, pg_catalog.strpos(setting, '=') + 1)
    FROM pg_catalog.pg_db_role_setting AS role_setting,
      LATERAL pg_catalog.unnest(role_setting.setconfig) AS setting
    WHERE setting LIKE 'auto_explain.log_min_duration=%'
      AND (role_setting.setdatabase = 0 OR role_setting.setdatabase IN (
        SELECT db.oid FROM pg_catalog.pg_database AS db
        WHERE db.datname = pg_catalog.current_database()))
      AND (role_setting.setrole = 0 OR role_setting.setrole IN (
        SELECT api_role.oid FROM pg_catalog.pg_roles AS api_role
        WHERE api_role.rolname IN ('authenticated', 'authenticator')))
  LOOP
    CONTINUE WHEN candidate IS NULL OR pg_catalog.btrim(candidate) = '';
    parsed := pg_catalog.regexp_match(pg_catalog.btrim(candidate),
      '^(-?[0-9]+)\s*(us|ms|s|min|h|d)?$');
    IF parsed IS NULL THEN
      RAISE EXCEPTION 'Log guard: auto_explain.log_min_duration is unreadable; read it by hand and stop';
    END IF;
    value_ms := CASE COALESCE(parsed[2], 'ms')
      WHEN 'us' THEN parsed[1]::BIGINT / 1000
      WHEN 'ms' THEN parsed[1]::BIGINT
      WHEN 's' THEN parsed[1]::BIGINT * 1000
      WHEN 'min' THEN parsed[1]::BIGINT * 60000
      WHEN 'h' THEN parsed[1]::BIGINT * 3600000
      ELSE parsed[1]::BIGINT * 86400000 END;
    IF value_ms >= 0 AND (threshold_ms IS NULL OR value_ms < threshold_ms) THEN
      threshold_ms := value_ms;
    END IF;
  END LOOP;
  IF threshold_ms IS NULL THEN
    RETURN;  -- auto_explain does not log slow statements here.
  END IF;
  FOREACH role_name IN ARRAY ARRAY['authenticated', 'authenticator'] LOOP
    SELECT pg_catalog.substr(setting, pg_catalog.strpos(setting, '=') + 1)
    INTO candidate
    FROM pg_catalog.pg_db_role_setting AS role_setting,
      LATERAL pg_catalog.unnest(role_setting.setconfig) AS setting
    WHERE setting LIKE 'statement_timeout=%'
      AND role_setting.setrole IN (
        SELECT api_role.oid FROM pg_catalog.pg_roles AS api_role
        WHERE api_role.rolname = role_name)
      AND (role_setting.setdatabase = 0 OR role_setting.setdatabase IN (
        SELECT db.oid FROM pg_catalog.pg_database AS db
        WHERE db.datname = pg_catalog.current_database()))
    ORDER BY role_setting.setdatabase DESC
    LIMIT 1;
    parsed := pg_catalog.regexp_match(pg_catalog.btrim(COALESCE(candidate, '0')),
      '^([0-9]+)\s*(us|ms|s|min|h|d)?$');
    IF parsed IS NULL THEN
      RAISE EXCEPTION 'Log guard: the % statement_timeout is unreadable; stop', role_name;
    END IF;
    role_timeout_ms := CASE COALESCE(parsed[2], 'ms')
      WHEN 'us' THEN parsed[1]::BIGINT / 1000
      WHEN 'ms' THEN parsed[1]::BIGINT
      WHEN 's' THEN parsed[1]::BIGINT * 1000
      WHEN 'min' THEN parsed[1]::BIGINT * 60000
      WHEN 'h' THEN parsed[1]::BIGINT * 3600000
      ELSE parsed[1]::BIGINT * 86400000 END;
    IF role_timeout_ms <= 0 OR role_timeout_ms >= threshold_ms THEN
      RAISE EXCEPTION 'Log guard: the % statement_timeout must stay below auto_explain.log_min_duration; stop', role_name;
    END IF;
  END LOOP;
END $$;
-- guard:log:end

-- Tables: public, no grants, RLS on without policies (H6, C8). Each user
-- table cascades from auth.users and is on the deletion allowlist and sweep.

-- H per (user, generation). H = SHA-256(R); R never reaches the server
-- outside a rebind or confirm call, and is never stored.
CREATE TABLE public.sync_rebind_verifiers (
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  reset_generation BIGINT NOT NULL CHECK (reset_generation >= 0),
  verifier_hash BYTEA NOT NULL
    CHECK (pg_catalog.octet_length(verifier_hash) = 32),
  source TEXT NOT NULL CHECK (source IN ('initialize', 'confirm', 'repair')),
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT sync_rebind_verifiers_pkey PRIMARY KEY (user_id, reset_generation)
);

-- The account's rebind failures in a sliding 24 h window (N4). At 10 the
-- rebind locks for a flat 24 h and the window starts again at 0.
CREATE TABLE public.sync_rebind_attempts (
  user_id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  failure_times TIMESTAMPTZ[] NOT NULL DEFAULT '{}'
    CHECK (pg_catalog.cardinality(failure_times) <= 10),
  locked_until TIMESTAMPTZ,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

-- H5/C7: raised only by erase_own_sync_data. A session bound below it never
-- rebinds, so a session that survived a privacy erase stays out.
CREATE TABLE public.sync_rebind_floors (
  user_id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  floor_generation BIGINT NOT NULL CHECK (floor_generation >= 0),
  raised_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

-- H7/C9: accounts that see the reset while the flag is off (QA accounts).
-- Keyed by user_id, so account deletion removes the entry (N6).
CREATE TABLE public.sync_reset_qa_users (
  user_id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  added_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

-- The operator flag, off by default. A table without users. Flip it only
-- after the production QA reset passes:
--   UPDATE public.sync_reset_rollout_config SET reset_enabled = TRUE
--   WHERE singleton = TRUE;
CREATE TABLE public.sync_reset_rollout_config (
  singleton BOOLEAN PRIMARY KEY DEFAULT TRUE CHECK (singleton),
  reset_enabled BOOLEAN NOT NULL DEFAULT FALSE,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

-- N7: one append-only row per flip: who, when, from and to.
CREATE TABLE public.sync_reset_rollout_audit (
  id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  changed_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  changed_by_session_role TEXT NOT NULL,
  changed_by_current_role TEXT NOT NULL,
  from_enabled BOOLEAN,
  to_enabled BOOLEAN NOT NULL
);

ALTER TABLE public.sync_rebind_verifiers ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sync_rebind_attempts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sync_rebind_floors ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sync_reset_qa_users ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sync_reset_rollout_config ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sync_reset_rollout_audit ENABLE ROW LEVEL SECURITY;
-- Supabase default privileges grant new public tables to the API roles.
REVOKE ALL ON TABLE public.sync_rebind_verifiers, public.sync_rebind_attempts,
  public.sync_rebind_floors, public.sync_reset_qa_users,
  public.sync_reset_rollout_config, public.sync_reset_rollout_audit
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON SEQUENCE public.sync_reset_rollout_audit_id_seq
  FROM PUBLIC, anon, authenticated, service_role;

-- Runs as the role that flips the flag, so the audit names that role.
CREATE FUNCTION private.audit_sync_reset_rollout_flip()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY INVOKER SET search_path = '' AS $$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    NEW.updated_at := pg_catalog.now();
    IF OLD.reset_enabled IS NOT DISTINCT FROM NEW.reset_enabled THEN
      RETURN NEW;
    END IF;
  END IF;
  INSERT INTO public.sync_reset_rollout_audit(
    changed_by_session_role, changed_by_current_role, from_enabled, to_enabled)
  VALUES (session_user::TEXT, current_user::TEXT,
    CASE WHEN TG_OP = 'UPDATE' THEN OLD.reset_enabled END, NEW.reset_enabled);
  RETURN NEW;
END $$;

CREATE FUNCTION private.reject_sync_reset_rollout_change()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY INVOKER SET search_path = '' AS $$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '42501',
    MESSAGE = 'sync_reset_rollout_change_refused', DETAIL = TG_TABLE_NAME;
END $$;

REVOKE ALL ON FUNCTION private.audit_sync_reset_rollout_flip(),
  private.reject_sync_reset_rollout_change()
  FROM PUBLIC, anon, authenticated, service_role;

CREATE TRIGGER audit_sync_reset_rollout_flip
  BEFORE INSERT OR UPDATE ON public.sync_reset_rollout_config
  FOR EACH ROW EXECUTE FUNCTION private.audit_sync_reset_rollout_flip();
-- A missing row would read as "off" without an audit row. Keep it.
CREATE TRIGGER reject_sync_reset_rollout_delete
  BEFORE DELETE ON public.sync_reset_rollout_config
  FOR EACH ROW EXECUTE FUNCTION private.reject_sync_reset_rollout_change();
CREATE TRIGGER reject_sync_reset_rollout_truncate
  BEFORE TRUNCATE ON public.sync_reset_rollout_config
  FOR EACH STATEMENT EXECUTE FUNCTION private.reject_sync_reset_rollout_change();
CREATE TRIGGER reject_sync_reset_rollout_audit_change
  BEFORE UPDATE OR DELETE ON public.sync_reset_rollout_audit
  FOR EACH ROW EXECUTE FUNCTION private.reject_sync_reset_rollout_change();
CREATE TRIGGER reject_sync_reset_rollout_audit_truncate
  BEFORE TRUNCATE ON public.sync_reset_rollout_audit
  FOR EACH STATEMENT EXECUTE FUNCTION private.reject_sync_reset_rollout_change();

-- Writes the first audit row (from NULL to off).
INSERT INTO public.sync_reset_rollout_config(singleton, reset_enabled)
VALUES (TRUE, FALSE);

-- C9: reset_supported = these functions exist AND (flag on OR QA account).
CREATE FUNCTION private.is_sync_reset_supported(p_user_id UUID)
RETURNS BOOLEAN LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT COALESCE((
      SELECT config.reset_enabled FROM public.sync_reset_rollout_config AS config
      WHERE config.singleton = TRUE), FALSE)
    OR EXISTS (
      SELECT 1 FROM public.sync_reset_qa_users AS qa
      WHERE qa.user_id = p_user_id);
$$;

-- SHA-256 of a 32-byte base64 proof, or NULL. The decode error is swallowed
-- because its message can quote an input character.
CREATE FUNCTION private.sync_rebind_proof_digest(p_proof TEXT)
RETURNS BYTEA LANGUAGE plpgsql IMMUTABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  proof BYTEA;
BEGIN
  IF p_proof IS NULL OR pg_catalog.length(p_proof) > 128 THEN
    RETURN NULL;
  END IF;
  BEGIN
    proof := pg_catalog.decode(p_proof, 'base64');
  EXCEPTION WHEN OTHERS THEN
    RETURN NULL;
  END;
  IF pg_catalog.octet_length(proof) <> 32 THEN
    RETURN NULL;
  END IF;
  RETURN extensions.digest(proof, 'sha256');
END $$;

-- A 32-byte base64 H as sent by initialize_v2, or NULL.
CREATE FUNCTION private.sync_rebind_decode_hash(p_hash TEXT)
RETURNS BYTEA LANGUAGE plpgsql IMMUTABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  hash BYTEA;
BEGIN
  IF p_hash IS NULL OR pg_catalog.length(p_hash) > 128 THEN
    RETURN NULL;
  END IF;
  BEGIN
    hash := pg_catalog.decode(p_hash, 'base64');
  EXCEPTION WHEN OTHERS THEN
    RETURN NULL;
  END;
  IF pg_catalog.octet_length(hash) <> 32 THEN
    RETURN NULL;
  END IF;
  RETURN hash;
END $$;

-- PostgREST's `Prefer: tx=rollback` runs a call and rolls it back after the
-- answer is built. On a rebind that would return a right/wrong verdict while
-- the failure count is undone: unlimited guesses. Every S1 RPC that writes
-- calls this first, before it reads or compares anything, and refuses with
-- one fixed code and no detail. This does not depend on the server
-- setting for that preference.
-- request.headers is unset outside PostgREST (psql, cron): no refusal. An
-- unreadable value is refused. All `prefer` keys are read (json keeps
-- duplicates). Keep the override off in the PostgREST settings too: that
-- setting is the first guard.
CREATE FUNCTION private.refuse_sync_rollback_preference()
RETURNS VOID LANGUAGE plpgsql SECURITY INVOKER SET search_path = '' AS $$
DECLARE
  raw_headers TEXT := pg_catalog.current_setting('request.headers', TRUE);
  refused BOOLEAN;
BEGIN
  IF raw_headers IS NULL OR raw_headers = '' THEN
    RETURN;
  END IF;
  BEGIN
    SELECT COALESCE(pg_catalog.bool_or(
        pg_catalog.regexp_replace(pg_catalog.lower(header.value), '[[:space:]"]', '', 'g')
          ~ '(^|[,;])tx=rollback($|[,;])'), FALSE)
    INTO refused
    FROM pg_catalog.json_each_text(raw_headers::pg_catalog.json) AS header
    WHERE pg_catalog.lower(header.key) = 'prefer';
  EXCEPTION WHEN OTHERS THEN
    refused := TRUE;
  END;
  IF refused THEN
    RAISE EXCEPTION USING ERRCODE = 'PT400', MESSAGE = 'sync_rollback_refused';
  END IF;
END $$;

REVOKE ALL ON FUNCTION private.is_sync_reset_supported(UUID),
  private.sync_rebind_proof_digest(TEXT), private.sync_rebind_decode_hash(TEXT),
  private.refuse_sync_rollback_preference()
  FROM PUBLIC, anon, authenticated, service_role;

-- H4, C2, S10c, H10, H12. Wraps the 130000 initializer, whose body stays
-- byte-equal. It branches before v1 runs:
--   capability branch (a reset guard exists): v1 validates the capability;
--     H is stored for the new generation, older H rows and the rebind
--     failures are cleared;
--   first setup (no identity yet): same writes;
--   idempotent branch (an identity exists): the session must be current and
--     H must be NULL. Nothing rebind-related is written, so a synced device
--     can never clear the lockout this way (N4).
-- A PT409 from v1 is re-raised with a HINT that tells lease waits
-- (SYNC_CLEANUP_LEASES) apart from legacy objects (SYNC_CLEANUP_LEGACY_OBJECTS).
CREATE FUNCTION public.initialize_own_sync_encryption_v2(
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

-- C1/H2 backfill and the N8 repair, at the verifier decrypt only. The caller
-- must be a live, current-generation session and must send the salt and
-- verifier ciphertext it just used, which must equal the profile's. A stale
-- key (an older salt) is refused with no H change.
-- Set-once: an existing H is never replaced, except by p_repair after a
-- verified mismatch, under the same rule (N8). No counter is cleared (N4).
-- Statuses: stored, matches, mismatch, repaired, stale.
CREATE FUNCTION public.confirm_own_sync_rebind_verifier(
  p_reset_generation BIGINT,
  p_proof TEXT,
  p_encryption_salt TEXT,
  p_verifier_ciphertext TEXT,
  p_repair BOOLEAN DEFAULT FALSE
)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  caller_id UUID := auth.uid();
  caller_session UUID;
  proof_digest BYTEA;
  stored_profile public.user_sync_profiles%ROWTYPE;
  stored_hash BYTEA;
BEGIN
  PERFORM private.refuse_sync_rollback_preference();
  IF caller_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_rebind_denied';
  END IF;
  IF NOT public.is_own_auth_session_live() THEN
    RAISE SQLSTATE 'PT401' USING MESSAGE = 'device_session_revoked';
  END IF;
  caller_session := public.sync_current_session_id();
  proof_digest := private.sync_rebind_proof_digest(p_proof);
  IF caller_session IS NULL OR p_reset_generation IS NULL
     OR p_reset_generation < 0 OR proof_digest IS NULL
     OR p_encryption_salt IS NULL OR pg_catalog.length(p_encryption_salt) > 128
     OR p_verifier_ciphertext IS NULL
     OR pg_catalog.length(p_verifier_ciphertext) > 8192
     OR p_repair IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'sync_rebind_invalid_request';
  END IF;
  PERFORM private.try_sync_owner_admission(ARRAY[caller_id], ARRAY[caller_session]);
  SELECT profile.* INTO stored_profile
  FROM public.user_sync_profiles AS profile
  WHERE profile.id = caller_id
  FOR NO KEY UPDATE NOWAIT;
  IF NOT public.is_current_sync_session_generation(caller_id) THEN
    RAISE EXCEPTION 'Stale sync reset generation';
  END IF;
  IF stored_profile.id IS NULL
     OR COALESCE(stored_profile.is_deleted, FALSE)
     OR stored_profile.encryption_salt IS NOT DISTINCT FROM 'DELETED'
     OR EXISTS (SELECT 1 FROM public.sync_encryption_reset_guards AS reset_guard
                WHERE reset_guard.user_id = caller_id)
     OR stored_profile.reset_generation IS DISTINCT FROM p_reset_generation
     OR stored_profile.encryption_salt IS DISTINCT FROM p_encryption_salt
     OR stored_profile.verifier_ciphertext IS DISTINCT FROM p_verifier_ciphertext THEN
    RETURN pg_catalog.jsonb_build_object('status', 'stale');
  END IF;

  INSERT INTO public.sync_rebind_verifiers AS verifier
    (user_id, reset_generation, verifier_hash, source)
  VALUES (caller_id, stored_profile.reset_generation, proof_digest, 'confirm')
  ON CONFLICT ON CONSTRAINT sync_rebind_verifiers_pkey DO NOTHING;
  IF FOUND THEN
    RETURN pg_catalog.jsonb_build_object('status', 'stored');
  END IF;
  SELECT verifier.verifier_hash INTO stored_hash
  FROM public.sync_rebind_verifiers AS verifier
  WHERE verifier.user_id = caller_id
    AND verifier.reset_generation = stored_profile.reset_generation
  FOR UPDATE;
  IF stored_hash = proof_digest THEN
    RETURN pg_catalog.jsonb_build_object('status', 'matches');
  END IF;
  IF NOT p_repair THEN
    RETURN pg_catalog.jsonb_build_object('status', 'mismatch');
  END IF;
  UPDATE public.sync_rebind_verifiers AS verifier
  SET verifier_hash = proof_digest, source = 'repair',
      updated_at = pg_catalog.now()
  WHERE verifier.user_id = caller_id
    AND verifier.reset_generation = stored_profile.reset_generation;
  RETURN pg_catalog.jsonb_build_object('status', 'repaired');
END;
$$;

-- What a device needs before it asks for the passphrase. Returns the salt and
-- G only when a rebind is possible. Never returns H or any verifier.
-- States: no_profile, reset_pending, current, rebind_available,
-- rebind_unavailable (reason: foreign_binding, erased, no_verifier), locked.
CREATE FUNCTION public.get_own_sync_rebind_parameters()
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  caller_id UUID := auth.uid();
  caller_session UUID;
  supported BOOLEAN;
  stored_profile public.user_sync_profiles%ROWTYPE;
  caller_binding public.sync_session_reset_generations%ROWTYPE;
  attempt_state public.sync_rebind_attempts%ROWTYPE;
  floor_value BIGINT;
  recent_failures INTEGER;
  result JSONB;
BEGIN
  IF caller_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_rebind_denied';
  END IF;
  IF NOT public.is_own_auth_session_live() THEN
    RAISE SQLSTATE 'PT401' USING MESSAGE = 'device_session_revoked';
  END IF;
  caller_session := public.sync_current_session_id();
  supported := private.is_sync_reset_supported(caller_id);
  result := pg_catalog.jsonb_build_object('reset_supported', supported,
    'max_attempts', 10);

  SELECT profile.* INTO stored_profile
  FROM public.user_sync_profiles AS profile
  WHERE profile.id = caller_id;
  IF EXISTS (SELECT 1 FROM public.sync_encryption_reset_guards AS reset_guard
             WHERE reset_guard.user_id = caller_id)
     OR (stored_profile.id IS NOT NULL
         AND (COALESCE(stored_profile.is_deleted, FALSE)
              OR stored_profile.encryption_salt IS NOT DISTINCT FROM 'DELETED')) THEN
    RETURN result || pg_catalog.jsonb_build_object('state', 'reset_pending');
  END IF;
  IF stored_profile.id IS NULL THEN
    RETURN result || pg_catalog.jsonb_build_object('state', 'no_profile');
  END IF;
  result := result || pg_catalog.jsonb_build_object(
    'reset_generation', stored_profile.reset_generation);

  SELECT binding.* INTO caller_binding
  FROM public.sync_session_reset_generations AS binding
  WHERE binding.session_id = caller_session;
  IF caller_session IS NOT NULL AND (caller_binding.session_id IS NULL
     OR (caller_binding.user_id = caller_id
         AND caller_binding.reset_generation = stored_profile.reset_generation)) THEN
    RETURN result || pg_catalog.jsonb_build_object('state', 'current');
  END IF;
  IF caller_session IS NULL OR caller_binding.user_id IS DISTINCT FROM caller_id
     OR caller_binding.reset_generation > stored_profile.reset_generation THEN
    RETURN result || pg_catalog.jsonb_build_object('state', 'rebind_unavailable',
      'reason', 'foreign_binding');
  END IF;

  SELECT attempt.* INTO attempt_state
  FROM public.sync_rebind_attempts AS attempt
  WHERE attempt.user_id = caller_id;
  IF attempt_state.locked_until > pg_catalog.now() THEN
    RETURN result || pg_catalog.jsonb_build_object('state', 'locked',
      'remaining', 0,
      'retry_after_s', pg_catalog.ceil(EXTRACT(EPOCH FROM
        attempt_state.locked_until - pg_catalog.now()))::BIGINT);
  END IF;

  SELECT rebind_floor.floor_generation INTO floor_value
  FROM public.sync_rebind_floors AS rebind_floor
  WHERE rebind_floor.user_id = caller_id;
  IF floor_value IS NOT NULL AND caller_binding.reset_generation < floor_value THEN
    RETURN result || pg_catalog.jsonb_build_object('state', 'rebind_unavailable',
      'reason', 'erased');
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.sync_rebind_verifiers AS verifier
                 WHERE verifier.user_id = caller_id
                   AND verifier.reset_generation = stored_profile.reset_generation) THEN
    RETURN result || pg_catalog.jsonb_build_object('state', 'rebind_unavailable',
      'reason', 'no_verifier');
  END IF;

  SELECT pg_catalog.count(*) INTO recent_failures
  FROM pg_catalog.unnest(COALESCE(attempt_state.failure_times,
    '{}'::TIMESTAMPTZ[])) AS failure(failed_at)
  WHERE failure.failed_at > pg_catalog.now() - INTERVAL '24 hours';
  RETURN result || pg_catalog.jsonb_build_object('state', 'rebind_available',
    'encryption_salt', stored_profile.encryption_salt,
    'remaining', 10 - recent_failures);
END;
$$;

-- Rebinds only the calling, live session of the caller to the current
-- generation, given R for that generation. The order is fixed (H9):
--   0. a `Prefer: tx=rollback` request is refused before anything is read;
--   1. caller, liveness (C5: is_own_auth_session_live), request shape;
--   2. owner admission, then the profile without waiting;
--   3. a profile at G with no pending reset;
--   4. "already current" before any counter access (C5);
--   5. another account's binding is never moved (S10c);
--   6. the lockout: 10 failures in a sliding 24 h window lock it for a flat
--      24 h, with no early clear (N4);
--   7. the rebind floor (H5): a session that survived a privacy erase never
--      rebinds;
--   8. H for G must exist (H alone cannot rebind: R is compared, not H);
--   9. compare SHA-256(R) with H; a mismatch counts and returns JSON so the
--      counter commits.
-- No SET statement_timeout here: the PG16 proof
-- (test/postgres/sync_rebind_statement_timeout_proof.py, run 20. 11.) shows a
-- function-level SET does not cancel a call already running. The role
-- timeout of authenticated/authenticator (8 s) is the guard; it cancels a
-- 9 s call at 8 s.
CREATE FUNCTION public.rebind_own_sync_session(
  p_reset_generation BIGINT,
  p_proof TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  caller_id UUID := auth.uid();
  caller_session UUID;
  proof_digest BYTEA;
  stored_profile public.user_sync_profiles%ROWTYPE;
  caller_binding public.sync_session_reset_generations%ROWTYPE;
  attempt_state public.sync_rebind_attempts%ROWTYPE;
  floor_value BIGINT;
  stored_hash BYTEA;
  recent TIMESTAMPTZ[];
BEGIN
  -- 0. A rolled-back call would answer with its count undone.
  PERFORM private.refuse_sync_rollback_preference();
  -- 1.
  IF caller_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_rebind_denied';
  END IF;
  IF NOT public.is_own_auth_session_live() THEN
    RAISE SQLSTATE 'PT401' USING MESSAGE = 'device_session_revoked';
  END IF;
  caller_session := public.sync_current_session_id();
  proof_digest := private.sync_rebind_proof_digest(p_proof);
  IF caller_session IS NULL OR p_reset_generation IS NULL
     OR p_reset_generation < 0 OR proof_digest IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'sync_rebind_invalid_request';
  END IF;

  -- 2. Lock order of authorize_own_sync_blob_upload.
  PERFORM private.try_sync_owner_admission(ARRAY[caller_id], ARRAY[caller_session]);
  SELECT profile.* INTO stored_profile
  FROM public.user_sync_profiles AS profile
  WHERE profile.id = caller_id
  FOR NO KEY UPDATE NOWAIT;

  -- 3.
  IF stored_profile.id IS NULL THEN
    RETURN pg_catalog.jsonb_build_object('status', 'no_profile');
  END IF;
  IF COALESCE(stored_profile.is_deleted, FALSE)
     OR stored_profile.encryption_salt IS NOT DISTINCT FROM 'DELETED'
     OR EXISTS (SELECT 1 FROM public.sync_encryption_reset_guards AS reset_guard
                WHERE reset_guard.user_id = caller_id) THEN
    RETURN pg_catalog.jsonb_build_object('status', 'reset_pending');
  END IF;
  IF stored_profile.reset_generation IS DISTINCT FROM p_reset_generation THEN
    RETURN pg_catalog.jsonb_build_object('status', 'stale_generation',
      'reset_generation', stored_profile.reset_generation);
  END IF;

  -- 4.
  SELECT binding.* INTO caller_binding
  FROM public.sync_session_reset_generations AS binding
  WHERE binding.session_id = caller_session;
  IF caller_binding.session_id IS NULL
     OR (caller_binding.user_id = caller_id
         AND caller_binding.reset_generation = stored_profile.reset_generation) THEN
    RETURN pg_catalog.jsonb_build_object('status', 'current',
      'reset_generation', stored_profile.reset_generation);
  END IF;

  -- 5.
  IF caller_binding.user_id IS DISTINCT FROM caller_id
     OR caller_binding.reset_generation > stored_profile.reset_generation THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_rebind_denied';
  END IF;

  -- 6.
  SELECT attempt.* INTO attempt_state
  FROM public.sync_rebind_attempts AS attempt
  WHERE attempt.user_id = caller_id
  FOR UPDATE;
  IF attempt_state.locked_until > pg_catalog.now() THEN
    RETURN pg_catalog.jsonb_build_object('status', 'locked', 'remaining', 0,
      'retry_after_s', pg_catalog.ceil(EXTRACT(EPOCH FROM
        attempt_state.locked_until - pg_catalog.now()))::BIGINT);
  END IF;

  -- 7.
  SELECT rebind_floor.floor_generation INTO floor_value
  FROM public.sync_rebind_floors AS rebind_floor
  WHERE rebind_floor.user_id = caller_id;
  IF floor_value IS NOT NULL AND caller_binding.reset_generation < floor_value THEN
    RETURN pg_catalog.jsonb_build_object('status', 'rebind_unavailable',
      'reason', 'erased');
  END IF;

  -- 8.
  SELECT verifier.verifier_hash INTO stored_hash
  FROM public.sync_rebind_verifiers AS verifier
  WHERE verifier.user_id = caller_id
    AND verifier.reset_generation = stored_profile.reset_generation;
  IF stored_hash IS NULL THEN
    RETURN pg_catalog.jsonb_build_object('status', 'rebind_unavailable',
      'reason', 'no_verifier');
  END IF;

  -- 9.
  IF proof_digest = stored_hash THEN
    UPDATE public.sync_session_reset_generations AS binding
    SET reset_generation = stored_profile.reset_generation,
        bound_at = pg_catalog.now()
    WHERE binding.session_id = caller_session
      AND binding.user_id = caller_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_rebind_denied';
    END IF;
    RETURN pg_catalog.jsonb_build_object('status', 'rebound',
      'reset_generation', stored_profile.reset_generation);
  END IF;

  recent := ARRAY(
    SELECT failure.failed_at
    FROM pg_catalog.unnest(COALESCE(attempt_state.failure_times,
      '{}'::TIMESTAMPTZ[])) AS failure(failed_at)
    WHERE failure.failed_at > pg_catalog.now() - INTERVAL '24 hours'
    ORDER BY failure.failed_at
  ) || pg_catalog.now();
  IF pg_catalog.cardinality(recent) >= 10 THEN
    INSERT INTO public.sync_rebind_attempts AS attempt
      (user_id, failure_times, locked_until, updated_at)
    VALUES (caller_id, '{}', pg_catalog.now() + INTERVAL '24 hours',
      pg_catalog.now())
    ON CONFLICT (user_id) DO UPDATE
    SET failure_times = '{}', locked_until = EXCLUDED.locked_until,
        updated_at = EXCLUDED.updated_at;
    RETURN pg_catalog.jsonb_build_object('status', 'locked', 'remaining', 0,
      'retry_after_s', 86400);
  END IF;
  INSERT INTO public.sync_rebind_attempts AS attempt
    (user_id, failure_times, locked_until, updated_at)
  VALUES (caller_id, recent, NULL, pg_catalog.now())
  ON CONFLICT (user_id) DO UPDATE
  SET failure_times = EXCLUDED.failure_times, locked_until = NULL,
      updated_at = EXCLUDED.updated_at;
  RETURN pg_catalog.jsonb_build_object('status', 'wrong_passphrase',
    'remaining', 10 - pg_catalog.cardinality(recent));
END;
$$;

-- H5/C7 and N7. The privacy erase: the same wipe as wipe_own_sync_data_v2,
-- plus the rebind floor and the removal of every H, in one transaction.
-- It is refused on the server while the reset is not supported for the
-- caller (flag off and not a QA account).
CREATE FUNCTION public.erase_own_sync_data(
  p_expected_generation BIGINT,
  p_capability TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  caller_id UUID := auth.uid();
  wiped JSONB;
  erased_generation BIGINT;
BEGIN
  PERFORM private.refuse_sync_rollback_preference();
  IF caller_id IS NULL OR NOT private.is_sync_reset_supported(caller_id) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_reset_unavailable';
  END IF;
  wiped := public.wipe_own_sync_data_v2(p_expected_generation, p_capability);
  erased_generation := (wiped ->> 'reset_generation')::BIGINT;
  IF erased_generation IS NULL THEN
    RAISE EXCEPTION 'Stale sync reset generation';
  END IF;
  INSERT INTO public.sync_rebind_floors AS rebind_floor
    (user_id, floor_generation, raised_at)
  VALUES (caller_id, erased_generation, pg_catalog.now())
  ON CONFLICT (user_id) DO UPDATE
  SET floor_generation = GREATEST(rebind_floor.floor_generation,
        EXCLUDED.floor_generation),
      raised_at = EXCLUDED.raised_at;
  DELETE FROM public.sync_rebind_verifiers AS verifier
  WHERE verifier.user_id = caller_id;
  RETURN wiped;
END;
$$;

-- ACLs as the plan says: {owner=X, authenticated=X}, like 130000:75-76.
REVOKE ALL ON FUNCTION
  public.initialize_own_sync_encryption_v2(TEXT, TEXT, TEXT, TEXT, BIGINT, TEXT),
  public.confirm_own_sync_rebind_verifier(BIGINT, TEXT, TEXT, TEXT, BOOLEAN),
  public.get_own_sync_rebind_parameters(),
  public.rebind_own_sync_session(BIGINT, TEXT),
  public.erase_own_sync_data(BIGINT, TEXT)
  FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION
  public.initialize_own_sync_encryption_v2(TEXT, TEXT, TEXT, TEXT, BIGINT, TEXT),
  public.confirm_own_sync_rebind_verifier(BIGINT, TEXT, TEXT, TEXT, BOOLEAN),
  public.get_own_sync_rebind_parameters(),
  public.rebind_own_sync_session(BIGINT, TEXT),
  public.erase_own_sync_data(BIGINT, TEXT)
  TO authenticated;

-- H6/C8/N6: the deletion allowlist, sweep and residual check name the four
-- new user tables. Bodies are the latest ones (20261103184244 allowlist and
-- residuals, 20261106160000 sweep) with only the inventory extended.
-- Retains 20261103184244_hermes_binding_migrations.sql; extends the user-table allowlist only.
CREATE OR REPLACE FUNCTION public.assert_account_deletion_catalog_allowlist()
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  unknown_table TEXT;
  allowed_tables CONSTANT TEXT[] := ARRAY[
    'profiles', 'user_sync_profiles', 'sync_folders', 'sync_conversations',
    'sync_messages', 'sync_attachments', 'sync_tool_data',
    'sync_agent_memories', 'sync_agent_runs',
    'sync_agent_skills', 'sync_conversation_preferences', 'sync_agent_skill_files', 'sync_tasks', 'sync_workspace_files', 'sync_cost_events',
    'user_subscriptions',
    'user_devices', 'sync_encryption_reset_guards',
    'sync_session_reset_generations', 'sync_session_ciphertext_capabilities',
    'sync_account_ciphertext_epochs', 'revenuecat_webhook_events',
    'ai_content_reports', 'developer_contacts', 'app_logs',
    -- Created by 20260724140000 (cursor v2). It carries user_id and an
    -- auth.users FK, so omitting it makes this assertion raise
    -- `unallowlisted_user_table` and every account deletion fails before it
    -- starts. Listing it here is safe whether or not cursor v2 has deployed:
    -- the assertion only inspects tables that actually exist.
    'user_sync_change_heads',
    'sync_version_increment_ledger',
    'sync_subscription_refresh_allowances', 'user_ssh_authority',
    'hermes_binding_migrations',
    -- S1 (chatapp-td8zd): passphrase rebind state, public with no grants.
    'sync_rebind_verifiers', 'sync_rebind_attempts', 'sync_rebind_floors',
    'sync_reset_qa_users'
  ];
  survivor_tables CONSTANT TEXT[] := ARRAY[
    'account_deletion_receipts', 'account_deletion_tombstones',
    'admin_operation_events',
    'account_deletion_hermes_frozen_authority', 'account_deletion_hermes_v2_proofs',
    -- Minimal service-owned issued-capability evidence survives auth retirement.
    -- Never include these in the private-row purge or live-account residuals:
    -- unknown admitted PUTs must remain owned and repeatedly purged.
    'sync_blob_upload_reservations', 'sync_blob_cleanup_jobs'
  ];
BEGIN
  PERFORM public.require_account_deletion_service_role();
  SELECT column_info.table_name INTO unknown_table
  FROM information_schema.columns AS column_info
  JOIN information_schema.tables AS table_info
    ON table_info.table_schema = column_info.table_schema
   AND table_info.table_name = column_info.table_name
  WHERE column_info.table_schema = 'public'
    AND table_info.table_type = 'BASE TABLE'
    AND column_info.column_name = 'user_id'
    AND NOT (column_info.table_name = ANY(allowed_tables || survivor_tables))
  ORDER BY column_info.table_name
  LIMIT 1;
  IF unknown_table IS NOT NULL THEN
    RAISE EXCEPTION 'unallowlisted_user_table'
      USING ERRCODE = 'P0001', DETAIL = unknown_table;
  END IF;

  SELECT relation.relname INTO unknown_table
  FROM pg_catalog.pg_constraint AS constraint_info
  JOIN pg_catalog.pg_class AS relation
    ON relation.oid = constraint_info.conrelid
  JOIN pg_catalog.pg_namespace AS namespace
    ON namespace.oid = relation.relnamespace
  WHERE constraint_info.contype = 'f'
    AND constraint_info.confrelid = 'auth.users'::pg_catalog.regclass
    AND namespace.nspname = 'public'
    AND NOT (relation.relname = ANY(allowed_tables || survivor_tables))
  ORDER BY relation.relname
  LIMIT 1;
  IF unknown_table IS NOT NULL THEN
    RAISE EXCEPTION 'unallowlisted_auth_user_table'
      USING ERRCODE = 'P0001', DETAIL = unknown_table;
  END IF;
END;
$$;

-- Retains 20261106160000_deletion_conflicts_agent_run_reads.sql; extends the swept inventory only.
CREATE OR REPLACE FUNCTION public.delete_account_relational_data(
  p_operation_id UUID,
  p_lease_token UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  deletion public.account_deletion_receipts%ROWTYPE;
  target_user_id UUID;
  current_table TEXT;
  owner_column TEXT;
  deleted_count BIGINT;
  residual_count BIGINT;
  authority_time TIMESTAMPTZ;
  batch_size CONSTANT INTEGER := 500;
  complete BOOLEAN := TRUE;
  counts JSONB := '{}'::JSONB;
  residuals JSONB := '{}'::JSONB;
BEGIN
  PERFORM public.require_account_deletion_service_role();
  PERFORM public.assert_account_deletion_catalog_allowlist();
  SELECT receipt.* INTO deletion
  FROM public.account_deletion_receipts AS receipt
  WHERE receipt.operation_id = p_operation_id
  FOR UPDATE;
  authority_time := pg_catalog.clock_timestamp();
  IF deletion.operation_id IS NULL
     OR deletion.status NOT IN ('relational', 'verifying')
     OR p_lease_token IS NULL OR deletion.lease_token IS NULL
     OR deletion.lease_token IS DISTINCT FROM p_lease_token
     OR deletion.lease_expires_at IS NULL
     OR deletion.lease_expires_at <= authority_time THEN
    RAISE EXCEPTION 'deletion_lease_lost' USING ERRCODE = 'PT409';
  END IF;
  target_user_id := deletion.user_id;
  PERFORM private.try_sync_owner_admission(ARRAY[target_user_id]);

  FOREACH current_table IN ARRAY ARRAY[
    'sync_attachments', 'sync_tool_data', 'sync_agent_memories',
    'sync_agent_runs',
    'sync_agent_skills', 'sync_conversation_preferences', 'sync_agent_skill_files', 'sync_tasks', 'sync_workspace_files',
    'sync_messages', 'sync_conversations', 'sync_folders', 'sync_cost_events',
    'revenuecat_webhook_events', 'user_subscriptions', 'user_devices',
    'sync_session_reset_generations', 'sync_session_ciphertext_capabilities',
    'sync_encryption_reset_guards', 'sync_account_ciphertext_epochs',
    'ai_content_reports', 'developer_contacts', 'app_logs',
    -- Cursor v2's per-user head. Its auth.users FK is ON DELETE CASCADE, so
    -- the row would eventually go anyway, but the sweep deletes and then
    -- residual-verifies every allowlisted table, and a table it never visits
    -- can never be proven empty. The to_regclass guard below skips it
    -- harmlessly while cursor v2 is still undeployed.
    'user_sync_change_heads', 'sync_version_increment_ledger',
    'sync_subscription_refresh_allowances', 'user_ssh_authority',
    'hermes_binding_migrations',
    'sync_rebind_verifiers', 'sync_rebind_attempts', 'sync_rebind_floors',
    'sync_reset_qa_users',
    'user_sync_profiles', 'profiles'
  ] LOOP
    IF pg_catalog.to_regclass('public.' || current_table) IS NULL THEN
      counts := counts || pg_catalog.jsonb_build_object(current_table, 0);
      residuals := residuals || pg_catalog.jsonb_build_object(current_table, 0);
      CONTINUE;
    END IF;
    owner_column := CASE WHEN current_table IN ('user_sync_profiles', 'profiles')
      THEN 'id' ELSE 'user_id' END;
    IF NOT EXISTS (
      SELECT 1 FROM information_schema.columns AS column_info
      WHERE column_info.table_schema = 'public'
        AND column_info.table_name = current_table
        AND column_info.column_name = owner_column
    ) THEN
      IF current_table = 'app_logs' THEN
        counts := counts || pg_catalog.jsonb_build_object(current_table, 0);
        residuals := residuals || pg_catalog.jsonb_build_object(current_table, 0);
        CONTINUE;
      END IF;
      RAISE EXCEPTION 'deletion_owner_column_missing'
        USING ERRCODE = 'P0001', DETAIL = current_table;
    END IF;
    IF current_table = 'app_logs' THEN
      EXECUTE pg_catalog.format(
        'WITH deletion_batch AS ('
        '  SELECT ctid FROM public.%I WHERE %I = $1::TEXT LIMIT $2'
        '), deleted AS ('
        '  DELETE FROM public.%I AS target USING deletion_batch '
        '  WHERE target.ctid = deletion_batch.ctid RETURNING 1'
        ') SELECT count(*) FROM deleted',
        current_table, owner_column, current_table
      ) INTO deleted_count USING target_user_id, batch_size;
      EXECUTE pg_catalog.format(
        'SELECT count(*) FROM ('
        '  SELECT 1 FROM public.%I WHERE %I = $1::TEXT LIMIT 1'
        ') AS bounded_residual',
        current_table, owner_column
      ) INTO residual_count USING target_user_id;
    ELSE
      EXECUTE pg_catalog.format(
        'WITH deletion_batch AS ('
        '  SELECT ctid FROM public.%I WHERE %I = $1 LIMIT $2'
        '), deleted AS ('
        '  DELETE FROM public.%I AS target USING deletion_batch '
        '  WHERE target.ctid = deletion_batch.ctid RETURNING 1'
        ') SELECT count(*) FROM deleted',
        current_table, owner_column, current_table
      ) INTO deleted_count USING target_user_id, batch_size;
      EXECUTE pg_catalog.format(
        'SELECT count(*) FROM ('
        '  SELECT 1 FROM public.%I WHERE %I = $1 LIMIT 1'
        ') AS bounded_residual',
        current_table, owner_column
      ) INTO residual_count USING target_user_id;
    END IF;
    counts := counts || pg_catalog.jsonb_build_object(current_table, deleted_count);
    residuals := residuals
      || pg_catalog.jsonb_build_object(current_table, residual_count);
    complete := complete AND residual_count = 0;
  END LOOP;
  RETURN pg_catalog.jsonb_build_object(
    'complete', complete,
    'deleted', counts,
    'residuals', residuals
  );
END;
$$;

-- Retains 20261103184244_hermes_binding_migrations.sql; extends the residual inventory only.
CREATE OR REPLACE FUNCTION public.account_deletion_relational_residuals(
  p_operation_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target_user_id UUID;
  current_table TEXT;
  owner_column TEXT;
  residual_count BIGINT;
  counts JSONB := '{}'::JSONB;
BEGIN
  PERFORM public.require_account_deletion_service_role();
  PERFORM public.assert_account_deletion_catalog_allowlist();
  SELECT user_id INTO target_user_id
  FROM public.account_deletion_receipts
  WHERE operation_id = p_operation_id;
  IF target_user_id IS NULL THEN
    RAISE EXCEPTION 'deletion_operation_missing' USING ERRCODE = '22023';
  END IF;
  FOREACH current_table IN ARRAY ARRAY[
    'sync_attachments', 'sync_tool_data', 'sync_agent_memories',
    'sync_agent_runs',
    'sync_agent_skills', 'sync_conversation_preferences', 'sync_agent_skill_files', 'sync_tasks', 'sync_workspace_files',
    'sync_messages', 'sync_conversations', 'sync_folders', 'sync_cost_events',
    'revenuecat_webhook_events', 'user_subscriptions', 'user_devices',
    'sync_session_reset_generations', 'sync_session_ciphertext_capabilities',
    'sync_encryption_reset_guards', 'sync_account_ciphertext_epochs',
    'ai_content_reports', 'developer_contacts', 'app_logs',
    'user_sync_change_heads', 'sync_version_increment_ledger',
    'sync_subscription_refresh_allowances', 'user_ssh_authority',
    'hermes_binding_migrations',
    'sync_rebind_verifiers', 'sync_rebind_attempts', 'sync_rebind_floors',
    'sync_reset_qa_users',
    'user_sync_profiles', 'profiles'
  ] LOOP
    IF pg_catalog.to_regclass('public.' || current_table) IS NULL THEN
      counts := counts || pg_catalog.jsonb_build_object(current_table, 0);
      CONTINUE;
    END IF;
    owner_column := CASE WHEN current_table IN ('user_sync_profiles', 'profiles')
      THEN 'id' ELSE 'user_id' END;
    IF NOT EXISTS (
      SELECT 1 FROM information_schema.columns AS column_info
      WHERE column_info.table_schema = 'public'
        AND column_info.table_name = current_table
        AND column_info.column_name = owner_column
    ) THEN
      IF current_table = 'app_logs' THEN
        counts := counts || pg_catalog.jsonb_build_object(current_table, 0);
        CONTINUE;
      END IF;
      RAISE EXCEPTION 'deletion_owner_column_missing'
        USING ERRCODE = 'P0001', DETAIL = current_table;
    END IF;
    IF current_table = 'app_logs' THEN
      EXECUTE pg_catalog.format(
        'SELECT count(*) FROM ('
        '  SELECT 1 FROM public.%I WHERE %I = $1::TEXT LIMIT 1'
        ') AS bounded_residual',
        current_table, owner_column
      ) INTO residual_count USING target_user_id;
    ELSE
      EXECUTE pg_catalog.format(
        'SELECT count(*) FROM ('
        '  SELECT 1 FROM public.%I WHERE %I = $1 LIMIT 1'
        ') AS bounded_residual',
        current_table, owner_column
      ) INTO residual_count USING target_user_id;
    END IF;
    counts := counts || pg_catalog.jsonb_build_object(current_table, residual_count);
  END LOOP;
  RETURN counts;
END;
$$;

-- The new routines (the trigger functions too) and tables share the
-- initializer's owner. Each named routine must exist exactly once.
DO $$
DECLARE
  expected OID := (SELECT routine.proowner FROM pg_catalog.pg_proc AS routine
    WHERE routine.oid = 'public.initialize_own_sync_encryption(text,text,text,text,bigint)'::pg_catalog.regprocedure);
BEGIN
  IF (
    SELECT pg_catalog.count(*) <> 11 OR pg_catalog.bool_or(routine.proowner <> expected)
    FROM pg_catalog.pg_proc AS routine
    JOIN pg_catalog.pg_namespace AS namespace ON namespace.oid = routine.pronamespace
    WHERE (namespace.nspname, routine.proname) IN (
      ('public', 'initialize_own_sync_encryption_v2'),
      ('public', 'confirm_own_sync_rebind_verifier'),
      ('public', 'get_own_sync_rebind_parameters'),
      ('public', 'rebind_own_sync_session'),
      ('public', 'erase_own_sync_data'),
      ('private', 'is_sync_reset_supported'),
      ('private', 'sync_rebind_proof_digest'),
      ('private', 'sync_rebind_decode_hash'),
      ('private', 'refuse_sync_rollback_preference'),
      ('private', 'audit_sync_reset_rollout_flip'),
      ('private', 'reject_sync_reset_rollout_change'))
  ) OR EXISTS (
    SELECT 1 FROM pg_catalog.pg_class AS relation
    JOIN pg_catalog.pg_namespace AS namespace ON namespace.oid = relation.relnamespace
    WHERE namespace.nspname = 'public'
      AND relation.relname IN ('sync_rebind_verifiers', 'sync_rebind_attempts',
        'sync_rebind_floors', 'sync_reset_qa_users',
        'sync_reset_rollout_config', 'sync_reset_rollout_audit')
      AND relation.relowner <> expected
  ) THEN
    RAISE EXCEPTION 'S1 must be applied by the owner of initialize_own_sync_encryption';
  END IF;
END $$;

NOTIFY pgrst, 'reload schema';
COMMIT;
