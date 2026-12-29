-- SPDX-License-Identifier: MIT
-- ============================================================
-- Freemium Trial & Device Management
-- ============================================================
-- Adds trial tracking columns to user_subscriptions and creates
-- a user_devices table for 5-device-per-subscription limit.
-- ============================================================

-- 1. Add trial columns to user_subscriptions
ALTER TABLE user_subscriptions
  ADD COLUMN IF NOT EXISTS trial_started_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS trial_expires_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS trial_platform TEXT;  -- 'play_store' or 'supabase'

-- Index for quick trial status checks
CREATE INDEX IF NOT EXISTS idx_user_subscriptions_trial
  ON user_subscriptions (user_id)
  WHERE trial_started_at IS NOT NULL;

-- 2. Create user_devices table
CREATE TABLE IF NOT EXISTS user_devices (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  device_id TEXT NOT NULL,          -- reuses analytics_device_id UUID
  device_name TEXT,                 -- human-readable name from device_info_plus
  platform TEXT NOT NULL,           -- 'android', 'windows', 'ios', etc.
  app_version TEXT,
  is_active BOOLEAN DEFAULT TRUE,
  first_registered_at TIMESTAMPTZ DEFAULT NOW(),
  last_active_at TIMESTAMPTZ DEFAULT NOW(),
  UNIQUE(user_id, device_id)
);

-- Indexes
CREATE INDEX IF NOT EXISTS idx_user_devices_user_active
  ON user_devices (user_id)
  WHERE is_active = TRUE;

CREATE INDEX IF NOT EXISTS idx_user_devices_last_active
  ON user_devices (last_active_at)
  WHERE is_active = TRUE;

-- 3. RLS policies for user_devices
ALTER TABLE user_devices ENABLE ROW LEVEL SECURITY;

-- Users can only see their own devices
CREATE POLICY user_devices_select ON user_devices
  FOR SELECT
  USING (auth.uid() = user_id);

-- Users can only insert their own devices
CREATE POLICY user_devices_insert ON user_devices
  FOR INSERT
  WITH CHECK (auth.uid() = user_id);

-- Users can only update their own devices
CREATE POLICY user_devices_update ON user_devices
  FOR UPDATE
  USING (auth.uid() = user_id);

-- Users can only delete their own devices
CREATE POLICY user_devices_delete ON user_devices
  FOR DELETE
  USING (auth.uid() = user_id);

-- 4. Auto-prune function: deactivate devices inactive >90 days
CREATE OR REPLACE FUNCTION prune_inactive_devices()
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
DECLARE
  pruned_count INTEGER;
BEGIN
  UPDATE user_devices
  SET is_active = FALSE
  WHERE is_active = TRUE
    AND last_active_at < NOW() - INTERVAL '90 days';

  GET DIAGNOSTICS pruned_count = ROW_COUNT;
  RETURN pruned_count;
END;
$$;
