-- SPDX-License-Identifier: MIT
-- The cleanup dispatcher selects its request header by key format.
-- Keep authorization_secret_name and all credentials in Vault. New secrets use
-- apikey; existing Vault Bearer values keep the legacy dispatcher path working.
BEGIN;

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
    headers:=CASE WHEN left(worker_authorization,10)='sb_secret_'
      THEN jsonb_build_object('Content-Type','application/json','apikey',worker_authorization)
      ELSE jsonb_build_object('Content-Type','application/json','Authorization',worker_authorization) END,
    timeout_milliseconds:=3000) INTO worker_request_id;
  -- This is the actual queued request identity, not a completion receipt.
  -- The restricted operator can correlate its passive response read exactly.
  UPDATE private.sync_blob_cleanup_configuration SET last_dispatch=now(),
    last_request_id=worker_request_id,last_status='dispatched' WHERE id=1;
  RETURN 'dispatched';
END $$;


COMMIT;
