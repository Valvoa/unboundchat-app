-- SPDX-License-Identifier: MIT
-- Migration: Fix analytics RLS policies and add RPC functions
-- Date: 2025-02-05
-- Description: Adds missing RLS policies and RPC functions for analytics tables.
--              Safe to run even if tables already exist (uses IF NOT EXISTS / OR REPLACE).

-- ============================================================================
-- PART 1: RLS Policies for user_milestones
-- ============================================================================

-- Ensure RLS is enabled
ALTER TABLE user_milestones ENABLE ROW LEVEL SECURITY;

-- Drop existing policies if any (safe re-run)
DROP POLICY IF EXISTS "anon_insert_milestones" ON user_milestones;
DROP POLICY IF EXISTS "auth_insert_milestones" ON user_milestones;

-- user_milestones: Insert only (milestones are immutable once created)
CREATE POLICY "anon_insert_milestones" ON user_milestones
  FOR INSERT TO anon WITH CHECK (true);
CREATE POLICY "auth_insert_milestones" ON user_milestones
  FOR INSERT TO authenticated WITH CHECK (true);

-- ============================================================================
-- PART 2: RLS Policies for daily_active_users
-- ============================================================================

-- Ensure RLS is enabled
ALTER TABLE daily_active_users ENABLE ROW LEVEL SECURITY;

-- Drop existing policies if any (safe re-run)
DROP POLICY IF EXISTS "anon_insert_dau" ON daily_active_users;
DROP POLICY IF EXISTS "auth_insert_dau" ON daily_active_users;
DROP POLICY IF EXISTS "anon_update_dau" ON daily_active_users;
DROP POLICY IF EXISTS "auth_update_dau" ON daily_active_users;

-- daily_active_users: Insert and update (for incrementing counters)
CREATE POLICY "anon_insert_dau" ON daily_active_users
  FOR INSERT TO anon WITH CHECK (true);
CREATE POLICY "auth_insert_dau" ON daily_active_users
  FOR INSERT TO authenticated WITH CHECK (true);
CREATE POLICY "anon_update_dau" ON daily_active_users
  FOR UPDATE TO anon USING (true);
CREATE POLICY "auth_update_dau" ON daily_active_users
  FOR UPDATE TO authenticated USING (true);

-- ============================================================================
-- PART 3: RLS Policies for feature_usage
-- ============================================================================

-- Ensure RLS is enabled
ALTER TABLE feature_usage ENABLE ROW LEVEL SECURITY;

-- Drop existing policies if any (safe re-run)
DROP POLICY IF EXISTS "anon_insert_feature" ON feature_usage;
DROP POLICY IF EXISTS "auth_insert_feature" ON feature_usage;
DROP POLICY IF EXISTS "anon_update_feature" ON feature_usage;
DROP POLICY IF EXISTS "auth_update_feature" ON feature_usage;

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
-- PART 4: RPC Functions for Atomic Increments
-- ============================================================================

-- Atomic upsert for daily_active_users with increment support
CREATE OR REPLACE FUNCTION public.upsert_daily_metric(
  p_device_id TEXT,
  p_active_date DATE,
  p_field TEXT,
  p_increment INTEGER,
  p_app_version TEXT DEFAULT NULL
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF p_field = 'session_count' THEN
    INSERT INTO public.daily_active_users (device_id, active_date, session_count, app_version, updated_at)
    VALUES (p_device_id, p_active_date, p_increment, p_app_version, pg_catalog.now())
    ON CONFLICT (device_id, active_date) DO UPDATE SET
      session_count = public.daily_active_users.session_count + p_increment,
      app_version = COALESCE(p_app_version, public.daily_active_users.app_version),
      updated_at = pg_catalog.now();
  ELSIF p_field = 'total_duration_seconds' THEN
    INSERT INTO public.daily_active_users (device_id, active_date, total_duration_seconds, app_version, updated_at)
    VALUES (p_device_id, p_active_date, p_increment, p_app_version, pg_catalog.now())
    ON CONFLICT (device_id, active_date) DO UPDATE SET
      total_duration_seconds = public.daily_active_users.total_duration_seconds + p_increment,
      updated_at = pg_catalog.now();
  ELSIF p_field = 'messages_sent' THEN
    INSERT INTO public.daily_active_users (device_id, active_date, messages_sent, app_version, updated_at)
    VALUES (p_device_id, p_active_date, p_increment, p_app_version, pg_catalog.now())
    ON CONFLICT (device_id, active_date) DO UPDATE SET
      messages_sent = public.daily_active_users.messages_sent + p_increment,
      updated_at = pg_catalog.now();
  END IF;
END;
$$;

-- Atomic upsert for feature_usage with increment
CREATE OR REPLACE FUNCTION public.upsert_feature_usage(
  p_device_id TEXT,
  p_feature_name TEXT,
  p_usage_date DATE,
  p_increment INTEGER DEFAULT 1
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  INSERT INTO public.feature_usage (device_id, feature_name, usage_date, usage_count)
  VALUES (p_device_id, p_feature_name, p_usage_date, p_increment)
  ON CONFLICT (device_id, feature_name, usage_date) DO UPDATE SET
    usage_count = public.feature_usage.usage_count + p_increment;
END;
$$;

-- ============================================================================
-- PART 5: Grant Permissions
-- ============================================================================

GRANT EXECUTE ON FUNCTION public.upsert_daily_metric TO anon;
GRANT EXECUTE ON FUNCTION public.upsert_daily_metric TO authenticated;
GRANT EXECUTE ON FUNCTION public.upsert_feature_usage TO anon;
GRANT EXECUTE ON FUNCTION public.upsert_feature_usage TO authenticated;
