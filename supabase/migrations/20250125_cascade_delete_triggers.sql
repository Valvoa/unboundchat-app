-- SPDX-License-Identifier: MIT
-- Migration: Cascade Delete Triggers
-- Date: 2026-01-25
-- Purpose: Automatically cascade is_deleted flag from conversations → messages → attachments
--          Prevents orphaned cloud data (messages/attachments with deleted parents)

-- ============================================================================
-- TRIGGER 1: Cascade conversation delete to messages
-- ============================================================================
-- When a conversation is marked as deleted, automatically mark all its messages as deleted

CREATE OR REPLACE FUNCTION cascade_conversation_delete()
RETURNS TRIGGER AS $$
BEGIN
  IF NEW.is_deleted = true AND OLD.is_deleted = false THEN
    UPDATE sync_messages
    SET is_deleted = true, updated_at = NOW()
    WHERE conversation_sync_id = NEW.sync_id
      AND user_id = NEW.user_id
      AND is_deleted = false;
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- Create trigger on sync_conversations table
DROP TRIGGER IF EXISTS trigger_cascade_conversation_delete ON sync_conversations;
CREATE TRIGGER trigger_cascade_conversation_delete
  AFTER UPDATE OF is_deleted ON sync_conversations
  FOR EACH ROW
  WHEN (NEW.is_deleted = true AND OLD.is_deleted = false)
  EXECUTE FUNCTION cascade_conversation_delete();

-- ============================================================================
-- TRIGGER 2: Cascade message delete to attachments
-- ============================================================================
-- When a message is marked as deleted, automatically mark all its attachments as deleted

CREATE OR REPLACE FUNCTION cascade_message_delete()
RETURNS TRIGGER AS $$
BEGIN
  IF NEW.is_deleted = true AND OLD.is_deleted = false THEN
    UPDATE sync_attachments
    SET is_deleted = true, updated_at = NOW()
    WHERE message_sync_id = NEW.sync_id
      AND user_id = NEW.user_id
      AND is_deleted = false;
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- Create trigger on sync_messages table
DROP TRIGGER IF EXISTS trigger_cascade_message_delete ON sync_messages;
CREATE TRIGGER trigger_cascade_message_delete
  AFTER UPDATE OF is_deleted ON sync_messages
  FOR EACH ROW
  WHEN (NEW.is_deleted = true AND OLD.is_deleted = false)
  EXECUTE FUNCTION cascade_message_delete();

-- ============================================================================
-- RPC FUNCTION: One-time cleanup of historical orphan data
-- ============================================================================
-- Call via: SELECT * FROM cleanup_orphan_messages('user-uuid-here');
-- Returns: Number of messages and attachments that were marked as deleted

CREATE OR REPLACE FUNCTION cleanup_orphan_messages(p_user_id UUID)
RETURNS TABLE(cleaned_messages INT, cleaned_attachments INT) AS $$
DECLARE
  v_msg_count INT;
  v_att_count INT;
BEGIN
  -- Mark orphan messages as deleted (conversation is deleted but message is not)
  WITH updated AS (
    UPDATE sync_messages m
    SET is_deleted = true, updated_at = NOW()
    FROM sync_conversations c
    WHERE m.conversation_sync_id = c.sync_id
      AND m.user_id = c.user_id
      AND c.is_deleted = true
      AND m.is_deleted = false
      AND m.user_id = p_user_id
    RETURNING m.sync_id
  )
  SELECT COUNT(*) INTO v_msg_count FROM updated;

  -- Mark orphan attachments as deleted (message is deleted but attachment is not)
  WITH updated AS (
    UPDATE sync_attachments a
    SET is_deleted = true, updated_at = NOW()
    FROM sync_messages m
    WHERE a.message_sync_id = m.sync_id
      AND a.user_id = m.user_id
      AND m.is_deleted = true
      AND a.is_deleted = false
      AND a.user_id = p_user_id
    RETURNING a.sync_id
  )
  SELECT COUNT(*) INTO v_att_count FROM updated;

  RETURN QUERY SELECT v_msg_count, v_att_count;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- Grant execute permission to authenticated users (they can only clean their own data due to RLS)
GRANT EXECUTE ON FUNCTION cleanup_orphan_messages(UUID) TO authenticated;
