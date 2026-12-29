-- SPDX-License-Identifier: MIT
-- Advance already-authorized deletions after quiesce even when the app is gone.
-- Selection confers no authority: the worker still takes the saga's fenced lease.
BEGIN;

CREATE EXTENSION IF NOT EXISTS pg_cron;
CREATE EXTENSION IF NOT EXISTS pg_net;

CREATE INDEX IF NOT EXISTS account_deletion_receipts_scheduler_due_idx
  ON public.account_deletion_receipts(updated_at, operation_id)
  WHERE status <> 'completed';

CREATE OR REPLACE FUNCTION public.list_due_account_deletions()
RETURNS SETOF public.account_deletion_receipts
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  PERFORM public.require_account_deletion_service_role();
  RETURN QUERY SELECT receipt.*
    FROM public.account_deletion_receipts AS receipt
    WHERE receipt.status <> 'completed'
      AND receipt.quiesce_until <= pg_catalog.clock_timestamp()
      AND (receipt.lease_token IS NULL
        OR receipt.lease_expires_at <= pg_catalog.clock_timestamp())
    -- Failed/pending work moves behind receipts not recently attempted. Do not
    -- filter by the app's retry budget: operator-repaired work must recover too.
    ORDER BY receipt.updated_at, receipt.operation_id
    LIMIT 5;
END;
$$;
REVOKE ALL ON FUNCTION public.list_due_account_deletions()
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.list_due_account_deletions() TO service_role;

CREATE SCHEMA IF NOT EXISTS private;
CREATE TABLE IF NOT EXISTS private.account_deletion_scheduler_configuration (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  worker_url TEXT NOT NULL DEFAULT '',
  last_dispatch TIMESTAMPTZ,
  last_request_id BIGINT,
  last_status TEXT NOT NULL DEFAULT 'unconfigured'
);
INSERT INTO private.account_deletion_scheduler_configuration(id) VALUES (1)
  ON CONFLICT (id) DO NOTHING;
REVOKE ALL ON private.account_deletion_scheduler_configuration
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.dispatch_account_deletion_scheduler()
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  config private.account_deletion_scheduler_configuration%ROWTYPE;
  scheduler_secret TEXT;
  secret_count BIGINT;
  request_id BIGINT;
BEGIN
  -- Serialize enqueues only; HTTP is asynchronous and receipts own processing
  -- leases. Overlapping workers cannot bypass their normal saga fencing.
  SELECT * INTO config FROM private.account_deletion_scheduler_configuration
    WHERE id = 1 FOR UPDATE NOWAIT;
  IF NOT FOUND THEN RETURN 'unconfigured'; END IF;
  IF config.worker_url = '' THEN
    UPDATE private.account_deletion_scheduler_configuration
      SET last_status = 'unconfigured' WHERE id = 1;
    RETURN 'unconfigured';
  END IF;
  IF config.worker_url !~ '^https://[^/]+/functions/v1/delete-user/advance-due$' THEN
    UPDATE private.account_deletion_scheduler_configuration
      SET last_status = 'invalid_url' WHERE id = 1;
    RETURN 'invalid_url';
  END IF;
  BEGIN
    EXECUTE 'SELECT count(*), min(decrypted_secret) FROM vault.decrypted_secrets WHERE name=$1'
      INTO secret_count, scheduler_secret USING 'account_deletion_scheduler_secret';
  EXCEPTION WHEN undefined_table OR invalid_schema_name THEN
    secret_count := 0;
  END;
  IF secret_count <> 1 OR scheduler_secret IS NULL
      OR pg_catalog.octet_length(scheduler_secret) < 32 THEN
    UPDATE private.account_deletion_scheduler_configuration
      SET last_status = 'missing_authorization' WHERE id = 1;
    RETURN 'missing_authorization';
  END IF;
  BEGIN
    SELECT net.http_post(
      url := config.worker_url,
      headers := pg_catalog.jsonb_build_object(
        'Content-Type', 'application/json',
        'Authorization', 'Bearer ' || scheduler_secret
      ),
      body := '{}'::JSONB,
      timeout_milliseconds := 120000
    ) INTO request_id;
  EXCEPTION WHEN OTHERS THEN
    -- Never expose provider messages or injected authorization. The next cron
    -- tick retries enqueue; the receipt itself is unaffected by delivery.
    UPDATE private.account_deletion_scheduler_configuration
      SET last_status = 'enqueue_failed' WHERE id = 1;
    RETURN 'enqueue_failed';
  END;
  UPDATE private.account_deletion_scheduler_configuration
    SET last_dispatch = pg_catalog.clock_timestamp(), last_request_id = request_id,
        last_status = 'dispatched' WHERE id = 1;
  RETURN 'dispatched';
EXCEPTION WHEN lock_not_available THEN
  RETURN 'dispatch_busy';
END;
$$;
REVOKE ALL ON FUNCTION public.dispatch_account_deletion_scheduler()
  FROM PUBLIC, anon, authenticated, service_role;

-- pg_net's runtime queue contains the injected bearer; application roles must
-- never be able to inspect it. Platform operators remain privileged.
DO $$ BEGIN
  IF pg_catalog.to_regclass('net.http_request_queue') IS NOT NULL THEN
    REVOKE ALL ON net.http_request_queue FROM PUBLIC, anon, authenticated;
  END IF;
END $$;

SELECT cron.unschedule('unboundchat-account-deletion-v1')
  WHERE EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'unboundchat-account-deletion-v1');
SELECT cron.schedule('unboundchat-account-deletion-v1', '*/5 * * * *',
  $job$SELECT public.dispatch_account_deletion_scheduler();$job$);

COMMIT;
