-- SPDX-License-Identifier: MIT
-- Scheduler attempts are independent of fenced saga progress: even a rejected
-- lease must yield its place to work that has not yet had a scheduling turn.
BEGIN;

CREATE TABLE private.account_deletion_scheduler_attempts (
  operation_id UUID PRIMARY KEY
    REFERENCES public.account_deletion_receipts(operation_id) ON DELETE CASCADE,
  last_selected_at TIMESTAMPTZ NOT NULL,
  next_attempt_at TIMESTAMPTZ NOT NULL,
  CHECK (next_attempt_at >= last_selected_at)
);
ALTER TABLE private.account_deletion_scheduler_attempts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.account_deletion_scheduler_attempts
  FROM PUBLIC, anon, authenticated, service_role;
CREATE INDEX account_deletion_scheduler_attempts_due_idx
  ON private.account_deletion_scheduler_attempts(next_attempt_at, operation_id);

CREATE OR REPLACE FUNCTION public.list_due_account_deletions()
RETURNS SETOF public.account_deletion_receipts
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  selection_time TIMESTAMPTZ := pg_catalog.clock_timestamp();
BEGIN
  PERFORM public.require_account_deletion_service_role();
  RETURN QUERY
    WITH candidates AS MATERIALIZED (
      SELECT receipt.*,
        COALESCE(attempt.next_attempt_at, receipt.updated_at) AS due_at
      FROM public.account_deletion_receipts AS receipt
      LEFT JOIN private.account_deletion_scheduler_attempts AS attempt
        USING (operation_id)
      WHERE receipt.status <> 'completed'
        AND receipt.quiesce_until <= selection_time
        AND (receipt.lease_token IS NULL
          OR receipt.lease_expires_at <= selection_time)
        AND (attempt.operation_id IS NULL OR attempt.next_attempt_at <= selection_time)
      ORDER BY due_at, receipt.operation_id
      LIMIT 5
      FOR UPDATE OF receipt SKIP LOCKED
    ), selected AS (
      INSERT INTO private.account_deletion_scheduler_attempts AS attempt
        (operation_id, last_selected_at, next_attempt_at)
      SELECT operation_id, selection_time, selection_time + INTERVAL '5 minutes'
      FROM candidates
      ON CONFLICT (operation_id) DO UPDATE
        SET last_selected_at = EXCLUDED.last_selected_at,
            next_attempt_at = EXCLUDED.next_attempt_at
        -- Recheck after a concurrent selector commits, even if this statement
        -- took its snapshot before that selector released the receipt lock.
        WHERE attempt.next_attempt_at <= selection_time
      RETURNING operation_id
    )
    SELECT receipt.* FROM candidates AS candidate
    JOIN selected USING (operation_id)
    JOIN public.account_deletion_receipts AS receipt USING (operation_id)
    ORDER BY candidate.due_at, candidate.operation_id;
END;
$$;
REVOKE ALL ON FUNCTION public.list_due_account_deletions()
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.list_due_account_deletions() TO service_role;

COMMIT;
