-- SPDX-License-Identifier: MIT
-- Restore the subscription gate on sync-profile updates.
--
-- The user_sync_profiles UPDATE policy omitted the can_user_sync gate already
-- enforced by INSERT. An unpaid or lapsed user with an existing profile row
-- could therefore update and re-sync encrypted API keys and settings,
-- bypassing the paid gate.

DROP POLICY IF EXISTS "Users can update own sync profile"
  ON public.user_sync_profiles;

CREATE POLICY "Users can update own sync profile"
  ON public.user_sync_profiles FOR UPDATE TO authenticated
  USING (
    id = (SELECT auth.uid())
    AND public.is_current_sync_session_generation((SELECT auth.uid()))
    AND public.can_user_sync((SELECT auth.uid()))
  )
  WITH CHECK (
    id = (SELECT auth.uid())
    AND public.is_current_sync_session_generation((SELECT auth.uid()))
    AND public.can_user_sync((SELECT auth.uid()))
  );
