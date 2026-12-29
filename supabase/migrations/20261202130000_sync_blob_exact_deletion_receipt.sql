-- SPDX-License-Identifier: MIT
-- Exact S3 cleanup evidence under the existing owner and session admission.
-- A fence authorizes one S3 delete. The worker's durable settlement proves
-- the late-delete criterion. Neither establishes legacy Storage erasure.
BEGIN;

CREATE FUNCTION public.claim_own_sync_blob_deletion_exact(
  p_storage_key TEXT,
  p_expected_generation BIGINT
)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  owner_id UUID := auth.uid();
  profile_generation BIGINT;
  path_generation BIGINT;
  reservation public.sync_blob_upload_reservations%ROWTYPE;
  has_job BOOLEAN;
  is_live BOOLEAN;
  claim JSONB;
  receipt_state TEXT;
  pending_count INTEGER := 0;
  key_bytes BYTEA;
  key_hex TEXT;
  -- Match JavaScript trim whitespace by its UTF-8 bytes, including in the
  -- SQL_ASCII migration fixture. Anchor only at whole-byte boundaries.
  whitespace_bytes CONSTANT TEXT :=
    '(0[9a-d]|20|c2a0|e19a80|e2808[0-9a]|e280a[89f]|e2819f|e38080|efbbbf)';
BEGIN
  IF owner_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_blob_cleanup_denied';
  END IF;
  IF p_expected_generation IS NULL OR p_expected_generation < 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'invalid_reset_generation';
  END IF;
  key_bytes := pg_catalog.convert_to(p_storage_key, 'UTF8');
  IF key_bytes IS NULL OR pg_catalog.octet_length(key_bytes) NOT BETWEEN 1 AND 1024 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'sync_blob_key_invalid';
  END IF;
  key_hex := pg_catalog.encode(key_bytes, 'hex');
  IF pg_catalog.strpos(p_storage_key, '..') > 0
     OR (key_hex COLLATE pg_catalog."C")
        ~ ('^' || whitespace_bytes || '|^(..)*' || whitespace_bytes || '$') THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'sync_blob_key_invalid';
  END IF;
  IF NOT pg_catalog.starts_with(p_storage_key COLLATE pg_catalog."C", owner_id::TEXT || '/') THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_blob_cleanup_denied';
  END IF;
  path_generation := public.sync_blob_path_generation(p_storage_key, owner_id);

  PERFORM private.try_sync_owner_admission(ARRAY[owner_id]);
  SELECT profile.reset_generation INTO profile_generation
  FROM public.user_sync_profiles AS profile
  WHERE profile.id = owner_id
  FOR NO KEY UPDATE NOWAIT;
  IF profile_generation IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_blob_cleanup_denied';
  END IF;
  IF profile_generation <> p_expected_generation
     OR (path_generation IS NOT NULL AND path_generation <> p_expected_generation) THEN
    RAISE EXCEPTION USING ERRCODE = 'PT409', MESSAGE = 'stale_reset_generation';
  END IF;

  -- The session function acquires the session admission lock and can bind an
  -- absent session in this transaction. Every refusal rolls that write back.
  IF public.is_sync_read_format_compatible(owner_id) IS NOT TRUE THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_blob_cleanup_denied';
  END IF;
  IF public.is_current_sync_session_generation(owner_id) IS NOT TRUE
     OR public.is_sync_write_format_compatible(owner_id) IS NOT TRUE THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sync_blob_cleanup_denied';
  END IF;

  SELECT r.* INTO reservation
  FROM public.sync_blob_upload_reservations AS r
  WHERE r.user_id = owner_id AND r.storage_key = p_storage_key
    AND r.storage_key COLLATE pg_catalog."C" = p_storage_key;
  IF FOUND THEN
    IF path_generation IS NOT NULL
       AND reservation.reset_generation IS DISTINCT FROM path_generation THEN
      RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'sync_blob_cleanup_evidence_inconsistent';
    END IF;
    IF reservation.reset_generation IS NOT NULL
       AND reservation.reset_generation <> p_expected_generation THEN
      RAISE EXCEPTION USING ERRCODE = 'PT409', MESSAGE = 'stale_reset_generation';
    END IF;
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM public.sync_blob_cleanup_jobs AS j
    WHERE j.user_id = owner_id AND j.storage_key = p_storage_key
      AND j.storage_key COLLATE pg_catalog."C" = p_storage_key
  ) INTO has_job;
  -- The maintenance reconciliation owns historical gaps. The inherited claim
  -- can recreate a job, so detect a missing job before it could mask the gap.
  IF (reservation.claimed_at IS NOT NULL AND (reservation.settled_at IS NULL) <> has_job)
     OR (has_job AND reservation.storage_key IS NULL) THEN
    RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'sync_blob_cleanup_evidence_inconsistent';
  END IF;

  claim := public.claim_own_sync_blob_deletion(ARRAY[p_storage_key]);
  SELECT EXISTS (
    SELECT 1 FROM public.sync_attachments AS a
    WHERE a.user_id = owner_id AND NOT a.is_deleted AND a.storage_path = p_storage_key
      AND a.storage_path COLLATE pg_catalog."C" = p_storage_key
  ) OR EXISTS (
    SELECT 1 FROM public.sync_workspace_files AS w
    WHERE w.user_id = owner_id AND NOT w.is_deleted AND w.blob_path = p_storage_key
      AND w.blob_path COLLATE pg_catalog."C" = p_storage_key
  ) INTO is_live;

  IF NOT is_live
     AND claim = pg_catalog.jsonb_build_object('keys', ARRAY[p_storage_key], 'pending', 1)
     AND EXISTS (
       SELECT 1 FROM public.sync_blob_upload_reservations AS r
       JOIN public.sync_blob_cleanup_jobs AS j USING (user_id, storage_key)
       WHERE r.user_id = owner_id AND r.storage_key = p_storage_key
         AND r.storage_key COLLATE pg_catalog."C" = p_storage_key
         AND j.storage_key COLLATE pg_catalog."C" = p_storage_key
         AND r.claimed_at IS NOT NULL AND r.settled_at IS NULL
         AND (r.reset_generation = p_expected_generation
              OR (r.reset_generation IS NULL AND path_generation IS NULL))
     ) THEN
    -- DeleteObjects requires XML 1.0 text. Raising here rolls back the
    -- singleton claim and its job. Historical read-only states need no XML.
    IF (key_hex COLLATE pg_catalog."C") ~ '^(..)*(0[0-8bcef]|1[0-9a-f]|efbfb[ef])' THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'sync_blob_key_invalid';
    END IF;
    receipt_state := 'fenced';
    pending_count := 1;
  ELSIF NOT is_live AND reservation.claimed_at IS NULL AND reservation.settled_at IS NULL
        AND reservation.put_horizon > pg_catalog.now()
        AND claim = '{"keys":[],"pending":1}'::JSONB THEN
    receipt_state := 'deferred';
    pending_count := 1;
  ELSIF claim = '{"keys":[],"pending":0}'::JSONB THEN
    IF is_live AND reservation.claimed_at IS NULL AND reservation.settled_at IS NULL THEN
      receipt_state := 'live';
    ELSIF NOT is_live AND reservation.claimed_at IS NOT NULL AND reservation.settled_at IS NOT NULL THEN
      receipt_state := 'settled';
    END IF;
  END IF;

  IF receipt_state IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'sync_blob_cleanup_evidence_inconsistent';
  END IF;
  -- Edge confirms the fenced singleton delete before returning its receipt.
  RETURN pg_catalog.jsonb_build_object(
    'key', p_storage_key,
    'resetGeneration', profile_generation::TEXT,
    'store', 's3',
    'state', receipt_state,
    'deleteRequired', receipt_state = 'fenced',
    'pending', pending_count
  );
END;
$$;

REVOKE ALL ON FUNCTION public.claim_own_sync_blob_deletion_exact(TEXT, BIGINT)
  FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.claim_own_sync_blob_deletion_exact(TEXT, BIGINT)
  TO authenticated;

NOTIFY pgrst, 'reload schema';
COMMIT;
