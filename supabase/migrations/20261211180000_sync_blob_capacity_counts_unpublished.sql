-- SPDX-License-Identifier: MIT
-- Cleanup capacity bounds outstanding cleanup obligations, not kept files. A
-- reservation whose key a live attachment or workspace file still references
-- is never settled while that reference lives, so it no longer counts toward
-- the 4,096 cap. Threshold and error are unchanged. The count runs only for a
-- key without a reservation (the only case the cap admits or refuses), at most
-- once per call, and stops at the threshold.
BEGIN;
SET LOCAL lock_timeout = '5s';

CREATE OR REPLACE FUNCTION public.reserve_own_sync_blob_upload(
  p_storage_key TEXT, p_logical_key TEXT, p_reset_generation BIGINT DEFAULT NULL
) RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE owner UUID := auth.uid(); generation BIGINT; parsed BIGINT; debt BIGINT;
BEGIN
  IF owner IS NULL OR p_storage_key IS NULL OR p_logical_key IS NULL
     OR length(p_storage_key) > 1024 OR length(p_logical_key) > 1024
     OR NOT starts_with(p_storage_key, owner::TEXT || '/')
     OR NOT starts_with(p_logical_key, owner::TEXT || '/')
     OR p_storage_key LIKE '%..%' OR p_logical_key LIKE '%..%' THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='sync_blob_owner_invalid';
  END IF;
  SELECT reset_generation INTO generation FROM public.user_sync_profiles WHERE id=owner;
  IF p_reset_generation IS NOT NULL THEN generation := p_reset_generation; END IF;
  PERFORM public.authorize_own_sync_blob_upload(generation);
  parsed := public.sync_blob_path_generation(p_storage_key, owner);
  IF parsed IS DISTINCT FROM p_reset_generation THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='sync_blob_generation_invalid';
  END IF;
  IF EXISTS (SELECT 1 FROM public.sync_blob_upload_reservations
             WHERE user_id=owner AND storage_key=p_storage_key AND claimed_at IS NOT NULL) THEN
    RAISE EXCEPTION USING ERRCODE='PT409', MESSAGE='sync_blob_key_retired';
  END IF;
  IF parsed IS NOT NULL AND EXISTS (SELECT 1 FROM public.sync_blob_upload_reservations
             WHERE user_id=owner AND storage_key=p_storage_key) THEN
    RAISE EXCEPTION USING ERRCODE='PT409', MESSAGE='sync_blob_key_reused';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.sync_blob_upload_reservations
                 WHERE user_id=owner AND storage_key=p_storage_key) THEN
    SELECT count(*) INTO debt FROM (
      SELECT 1 FROM public.sync_blob_upload_reservations AS r
      WHERE r.user_id=owner AND r.settled_at IS NULL
        AND NOT EXISTS(SELECT 1 FROM public.sync_attachments AS a
          WHERE a.user_id=owner AND a.storage_path=r.storage_key AND NOT a.is_deleted)
        AND NOT EXISTS(SELECT 1 FROM public.sync_workspace_files AS w
          WHERE w.user_id=owner AND w.blob_path=r.storage_key AND NOT w.is_deleted)
      LIMIT 4096
    ) AS obligations;
    IF debt >= 4096 THEN
      RAISE EXCEPTION USING ERRCODE='PT429', MESSAGE='sync_blob_cleanup_capacity';
    END IF;
  END IF;
  INSERT INTO public.sync_blob_upload_reservations
  (user_id,storage_key,logical_key,reset_generation,signed_until,put_horizon)
  VALUES(owner,p_storage_key,p_logical_key,generation,now()+INTERVAL '60 seconds',now()+INTERVAL '15 minutes')
  ON CONFLICT(user_id,storage_key) DO UPDATE
    SET signed_until=EXCLUDED.signed_until, put_horizon=EXCLUDED.put_horizon;
  -- Every issued capability has a discovery owner, including losing uploads
  -- and crashes before metadata publication. The worker rechecks references
  -- under the same profile lock before converting discovery into a claim.
  INSERT INTO public.sync_blob_cleanup_jobs(user_id,storage_key,next_attempt)
  VALUES(owner,p_storage_key,now()+INTERVAL '15 minutes') ON CONFLICT DO NOTHING;
  RETURN jsonb_build_object('storageKey',p_storage_key,'resetGeneration',generation::TEXT);
END $$;

CREATE OR REPLACE FUNCTION public.claim_own_sync_blob_deletion(p_keys TEXT[])
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE owner UUID:=auth.uid(); generation BIGINT; key TEXT; accepted TEXT[]:='{}'; pending INT:=0; debt BIGINT;
BEGIN
  IF owner IS NULL OR p_keys IS NULL OR cardinality(p_keys)>1000 THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_cleanup_denied';
  END IF;
  PERFORM private.try_sync_owner_admission(ARRAY[owner]);
  -- Metadata writers obtain this same lock with NOWAIT before consulting the
  -- ledger. They either commit first (and are protected below), or see our
  -- permanent claim and cannot publish the key after selection.
  SELECT reset_generation INTO generation FROM public.user_sync_profiles WHERE id=owner FOR NO KEY UPDATE NOWAIT;
  IF NOT public.is_sync_read_format_compatible(owner)
     OR NOT public.is_current_sync_session_generation(owner)
     OR NOT public.is_sync_write_format_compatible(owner) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_cleanup_denied';
  END IF;
  FOR key IN SELECT DISTINCT unnest(p_keys) LOOP
    IF key IS NULL OR length(key)>1024 OR NOT starts_with(key,owner::TEXT||'/') OR key LIKE '%..%' THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='sync_blob_key_invalid';
    END IF;
    IF EXISTS(SELECT 1 FROM public.sync_attachments WHERE user_id=owner AND storage_path=key AND NOT is_deleted)
       OR EXISTS(SELECT 1 FROM public.sync_workspace_files WHERE user_id=owner AND blob_path=key AND NOT is_deleted) THEN
      -- The known current object is not a requested cleanup obligation.
      CONTINUE;
    END IF;
    IF EXISTS(SELECT 1 FROM public.sync_blob_upload_reservations WHERE user_id=owner AND storage_key=key
                 AND claimed_at IS NULL AND put_horizon>now()) THEN
      pending:=pending+1; CONTINUE;
    END IF;
    IF EXISTS(SELECT 1 FROM public.sync_blob_upload_reservations
              WHERE user_id=owner AND storage_key=key AND settled_at IS NOT NULL) THEN
      CONTINUE;
    END IF;
    IF NOT EXISTS(SELECT 1 FROM public.sync_blob_upload_reservations WHERE user_id=owner AND storage_key=key) THEN
      -- The profile lock keeps references fixed, so one count plus the new
      -- unreferenced keys inserted below stays exact for this call.
      IF debt IS NULL THEN
        SELECT count(*) INTO debt FROM (
          SELECT 1 FROM public.sync_blob_upload_reservations AS r
          WHERE r.user_id=owner AND r.settled_at IS NULL
            AND NOT EXISTS(SELECT 1 FROM public.sync_attachments AS a
              WHERE a.user_id=owner AND a.storage_path=r.storage_key AND NOT a.is_deleted)
            AND NOT EXISTS(SELECT 1 FROM public.sync_workspace_files AS w
              WHERE w.user_id=owner AND w.blob_path=r.storage_key AND NOT w.is_deleted)
          LIMIT 4096
        ) AS obligations;
      END IF;
      IF debt>=4096 THEN
        RAISE EXCEPTION USING ERRCODE='PT429',MESSAGE='sync_blob_cleanup_capacity';
      END IF;
      debt:=debt+1;
    END IF;
    INSERT INTO public.sync_blob_upload_reservations
    (user_id,storage_key,logical_key,reset_generation,signed_until,put_horizon,claimed_at)
    VALUES(owner,key,key,public.sync_blob_path_generation(key,owner),now(),now(),now())
    ON CONFLICT(user_id,storage_key) DO UPDATE SET claimed_at=COALESCE(sync_blob_upload_reservations.claimed_at,now());
    INSERT INTO public.sync_blob_cleanup_jobs(user_id,storage_key) VALUES(owner,key) ON CONFLICT DO NOTHING;
    accepted:=array_append(accepted,key);
  END LOOP;
  -- Only a proven late delete settles debt; retired keys cannot be revived.
  RETURN jsonb_build_object('keys',to_jsonb(accepted),'pending',pending+cardinality(accepted));
END $$;

CREATE OR REPLACE FUNCTION public.claim_own_retired_sync_blob_cleanup(
  p_reset_generation BIGINT, p_capability TEXT, p_keys TEXT[] DEFAULT '{}'
) RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' SET lock_timeout='100ms' AS $$
DECLARE owner_id UUID:=auth.uid(); secret BYTEA; pending_guard public.sync_encryption_reset_guards%ROWTYPE;
  profile public.user_sync_profiles%ROWTYPE; key TEXT; parsed BIGINT;
  accepted TEXT[]:='{}'; legacy TEXT[]:='{}'; candidates TEXT[]; debt INT; receipts JSONB:='[]'; receipt UUID;
  outstanding INT; was_settled BOOLEAN;
BEGIN
  PERFORM private.require_no_sync_reset_deletion(owner_id);
  PERFORM private.require_sync_reset_build();
  IF owner_id IS NULL OR p_capability IS NULL OR length(p_capability)>128
     OR p_keys IS NULL OR cardinality(p_keys)>1000 THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_cleanup_denied';
  END IF;
  BEGIN secret:=pg_catalog.decode(p_capability,'base64');
  EXCEPTION WHEN invalid_parameter_value THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_cleanup_denied';
  END;
  PERFORM private.try_sync_owner_admission(ARRAY[owner_id]);
  PERFORM private.require_no_sync_reset_deletion(owner_id);
  SELECT * INTO pending_guard FROM public.sync_encryption_reset_guards WHERE user_id=owner_id FOR UPDATE;
  SELECT * INTO profile FROM public.user_sync_profiles WHERE id=owner_id FOR NO KEY UPDATE NOWAIT;
  IF octet_length(secret)<>32 OR pending_guard.user_id IS NULL OR profile.id IS NULL
     OR profile.is_deleted IS DISTINCT FROM TRUE OR profile.encryption_salt IS DISTINCT FROM 'DELETED'
     OR pending_guard.reset_generation IS DISTINCT FROM p_reset_generation
     OR profile.reset_generation IS DISTINCT FROM p_reset_generation
     OR pending_guard.nonce_hash IS DISTINCT FROM extensions.digest(secret,'sha256') THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_cleanup_denied';
  END IF;
  -- SQL inventories legacy Storage, including nested directories, under the
  -- same fence. The Edge uses the service-role Storage API to remove bytes;
  -- deleting storage.objects directly would leak the backing objects.
  SELECT COALESCE(array_agg(name ORDER BY name),'{}') INTO legacy FROM (
    SELECT name FROM storage.objects WHERE bucket_id='sync-attachments'
      AND starts_with(name,owner_id::TEXT||'/') ORDER BY name LIMIT 1000
  ) inventory;
  SELECT COALESCE(array_agg(storage_key ORDER BY storage_key),'{}') INTO candidates FROM (
    SELECT storage_key FROM public.sync_blob_upload_reservations WHERE user_id=owner_id
      AND settled_at IS NULL AND (reset_generation IS NULL OR reset_generation<p_reset_generation)
      ORDER BY storage_key LIMIT 1000
  ) obligations;
  FOR key IN SELECT item FROM unnest(candidates||legacy||p_keys) WITH ORDINALITY AS inventory(item,position)
    GROUP BY item ORDER BY min(position) LIMIT 1000 LOOP
    parsed:=public.sync_blob_path_generation(key,owner_id);
    IF key IS NULL OR length(key)>1024 OR NOT starts_with(key,owner_id::TEXT||'/')
       OR key LIKE '%..%' OR (parsed IS NOT NULL AND parsed>=p_reset_generation)
       OR EXISTS(SELECT 1 FROM public.sync_blob_upload_reservations
          WHERE user_id=owner_id AND storage_key=key AND reset_generation>=p_reset_generation)
       OR EXISTS(SELECT 1 FROM public.sync_attachments WHERE user_id=owner_id AND storage_path=key AND NOT is_deleted)
       OR EXISTS(SELECT 1 FROM public.sync_workspace_files WHERE user_id=owner_id AND blob_path=key AND NOT is_deleted) THEN
      RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_cleanup_denied';
    END IF;
    -- Never supersede an in-flight delete. Its receipt alone owns this lease;
    -- replacing it could let a second delete settle while the first is active.
    IF EXISTS(SELECT 1 FROM public.sync_blob_cleanup_jobs WHERE user_id=owner_id
        AND storage_key=key AND lease_until>now()) THEN
      CONTINUE;
    END IF;
    -- The profile lock keeps references fixed, so one count plus the
    -- unreferenced keys this loop adds or reopens stays exact for this call.
    SELECT settled_at IS NOT NULL INTO was_settled FROM public.sync_blob_upload_reservations
      WHERE user_id=owner_id AND storage_key=key;
    IF NOT FOUND THEN
      IF outstanding IS NULL THEN
        SELECT count(*) INTO outstanding FROM (
          SELECT 1 FROM public.sync_blob_upload_reservations AS r
          WHERE r.user_id=owner_id AND r.settled_at IS NULL
            AND NOT EXISTS(SELECT 1 FROM public.sync_attachments AS a
              WHERE a.user_id=owner_id AND a.storage_path=r.storage_key AND NOT a.is_deleted)
            AND NOT EXISTS(SELECT 1 FROM public.sync_workspace_files AS w
              WHERE w.user_id=owner_id AND w.blob_path=r.storage_key AND NOT w.is_deleted)
          LIMIT 4096
        ) AS obligations;
      END IF;
      IF outstanding>=4096 THEN
        RAISE EXCEPTION USING ERRCODE='PT429',MESSAGE='sync_blob_cleanup_capacity';
      END IF;
      outstanding:=outstanding+1;
    ELSIF was_settled AND outstanding IS NOT NULL THEN
      outstanding:=outstanding+1;
    END IF;
    INSERT INTO public.sync_blob_upload_reservations
      (user_id,storage_key,logical_key,reset_generation,signed_until,put_horizon,claimed_at)
      VALUES(owner_id,key,key,parsed,now(),now(),now())
      ON CONFLICT(user_id,storage_key) DO UPDATE
        SET claimed_at=COALESCE(sync_blob_upload_reservations.claimed_at,now()),
            settled_at=NULL;
    -- A bounded Edge delete may be in flight after this transaction. Lease the
    -- existing job so the worker cannot settle it and allow initialization
    -- during that delete. The worker resumes after the two-minute lease.
    receipt:=extensions.gen_random_uuid();
    INSERT INTO public.sync_blob_cleanup_jobs(user_id,storage_key,lease,lease_until)
      VALUES(owner_id,key,receipt,now()+interval '2 minutes')
      ON CONFLICT(user_id,storage_key) DO UPDATE
        SET lease=EXCLUDED.lease,lease_until=EXCLUDED.lease_until;
    accepted:=array_append(accepted,key);
    receipts:=receipts||jsonb_build_array(jsonb_build_object('user_id',owner_id,'storage_key',key,'lease',receipt,'lease_until',now()+interval '2 minutes'));
  END LOOP;
  -- Missing jobs are not deletion receipts. Count reservations themselves.
  SELECT count(*) INTO debt FROM (
    SELECT 1 FROM public.sync_blob_upload_reservations WHERE user_id=owner_id
      AND settled_at IS NULL AND (reset_generation IS NULL OR reset_generation<p_reset_generation)
      LIMIT 4097
  ) obligations;
  RETURN jsonb_build_object('keys',accepted,'legacyKeys',legacy,'pending',debt,'leases',receipts);
END $$;

COMMIT;
