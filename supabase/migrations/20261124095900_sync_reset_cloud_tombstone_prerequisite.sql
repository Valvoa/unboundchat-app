-- SPDX-License-Identifier: MIT
-- Prerequisite of 20261124100000: private.sync_reset_deletion_admitted is a
-- LANGUAGE sql function that reads this deny list, so the table must exist when
-- that file is applied, also where the Cloud batch (20261023120000,
-- 20261101000000, ...) comes later.
-- Same definition and access as in 20261101000000, which now creates it only
-- if missing. Empty table, no client access; a no-op where Cloud ran first.
BEGIN;
SET LOCAL lock_timeout = '5s';
CREATE TABLE IF NOT EXISTS public.cloud_account_tombstones (
  account_id uuid PRIMARY KEY,
  retired_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.cloud_account_tombstones ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS live_device_session ON public.cloud_account_tombstones;
REVOKE ALL ON public.cloud_account_tombstones FROM PUBLIC,anon,authenticated,service_role;
COMMIT;
