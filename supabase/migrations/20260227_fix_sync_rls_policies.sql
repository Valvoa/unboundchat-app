-- SPDX-License-Identifier: MIT
-- ============================================================
-- Fix: Nuclear-Drop Old RLS Policies on Core Sync Tables
-- ============================================================
-- The original sync tables (sync_conversations, sync_messages,
-- sync_attachments) were created via the Supabase dashboard, so
-- their policies have auto-generated names like:
--   "Enable insert for authenticated users only"
--
-- The subscription gate migration (20260226) dropped policies by
-- specific names ("Users can insert own conversations") which
-- didn't match → the DROP was a no-op, and a SECOND permissive
-- policy was created alongside the old one.
--
-- PostgreSQL permissive policies use OR logic: if ANY passes,
-- access is granted. The old dashboard policy (no subscription
-- check) always passes, bypassing the gate entirely.
--
-- This migration dynamically finds and drops ALL existing
-- INSERT/UPDATE policies on the affected tables, then recreates
-- only the subscription-gated versions.
-- ============================================================

-- ---- sync_conversations: drop ALL INSERT/UPDATE policies ----
DO $$
DECLARE
  pol RECORD;
BEGIN
  FOR pol IN
    SELECT policyname FROM pg_policies
    WHERE tablename = 'sync_conversations'
      AND schemaname = 'public'
      AND cmd IN ('INSERT', 'UPDATE')
  LOOP
    EXECUTE format(
      'DROP POLICY IF EXISTS %I ON sync_conversations', pol.policyname
    );
    RAISE NOTICE 'Dropped policy % on sync_conversations', pol.policyname;
  END LOOP;
END $$;

-- Recreate with subscription gate
CREATE POLICY "Users can insert own conversations" ON sync_conversations
  FOR INSERT
  WITH CHECK (auth.uid() = user_id AND public.can_user_sync(auth.uid()));

CREATE POLICY "Users can update own conversations" ON sync_conversations
  FOR UPDATE
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id AND public.can_user_sync(auth.uid()));

-- ---- sync_messages: drop ALL INSERT/UPDATE policies ----
DO $$
DECLARE
  pol RECORD;
BEGIN
  FOR pol IN
    SELECT policyname FROM pg_policies
    WHERE tablename = 'sync_messages'
      AND schemaname = 'public'
      AND cmd IN ('INSERT', 'UPDATE')
  LOOP
    EXECUTE format(
      'DROP POLICY IF EXISTS %I ON sync_messages', pol.policyname
    );
    RAISE NOTICE 'Dropped policy % on sync_messages', pol.policyname;
  END LOOP;
END $$;

CREATE POLICY "Users can insert own messages" ON sync_messages
  FOR INSERT
  WITH CHECK (auth.uid() = user_id AND public.can_user_sync(auth.uid()));

CREATE POLICY "Users can update own messages" ON sync_messages
  FOR UPDATE
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id AND public.can_user_sync(auth.uid()));

-- ---- sync_attachments: drop ALL INSERT/UPDATE policies ----
DO $$
DECLARE
  pol RECORD;
BEGIN
  FOR pol IN
    SELECT policyname FROM pg_policies
    WHERE tablename = 'sync_attachments'
      AND schemaname = 'public'
      AND cmd IN ('INSERT', 'UPDATE')
  LOOP
    EXECUTE format(
      'DROP POLICY IF EXISTS %I ON sync_attachments', pol.policyname
    );
    RAISE NOTICE 'Dropped policy % on sync_attachments', pol.policyname;
  END LOOP;
END $$;

CREATE POLICY "Users can insert own attachments" ON sync_attachments
  FOR INSERT
  WITH CHECK (auth.uid() = user_id AND public.can_user_sync(auth.uid()));

CREATE POLICY "Users can update own attachments" ON sync_attachments
  FOR UPDATE
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id AND public.can_user_sync(auth.uid()));

-- ---- sync_folders: drop ALL INSERT/UPDATE/ALL policies (if table exists) ----
-- Note: sync_folders had a dashboard-created ALL policy ("Users can manage
-- their own folders") which also bypassed the subscription gate.
DO $$
DECLARE
  pol RECORD;
BEGIN
  IF EXISTS (
    SELECT 1 FROM pg_tables
    WHERE schemaname = 'public' AND tablename = 'sync_folders'
  ) THEN
    -- Drop INSERT, UPDATE, and ALL policies (ALL covers all commands)
    FOR pol IN
      SELECT policyname FROM pg_policies
      WHERE tablename = 'sync_folders'
        AND schemaname = 'public'
        AND cmd IN ('INSERT', 'UPDATE', 'ALL')
    LOOP
      EXECUTE format(
        'DROP POLICY IF EXISTS %I ON sync_folders', pol.policyname
      );
      RAISE NOTICE 'Dropped policy % on sync_folders', pol.policyname;
    END LOOP;

    -- Recreate per-command policies (the ALL policy was providing SELECT/DELETE)
    CREATE POLICY "Users can insert own folders" ON sync_folders
      FOR INSERT
      WITH CHECK (auth.uid() = user_id AND public.can_user_sync(auth.uid()));

    CREATE POLICY "Users can update own folders" ON sync_folders
      FOR UPDATE
      USING (auth.uid() = user_id)
      WITH CHECK (auth.uid() = user_id AND public.can_user_sync(auth.uid()));

    CREATE POLICY "Users can view own folders" ON sync_folders
      FOR SELECT
      USING (auth.uid() = user_id);

    CREATE POLICY "Users can delete own folders" ON sync_folders
      FOR DELETE
      USING (auth.uid() = user_id);
  END IF;
END $$;

-- ============================================================
-- Diagnostic: audit view to verify final policy state
-- Run: SELECT * FROM sync_policy_audit;
-- ============================================================
CREATE OR REPLACE VIEW sync_policy_audit AS
SELECT tablename, policyname, permissive, cmd, qual, with_check
FROM pg_policies
WHERE schemaname = 'public'
  AND tablename LIKE 'sync_%'
ORDER BY tablename, cmd, policyname;
