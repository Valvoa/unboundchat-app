-- SPDX-License-Identifier: MIT
-- Migration: Sync Tool Data Table
-- Date: 2026-02-05
-- Purpose: Cloud sync table for conversation-scoped tool data (persistent memory)
--          Stores encrypted tool data records that sync across devices

-- ============================================================================
-- TABLE: sync_tool_data
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.sync_tool_data (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  sync_id TEXT NOT NULL,
  conversation_sync_id TEXT NOT NULL,

  -- Encrypted payload (AES-256-GCM)
  encrypted_data TEXT NOT NULL,
  nonce TEXT NOT NULL,

  -- Sync metadata
  is_deleted BOOLEAN DEFAULT FALSE,
  revision INT DEFAULT 1,

  -- Timestamps
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW(),

  -- Unique constraint for upsert
  UNIQUE (user_id, sync_id)
);

-- Index for efficient querying by conversation
CREATE INDEX IF NOT EXISTS idx_sync_tool_data_conversation
  ON sync_tool_data(user_id, conversation_sync_id);

-- Index for incremental pull
CREATE INDEX IF NOT EXISTS idx_sync_tool_data_updated
  ON sync_tool_data(user_id, updated_at);

-- ============================================================================
-- ROW LEVEL SECURITY
-- ============================================================================

ALTER TABLE sync_tool_data ENABLE ROW LEVEL SECURITY;

-- Users can only see their own tool data
CREATE POLICY "Users can select own tool data" ON sync_tool_data
  FOR SELECT
  TO authenticated
  USING (auth.uid() = user_id);

-- Users can only insert their own tool data
CREATE POLICY "Users can insert own tool data" ON sync_tool_data
  FOR INSERT
  TO authenticated
  WITH CHECK (auth.uid() = user_id);

-- Users can only update their own tool data
CREATE POLICY "Users can update own tool data" ON sync_tool_data
  FOR UPDATE
  TO authenticated
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);

-- Users can only delete their own tool data
CREATE POLICY "Users can delete own tool data" ON sync_tool_data
  FOR DELETE
  TO authenticated
  USING (auth.uid() = user_id);

-- ============================================================================
-- TRIGGER: Cascade conversation delete to tool data
-- ============================================================================
-- When a conversation is marked as deleted, automatically mark all its
-- tool data records as deleted

CREATE OR REPLACE FUNCTION cascade_conversation_delete_tool_data()
RETURNS TRIGGER AS $$
BEGIN
  IF NEW.is_deleted = true AND OLD.is_deleted = false THEN
    UPDATE sync_tool_data
    SET is_deleted = true, updated_at = NOW()
    WHERE conversation_sync_id = NEW.sync_id
      AND user_id = NEW.user_id
      AND is_deleted = false;
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS trigger_cascade_conversation_delete_tool_data ON sync_conversations;
CREATE TRIGGER trigger_cascade_conversation_delete_tool_data
  AFTER UPDATE OF is_deleted ON sync_conversations
  FOR EACH ROW
  WHEN (NEW.is_deleted = true AND OLD.is_deleted = false)
  EXECUTE FUNCTION cascade_conversation_delete_tool_data();
