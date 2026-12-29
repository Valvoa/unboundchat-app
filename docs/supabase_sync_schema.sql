-- SPDX-License-Identifier: MIT
-- ============================================================
-- UnboundChat Sync Schema for Supabase
-- Run this in Supabase Dashboard > SQL Editor
-- ============================================================

-- 1. User sync profiles - stores encryption salt and sync metadata
CREATE TABLE IF NOT EXISTS user_sync_profiles (
  id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  encryption_salt TEXT NOT NULL,           -- Base64 encoded salt for PBKDF2 key derivation
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW(),
  last_sync_at TIMESTAMPTZ,
  device_count INTEGER DEFAULT 1,
  sync_version INTEGER DEFAULT 1,          -- For future schema migrations
  failed_decryption_attempts INTEGER DEFAULT 0,  -- Tracks wrong passphrase attempts (max 10)
  -- Passphrase verifier: a fixed plaintext (currently the bytes of "verify-v1")
  -- encrypted with the user's derived key. Lets the client confirm a passphrase
  -- is correct without depending on the existence of any user data — fixes the
  -- prior "no cloud data → assume passphrase is right" bypass.
  verifier_ciphertext TEXT,
  verifier_nonce TEXT
);

-- Migration: Add failed_decryption_attempts column to existing tables
-- ALTER TABLE user_sync_profiles ADD COLUMN IF NOT EXISTS failed_decryption_attempts INTEGER DEFAULT 0;

-- Migration: Add passphrase verifier columns to existing tables
-- ALTER TABLE user_sync_profiles ADD COLUMN IF NOT EXISTS verifier_ciphertext TEXT;
-- ALTER TABLE user_sync_profiles ADD COLUMN IF NOT EXISTS verifier_nonce TEXT;

-- 2. Encrypted conversations - all content is E2E encrypted
CREATE TABLE IF NOT EXISTS sync_conversations (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  sync_id TEXT NOT NULL,                   -- Client-generated UUID (matches local syncId)
  encrypted_data TEXT NOT NULL,            -- AES-256-GCM encrypted JSON (title, emoji, etc.)
  nonce TEXT NOT NULL,                     -- Base64 encoded 12-byte nonce
  revision INTEGER NOT NULL DEFAULT 1,     -- Incremented on each update for conflict detection
  is_deleted BOOLEAN DEFAULT FALSE,        -- Soft delete flag
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW(),
  UNIQUE(user_id, sync_id)
);

-- 3. Encrypted messages - all content is E2E encrypted
CREATE TABLE IF NOT EXISTS sync_messages (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  conversation_sync_id TEXT NOT NULL,      -- Reference to parent conversation's sync_id
  sync_id TEXT NOT NULL,                   -- Client-generated UUID (matches local syncId)
  encrypted_data TEXT NOT NULL,            -- AES-256-GCM encrypted JSON (content, role, etc.)
  nonce TEXT NOT NULL,                     -- Base64 encoded 12-byte nonce
  revision INTEGER NOT NULL DEFAULT 1,     -- Incremented on each update
  is_deleted BOOLEAN DEFAULT FALSE,        -- Soft delete flag
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW(),
  UNIQUE(user_id, sync_id)
);

-- 4. Encrypted attachment metadata
CREATE TABLE IF NOT EXISTS sync_attachments (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  message_sync_id TEXT NOT NULL,           -- Reference to parent message's sync_id
  sync_id TEXT NOT NULL,                   -- Client-generated UUID
  encrypted_metadata TEXT NOT NULL,        -- Encrypted file name, type, size
  nonce TEXT NOT NULL,
  storage_path TEXT,                       -- Opaque encrypted blob key: {user_id}/{attachment_sync_id}/file.bin
  file_size INTEGER,                       -- File size in bytes (for quota tracking)
  is_deleted BOOLEAN DEFAULT FALSE,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW(),
  UNIQUE(user_id, sync_id)
);

-- ============================================================
-- Enable Row Level Security (RLS)
-- ============================================================

ALTER TABLE user_sync_profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE sync_conversations ENABLE ROW LEVEL SECURITY;
ALTER TABLE sync_messages ENABLE ROW LEVEL SECURITY;
ALTER TABLE sync_attachments ENABLE ROW LEVEL SECURITY;

-- ============================================================
-- RLS Policies - Users can only access their own data
-- ============================================================

-- User profiles
CREATE POLICY "Users can view own profile"
  ON user_sync_profiles FOR SELECT
  USING (auth.uid() = id);

CREATE POLICY "Users can insert own profile"
  ON user_sync_profiles FOR INSERT
  WITH CHECK (auth.uid() = id);

CREATE POLICY "Users can update own profile"
  ON user_sync_profiles FOR UPDATE
  USING (auth.uid() = id);

-- Conversations
CREATE POLICY "Users can view own conversations"
  ON sync_conversations FOR SELECT
  USING (auth.uid() = user_id);

CREATE POLICY "Users can insert own conversations"
  ON sync_conversations FOR INSERT
  WITH CHECK (auth.uid() = user_id);

CREATE POLICY "Users can update own conversations"
  ON sync_conversations FOR UPDATE
  USING (auth.uid() = user_id);

CREATE POLICY "Users can delete own conversations"
  ON sync_conversations FOR DELETE
  USING (auth.uid() = user_id);

-- Messages
CREATE POLICY "Users can view own messages"
  ON sync_messages FOR SELECT
  USING (auth.uid() = user_id);

CREATE POLICY "Users can insert own messages"
  ON sync_messages FOR INSERT
  WITH CHECK (auth.uid() = user_id);

CREATE POLICY "Users can update own messages"
  ON sync_messages FOR UPDATE
  USING (auth.uid() = user_id);

CREATE POLICY "Users can delete own messages"
  ON sync_messages FOR DELETE
  USING (auth.uid() = user_id);

-- Attachments
CREATE POLICY "Users can view own attachments"
  ON sync_attachments FOR SELECT
  USING (auth.uid() = user_id);

CREATE POLICY "Users can insert own attachments"
  ON sync_attachments FOR INSERT
  WITH CHECK (auth.uid() = user_id);

CREATE POLICY "Users can update own attachments"
  ON sync_attachments FOR UPDATE
  USING (auth.uid() = user_id);

CREATE POLICY "Users can delete own attachments"
  ON sync_attachments FOR DELETE
  USING (auth.uid() = user_id);

-- ============================================================
-- Indexes for query performance
-- ============================================================

-- Index for fetching conversations updated after a timestamp (for sync)
CREATE INDEX IF NOT EXISTS idx_sync_conversations_updated
  ON sync_conversations(user_id, updated_at);

-- Index for fetching messages updated after a timestamp
CREATE INDEX IF NOT EXISTS idx_sync_messages_updated
  ON sync_messages(user_id, updated_at);

-- Index for fetching messages by conversation
CREATE INDEX IF NOT EXISTS idx_sync_messages_conversation
  ON sync_messages(user_id, conversation_sync_id);

-- Index for fetching attachments by message
CREATE INDEX IF NOT EXISTS idx_sync_attachments_message
  ON sync_attachments(user_id, message_sync_id);

-- ============================================================
-- Trigger to auto-update updated_at timestamp
-- ============================================================

CREATE OR REPLACE FUNCTION update_updated_at_column()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  NEW.updated_at = pg_catalog.now();
  RETURN NEW;
END;
$$;

CREATE TRIGGER update_sync_conversations_updated_at
  BEFORE UPDATE ON sync_conversations
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

CREATE TRIGGER update_sync_messages_updated_at
  BEFORE UPDATE ON sync_messages
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

CREATE TRIGGER update_sync_attachments_updated_at
  BEFORE UPDATE ON sync_attachments
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

CREATE TRIGGER update_user_sync_profiles_updated_at
  BEFORE UPDATE ON user_sync_profiles
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

-- ============================================================
-- Legacy storage bucket for encrypted attachments
-- ============================================================
-- New clients store encrypted attachment blobs in S3-compatible object storage
-- via the `sync-blob-storage` Supabase Edge Function. This bucket and its
-- policies are retained so older clients can still read/delete objects during
-- migration.
-- STEP 1: Create the bucket via Supabase Dashboard > Storage > New Bucket
--   Bucket name: sync-attachments
--   Public: false
--   File size limit: 50MB (52428800 bytes)
--
-- STEP 2: Run the following SQL to set up storage RLS policies
--   This allows users to only access files in their own folder
--   Storage path convention: {user_id}/{attachment_sync_id}/encrypted_file
-- ============================================================

-- Create bucket via SQL (alternative to Dashboard)
INSERT INTO storage.buckets (id, name, public, file_size_limit)
VALUES ('sync-attachments', 'sync-attachments', false, 52428800)
ON CONFLICT (id) DO NOTHING;

-- CRITICAL: Storage RLS policies - without these, uploads will fail with 403
CREATE POLICY "Users can upload own attachments"
  ON storage.objects FOR INSERT
  WITH CHECK (
    bucket_id = 'sync-attachments' AND
    auth.uid()::text = (storage.foldername(name))[1]
  );

CREATE POLICY "Users can view own attachments"
  ON storage.objects FOR SELECT
  USING (
    bucket_id = 'sync-attachments' AND
    auth.uid()::text = (storage.foldername(name))[1]
  );

CREATE POLICY "Users can update own attachments"
  ON storage.objects FOR UPDATE
  USING (
    bucket_id = 'sync-attachments' AND
    auth.uid()::text = (storage.foldername(name))[1]
  );

CREATE POLICY "Users can delete own attachments"
  ON storage.objects FOR DELETE
  USING (
    bucket_id = 'sync-attachments' AND
    auth.uid()::text = (storage.foldername(name))[1]
  );

-- ============================================================
-- Admin Functions (SECURITY DEFINER to bypass RLS)
-- ============================================================
-- HISTORICAL REFERENCE ONLY. The versioned definitions now live in
-- supabase/migrations/20260924110400_admin_legacy_rpcs_captured.sql, which
-- also DROPS admin_delete_user_data (account deletion uses the delete-user
-- saga). Do not run the definitions below.
-- These functions are for admin use only, run from SQL Editor.
-- They use SECURITY DEFINER to bypass RLS and see all user data.
-- Note: User content is E2E encrypted - admins see counts, not content.

-- 1. Get all users with their usage statistics
CREATE OR REPLACE FUNCTION admin_get_user_stats()
RETURNS TABLE (
  user_id UUID,
  email TEXT,
  last_sign_in_at TIMESTAMPTZ,
  last_sync_at TIMESTAMPTZ,
  device_count INTEGER,
  conversation_count BIGINT,
  message_count BIGINT,
  attachment_count BIGINT,
  storage_bytes BIGINT,
  account_created_at TIMESTAMPTZ
)
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  RETURN QUERY
  SELECT
    u.id,
    u.email::TEXT,  -- Cast VARCHAR(255) to TEXT
    u.last_sign_in_at,
    p.last_sync_at,
    COALESCE(p.device_count, 0)::INTEGER,
    (SELECT COUNT(*) FROM sync_conversations c WHERE c.user_id = u.id AND NOT c.is_deleted),
    (SELECT COUNT(*) FROM sync_messages m WHERE m.user_id = u.id AND NOT m.is_deleted),
    (SELECT COUNT(*) FROM sync_attachments a WHERE a.user_id = u.id AND NOT a.is_deleted),
    COALESCE((SELECT SUM(a.file_size) FROM sync_attachments a WHERE a.user_id = u.id AND NOT a.is_deleted), 0)::BIGINT,
    COALESCE(p.created_at, u.created_at)
  FROM auth.users u
  LEFT JOIN user_sync_profiles p ON p.id = u.id
  ORDER BY p.last_sync_at DESC NULLS LAST;
END;
$$ LANGUAGE plpgsql;

-- 2. Find users who haven't synced in X days
CREATE OR REPLACE FUNCTION admin_get_inactive_users(inactive_days INTEGER DEFAULT 90)
RETURNS TABLE (
  user_id UUID,
  email TEXT,
  last_sync_at TIMESTAMPTZ,
  last_sign_in_at TIMESTAMPTZ,
  days_inactive INTEGER,
  conversation_count BIGINT,
  message_count BIGINT,
  storage_bytes BIGINT
)
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  RETURN QUERY
  SELECT
    u.id,
    u.email::TEXT,  -- Cast VARCHAR(255) to TEXT
    p.last_sync_at,
    u.last_sign_in_at,
    EXTRACT(DAY FROM NOW() - COALESCE(p.last_sync_at, p.created_at, u.created_at))::INTEGER,
    (SELECT COUNT(*) FROM sync_conversations c WHERE c.user_id = u.id AND NOT c.is_deleted),
    (SELECT COUNT(*) FROM sync_messages m WHERE m.user_id = u.id AND NOT m.is_deleted),
    COALESCE((SELECT SUM(a.file_size) FROM sync_attachments a WHERE a.user_id = u.id AND NOT a.is_deleted), 0)::BIGINT
  FROM auth.users u
  LEFT JOIN user_sync_profiles p ON p.id = u.id
  WHERE COALESCE(p.last_sync_at, p.created_at, u.created_at) < NOW() - (inactive_days || ' days')::INTERVAL
  ORDER BY COALESCE(p.last_sync_at, p.created_at, u.created_at) ASC NULLS FIRST;
END;
$$ LANGUAGE plpgsql;

-- 3. Get aggregate statistics for dashboard
CREATE OR REPLACE FUNCTION admin_get_aggregate_stats()
RETURNS TABLE (
  total_users BIGINT,
  users_with_data BIGINT,
  active_users_7d BIGINT,
  active_users_30d BIGINT,
  total_conversations BIGINT,
  total_messages BIGINT,
  total_attachments BIGINT,
  total_storage_bytes BIGINT,
  total_storage_mb NUMERIC
)
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  storage_total BIGINT;
BEGIN
  SELECT COALESCE(SUM(file_size), 0) INTO storage_total FROM sync_attachments WHERE NOT is_deleted;

  RETURN QUERY
  SELECT
    (SELECT COUNT(*) FROM auth.users),
    (SELECT COUNT(*) FROM user_sync_profiles),
    (SELECT COUNT(*) FROM user_sync_profiles WHERE last_sync_at > NOW() - INTERVAL '7 days'),
    (SELECT COUNT(*) FROM user_sync_profiles WHERE last_sync_at > NOW() - INTERVAL '30 days'),
    (SELECT COUNT(*) FROM sync_conversations WHERE NOT is_deleted),
    (SELECT COUNT(*) FROM sync_messages WHERE NOT is_deleted),
    (SELECT COUNT(*) FROM sync_attachments WHERE NOT is_deleted),
    storage_total,
    ROUND(storage_total / 1048576.0, 2);  -- Convert to MB
END;
$$ LANGUAGE plpgsql;

-- 4. Delete all data for a specific user (admin action)
-- WARNING: This is irreversible! Use with caution.
-- Note: Remote blob files must be deleted separately. Use the app wipe path,
-- the delete-user Edge Function, or the object storage/Supabase Storage
-- migration tooling.
CREATE OR REPLACE FUNCTION admin_delete_user_data(target_user_id UUID)
RETURNS TABLE (
  messages_deleted BIGINT,
  conversations_deleted BIGINT,
  attachments_deleted BIGINT,
  folders_deleted BIGINT,
  profile_deleted BOOLEAN,
  storage_note TEXT
)
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  msgs_count BIGINT;
  convs_count BIGINT;
  atts_count BIGINT;
  folders_count BIGINT;
BEGIN
  -- Delete messages first (child records)
  DELETE FROM sync_messages WHERE user_id = target_user_id;
  GET DIAGNOSTICS msgs_count = ROW_COUNT;

  -- Delete conversations
  DELETE FROM sync_conversations WHERE user_id = target_user_id;
  GET DIAGNOSTICS convs_count = ROW_COUNT;

  -- Delete attachment metadata
  DELETE FROM sync_attachments WHERE user_id = target_user_id;
  GET DIAGNOSTICS atts_count = ROW_COUNT;

  -- Delete folders (if table exists, ignore error if not)
  BEGIN
    DELETE FROM sync_folders WHERE user_id = target_user_id;
    GET DIAGNOSTICS folders_count = ROW_COUNT;
  EXCEPTION WHEN undefined_table THEN
    folders_count := 0;
  END;

  -- Delete user profile
  DELETE FROM user_sync_profiles WHERE id = target_user_id;

  RETURN QUERY SELECT
    msgs_count,
    convs_count,
    atts_count,
    folders_count,
    TRUE,
    'Note: Remote blob files under /' || target_user_id::text || '/ must be deleted separately via app wipe/delete-user tooling';
END;
$$ LANGUAGE plpgsql;

-- ============================================================
-- Admin Usage Examples (run in SQL Editor)
-- ============================================================
--
-- Dashboard overview:
--   SELECT * FROM admin_get_aggregate_stats();
--
-- List all users with usage:
--   SELECT * FROM admin_get_user_stats();
--
-- Find inactive users (90+ days):
--   SELECT * FROM admin_get_inactive_users(90);
--
-- Find heavy users (most messages):
--   SELECT * FROM admin_get_user_stats() ORDER BY message_count DESC LIMIT 10;
--
-- Find users using most storage:
--   SELECT * FROM admin_get_user_stats() ORDER BY storage_bytes DESC LIMIT 10;
--
-- Delete a user's data (CAREFUL!):
--   SELECT * FROM admin_delete_user_data('user-uuid-here');
-- ============================================================


-- ============================================================
-- App Logs Table (Analytics/Debugging)
-- ============================================================
-- This table is separate from the sync system and is used for
-- remote logging of app errors and events. Logs are NOT encrypted
-- as they don't contain user content, only technical diagnostics.
--
-- Note: This uses the anon key, not authenticated users, so RLS
-- policies must allow inserts from the 'anon' role.
-- ============================================================

CREATE TABLE IF NOT EXISTS app_logs (
  id UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  level TEXT NOT NULL,              -- 'debug', 'info', 'warning', 'error'
  message TEXT NOT NULL,
  error TEXT,                       -- Error message if applicable
  stack_trace TEXT,                 -- Stack trace for errors
  device_id TEXT,                   -- Anonymous device identifier
  device_model TEXT,                -- e.g., 'Windows 11', 'iPhone 15'
  os_version TEXT,                  -- OS version string
  app_version TEXT,                 -- App version (e.g., '1.3.0')
  extra_data JSONB                  -- Additional context as JSON
);

-- Indexes for efficient querying
CREATE INDEX IF NOT EXISTS idx_app_logs_created_at ON app_logs(created_at DESC);
CREATE INDEX IF NOT EXISTS idx_app_logs_level ON app_logs(level);
CREATE INDEX IF NOT EXISTS idx_app_logs_device_id ON app_logs(device_id);

-- Enable RLS (required for Supabase security)
ALTER TABLE app_logs ENABLE ROW LEVEL SECURITY;

-- Allow anonymous users to insert logs (app uses anon key for logging)
DROP POLICY IF EXISTS "Allow anonymous inserts" ON app_logs;
CREATE POLICY "Allow anonymous inserts" ON app_logs
  FOR INSERT
  TO anon
  WITH CHECK (true);

-- Allow authenticated users to insert logs (if user is logged in)
DROP POLICY IF EXISTS "Allow authenticated inserts" ON app_logs;
CREATE POLICY "Allow authenticated inserts" ON app_logs
  FOR INSERT
  TO authenticated
  WITH CHECK (true);

-- ============================================================
-- App Logs Admin Queries (run in SQL Editor)
-- ============================================================
--
-- View recent errors:
--   SELECT * FROM app_logs WHERE level = 'error' ORDER BY created_at DESC LIMIT 50;
--
-- Errors by app version:
--   SELECT app_version, COUNT(*) FROM app_logs WHERE level = 'error' GROUP BY app_version;
--
-- Clean up old logs (older than 30 days):
--   DELETE FROM app_logs WHERE created_at < NOW() - INTERVAL '30 days';
--
-- ============================================================
