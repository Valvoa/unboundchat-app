-- SPDX-License-Identifier: MIT
-- Rolls back the pending reset status RPC after a committed apply.
-- Never applied automatically; only on the operator's announced rollback.
-- When rolling back the agent-run write policies too, run that rollback first.
-- Verify PostgREST schema cache reload after commit.
BEGIN;
SET LOCAL lock_timeout = '5s';

DROP FUNCTION public.get_own_sync_pending_reset_status(json);

NOTIFY pgrst, 'reload schema';
COMMIT;
