-- SPDX-License-Identifier: MIT
-- Run after 20261225100000_sync_storage_limits.rollback.sql.
BEGIN;
SET LOCAL lock_timeout = '500ms';
ALTER TABLE public.sync_blob_upload_reservations DROP COLUMN size_bytes;
COMMIT;
