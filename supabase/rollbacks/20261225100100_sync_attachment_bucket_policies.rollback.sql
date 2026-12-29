-- SPDX-License-Identifier: MIT
-- Let clients write to the older attachment bucket directly again.
BEGIN;
SET LOCAL lock_timeout = '500ms';
CREATE POLICY "Users can upload own sync attachments" ON storage.objects
FOR INSERT TO authenticated WITH CHECK (
  bucket_id = 'sync-attachments'
  AND (storage.foldername(name))[1] = (SELECT auth.uid())::TEXT
  AND public.can_user_sync((SELECT auth.uid()))
  AND public.is_sync_profile_active((SELECT auth.uid()))
);
CREATE POLICY "Users can update own sync attachments" ON storage.objects
FOR UPDATE TO authenticated USING (
  bucket_id = 'sync-attachments'
  AND (storage.foldername(name))[1] = (SELECT auth.uid())::TEXT
  AND public.is_sync_read_format_compatible((SELECT auth.uid()))
) WITH CHECK (
  bucket_id = 'sync-attachments'
  AND (storage.foldername(name))[1] = (SELECT auth.uid())::TEXT
  AND public.can_user_sync((SELECT auth.uid()))
  AND public.is_sync_profile_active((SELECT auth.uid()))
);
COMMIT;
