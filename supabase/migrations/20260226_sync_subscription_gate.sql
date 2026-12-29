-- SPDX-License-Identifier: MIT
-- ============================================================
-- Sync Subscription Gate (Server-Side RLS Enforcement)
-- ============================================================
-- Adds server-side enforcement so sync writes (INSERT/UPDATE)
-- require an active subscription. SELECTs and DELETEs remain
-- open so expired users can still pull their data and clean up.
--
-- This mirrors the client-side `canUseSync` logic but enforces
-- it at the database level to prevent bypass via modified
-- clients or direct API calls.
-- ============================================================

-- 1. Helper function: can_user_sync(user_id)
-- Returns TRUE if the user has sync access from any source.
-- STABLE SECURITY DEFINER: runs as owner, cacheable within transaction.
CREATE OR REPLACE FUNCTION public.can_user_sync(check_user_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  sub RECORD;
BEGIN
  -- Single indexed lookup on user_subscriptions(user_id) UNIQUE constraint
  SELECT
    is_pro,
    status,
    subscription_expires_at,
    has_promo_access,
    promo_access_expires_at,
    trial_expires_at
  INTO sub
  FROM user_subscriptions
  WHERE user_id = check_user_id;

  -- No subscription record at all → no sync access
  IF NOT FOUND THEN
    RETURN FALSE;
  END IF;

  -- 1. Active paid subscription
  IF sub.is_pro = TRUE AND sub.status IN ('active', 'cancelled', 'grace_period') THEN
    RETURN TRUE;
  END IF;

  -- 2. Valid promo access (not expired, or no expiry = forever)
  IF sub.has_promo_access = TRUE AND (
    sub.promo_access_expires_at IS NULL OR
    sub.promo_access_expires_at > NOW()
  ) THEN
    RETURN TRUE;
  END IF;

  -- 3. Active trial
  IF sub.trial_expires_at IS NOT NULL AND sub.trial_expires_at > NOW() THEN
    RETURN TRUE;
  END IF;

  -- 4. 7-day sync grace period after subscription expiration
  IF sub.subscription_expires_at IS NOT NULL AND
     sub.subscription_expires_at + INTERVAL '7 days' > NOW() THEN
    RETURN TRUE;
  END IF;

  -- 5. 7-day grace period after promo access expiration (promo revoked/expired)
  IF sub.has_promo_access = FALSE AND
     sub.promo_access_expires_at IS NOT NULL AND
     sub.promo_access_expires_at + INTERVAL '7 days' > NOW() THEN
    RETURN TRUE;
  END IF;

  RETURN FALSE;
END;
$$;

-- Grant execute to authenticated users (needed for RLS policy evaluation)
GRANT EXECUTE ON FUNCTION public.can_user_sync(UUID) TO authenticated;

-- ============================================================
-- 2. Update RLS policies on sync tables
-- Gate INSERT and UPDATE behind can_user_sync().
-- Keep SELECT and DELETE unchanged.
-- ============================================================

-- ---- sync_conversations ----
DROP POLICY IF EXISTS "Users can insert own conversations" ON sync_conversations;
CREATE POLICY "Users can insert own conversations" ON sync_conversations
  FOR INSERT
  WITH CHECK (auth.uid() = user_id AND public.can_user_sync(auth.uid()));

DROP POLICY IF EXISTS "Users can update own conversations" ON sync_conversations;
CREATE POLICY "Users can update own conversations" ON sync_conversations
  FOR UPDATE
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id AND public.can_user_sync(auth.uid()));

-- ---- sync_messages ----
DROP POLICY IF EXISTS "Users can insert own messages" ON sync_messages;
CREATE POLICY "Users can insert own messages" ON sync_messages
  FOR INSERT
  WITH CHECK (auth.uid() = user_id AND public.can_user_sync(auth.uid()));

DROP POLICY IF EXISTS "Users can update own messages" ON sync_messages;
CREATE POLICY "Users can update own messages" ON sync_messages
  FOR UPDATE
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id AND public.can_user_sync(auth.uid()));

-- ---- sync_attachments ----
DROP POLICY IF EXISTS "Users can insert own attachments" ON sync_attachments;
CREATE POLICY "Users can insert own attachments" ON sync_attachments
  FOR INSERT
  WITH CHECK (auth.uid() = user_id AND public.can_user_sync(auth.uid()));

DROP POLICY IF EXISTS "Users can update own attachments" ON sync_attachments;
CREATE POLICY "Users can update own attachments" ON sync_attachments
  FOR UPDATE
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id AND public.can_user_sync(auth.uid()));

-- ---- sync_folders ----
-- sync_folders may not exist yet in all environments; use IF EXISTS on DROP
-- and wrap CREATE in a DO block with existence check.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_tables WHERE schemaname = 'public' AND tablename = 'sync_folders') THEN
    -- Drop existing INSERT/UPDATE policies
    DROP POLICY IF EXISTS "Users can insert own folders" ON sync_folders;
    DROP POLICY IF EXISTS "Users can update own folders" ON sync_folders;

    -- Recreate with subscription gate
    CREATE POLICY "Users can insert own folders" ON sync_folders
      FOR INSERT
      WITH CHECK (auth.uid() = user_id AND public.can_user_sync(auth.uid()));

    CREATE POLICY "Users can update own folders" ON sync_folders
      FOR UPDATE
      USING (auth.uid() = user_id)
      WITH CHECK (auth.uid() = user_id AND public.can_user_sync(auth.uid()));
  END IF;
END
$$;

-- ---- sync_tool_data ----
DROP POLICY IF EXISTS "Users can insert own tool data" ON sync_tool_data;
CREATE POLICY "Users can insert own tool data" ON sync_tool_data
  FOR INSERT
  TO authenticated
  WITH CHECK (auth.uid() = user_id AND public.can_user_sync(auth.uid()));

DROP POLICY IF EXISTS "Users can update own tool data" ON sync_tool_data;
CREATE POLICY "Users can update own tool data" ON sync_tool_data
  FOR UPDATE
  TO authenticated
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id AND public.can_user_sync(auth.uid()));

-- ---- sync_cost_events ----
DROP POLICY IF EXISTS "Users can insert own cost events" ON sync_cost_events;
CREATE POLICY "Users can insert own cost events" ON sync_cost_events
  FOR INSERT
  WITH CHECK (auth.uid() = user_id AND public.can_user_sync(auth.uid()));

DROP POLICY IF EXISTS "Users can update own cost events" ON sync_cost_events;
CREATE POLICY "Users can update own cost events" ON sync_cost_events
  FOR UPDATE
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id AND public.can_user_sync(auth.uid()));

-- ============================================================
-- 3. Update storage policies for sync-attachments bucket
-- Gate INSERT and UPDATE behind can_user_sync().
-- Keep SELECT and DELETE unchanged.
-- ============================================================

DROP POLICY IF EXISTS "Users can upload own attachments" ON storage.objects;
CREATE POLICY "Users can upload own attachments"
  ON storage.objects FOR INSERT
  WITH CHECK (
    bucket_id = 'sync-attachments' AND
    auth.uid()::text = (storage.foldername(name))[1] AND
    public.can_user_sync(auth.uid())
  );

DROP POLICY IF EXISTS "Users can update own attachments" ON storage.objects;
CREATE POLICY "Users can update own attachments"
  ON storage.objects FOR UPDATE
  USING (
    bucket_id = 'sync-attachments' AND
    auth.uid()::text = (storage.foldername(name))[1]
  )
  WITH CHECK (
    bucket_id = 'sync-attachments' AND
    auth.uid()::text = (storage.foldername(name))[1] AND
    public.can_user_sync(auth.uid())
  );
