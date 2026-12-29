-- SPDX-License-Identifier: MIT
-- Clients upload through signed addresses only. Reading and deleting older objects
-- in this bucket stays open. Kept apart from the storage limit, so that the lock on
-- storage.objects is never awaited while the sync tables are locked.
BEGIN;
SET LOCAL lock_timeout = '500ms';
DROP POLICY "Users can upload own sync attachments" ON storage.objects;
DROP POLICY "Users can update own sync attachments" ON storage.objects;
COMMIT;
