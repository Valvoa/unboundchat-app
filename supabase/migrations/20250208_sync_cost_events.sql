-- SPDX-License-Identifier: MIT
-- Cost events sync table (append-only)
-- NOT encrypted — cost data is not user content (model IDs, token counts, dollar amounts)
-- NO DELETE policy — cost events are immutable financial records
CREATE TABLE IF NOT EXISTS sync_cost_events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  sync_id TEXT NOT NULL,
  conversation_sync_id TEXT,
  message_sync_id TEXT,
  api_key_hash TEXT NOT NULL,
  model_id TEXT NOT NULL,
  cost DOUBLE PRECISION NOT NULL,
  search_cost DOUBLE PRECISION,
  prompt_tokens INT,
  completion_tokens INT,
  generation_id TEXT,
  event_created_at TIMESTAMPTZ NOT NULL,
  revision INT DEFAULT 1,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW(),
  UNIQUE (user_id, sync_id)
);

-- Index for pulling changes since a timestamp
CREATE INDEX IF NOT EXISTS idx_sync_cost_events_updated
  ON sync_cost_events (user_id, updated_at);

-- Index for querying by conversation
CREATE INDEX IF NOT EXISTS idx_sync_cost_events_conversation
  ON sync_cost_events (user_id, conversation_sync_id)
  WHERE conversation_sync_id IS NOT NULL;

-- Index for querying by date range
CREATE INDEX IF NOT EXISTS idx_sync_cost_events_created
  ON sync_cost_events (user_id, event_created_at);

-- RLS policies: user can only access own cost events
ALTER TABLE sync_cost_events ENABLE ROW LEVEL SECURITY;

-- SELECT: users can read their own cost events
CREATE POLICY "Users can read own cost events"
  ON sync_cost_events FOR SELECT
  USING (auth.uid() = user_id);

-- INSERT: users can create own cost events
CREATE POLICY "Users can insert own cost events"
  ON sync_cost_events FOR INSERT
  WITH CHECK (auth.uid() = user_id);

-- UPDATE: users can update own cost events (for revision bumps)
CREATE POLICY "Users can update own cost events"
  ON sync_cost_events FOR UPDATE
  USING (auth.uid() = user_id);

-- NO DELETE policy — cost events are immutable financial records
