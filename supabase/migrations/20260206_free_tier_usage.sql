-- SPDX-License-Identifier: MIT
-- Free tier usage tracking
-- Tracks per-device usage for the free tier proxy
-- Only accessed by the free-tier-proxy edge function via service role key

CREATE TABLE IF NOT EXISTS free_tier_usage (
  id UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  device_id TEXT NOT NULL UNIQUE,
  messages_used INTEGER NOT NULL DEFAULT 0,
  total_cost_usd NUMERIC(10, 6) NOT NULL DEFAULT 0,
  is_exhausted BOOLEAN NOT NULL DEFAULT FALSE,
  first_used_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
  last_used_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);

-- Index for fast lookup by device_id (already UNIQUE but explicit for clarity)
CREATE INDEX IF NOT EXISTS idx_free_tier_usage_device_id ON free_tier_usage(device_id);

-- Enable RLS with no policies = only service role can access
ALTER TABLE free_tier_usage ENABLE ROW LEVEL SECURITY;
