-- SPDX-License-Identifier: MIT
-- Migration: Sync Agent Memories Table
-- Date: 2026-07-05
-- Purpose: Cloud sync table for the AgentMemories entity (agent persistent memory).
--          Stores encrypted memory records that sync across devices using the
--          same encrypted-blob pattern as sync_tool_data. AgentMemories can be
--          global, project-scoped, or conversation-scoped; scope routing lives in
--          the nullable conversation_sync_id / project_sync_id columns. The server
--          never sees plaintext (encrypted_data + nonce, AES-256-GCM client-side).

-- ============================================================================
-- TABLE: sync_agent_memories
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.sync_agent_memories (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  sync_id TEXT NOT NULL,

  -- Scope routing (nullable: memories may be global, project-, or
  -- conversation-scoped). Mirrors the tool_data conversation_sync_id parent ref,
  -- but nullable because agent memories are not always conversation-bound.
  conversation_sync_id TEXT,
  project_sync_id TEXT,

  -- Encrypted payload (AES-256-GCM)
  encrypted_data TEXT NOT NULL,
  nonce TEXT NOT NULL,

  -- Sync metadata
  is_deleted BOOLEAN DEFAULT FALSE,
  revision INTEGER NOT NULL DEFAULT 1,

  -- Timestamps
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW(),

  -- Unique constraint for upsert
  UNIQUE (user_id, sync_id)
);

-- Index for incremental pull
CREATE INDEX IF NOT EXISTS idx_sync_agent_memories_updated
  ON public.sync_agent_memories(user_id, updated_at);

-- Index for querying by conversation (partial: conversation_sync_id is nullable,
-- matching the sync_cost_events nullable-parent index precedent)
CREATE INDEX IF NOT EXISTS idx_sync_agent_memories_conversation
  ON public.sync_agent_memories(user_id, conversation_sync_id)
  WHERE conversation_sync_id IS NOT NULL;

-- Index for querying by project (partial: project_sync_id is nullable)
CREATE INDEX IF NOT EXISTS idx_sync_agent_memories_project
  ON public.sync_agent_memories(user_id, project_sync_id)
  WHERE project_sync_id IS NOT NULL;

-- ============================================================================
-- ROW LEVEL SECURITY
-- ============================================================================

ALTER TABLE public.sync_agent_memories ENABLE ROW LEVEL SECURITY;

-- Users can only see their own agent memories
DROP POLICY IF EXISTS "Users can select own agent memories" ON public.sync_agent_memories;
CREATE POLICY "Users can select own agent memories" ON public.sync_agent_memories
  FOR SELECT
  TO authenticated
  USING (auth.uid() = user_id);

-- Users can only insert their own agent memories (subscription-gated below)
DROP POLICY IF EXISTS "Users can insert own agent memories" ON public.sync_agent_memories;
CREATE POLICY "Users can insert own agent memories" ON public.sync_agent_memories
  FOR INSERT
  TO authenticated
  WITH CHECK (auth.uid() = user_id AND public.can_user_sync(auth.uid()));

-- Users can only update their own agent memories (subscription-gated below)
DROP POLICY IF EXISTS "Users can update own agent memories" ON public.sync_agent_memories;
CREATE POLICY "Users can update own agent memories" ON public.sync_agent_memories
  FOR UPDATE
  TO authenticated
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id AND public.can_user_sync(auth.uid()));

-- Users can only delete their own agent memories (DELETE remains open, matching
-- the sync subscription-gate convention so expired users can still clean up)
DROP POLICY IF EXISTS "Users can delete own agent memories" ON public.sync_agent_memories;
CREATE POLICY "Users can delete own agent memories" ON public.sync_agent_memories
  FOR DELETE
  TO authenticated
  USING (auth.uid() = user_id);

-- ============================================================================
-- REVISION / TOMBSTONE INVARIANTS
-- ============================================================================
-- Register the shared sync_apply_mutable_row_invariants() BEFORE INSERT OR UPDATE
-- trigger (defined in 20260530_harden_sync_revision_invariants.sql). That migration
-- registers the pre-existing sync tables via a table-name array/loop; because this
-- is a new table added afterwards, we register it here with a standalone
-- CREATE TRIGGER rather than editing that array.

DO $$
BEGIN
  IF to_regclass('public.sync_agent_memories') IS NOT NULL THEN
    DROP TRIGGER IF EXISTS trigger_sync_agent_memories_invariants
      ON public.sync_agent_memories;
    CREATE TRIGGER trigger_sync_agent_memories_invariants
      BEFORE INSERT OR UPDATE ON public.sync_agent_memories
      FOR EACH ROW
      EXECUTE FUNCTION public.sync_apply_mutable_row_invariants();
  END IF;
END
$$;

-- ============================================================================
-- TRIGGER: Cascade conversation delete to agent memories
-- ============================================================================
-- When a conversation is marked as deleted, automatically mark all its
-- conversation-scoped agent memories as deleted. Mirrors the tool_data cascade
-- (cascade_conversation_delete_tool_data). conversation_sync_id is nullable, so
-- global/project-scoped rows are naturally skipped by the equality predicate.
--
-- NOTE: No cascade trigger is added for project_sync_id — no existing sync table
-- demonstrates a project-parent cascade pattern, and project deletes are handled
-- by the client. Add one here only if a project-parent sync table adopts that
-- convention in the future.

CREATE OR REPLACE FUNCTION public.cascade_conversation_delete_agent_memories()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF NEW.is_deleted = TRUE AND COALESCE(OLD.is_deleted, FALSE) = FALSE THEN
    UPDATE public.sync_agent_memories
    SET is_deleted = TRUE
    WHERE conversation_sync_id = NEW.sync_id
      AND user_id = NEW.user_id
      AND COALESCE(is_deleted, FALSE) = FALSE;
  END IF;
  RETURN NEW;
END;
$$;

DO $$
BEGIN
  IF to_regclass('public.sync_conversations') IS NOT NULL
    AND to_regclass('public.sync_agent_memories') IS NOT NULL THEN
    DROP TRIGGER IF EXISTS trigger_cascade_conversation_delete_agent_memories
      ON public.sync_conversations;
    CREATE TRIGGER trigger_cascade_conversation_delete_agent_memories
      AFTER UPDATE OF is_deleted ON public.sync_conversations
      FOR EACH ROW
      WHEN (NEW.is_deleted = TRUE AND COALESCE(OLD.is_deleted, FALSE) = FALSE)
      EXECUTE FUNCTION public.cascade_conversation_delete_agent_memories();
  END IF;
END
$$;
