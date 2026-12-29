-- SPDX-License-Identifier: MIT
-- Engagement Analytics Tables
-- Privacy-respecting funnel, DAU/MAU, and feature tracking

-- ============================================================================
-- Table 1: user_milestones - Onboarding funnel tracking
-- ============================================================================
-- Tracks key user journey milestones: install → api_key_added → first_message
-- Each milestone can only be reached once per device (idempotent)

CREATE TABLE user_milestones (
  id UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  device_id TEXT NOT NULL,
  milestone TEXT NOT NULL,  -- 'install', 'api_key_added', 'first_message', 'first_conversation'
  reached_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  app_version TEXT,
  platform TEXT,            -- 'android', 'ios', 'windows', 'macos', 'linux'
  os_version TEXT,
  locale TEXT,
  extra_data JSONB,         -- e.g., {"provider": "openrouter"} for api_key_added

  UNIQUE(device_id, milestone)  -- Each milestone only once per device
);

-- Indexes for common query patterns
CREATE INDEX idx_milestones_date ON user_milestones(reached_at);
CREATE INDEX idx_milestones_type ON user_milestones(milestone);
CREATE INDEX idx_milestones_device ON user_milestones(device_id);

-- ============================================================================
-- Table 2: daily_active_users - DAU/MAU tracking
-- ============================================================================
-- One row per device per day, updated via upsert for session/message counts

CREATE TABLE daily_active_users (
  id UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  device_id TEXT NOT NULL,
  active_date DATE NOT NULL DEFAULT CURRENT_DATE,
  session_count INTEGER DEFAULT 1,
  total_duration_seconds INTEGER DEFAULT 0,
  messages_sent INTEGER DEFAULT 0,
  app_version TEXT,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW(),

  UNIQUE(device_id, active_date)
);

-- Indexes for DAU/MAU queries
CREATE INDEX idx_dau_date ON daily_active_users(active_date);
CREATE INDEX idx_dau_device ON daily_active_users(device_id);

-- ============================================================================
-- Table 3: feature_usage - Feature popularity tracking
-- ============================================================================
-- Tracks which features users engage with (aggregated daily per device)

CREATE TABLE feature_usage (
  id UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  device_id TEXT NOT NULL,
  feature_name TEXT NOT NULL,
  usage_date DATE NOT NULL DEFAULT CURRENT_DATE,
  usage_count INTEGER DEFAULT 1,
  created_at TIMESTAMPTZ DEFAULT NOW(),

  UNIQUE(device_id, feature_name, usage_date)
);

-- Indexes for feature analytics queries
CREATE INDEX idx_feature_date ON feature_usage(usage_date);
CREATE INDEX idx_feature_name ON feature_usage(feature_name);

-- ============================================================================
-- Row Level Security (RLS) Policies
-- ============================================================================
-- Allow anonymous inserts/updates (app uses anon key)
-- No SELECT policy = data is write-only from client perspective

ALTER TABLE user_milestones ENABLE ROW LEVEL SECURITY;
ALTER TABLE daily_active_users ENABLE ROW LEVEL SECURITY;
ALTER TABLE feature_usage ENABLE ROW LEVEL SECURITY;

-- user_milestones: Insert only (milestones are immutable once created)
CREATE POLICY "anon_insert_milestones" ON user_milestones
  FOR INSERT TO anon WITH CHECK (true);
CREATE POLICY "auth_insert_milestones" ON user_milestones
  FOR INSERT TO authenticated WITH CHECK (true);

-- daily_active_users: Insert and update (for incrementing counters)
CREATE POLICY "anon_insert_dau" ON daily_active_users
  FOR INSERT TO anon WITH CHECK (true);
CREATE POLICY "auth_insert_dau" ON daily_active_users
  FOR INSERT TO authenticated WITH CHECK (true);
CREATE POLICY "anon_update_dau" ON daily_active_users
  FOR UPDATE TO anon USING (true);
CREATE POLICY "auth_update_dau" ON daily_active_users
  FOR UPDATE TO authenticated USING (true);

-- feature_usage: Insert and update (for incrementing counters)
CREATE POLICY "anon_insert_feature" ON feature_usage
  FOR INSERT TO anon WITH CHECK (true);
CREATE POLICY "auth_insert_feature" ON feature_usage
  FOR INSERT TO authenticated WITH CHECK (true);
CREATE POLICY "anon_update_feature" ON feature_usage
  FOR UPDATE TO anon USING (true);
CREATE POLICY "auth_update_feature" ON feature_usage
  FOR UPDATE TO authenticated USING (true);

-- ============================================================================
-- Helpful Dashboard Queries (save in Supabase SQL Editor)
-- ============================================================================

-- 🎯 Onboarding Funnel (MOST IMPORTANT)
-- Shows conversion rates: Install → API Key → First Message
/*
WITH funnel AS (
  SELECT
    DATE_TRUNC('week', reached_at) as week,
    COUNT(DISTINCT CASE WHEN milestone = 'install' THEN device_id END) as installs,
    COUNT(DISTINCT CASE WHEN milestone = 'api_key_added' THEN device_id END) as added_key,
    COUNT(DISTINCT CASE WHEN milestone = 'first_message' THEN device_id END) as sent_message
  FROM user_milestones
  WHERE reached_at >= NOW() - INTERVAL '8 weeks'
  GROUP BY week
)
SELECT
  week,
  installs,
  added_key,
  sent_message,
  ROUND(100.0 * added_key / NULLIF(installs, 0), 1) as pct_added_key,
  ROUND(100.0 * sent_message / NULLIF(installs, 0), 1) as pct_sent_message
FROM funnel
ORDER BY week DESC;
*/

-- 📊 Daily Active Users (last 30 days)
/*
SELECT
  active_date,
  COUNT(DISTINCT device_id) as dau,
  SUM(messages_sent) as total_messages,
  SUM(session_count) as total_sessions
FROM daily_active_users
WHERE active_date >= CURRENT_DATE - INTERVAL '30 days'
GROUP BY active_date
ORDER BY active_date DESC;
*/

-- 📈 Monthly Active Users
/*
SELECT
  DATE_TRUNC('month', active_date) as month,
  COUNT(DISTINCT device_id) as mau
FROM daily_active_users
WHERE active_date >= NOW() - INTERVAL '6 months'
GROUP BY month
ORDER BY month DESC;
*/

-- 🔄 Retention Cohorts
/*
WITH cohorts AS (
  SELECT device_id, DATE(reached_at) as install_date
  FROM user_milestones
  WHERE milestone = 'install'
    AND reached_at >= NOW() - INTERVAL '8 weeks'
)
SELECT
  DATE_TRUNC('week', c.install_date) as cohort_week,
  COUNT(DISTINCT c.device_id) as cohort_size,
  COUNT(DISTINCT CASE WHEN d.active_date = c.install_date + 1 THEN c.device_id END) as day_1,
  COUNT(DISTINCT CASE WHEN d.active_date BETWEEN c.install_date + 2 AND c.install_date + 7 THEN c.device_id END) as day_7,
  COUNT(DISTINCT CASE WHEN d.active_date BETWEEN c.install_date + 8 AND c.install_date + 30 THEN c.device_id END) as day_30
FROM cohorts c
LEFT JOIN daily_active_users d ON c.device_id = d.device_id
GROUP BY cohort_week
ORDER BY cohort_week DESC;
*/

-- ⭐ Feature Popularity
/*
SELECT
  feature_name,
  COUNT(DISTINCT device_id) as unique_users,
  SUM(usage_count) as total_uses
FROM feature_usage
WHERE usage_date >= CURRENT_DATE - INTERVAL '30 days'
GROUP BY feature_name
ORDER BY unique_users DESC;
*/

-- 🔑 API Key Provider Distribution
/*
SELECT
  extra_data->>'provider' as provider,
  COUNT(*) as count,
  ROUND(100.0 * COUNT(*) / SUM(COUNT(*)) OVER (), 1) as percentage
FROM user_milestones
WHERE milestone = 'api_key_added'
GROUP BY provider
ORDER BY count DESC;
*/
