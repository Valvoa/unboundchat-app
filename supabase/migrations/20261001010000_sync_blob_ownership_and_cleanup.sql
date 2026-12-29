-- SPDX-License-Identifier: MIT
-- Upload/metadata/GC decisions share a profile lock. Network I/O happens after
-- irreversible ownership has committed. Signed PUT expiry never proves that an
-- already admitted transfer finished: unknown jobs remain scheduled and count
-- against the finite admission budget until an operationally proven settlement.
BEGIN;

CREATE TABLE public.sync_blob_upload_reservations (
  user_id UUID NOT NULL,
  storage_key TEXT NOT NULL CHECK (length(storage_key) BETWEEN 1 AND 1024),
  logical_key TEXT NOT NULL CHECK (length(logical_key) BETWEEN 1 AND 1024),
  reset_generation BIGINT,
  signed_until TIMESTAMPTZ NOT NULL,
  put_horizon TIMESTAMPTZ NOT NULL,
  finalized_at TIMESTAMPTZ,
  published_at TIMESTAMPTZ,
  claimed_at TIMESTAMPTZ,
  PRIMARY KEY (user_id, storage_key)
);
CREATE TABLE public.sync_blob_cleanup_jobs (
  user_id UUID NOT NULL,
  storage_key TEXT NOT NULL,
  next_attempt TIMESTAMPTZ NOT NULL DEFAULT now(),
  lease UUID,
  lease_until TIMESTAMPTZ,
  attempt_count BIGINT NOT NULL DEFAULT 0,
  last_attempt TIMESTAMPTZ,
  last_error TEXT,
  -- No FK to auth.users: retirement cannot abandon an issued storage capability.
  PRIMARY KEY (user_id, storage_key)
);
CREATE INDEX sync_blob_cleanup_due ON public.sync_blob_cleanup_jobs(next_attempt, user_id, storage_key);
ALTER TABLE public.sync_blob_upload_reservations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sync_blob_cleanup_jobs ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.sync_blob_upload_reservations, public.sync_blob_cleanup_jobs
  FROM PUBLIC, anon, authenticated, service_role;

-- Grandfather committed pointers so rollout does not invalidate existing bytes.
-- Unknown historical PUT capabilities remain conservative cleanup obligations.
INSERT INTO public.sync_blob_upload_reservations
(user_id, storage_key, logical_key, reset_generation, signed_until, put_horizon, finalized_at, published_at)
SELECT user_id, path,
 CASE WHEN public.sync_blob_path_generation(path,user_id) IS NULL THEN path
 ELSE regexp_replace(path,'^([^/]+)/[.]sync-generation/[0-9]+/[^/]+/','\1/') END,
 public.sync_blob_path_generation(path, user_id), now(), now(), now(), now()
FROM (
  SELECT user_id, storage_path AS path FROM public.sync_attachments WHERE storage_path IS NOT NULL
  UNION SELECT user_id, blob_path FROM public.sync_workspace_files WHERE blob_path IS NOT NULL
) pointers ON CONFLICT DO NOTHING;

-- Existing tombstones own cleanup too; their metadata pointer is not live.
UPDATE public.sync_blob_upload_reservations reservations SET claimed_at=now()
 WHERE NOT EXISTS(SELECT 1 FROM public.sync_attachments WHERE user_id=reservations.user_id AND storage_path=reservations.storage_key AND NOT is_deleted)
 AND NOT EXISTS(SELECT 1 FROM public.sync_workspace_files WHERE user_id=reservations.user_id AND blob_path=reservations.storage_key AND NOT is_deleted);
INSERT INTO public.sync_blob_cleanup_jobs(user_id,storage_key,next_attempt)
 SELECT user_id,storage_key,put_horizon FROM public.sync_blob_upload_reservations;

CREATE FUNCTION public.reserve_own_sync_blob_upload(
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
  SELECT count(*) INTO debt FROM public.sync_blob_upload_reservations WHERE user_id=owner;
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
REVOKE ALL ON FUNCTION public.reserve_own_sync_blob_upload(TEXT,TEXT,BIGINT) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.reserve_own_sync_blob_upload(TEXT,TEXT,BIGINT) TO authenticated;

CREATE FUNCTION public.finalize_own_sync_blob_upload(p_storage_key TEXT, p_reset_generation BIGINT)
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE owner UUID := auth.uid();
BEGIN
  PERFORM public.authorize_own_sync_blob_upload(p_reset_generation);
  IF public.sync_blob_path_generation(p_storage_key,owner) IS DISTINCT FROM p_reset_generation THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='sync_blob_generation_invalid';
  END IF;
  UPDATE public.sync_blob_upload_reservations SET finalized_at=now()
  WHERE user_id=owner AND storage_key=p_storage_key AND reset_generation=p_reset_generation AND claimed_at IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='PT409', MESSAGE='sync_blob_reservation_unavailable'; END IF;
  RETURN p_storage_key;
END $$;
REVOKE ALL ON FUNCTION public.finalize_own_sync_blob_upload(TEXT,BIGINT) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.finalize_own_sync_blob_upload(TEXT,BIGINT) TO authenticated;

CREATE OR REPLACE FUNCTION public.enforce_sync_blob_upload_generation()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE path TEXT; generation BIGINT; current_generation BIGINT;
BEGIN
  IF TG_TABLE_NAME='sync_workspace_files' THEN path := NEW.blob_path; ELSE path := NEW.storage_path; END IF;
  IF path IS NULL OR NEW.is_deleted THEN RETURN NEW; END IF;
  generation := public.sync_blob_path_generation(path,NEW.user_id);
  SELECT reset_generation INTO current_generation FROM public.user_sync_profiles WHERE id=NEW.user_id;
  PERFORM public.authorize_own_sync_blob_upload(COALESCE(generation,current_generation));
  IF EXISTS(SELECT 1 FROM public.sync_blob_upload_reservations
            WHERE user_id=NEW.user_id AND storage_key=path AND claimed_at IS NOT NULL) THEN
    RAISE EXCEPTION USING ERRCODE='PT409', MESSAGE='sync_blob_key_retired';
  END IF;
  IF generation IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.sync_blob_upload_reservations
     WHERE user_id=NEW.user_id AND storage_key=path AND reset_generation=generation
           AND finalized_at IS NOT NULL AND claimed_at IS NULL) THEN
    RAISE EXCEPTION USING ERRCODE='PT409', MESSAGE='sync_blob_not_finalized';
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER enforce_sync_blob_upload_generation ON public.sync_attachments;
CREATE TRIGGER enforce_sync_blob_upload_generation BEFORE INSERT OR UPDATE OF storage_path,user_id,is_deleted
ON public.sync_attachments FOR EACH ROW EXECUTE FUNCTION public.enforce_sync_blob_upload_generation();
CREATE TRIGGER enforce_sync_blob_upload_generation BEFORE INSERT OR UPDATE OF blob_path,user_id,is_deleted
ON public.sync_workspace_files FOR EACH ROW EXECUTE FUNCTION public.enforce_sync_blob_upload_generation();
-- This AFTER trigger records only a real accepted metadata commit. A failed
-- optimistic write cannot protect an orphan, and a terminal claim still denies
-- any future publication in the BEFORE guard. Publication time is immutable.
CREATE FUNCTION public.record_sync_blob_publication()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE path TEXT; prefix TEXT;
BEGIN
 IF TG_TABLE_NAME='sync_workspace_files' THEN
  path:=NEW.blob_path; prefix:=NEW.user_id::TEXT||'/workspace/'||NEW.sync_id||'/';
 ELSE path:=NEW.storage_path; prefix:=NEW.user_id::TEXT||'/'||NEW.sync_id||'/'; END IF;
 IF NEW.is_deleted THEN
  UPDATE public.sync_blob_upload_reservations
   SET claimed_at=COALESCE(claimed_at,now())
   WHERE user_id=NEW.user_id AND starts_with(logical_key,prefix)
    AND NOT EXISTS(SELECT 1 FROM public.sync_attachments WHERE user_id=NEW.user_id AND storage_path=storage_key AND NOT is_deleted)
    AND NOT EXISTS(SELECT 1 FROM public.sync_workspace_files WHERE user_id=NEW.user_id AND blob_path=storage_key AND NOT is_deleted);
 ELSE
  UPDATE public.sync_blob_upload_reservations SET published_at=COALESCE(published_at,now())
   WHERE user_id=NEW.user_id AND storage_key=path AND claimed_at IS NULL;
 END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.record_sync_blob_publication() FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER record_sync_blob_publication AFTER INSERT OR UPDATE OF blob_path,user_id,is_deleted
 ON public.sync_workspace_files FOR EACH ROW EXECUTE FUNCTION public.record_sync_blob_publication();
CREATE TRIGGER record_sync_blob_publication AFTER INSERT OR UPDATE OF storage_path,user_id,is_deleted
 ON public.sync_attachments FOR EACH ROW EXECUTE FUNCTION public.record_sync_blob_publication();

ALTER TABLE public.sync_workspace_files DROP CONSTRAINT sync_workspace_files_blob_path_owned;
CREATE FUNCTION public.is_owned_sync_workspace_blob_path(p_path TEXT,p_user_id UUID)
RETURNS BOOLEAN LANGUAGE sql IMMUTABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT p_path IS NULL OR (length(p_path)<=1024 AND strpos(p_path,'..')=0 AND
 (starts_with(p_path,p_user_id::TEXT||'/workspace/') OR
  (public.sync_blob_path_generation(p_path,p_user_id) IS NOT NULL AND split_part(p_path,'/',5)='workspace')))
$$;
REVOKE ALL ON FUNCTION public.is_owned_sync_workspace_blob_path(TEXT,UUID) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.is_owned_sync_workspace_blob_path(TEXT,UUID) TO authenticated;
ALTER TABLE public.sync_workspace_files ADD CONSTRAINT sync_workspace_files_blob_path_owned
 CHECK(public.is_owned_sync_workspace_blob_path(blob_path,user_id));

CREATE FUNCTION public.claim_own_sync_blob_deletion(p_keys TEXT[])
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE owner UUID:=auth.uid(); generation BIGINT; key TEXT; accepted TEXT[]:='{}'; pending INT:=0; debt BIGINT;
BEGIN
  IF owner IS NULL OR p_keys IS NULL OR cardinality(p_keys)>1000 THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_cleanup_denied';
  END IF;
  LOCK TABLE public.sync_session_reset_generations IN SHARE ROW EXCLUSIVE MODE NOWAIT;
  -- Metadata writers obtain this same lock with NOWAIT before consulting the
  -- ledger. They either commit first (and are protected below), or see our
  -- permanent claim and cannot publish the key after selection.
  SELECT reset_generation INTO generation FROM public.user_sync_profiles WHERE id=owner FOR NO KEY UPDATE NOWAIT;
  IF NOT public.is_sync_read_format_compatible(owner) OR NOT public.is_current_sync_session_generation(owner) THEN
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
    SELECT count(*) INTO debt FROM public.sync_blob_upload_reservations WHERE user_id=owner;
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
  -- Claimed jobs remain unknown even after an observed successful deletion.
  RETURN jsonb_build_object('keys',to_jsonb(accepted),'pending',pending+cardinality(accepted));
END $$;
REVOKE ALL ON FUNCTION public.claim_own_sync_blob_deletion(TEXT[]) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.claim_own_sync_blob_deletion(TEXT[]) TO authenticated;

CREATE FUNCTION public.list_own_workspace_blob_candidates(p_sync_id TEXT)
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
  WHERE user_id=owner AND starts_with(logical_key,owner::TEXT||'/workspace/'||p_sync_id||'/');
  RETURN COALESCE(keys,'{}');
END $$;
REVOKE ALL ON FUNCTION public.list_own_workspace_blob_candidates(TEXT) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.list_own_workspace_blob_candidates(TEXT) TO authenticated;

-- Wipe and terminal account retirement create durable jobs before capabilities
-- can outlive their owner. Cleanup rows deliberately have no auth-user FK.
CREATE FUNCTION public.queue_retired_sync_blob_capabilities()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE owner UUID; generation BIGINT;
BEGIN
  IF TG_TABLE_NAME='users' THEN owner:=OLD.id; generation:=NULL;
  ELSE owner:=NEW.id; generation:=NEW.reset_generation;
    IF NEW.reset_generation IS NOT DISTINCT FROM OLD.reset_generation THEN RETURN NEW; END IF;
  END IF;
  UPDATE public.sync_blob_upload_reservations SET claimed_at=COALESCE(claimed_at,now())
    WHERE user_id=owner AND (generation IS NULL OR reset_generation IS NULL OR reset_generation<generation);
  INSERT INTO public.sync_blob_cleanup_jobs(user_id,storage_key,next_attempt)
    SELECT user_id,storage_key,GREATEST(now(),put_horizon) FROM public.sync_blob_upload_reservations
    WHERE user_id=owner AND claimed_at IS NOT NULL ON CONFLICT DO NOTHING;
  IF TG_TABLE_NAME='users' THEN RETURN OLD; ELSE RETURN NEW; END IF;
END $$;
REVOKE ALL ON FUNCTION public.queue_retired_sync_blob_capabilities() FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER queue_retired_sync_blob_capabilities AFTER UPDATE OF reset_generation ON public.user_sync_profiles
FOR EACH ROW EXECUTE FUNCTION public.queue_retired_sync_blob_capabilities();
CREATE TRIGGER queue_retired_sync_blob_capabilities BEFORE DELETE ON auth.users
FOR EACH ROW EXECUTE FUNCTION public.queue_retired_sync_blob_capabilities();

CREATE FUNCTION public.claim_sync_blob_cleanup_jobs(p_limit INT DEFAULT 100)
RETURNS TABLE(user_id UUID,storage_key TEXT,lease UUID)
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE job public.sync_blob_cleanup_jobs%ROWTYPE; reservation public.sync_blob_upload_reservations%ROWTYPE;
        next_lease UUID;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' OR p_limit NOT BETWEEN 1 AND 100 THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_worker_denied';
  END IF;
  FOR job IN SELECT jobs.* FROM public.sync_blob_cleanup_jobs jobs
    WHERE jobs.next_attempt<=now() AND (jobs.lease_until IS NULL OR jobs.lease_until<now())
    ORDER BY jobs.next_attempt,jobs.user_id,jobs.storage_key LIMIT p_limit FOR UPDATE SKIP LOCKED
  LOOP
    BEGIN
      SELECT * INTO reservation FROM public.sync_blob_upload_reservations
      WHERE sync_blob_upload_reservations.user_id=job.user_id AND sync_blob_upload_reservations.storage_key=job.storage_key;
      IF NOT FOUND THEN RAISE EXCEPTION 'sync_blob_cleanup_owner_missing'; END IF;
      IF reservation.claimed_at IS NULL THEN
        -- Never wait for a concurrent metadata/reset transaction. Missing
        -- retired profiles are safe: no user FK permits new metadata there.
        PERFORM 1 FROM public.user_sync_profiles WHERE id=job.user_id FOR NO KEY UPDATE NOWAIT;
        IF reservation.published_at IS NOT NULL OR reservation.put_horizon>now()
           OR EXISTS(SELECT 1 FROM public.sync_attachments WHERE sync_attachments.user_id=job.user_id
                     AND storage_path=job.storage_key AND NOT is_deleted)
           OR EXISTS(SELECT 1 FROM public.sync_workspace_files WHERE sync_workspace_files.user_id=job.user_id
                     AND blob_path=job.storage_key AND NOT is_deleted) THEN
          UPDATE public.sync_blob_cleanup_jobs SET next_attempt=now()+INTERVAL '15 minutes'
          WHERE sync_blob_cleanup_jobs.user_id=job.user_id AND sync_blob_cleanup_jobs.storage_key=job.storage_key;
          CONTINUE;
        END IF;
        UPDATE public.sync_blob_upload_reservations SET claimed_at=now()
        WHERE sync_blob_upload_reservations.user_id=job.user_id AND sync_blob_upload_reservations.storage_key=job.storage_key;
      END IF;
      next_lease:=gen_random_uuid();
      UPDATE public.sync_blob_cleanup_jobs SET lease=next_lease,lease_until=now()+INTERVAL '2 minutes'
      WHERE sync_blob_cleanup_jobs.user_id=job.user_id AND sync_blob_cleanup_jobs.storage_key=job.storage_key;
      user_id:=job.user_id; storage_key:=job.storage_key; lease:=next_lease; RETURN NEXT;
    EXCEPTION WHEN lock_not_available THEN
      UPDATE public.sync_blob_cleanup_jobs SET next_attempt=now()+INTERVAL '1 minute'
      WHERE sync_blob_cleanup_jobs.user_id=job.user_id AND sync_blob_cleanup_jobs.storage_key=job.storage_key;
    END;
  END LOOP;
END $$;
CREATE FUNCTION public.record_sync_blob_cleanup_attempt(p_user_id UUID,p_storage_key TEXT,p_lease UUID,p_succeeded BOOLEAN)
RETURNS BOOLEAN LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_worker_denied';
  END IF;
  UPDATE public.sync_blob_cleanup_jobs SET lease=NULL,lease_until=NULL,last_attempt=now(),
    attempt_count=attempt_count+1,next_attempt=now()+INTERVAL '15 minutes',
    last_error=CASE WHEN p_succeeded THEN NULL ELSE 'storage_delete_failed' END
  WHERE user_id=p_user_id AND storage_key=p_storage_key AND lease=p_lease AND lease_until>=now();
  RETURN FOUND;
END $$;
REVOKE ALL ON FUNCTION public.claim_sync_blob_cleanup_jobs(INT),public.record_sync_blob_cleanup_attempt(UUID,TEXT,UUID,BOOLEAN)
FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.claim_sync_blob_cleanup_jobs(INT),public.record_sync_blob_cleanup_attempt(UUID,TEXT,UUID,BOOLEAN) TO service_role;

CREATE FUNCTION public.record_sync_blob_cleanup_attempts(p_attempts JSONB, p_succeeded BOOLEAN)
RETURNS INT LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE item JSONB; recorded INT:=0;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' OR jsonb_typeof(p_attempts)<>'array' OR jsonb_array_length(p_attempts)>100 THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_worker_denied';
  END IF;
  FOR item IN SELECT value FROM jsonb_array_elements(p_attempts) LOOP
    IF public.record_sync_blob_cleanup_attempt((item->>'user_id')::UUID,item->>'storage_key',(item->>'lease')::UUID,p_succeeded) THEN
      recorded:=recorded+1;
    END IF;
  END LOOP;
  RETURN recorded;
END $$;
REVOKE ALL ON FUNCTION public.record_sync_blob_cleanup_attempts(JSONB,BOOLEAN) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.record_sync_blob_cleanup_attempts(JSONB,BOOLEAN) TO service_role;

CREATE SCHEMA IF NOT EXISTS private;
CREATE TABLE private.sync_blob_cleanup_configuration (
  id INT PRIMARY KEY CHECK(id=1), worker_url TEXT NOT NULL DEFAULT '',
  authorization_secret_name TEXT NOT NULL DEFAULT 'sync_blob_cleanup_service_authorization',
  last_dispatch TIMESTAMPTZ, last_request_id BIGINT,
  last_status TEXT NOT NULL DEFAULT 'unconfigured'
);
INSERT INTO private.sync_blob_cleanup_configuration(id) VALUES(1);
REVOKE ALL ON private.sync_blob_cleanup_configuration FROM PUBLIC,anon,authenticated,service_role;
CREATE FUNCTION public.dispatch_sync_blob_cleanup()
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE config private.sync_blob_cleanup_configuration%ROWTYPE; worker_authorization TEXT;
  worker_request_id BIGINT;
BEGIN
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
REVOKE ALL ON FUNCTION public.dispatch_sync_blob_cleanup() FROM PUBLIC,anon,authenticated,service_role;
-- pg_net queues contain the runtime Authorization header. Keep them outside
-- application-role access; the platform/DB operator remains privileged.
DO $$ BEGIN
  IF to_regclass('net.http_request_queue') IS NOT NULL THEN
    REVOKE ALL ON net.http_request_queue FROM PUBLIC,anon,authenticated;
  END IF;
END $$;
SELECT cron.schedule('unboundchat-sync-blob-cleanup-v1','* * * * *',
  $job$SELECT public.dispatch_sync_blob_cleanup();$job$);


-- Keep the existing epoch-completion gate while admitting validated physical
-- generation keys. All profile/session/ciphertext CAS checks remain unchanged.
CREATE OR REPLACE FUNCTION public.complete_argon2id_sync_ciphertext_migration(
  p_verifier_ciphertext TEXT,
  p_verifier_nonce TEXT,
  p_profile_updated_at TIMESTAMPTZ,
  p_encrypted_api_keys TEXT,
  p_api_keys_nonce TEXT,
  p_encrypted_model_settings TEXT,
  p_model_settings_nonce TEXT,
  p_encrypted_web_search_settings TEXT,
  p_web_search_settings_nonce TEXT,
  p_encrypted_title_gen_settings TEXT,
  p_title_gen_settings_nonce TEXT,
  p_encrypted_system_prompts TEXT,
  p_system_prompts_nonce TEXT,
  p_encrypted_chat_retention_settings TEXT,
  p_chat_retention_settings_nonce TEXT,
  p_legacy_blob_count INTEGER
)
RETURNS BOOLEAN
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_user_id UUID := auth.uid();
  current_session_id UUID := public.sync_current_session_id();
  epoch public.sync_account_ciphertext_epochs%ROWTYPE;
  table_name TEXT;
  ciphertext_column TEXT;
  has_legacy BOOLEAN;
  value TEXT;
BEGIN
  IF current_user_id IS NULL OR current_session_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;
  LOCK TABLE
    public.sync_attachments,
    public.sync_tool_data,
    public.sync_agent_memories,
    public.sync_agent_runs,
    public.sync_agent_skills,
    public.sync_agent_skill_files,
    public.sync_tasks,
    public.sync_workspace_files,
    public.sync_messages,
    public.sync_conversations,
    public.sync_folders
  IN SHARE ROW EXCLUSIVE MODE;
  PERFORM public.lock_sync_ciphertext_account(current_user_id);
  IF NOT public.is_sync_ciphertext_generation_bound_current(current_user_id) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;

  SELECT * INTO epoch
  FROM public.sync_account_ciphertext_epochs
  WHERE user_id = current_user_id
  FOR UPDATE;
  IF NOT FOUND
     OR epoch.migration_state <> 'migrating'
     OR epoch.migration_session_id <> current_session_id
     OR NOT public.sync_session_supports_ciphertext_format(current_user_id, 2) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;

  IF p_legacy_blob_count IS DISTINCT FROM 0 THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514',
      MESSAGE = 'LEGACY_SYNC_BLOB_REMAINS';
  END IF;


  FOREACH table_name IN ARRAY ARRAY[
    'sync_folders',
    'sync_conversations',
    'sync_messages',
    'sync_tool_data',
    'sync_agent_memories',
    'sync_agent_runs',
    'sync_agent_skills',
    'sync_agent_skill_files',
    'sync_tasks',
    'sync_workspace_files',
    'sync_attachments'
  ] LOOP
    ciphertext_column := CASE
      WHEN table_name = 'sync_attachments' THEN 'encrypted_metadata'
      ELSE 'encrypted_data'
    END;
    EXECUTE pg_catalog.format(
      'SELECT EXISTS ('
      'SELECT 1 FROM public.%I '
      'WHERE user_id = $1 AND (%I IS NULL OR %I NOT LIKE ''v2:%%'')'
      ')',
      table_name,
      ciphertext_column,
      ciphertext_column
    ) INTO has_legacy USING current_user_id;
    IF has_legacy THEN
      RAISE EXCEPTION USING
        ERRCODE = '23514',
        MESSAGE = 'LEGACY_SYNC_CIPHERTEXT_REMAINS',
        DETAIL = pg_catalog.format('table=%s', table_name);
    END IF;
  END LOOP;

  IF EXISTS (
    SELECT 1
    FROM public.sync_attachments
    WHERE user_id = current_user_id
      AND storage_path IS NOT NULL
      AND storage_path NOT LIKE current_user_id::TEXT || '/%/v2/file.bin'
  ) THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514',
      MESSAGE = 'LEGACY_SYNC_BLOB_PATH_REMAINS';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.sync_workspace_files
    WHERE user_id = current_user_id AND blob_path IS NOT NULL
      AND (NOT public.is_owned_sync_workspace_blob_path(blob_path,current_user_id)
           OR blob_path NOT LIKE '%/v2/file.bin')
  ) THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514', MESSAGE = 'LEGACY_SYNC_BLOB_PATH_REMAINS';
  END IF;

  FOREACH value IN ARRAY ARRAY[
    p_verifier_ciphertext,
    p_encrypted_api_keys,
    p_encrypted_model_settings,
    p_encrypted_web_search_settings,
    p_encrypted_title_gen_settings,
    p_encrypted_system_prompts,
    p_encrypted_chat_retention_settings
  ] LOOP
    IF value IS NOT NULL AND value NOT LIKE 'v2:%' THEN
      RAISE EXCEPTION USING
        ERRCODE = '23514',
        MESSAGE = 'LEGACY_SYNC_PROFILE_CIPHERTEXT_REMAINS';
    END IF;
  END LOOP;

  IF p_verifier_ciphertext IS NULL OR p_verifier_nonce IS NULL THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514',
      MESSAGE = 'SYNC_MIGRATION_VERIFIER_REQUIRED';
  END IF;

  IF (p_encrypted_api_keys IS NULL) <> (p_api_keys_nonce IS NULL)
     OR (p_encrypted_model_settings IS NULL) <> (p_model_settings_nonce IS NULL)
     OR (p_encrypted_web_search_settings IS NULL) <> (p_web_search_settings_nonce IS NULL)
     OR (p_encrypted_title_gen_settings IS NULL) <> (p_title_gen_settings_nonce IS NULL)
     OR (p_encrypted_system_prompts IS NULL) <> (p_system_prompts_nonce IS NULL)
     OR (p_encrypted_chat_retention_settings IS NULL) <>
        (p_chat_retention_settings_nonce IS NULL) THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514',
      MESSAGE = 'SYNC_MIGRATION_PROFILE_PAIR_INVALID';
  END IF;

  PERFORM pg_catalog.set_config(
    'unboundchat.sync_encryption_transition',
    'migrate',
    TRUE
  );

  UPDATE public.user_sync_profiles
  SET verifier_ciphertext = p_verifier_ciphertext,
      verifier_nonce = p_verifier_nonce,
      encrypted_api_keys = p_encrypted_api_keys,
      api_keys_nonce = p_api_keys_nonce,
      encrypted_model_settings = p_encrypted_model_settings,
      model_settings_nonce = p_model_settings_nonce,
      encrypted_web_search_settings = p_encrypted_web_search_settings,
      web_search_settings_nonce = p_web_search_settings_nonce,
      encrypted_title_gen_settings = p_encrypted_title_gen_settings,
      title_gen_settings_nonce = p_title_gen_settings_nonce,
      encrypted_system_prompts = p_encrypted_system_prompts,
      system_prompts_nonce = p_system_prompts_nonce,
      encrypted_chat_retention_settings = p_encrypted_chat_retention_settings,
      chat_retention_settings_nonce = p_chat_retention_settings_nonce,
      updated_at = pg_catalog.now()
  WHERE id = current_user_id
    AND COALESCE(is_deleted, FALSE) = FALSE
    AND updated_at = p_profile_updated_at;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514',
      MESSAGE = 'SYNC_MIGRATION_PROFILE_REQUIRED';
  END IF;

  UPDATE public.sync_account_ciphertext_epochs
  SET ciphertext_version = 2,
      migration_state = 'stable',
      migration_session_id = NULL,
      migration_started_at = NULL,
      updated_at = pg_catalog.now()
  WHERE user_id = current_user_id;

  PERFORM pg_catalog.set_config(
    'unboundchat.sync_encryption_transition',
    '',
    TRUE
  );
  RETURN TRUE;
END;
$$;


-- Keep the existing epoch-completion gate while admitting validated physical
-- generation keys. All profile/session/ciphertext CAS checks remain unchanged.
CREATE OR REPLACE FUNCTION public.complete_aad_sync_ciphertext_migration(
  p_verifier_ciphertext TEXT,
  p_verifier_nonce TEXT,
  p_profile_updated_at TIMESTAMPTZ,
  p_encrypted_api_keys TEXT,
  p_api_keys_nonce TEXT,
  p_encrypted_model_settings TEXT,
  p_model_settings_nonce TEXT,
  p_encrypted_web_search_settings TEXT,
  p_web_search_settings_nonce TEXT,
  p_encrypted_title_gen_settings TEXT,
  p_title_gen_settings_nonce TEXT,
  p_encrypted_system_prompts TEXT,
  p_system_prompts_nonce TEXT,
  p_encrypted_chat_retention_settings TEXT,
  p_chat_retention_settings_nonce TEXT,
  p_legacy_blob_count INTEGER
)
RETURNS BOOLEAN
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_user_id UUID := auth.uid();
  current_session_id UUID := public.sync_current_session_id();
  epoch public.sync_account_ciphertext_epochs%ROWTYPE;
  table_name TEXT;
  ciphertext_column TEXT;
  has_legacy BOOLEAN;
  value TEXT;
BEGIN
  IF current_user_id IS NULL OR current_session_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;
  LOCK TABLE
    public.sync_attachments,
    public.sync_tool_data,
    public.sync_agent_memories,
    public.sync_agent_runs,
    public.sync_agent_skills,
    public.sync_agent_skill_files,
    public.sync_tasks,
    public.sync_workspace_files,
    public.sync_messages,
    public.sync_conversations,
    public.sync_folders
  IN SHARE ROW EXCLUSIVE MODE;
  PERFORM public.lock_sync_ciphertext_account(current_user_id);
  IF NOT public.is_sync_ciphertext_generation_bound_current(current_user_id) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;
  SELECT * INTO epoch
  FROM public.sync_account_ciphertext_epochs
  WHERE user_id = current_user_id
  FOR UPDATE;
  IF NOT FOUND OR epoch.ciphertext_version <> 2
     OR epoch.migration_state <> 'migrating'
     OR epoch.migration_session_id <> current_session_id
     OR NOT public.sync_session_supports_ciphertext_format(current_user_id, 3)
  THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;
  IF p_legacy_blob_count IS DISTINCT FROM 0 THEN
    RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'LEGACY_SYNC_BLOB_REMAINS';
  END IF;

  FOREACH table_name IN ARRAY ARRAY[
    'sync_folders', 'sync_conversations', 'sync_messages',
    'sync_tool_data', 'sync_agent_memories', 'sync_agent_runs',
    'sync_agent_skills',
    'sync_agent_skill_files',
    'sync_tasks',
    'sync_workspace_files',
    'sync_attachments'
  ] LOOP
    ciphertext_column := CASE WHEN table_name = 'sync_attachments'
      THEN 'encrypted_metadata' ELSE 'encrypted_data' END;
    EXECUTE pg_catalog.format(
      'SELECT EXISTS (SELECT 1 FROM public.%I WHERE user_id = $1 '
      'AND (%I IS NULL OR %I NOT LIKE ''v3:%%''))',
      table_name, ciphertext_column, ciphertext_column
    ) INTO has_legacy USING current_user_id;
    IF has_legacy THEN
      RAISE EXCEPTION USING
        ERRCODE = '23514',
        MESSAGE = 'LEGACY_SYNC_CIPHERTEXT_REMAINS',
        DETAIL = pg_catalog.format('table=%s', table_name);
    END IF;
  END LOOP;
  IF EXISTS (
    SELECT 1 FROM public.sync_attachments
    WHERE user_id = current_user_id AND storage_path IS NOT NULL
      AND storage_path NOT LIKE current_user_id::TEXT || '/%/v3/file.bin'
  ) THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514', MESSAGE = 'LEGACY_SYNC_BLOB_PATH_REMAINS';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.sync_workspace_files
    WHERE user_id = current_user_id AND blob_path IS NOT NULL
      AND (NOT public.is_owned_sync_workspace_blob_path(blob_path,current_user_id)
           OR blob_path NOT LIKE '%/v3/file.bin')
  ) THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514', MESSAGE = 'LEGACY_SYNC_BLOB_PATH_REMAINS';
  END IF;
  FOREACH value IN ARRAY ARRAY[
    p_verifier_ciphertext,
    p_encrypted_api_keys,
    p_encrypted_model_settings,
    p_encrypted_web_search_settings,
    p_encrypted_title_gen_settings,
    p_encrypted_system_prompts,
    p_encrypted_chat_retention_settings
  ] LOOP
    IF value IS NOT NULL AND value NOT LIKE 'v3:%' THEN
      RAISE EXCEPTION USING
        ERRCODE = '23514', MESSAGE = 'LEGACY_SYNC_PROFILE_CIPHERTEXT_REMAINS';
    END IF;
  END LOOP;
  IF p_verifier_ciphertext IS NULL OR p_verifier_nonce IS NULL THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514', MESSAGE = 'SYNC_MIGRATION_VERIFIER_REQUIRED';
  END IF;
  IF (p_encrypted_api_keys IS NULL) <> (p_api_keys_nonce IS NULL)
     OR (p_encrypted_model_settings IS NULL) <> (p_model_settings_nonce IS NULL)
     OR (p_encrypted_web_search_settings IS NULL) <>
        (p_web_search_settings_nonce IS NULL)
     OR (p_encrypted_title_gen_settings IS NULL) <>
        (p_title_gen_settings_nonce IS NULL)
     OR (p_encrypted_system_prompts IS NULL) <>
        (p_system_prompts_nonce IS NULL)
     OR (p_encrypted_chat_retention_settings IS NULL) <>
        (p_chat_retention_settings_nonce IS NULL) THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514', MESSAGE = 'SYNC_MIGRATION_PROFILE_PAIR_INVALID';
  END IF;

  PERFORM pg_catalog.set_config(
    'unboundchat.sync_encryption_transition', 'migrate', TRUE
  );
  UPDATE public.user_sync_profiles
  SET verifier_ciphertext = p_verifier_ciphertext,
      verifier_nonce = p_verifier_nonce,
      encrypted_api_keys = p_encrypted_api_keys,
      api_keys_nonce = p_api_keys_nonce,
      encrypted_model_settings = p_encrypted_model_settings,
      model_settings_nonce = p_model_settings_nonce,
      encrypted_web_search_settings = p_encrypted_web_search_settings,
      web_search_settings_nonce = p_web_search_settings_nonce,
      encrypted_title_gen_settings = p_encrypted_title_gen_settings,
      title_gen_settings_nonce = p_title_gen_settings_nonce,
      encrypted_system_prompts = p_encrypted_system_prompts,
      system_prompts_nonce = p_system_prompts_nonce,
      encrypted_chat_retention_settings = p_encrypted_chat_retention_settings,
      chat_retention_settings_nonce = p_chat_retention_settings_nonce,
      updated_at = pg_catalog.now()
  WHERE id = current_user_id
    AND COALESCE(is_deleted, FALSE) = FALSE
    AND updated_at = p_profile_updated_at;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514', MESSAGE = 'SYNC_MIGRATION_PROFILE_REQUIRED';
  END IF;
  UPDATE public.sync_account_ciphertext_epochs
  SET ciphertext_version = 3,
      migration_state = 'stable',
      migration_session_id = NULL,
      migration_started_at = NULL,
      updated_at = pg_catalog.now()
  WHERE user_id = current_user_id
    AND ciphertext_version = 2
    AND migration_state = 'migrating'
    AND migration_session_id = current_session_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;
  PERFORM pg_catalog.set_config(
    'unboundchat.sync_encryption_transition', '', TRUE
  );
  RETURN TRUE;
END;
$$;

-- Bound the debt view and use indexed live-pointer checks, including after a
-- client restart. Current bytes are deliberately not cleanup obligations.
CREATE INDEX sync_attachments_live_blob_idx ON public.sync_attachments(user_id,storage_path)
 WHERE NOT is_deleted AND storage_path IS NOT NULL;
CREATE INDEX sync_workspace_files_live_blob_idx ON public.sync_workspace_files(user_id,blob_path)
 WHERE NOT is_deleted AND blob_path IS NOT NULL;
CREATE FUNCTION public.get_own_sync_blob_cleanup_status()
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE owner UUID:=auth.uid(); pending INT;
BEGIN
 IF owner IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_cleanup_denied'; END IF;
 LOCK TABLE public.sync_session_reset_generations IN SHARE ROW EXCLUSIVE MODE NOWAIT;
 PERFORM 1 FROM public.user_sync_profiles WHERE id=owner FOR SHARE NOWAIT;
 IF NOT public.is_sync_read_format_compatible(owner) OR NOT public.is_current_sync_session_generation(owner) THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sync_blob_cleanup_denied';
 END IF;
 SELECT count(*) INTO pending FROM (
  SELECT 1 FROM public.sync_blob_cleanup_jobs jobs
   JOIN public.sync_blob_upload_reservations reservations
    ON reservations.user_id=jobs.user_id AND reservations.storage_key=jobs.storage_key
   WHERE jobs.user_id=owner AND (reservations.claimed_at IS NOT NULL OR reservations.published_at IS NULL)
   AND NOT EXISTS(SELECT 1 FROM public.sync_attachments WHERE user_id=owner AND storage_path=jobs.storage_key AND NOT is_deleted)
   AND NOT EXISTS(SELECT 1 FROM public.sync_workspace_files WHERE user_id=owner AND blob_path=jobs.storage_key AND NOT is_deleted)
  LIMIT 4097
 ) bounded;
 RETURN jsonb_build_object('pending',pending);
END $$;
REVOKE ALL ON FUNCTION public.get_own_sync_blob_cleanup_status() FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.get_own_sync_blob_cleanup_status() TO authenticated;

COMMIT;
