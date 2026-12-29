-- SPDX-License-Identifier: MIT
-- Roll out this migration first, then the compatible edge function, then a
-- separately reviewed client: send generation, PUT the returned physical key,
-- finalize, and commit that key. An issued upload URL is valid
-- until its time runs out. Finalize is not
-- an atomic S3/SQL commit; this trigger is the last check at the metadata write.
-- Removing enforcement after client activation is not a safe rollback.
-- Upload authorization locks session bindings before the profile row, matching
-- the wipe RPC's binding writes then profile update. Both locks use NOWAIT:
-- legacy direct profile tombstones start with the profile already locked.

BEGIN;

-- NULL means an ordinary legacy reference, not generation zero. Any occurrence
-- of the reserved path segment must parse completely or fail closed.
CREATE FUNCTION public.sync_blob_path_generation(p_path TEXT, p_user_id UUID)
RETURNS BIGINT
LANGUAGE plpgsql
IMMUTABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  parts TEXT[];
  generation_text TEXT;
BEGIN
  IF p_path IS NULL THEN RETURN NULL; END IF;
  parts := pg_catalog.string_to_array(p_path, '/');
  IF NOT ('.sync-generation' = ANY(parts)) THEN RETURN NULL; END IF;
  IF p_user_id IS NULL
     OR pg_catalog.length(p_path) > 1024
     OR pg_catalog.array_length(parts, 1) < 5
     OR parts[1] <> p_user_id::TEXT
     OR parts[2] <> '.sync-generation'
     OR parts[3] !~ '^(0|[1-9][0-9]*)$'
     OR parts[4] !~ '^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
     OR p_path ~ '[[:cntrl:][:space:]%]'
     OR pg_catalog.strpos(p_path, pg_catalog.chr(92)) > 0
     OR pg_catalog.strpos(p_path, '..') > 0
     OR '' = ANY(parts) OR '.' = ANY(parts)
     OR '.sync-generation' = ANY(parts[5:pg_catalog.array_length(parts, 1)]) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'invalid_upload_reference';
  END IF;
  generation_text := parts[3];
  IF pg_catalog.length(generation_text) > 19 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'invalid_reset_generation';
  END IF;
  IF generation_text::NUMERIC > 9223372036854775807 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'invalid_reset_generation';
  END IF;
  RETURN generation_text::BIGINT;
END;
$$;
REVOKE ALL ON FUNCTION public.sync_blob_path_generation(TEXT, UUID)
  FROM PUBLIC, anon, authenticated;

CREATE FUNCTION public.authorize_own_sync_blob_upload(p_reset_generation BIGINT)
RETURNS TEXT
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_user_id UUID := auth.uid();
  current_generation BIGINT;
BEGIN
  -- Lock order: session bindings, then profile row; never wait for either.
  -- See 20260719210000_sync_encryption_identity_guards.sql:880 (binding
  -- INSERT) and :912 (profile UPDATE). Direct tombstones already hold the
  -- profile before their :542 binding INSERT, so NOWAIT is essential too.
  IF current_user_id IS NULL OR p_reset_generation IS NULL
     OR p_reset_generation < 0 THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_write_denied';
  END IF;

  -- The session gate can INSERT a missing binding. A row lock cannot protect
  -- an absent row or its unique-index conflict. Reserve the table's writer
  -- lock before the profile so that later gate INSERTs cannot wait on another
  -- transaction's binding. SHARE ROW EXCLUSIVE prevents concurrent writer
  -- lock upgrades; NOWAIT reports 55P03 (busy, retry) with no partial success.
  -- This briefly serializes protected authorizations across accounts, through
  -- the enclosing transaction; no storage/network work runs inside this RPC.
  LOCK TABLE public.sync_session_reset_generations
    IN SHARE ROW EXCLUSIVE MODE NOWAIT;

  -- RPC wipe locks attachment tables before the profile. The released direct
  -- profile tombstone already holds the profile before locking those tables.
  -- Attachment writers hold their table/row first, so NEVER wait for this row:
  -- NOWAIT (55P03) fails closed and lets the caller retry a busy profile instead
  -- of adding a profile/table or profile/ciphertext lock-order cycle.
  -- NO KEY UPDATE also avoids FK key-share conflicts and lock upgrades later
  -- in the transaction. This lock is held until the attachment commit.
  SELECT profile.reset_generation INTO current_generation
  FROM public.user_sync_profiles AS profile
  WHERE profile.id = current_user_id
  FOR NO KEY UPDATE NOWAIT;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_write_denied';
  END IF;
  -- Compare first so an old session also gets the stable reset-conflict code.
  -- This reveals only whether the caller's own supplied generation is stale;
  -- every success still requires all existing write gates below.
  IF current_generation <> p_reset_generation THEN
    RAISE EXCEPTION USING ERRCODE = 'PT409', MESSAGE = 'stale_reset_generation';
  END IF;
  IF NOT public.can_user_sync(current_user_id) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_write_denied';
  END IF;
  IF NOT public.is_sync_profile_active(current_user_id)
     OR public.is_own_sync_encryption_reset_pending() THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_write_denied';
  END IF;
  -- TEXT preserves all BIGINT digits over PostgREST/JavaScript.
  RETURN current_generation::TEXT;
END;
$$;
REVOKE ALL ON FUNCTION public.authorize_own_sync_blob_upload(BIGINT)
  FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.authorize_own_sync_blob_upload(BIGINT)
  TO authenticated;

CREATE FUNCTION public.enforce_sync_blob_upload_generation()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  path_generation BIGINT;
BEGIN
  IF NEW.storage_path IS NULL THEN RETURN NEW; END IF;
  IF TG_OP = 'UPDATE'
     AND NEW.storage_path IS NOT DISTINCT FROM OLD.storage_path
     AND NEW.user_id IS NOT DISTINCT FROM OLD.user_id THEN
    RETURN NEW;
  END IF;
  path_generation := public.sync_blob_path_generation(NEW.storage_path, NEW.user_id);
  IF path_generation IS NULL THEN RETURN NEW; END IF;
  IF auth.uid() IS NULL OR auth.uid() IS DISTINCT FROM NEW.user_id THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_write_denied';
  END IF;
  PERFORM public.authorize_own_sync_blob_upload(path_generation);
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.enforce_sync_blob_upload_generation()
  FROM PUBLIC, anon, authenticated;

-- BEFORE ROW guards run alphabetically. This runs before ciphertext, deletion,
-- parent admission and revision row guards; none of those guards is replaced.
-- It also runs for storage_path writes made by the ciphertext-upgrade RPCs.
CREATE TRIGGER enforce_sync_blob_upload_generation
  BEFORE INSERT OR UPDATE OF storage_path, user_id ON public.sync_attachments
  FOR EACH ROW EXECUTE FUNCTION public.enforce_sync_blob_upload_generation();

COMMIT;
