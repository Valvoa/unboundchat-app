-- SPDX-License-Identifier: MIT
-- Finalize attachment blob deletion through a narrow server-owned path.
--
-- Blob deletion is allowed independently of subscription write access. The
-- ordinary sync_attachments UPDATE policy is therefore the wrong authority
-- boundary for clearing the storage pointer after both object stores confirm
-- deletion. This RPC preserves ciphertext and logical revision while binding
-- every update to the authenticated owner and the exact tombstoned row state
-- observed before deletion.

CREATE OR REPLACE FUNCTION public.finalize_own_attachment_blob_deletions(
  p_items JSONB
)
RETURNS INTEGER
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_user_id UUID := auth.uid();
  requested_count INTEGER;
  parsed_count INTEGER;
  unique_count INTEGER;
  finalized_count INTEGER;
BEGIN
  IF current_user_id IS NULL
     OR p_items IS NULL
     OR pg_catalog.jsonb_typeof(p_items) <> 'array' THEN
    RAISE EXCEPTION USING
      ERRCODE = '22023', MESSAGE = 'ATTACHMENT_BLOB_FINALIZE_INVALID';
  END IF;

  requested_count := pg_catalog.jsonb_array_length(p_items);
  IF requested_count < 1 OR requested_count > 500 THEN
    RAISE EXCEPTION USING
      ERRCODE = '22023', MESSAGE = 'ATTACHMENT_BLOB_FINALIZE_INVALID';
  END IF;

  SELECT
    pg_catalog.count(*),
    pg_catalog.count(DISTINCT item.sync_id)
  INTO parsed_count, unique_count
  FROM pg_catalog.jsonb_to_recordset(p_items)
    AS item(sync_id TEXT, revision INTEGER, storage_path TEXT)
  WHERE NULLIF(pg_catalog.btrim(item.sync_id), '') IS NOT NULL
    AND item.revision >= 1
    AND NULLIF(pg_catalog.btrim(item.storage_path), '') IS NOT NULL
    AND item.storage_path LIKE current_user_id::TEXT || '/%';

  IF parsed_count <> requested_count OR unique_count <> requested_count THEN
    RAISE EXCEPTION USING
      ERRCODE = '22023', MESSAGE = 'ATTACHMENT_BLOB_FINALIZE_INVALID';
  END IF;

  IF NOT public.is_sync_profile_active(current_user_id)
     OR NOT public.is_sync_write_format_compatible(current_user_id) THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501', MESSAGE = 'ATTACHMENT_BLOB_FINALIZE_DENIED';
  END IF;

  -- The existing mutable-row trigger recognizes this server-owned mode and
  -- keeps ciphertext, revision, base revision, and timestamps unchanged.
  PERFORM pg_catalog.set_config(
    'unboundchat.sync_ciphertext_rewrap', 'true', TRUE
  );

  WITH requested AS (
    SELECT item.sync_id, item.revision, item.storage_path
    FROM pg_catalog.jsonb_to_recordset(p_items)
      AS item(sync_id TEXT, revision INTEGER, storage_path TEXT)
  )
  UPDATE public.sync_attachments AS attachment
  SET storage_path = NULL
  FROM requested
  WHERE attachment.user_id = current_user_id
    AND attachment.sync_id = requested.sync_id
    AND attachment.revision = requested.revision
    AND attachment.storage_path = requested.storage_path
    AND attachment.is_deleted = TRUE;

  GET DIAGNOSTICS finalized_count = ROW_COUNT;
  PERFORM pg_catalog.set_config(
    'unboundchat.sync_ciphertext_rewrap', '', TRUE
  );
  RETURN finalized_count;
END;
$$;

REVOKE ALL ON FUNCTION public.finalize_own_attachment_blob_deletions(JSONB)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION
  public.finalize_own_attachment_blob_deletions(JSONB)
  TO authenticated;
