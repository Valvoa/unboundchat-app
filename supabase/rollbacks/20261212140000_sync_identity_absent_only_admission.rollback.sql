-- SPDX-License-Identifier: MIT
-- Remove the absent-only first identity endpoint. Profiles it admitted stay;
-- initialize_own_sync_encryption_v3 and the rollout stage are unchanged.
-- Reapply the migration to restore the endpoint.
BEGIN;
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
SET LOCAL lock_timeout = '5s';

SELECT pg_catalog.pg_advisory_xact_lock(
  pg_catalog.hashtextextended('unboundchat.sync_identity_rollout', 0)
);

DROP FUNCTION IF EXISTS public.admit_first_sync_encryption_identity(UUID, TEXT, TEXT, TEXT);

NOTIFY pgrst, 'reload schema';
COMMIT;
