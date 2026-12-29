-- SPDX-License-Identifier: MIT
-- Migration: Add RLS policies for app_logs table
-- Date: 2025-01-24
-- Description: Allow all users (anonymous and authenticated) to insert logs
--
-- This fixes the error: "new row violates row-level security policy for table app_logs"
-- The app_logs table had RLS enabled but no INSERT policies defined.

-- Drop any existing policies to start fresh
DROP POLICY IF EXISTS "Allow anonymous inserts" ON app_logs;
DROP POLICY IF EXISTS "Allow authenticated inserts" ON app_logs;

-- Ensure RLS is enabled
ALTER TABLE app_logs ENABLE ROW LEVEL SECURITY;

-- Allow anonymous users (using anon key without login)
CREATE POLICY "Allow anonymous inserts" ON app_logs
  FOR INSERT
  TO anon
  WITH CHECK (true);

-- Allow authenticated users (logged in via Supabase Auth)
CREATE POLICY "Allow authenticated inserts" ON app_logs
  FOR INSERT
  TO authenticated
  WITH CHECK (true);
