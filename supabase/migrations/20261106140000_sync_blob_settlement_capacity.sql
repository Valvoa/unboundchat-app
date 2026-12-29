-- SPDX-License-Identifier: MIT
-- Settlement proof frees outstanding upload allowance without permitting a
-- physical key to be reused or published. Historical missing jobs are UNKNOWN.
BEGIN;
SET LOCAL lock_timeout = '5s';

ALTER TABLE public.sync_blob_upload_reservations
  ADD COLUMN settled_at TIMESTAMPTZ,
  ADD CONSTRAINT sync_blob_settled_remains_claimed
    CHECK (settled_at IS NULL OR claimed_at IS NOT NULL);
CREATE INDEX sync_blob_outstanding_by_user
  ON public.sync_blob_upload_reservations(user_id) WHERE settled_at IS NULL;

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
  SELECT count(*) INTO debt FROM public.sync_blob_upload_reservations WHERE user_id=owner AND settled_at IS NULL;
  IF debt >= 4096 AND NOT EXISTS (SELECT 1 FROM public.sync_blob_upload_reservations
                                WHERE user_id=owner AND storage_key=p_storage_key) THEN
    RAISE EXCEPTION USING ERRCODE='PT429', MESSAGE='sync_blob_cleanup_capacity';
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
    SELECT count(*) INTO debt FROM public.sync_blob_upload_reservations WHERE user_id=owner AND settled_at IS NULL;
    IF debt>=4096 AND NOT EXISTS(SELECT 1 FROM public.sync_blob_upload_reservations WHERE user_id=owner AND storage_key=key) THEN
      RAISE EXCEPTION USING ERRCODE='PT429',MESSAGE='sync_blob_cleanup_capacity';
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

-- Settled history is not cleanup inventory; it must not consume the Edge
-- handler's bounded workspace candidate list. Unknown outcomes stay discoverable.
CREATE OR REPLACE FUNCTION public.list_own_workspace_blob_candidates(p_sync_id TEXT)
RETURNS TEXT[] LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE owner UUID:=auth.uid(); keys TEXT[];
BEGIN
  IF owner IS NULL OR p_sync_id IS NULL OR length(p_sync_id)>128 OR p_sync_id~'[/[:cntrl:]]' THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_cleanup_denied';
  END IF;
  IF NOT public.is_sync_read_format_compatible(owner) OR NOT public.is_current_sync_session_generation(owner) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_cleanup_denied';
  END IF;
  SELECT array_agg(storage_key ORDER BY storage_key) INTO keys FROM public.sync_blob_upload_reservations
  WHERE user_id=owner AND settled_at IS NULL AND starts_with(logical_key,owner::TEXT||'/workspace/'||p_sync_id||'/');
  RETURN COALESCE(keys,'{}');
END $$;

CREATE OR REPLACE FUNCTION public.queue_retired_sync_blob_capabilities()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE owner UUID; generation BIGINT;
BEGIN
  IF TG_TABLE_NAME='users' THEN owner:=OLD.id; generation:=NULL;
  ELSE owner:=NEW.id; generation:=NEW.reset_generation;
    IF NEW.reset_generation IS NOT DISTINCT FROM OLD.reset_generation THEN RETURN NEW; END IF;
  END IF;
  PERFORM private.try_sync_owner_admission(ARRAY[owner]);
  UPDATE public.sync_blob_upload_reservations SET claimed_at=COALESCE(claimed_at,now())
    WHERE user_id=owner AND settled_at IS NULL AND (generation IS NULL OR reset_generation IS NULL OR reset_generation<generation);
  INSERT INTO public.sync_blob_cleanup_jobs(user_id,storage_key,next_attempt)
    SELECT user_id,storage_key,GREATEST(now(),put_horizon) FROM public.sync_blob_upload_reservations
    WHERE user_id=owner AND claimed_at IS NOT NULL AND settled_at IS NULL ON CONFLICT DO NOTHING;
  IF TG_TABLE_NAME='users' THEN RETURN OLD; ELSE RETURN NEW; END IF;
END $$;

CREATE OR REPLACE FUNCTION public.record_sync_blob_cleanup_attempt(p_user_id UUID,p_storage_key TEXT,p_lease UUID,p_succeeded BOOLEAN)
RETURNS BOOLEAN LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_worker_denied';
  END IF;
  PERFORM private.try_sync_owner_admission(ARRAY[p_user_id]);
  IF p_succeeded THEN
    -- claim_sync_blob_cleanup_jobs sets lease_until=now()+2 minutes. Its
    -- transaction start is a conservative lower bound on the later S3 delete,
    -- including leases already issued before this migration was applied. Wait an
    -- extra day for an in-flight PUT that started before its signature expired.
    WITH deleted AS (
      DELETE FROM public.sync_blob_cleanup_jobs AS jobs
      USING public.sync_blob_upload_reservations AS reservations
      WHERE jobs.user_id=p_user_id AND jobs.storage_key=p_storage_key
        AND jobs.lease=p_lease AND jobs.lease_until>=now()
        AND reservations.user_id=jobs.user_id
        AND reservations.storage_key=jobs.storage_key
        AND reservations.claimed_at IS NOT NULL
        AND jobs.lease_until-INTERVAL '2 minutes'
            > GREATEST(reservations.put_horizon,reservations.signed_until) + INTERVAL '1 day'
        AND NOT EXISTS(SELECT 1 FROM public.sync_attachments
          WHERE user_id=jobs.user_id AND storage_path=jobs.storage_key AND NOT is_deleted)
        AND NOT EXISTS(SELECT 1 FROM public.sync_workspace_files
          WHERE user_id=jobs.user_id AND blob_path=jobs.storage_key AND NOT is_deleted)
      RETURNING jobs.user_id,jobs.storage_key
    )
    UPDATE public.sync_blob_upload_reservations reservations SET settled_at=now()
    FROM deleted WHERE reservations.user_id=deleted.user_id
      AND reservations.storage_key=deleted.storage_key;
    IF FOUND THEN RETURN TRUE; END IF;
  END IF;
  UPDATE public.sync_blob_cleanup_jobs SET lease=NULL,lease_until=NULL,last_attempt=now(),
    attempt_count=attempt_count+1,next_attempt=now()+INTERVAL '15 minutes',
    last_error=CASE WHEN p_succeeded THEN NULL ELSE 'storage_delete_failed' END
  WHERE user_id=p_user_id AND storage_key=p_storage_key AND lease=p_lease AND lease_until>=now();
  RETURN FOUND;
END $$;

-- At most 1,000 proven receipts and 1,000 missing jobs per invocation. The
-- existing minute dispatcher continues this recovery even when its URL is unset.
-- Absence of a job (including jobs removed by the old settlement migration)
-- cannot prove a delete: requeue it and wait for a fresh, late-success receipt.
CREATE FUNCTION private.reconcile_sync_blob_settlements()
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE candidate RECORD; settled INT:=0; requeued INT:=0; busy INT:=0;
BEGIN
  FOR candidate IN
    SELECT jobs.user_id,jobs.storage_key FROM public.sync_blob_cleanup_jobs jobs
    JOIN public.sync_blob_upload_reservations reservations
      USING (user_id,storage_key)
    WHERE reservations.settled_at IS NULL AND reservations.claimed_at IS NOT NULL
      AND jobs.last_error IS NULL AND jobs.attempt_count>0
      AND jobs.last_attempt-INTERVAL '2 minutes'
        > GREATEST(reservations.put_horizon,reservations.signed_until)+INTERVAL '1 day'
      AND (jobs.lease_until IS NULL OR jobs.lease_until<now())
      AND NOT EXISTS(SELECT 1 FROM public.sync_attachments
        WHERE user_id=jobs.user_id AND storage_path=jobs.storage_key AND NOT is_deleted)
      AND NOT EXISTS(SELECT 1 FROM public.sync_workspace_files
        WHERE user_id=jobs.user_id AND blob_path=jobs.storage_key AND NOT is_deleted)
    ORDER BY jobs.next_attempt,jobs.user_id,jobs.storage_key
    LIMIT 1000 FOR UPDATE OF jobs SKIP LOCKED
  LOOP
    BEGIN
      PERFORM private.try_sync_owner_admission(ARRAY[candidate.user_id]);
      WITH deleted AS (
        DELETE FROM public.sync_blob_cleanup_jobs
        WHERE user_id=candidate.user_id AND storage_key=candidate.storage_key
        RETURNING user_id,storage_key
      )
      UPDATE public.sync_blob_upload_reservations reservations SET settled_at=now()
      FROM deleted WHERE reservations.user_id=deleted.user_id
        AND reservations.storage_key=deleted.storage_key;
      IF FOUND THEN settled:=settled+1; END IF;
    EXCEPTION WHEN lock_not_available THEN busy:=busy+1;
    END;
  END LOOP;
  FOR candidate IN
    SELECT reservations.user_id,reservations.storage_key
    FROM public.sync_blob_upload_reservations reservations
    WHERE reservations.settled_at IS NULL AND reservations.claimed_at IS NOT NULL
      AND NOT EXISTS(SELECT 1 FROM public.sync_blob_cleanup_jobs jobs
        WHERE jobs.user_id=reservations.user_id AND jobs.storage_key=reservations.storage_key)
    ORDER BY reservations.user_id,reservations.storage_key LIMIT 1000
  LOOP
    BEGIN
      PERFORM private.try_sync_owner_admission(ARRAY[candidate.user_id]);
      INSERT INTO public.sync_blob_cleanup_jobs(user_id,storage_key,next_attempt)
        SELECT user_id,storage_key,GREATEST(now(),put_horizon)
        FROM public.sync_blob_upload_reservations
        WHERE user_id=candidate.user_id AND storage_key=candidate.storage_key
          AND settled_at IS NULL AND claimed_at IS NOT NULL
        ON CONFLICT DO NOTHING;
      IF FOUND THEN requeued:=requeued+1; END IF;
    EXCEPTION WHEN lock_not_available THEN busy:=busy+1;
    END;
  END LOOP;
  IF settled+requeued+busy>0 THEN
    RAISE LOG 'sync_blob.recovery.observed settled=% requeued=% busy=%',settled,requeued,busy;
  END IF;
END $$;
REVOKE ALL ON FUNCTION private.reconcile_sync_blob_settlements()
  FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.dispatch_sync_blob_cleanup()
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE config private.sync_blob_cleanup_configuration%ROWTYPE; worker_authorization TEXT;
  worker_request_id BIGINT;
BEGIN
  PERFORM private.reconcile_sync_blob_settlements();
  SELECT * INTO config FROM private.sync_blob_cleanup_configuration WHERE id=1 FOR UPDATE NOWAIT;
  IF config.worker_url='' THEN RETURN 'unconfigured'; END IF;
  IF config.worker_url !~ '^https://[^/]+/functions/v1/sync-blob-storage/maintenance$' THEN
    UPDATE private.sync_blob_cleanup_configuration SET last_status='invalid_url' WHERE id=1;
    RETURN 'invalid_url';
  END IF;
  -- Secrets stay in Supabase Vault, injected from the secret store.
  -- They never enter the ordinary configuration row or a returned/logged value.
  BEGIN
    EXECUTE 'SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name=$1'
      INTO worker_authorization USING config.authorization_secret_name;
  EXCEPTION WHEN undefined_table OR invalid_schema_name THEN
    UPDATE private.sync_blob_cleanup_configuration SET last_status='missing_authorization' WHERE id=1;
    RETURN 'missing_authorization';
  END;
  IF worker_authorization IS NULL OR worker_authorization='' THEN
    UPDATE private.sync_blob_cleanup_configuration SET last_status='missing_authorization' WHERE id=1;
    RETURN 'missing_authorization';
  END IF;
  SELECT net.http_post(url:=config.worker_url,body:='{}'::JSONB,
    headers:=jsonb_build_object('Content-Type','application/json','Authorization',worker_authorization),
    timeout_milliseconds:=3000) INTO worker_request_id;
  -- This is the actual queued request identity, not a completion receipt.
  -- The restricted operator can correlate its passive response read exactly.
  UPDATE private.sync_blob_cleanup_configuration SET last_dispatch=now(),
    last_request_id=worker_request_id,last_status='dispatched' WHERE id=1;
  RETURN 'dispatched';
END $$;

SELECT private.reconcile_sync_blob_settlements();
COMMIT;
