-- SPDX-License-Identifier: MIT
-- Free-tier usage per client
-- Tracks a server-side client bucket derived from request metadata, next to the
-- usage of each device.

CREATE TABLE IF NOT EXISTS free_tier_client_usage (
  client_hash TEXT PRIMARY KEY,
  messages_used INTEGER NOT NULL DEFAULT 0,
  total_cost_usd NUMERIC(10, 6) NOT NULL DEFAULT 0,
  is_exhausted BOOLEAN NOT NULL DEFAULT FALSE,
  first_used_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
  last_used_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);

ALTER TABLE free_tier_client_usage ENABLE ROW LEVEL SECURITY;
