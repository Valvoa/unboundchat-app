-- SPDX-License-Identifier: MIT
-- A successful delete settles only after an expired upload capability plus one day. Keep the
-- claimed reservation as the permanent key-reuse/publication tombstone.
BEGIN;
SET LOCAL lock_timeout = '5s';

CREATE OR REPLACE FUNCTION public.record_sync_blob_cleanup_attempt(p_user_id UUID,p_storage_key TEXT,p_lease UUID,p_succeeded BOOLEAN)
RETURNS BOOLEAN LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_worker_denied';
  END IF;
  IF p_succeeded THEN
    -- claim_sync_blob_cleanup_jobs sets lease_until=now()+2 minutes. Its
    -- transaction start is a conservative lower bound on the later S3 delete,
    -- including leases already issued before this migration was applied. Wait an
    -- extra day for an in-flight PUT that started before its signature expired.
    DELETE FROM public.sync_blob_cleanup_jobs AS jobs
    USING public.sync_blob_upload_reservations AS reservations
    WHERE jobs.user_id=p_user_id AND jobs.storage_key=p_storage_key
      AND jobs.lease=p_lease AND jobs.lease_until>=now()
      AND reservations.user_id=jobs.user_id
      AND reservations.storage_key=jobs.storage_key
      AND reservations.claimed_at IS NOT NULL
      AND jobs.lease_until-INTERVAL '2 minutes'
          > GREATEST(reservations.put_horizon,reservations.signed_until) + INTERVAL '1 day';
    IF FOUND THEN RETURN TRUE; END IF;
  END IF;
  UPDATE public.sync_blob_cleanup_jobs SET lease=NULL,lease_until=NULL,last_attempt=now(),
    attempt_count=attempt_count+1,next_attempt=now()+INTERVAL '15 minutes',
    last_error=CASE WHEN p_succeeded THEN NULL ELSE 'storage_delete_failed' END
  WHERE user_id=p_user_id AND storage_key=p_storage_key AND lease=p_lease AND lease_until>=now();
  RETURN FOUND;
END $$;
REVOKE ALL ON FUNCTION public.record_sync_blob_cleanup_attempt(UUID,TEXT,UUID,BOOLEAN)
FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.record_sync_blob_cleanup_attempt(UUID,TEXT,UUID,BOOLEAN) TO service_role;

-- The old recorder accepted only live two-minute leases. Subtract the whole
-- lease from its receipt time so a delete near expiry cannot settle too early.
-- The extra day allows an in-flight PUT started before signature expiry to finish.
-- Indexed live-pointer checks also preserve any inconsistent historical rows.
DELETE FROM public.sync_blob_cleanup_jobs AS jobs
USING public.sync_blob_upload_reservations AS reservations
WHERE reservations.user_id=jobs.user_id
  AND reservations.storage_key=jobs.storage_key
  AND reservations.claimed_at IS NOT NULL
  AND jobs.last_error IS NULL
  AND jobs.attempt_count>0
  AND jobs.last_attempt-INTERVAL '2 minutes'
      > GREATEST(reservations.put_horizon,reservations.signed_until) + INTERVAL '1 day'
  AND NOT EXISTS (
    SELECT 1 FROM public.sync_attachments
    WHERE user_id=jobs.user_id AND storage_path=jobs.storage_key AND NOT is_deleted
  )
  AND NOT EXISTS (
    SELECT 1 FROM public.sync_workspace_files
    WHERE user_id=jobs.user_id AND blob_path=jobs.storage_key AND NOT is_deleted
  );

COMMIT;
