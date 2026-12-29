-- SPDX-License-Identifier: MIT
-- Room for the signed length of an upload. It stands alone because the exclusive
-- lock on this table must not be held together with any other table lock.
BEGIN;
SET LOCAL lock_timeout = '500ms';
ALTER TABLE public.sync_blob_upload_reservations ADD COLUMN size_bytes BIGINT;
COMMIT;
