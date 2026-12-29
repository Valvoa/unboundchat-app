-- SPDX-License-Identifier: MIT
-- Genesis baseline for the five dashboard-created sync tables.
--
-- Historical production created user_sync_profiles, sync_folders,
-- sync_conversations, sync_messages, and sync_attachments by hand in the
-- Supabase dashboard. No recorded migration created them, so a fresh database
-- could not apply later migrations that reference these relations.
--
-- This file is deliberately versioned before 20250110. Production's
-- supabase_migrations.schema_migrations history starts at version 20250110 and
-- records (version, statements, name), with no checksum column. Supabase
-- migration ordering therefore treats this earlier version as superseded
-- history and does not apply it to the existing production database, while an
-- empty migration history applies it first.
--
-- Every structural statement is guarded. On a database where these tables,
-- columns, indexes, and baseline policies already have this shape, this file is
-- an effective no-op. Columns introduced by later migrations (including
-- base_revision, profile ciphertext revision counters, and change_seq) are
-- intentionally absent here.

CREATE TABLE IF NOT EXISTS public.user_sync_profiles (
  id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  encryption_salt TEXT NOT NULL,
  created_at TIMESTAMPTZ DEFAULT pg_catalog.now(),
  updated_at TIMESTAMPTZ DEFAULT pg_catalog.now(),
  last_sync_at TIMESTAMPTZ,
  device_count INTEGER DEFAULT 1,
  sync_version INTEGER DEFAULT 1,
  failed_decryption_attempts INTEGER DEFAULT 0,
  verifier_ciphertext TEXT,
  verifier_nonce TEXT,
  is_deleted BOOLEAN NOT NULL DEFAULT FALSE,
  encrypted_api_keys TEXT,
  api_keys_nonce TEXT,
  encrypted_model_settings TEXT,
  model_settings_nonce TEXT,
  encrypted_web_search_settings TEXT,
  web_search_settings_nonce TEXT,
  encrypted_title_gen_settings TEXT,
  title_gen_settings_nonce TEXT,
  encrypted_system_prompts TEXT,
  system_prompts_nonce TEXT,
  encrypted_chat_retention_settings TEXT,
  chat_retention_settings_nonce TEXT
);

CREATE TABLE IF NOT EXISTS public.sync_folders (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  sync_id TEXT NOT NULL,
  encrypted_data TEXT NOT NULL,
  nonce TEXT NOT NULL,
  revision INTEGER NOT NULL DEFAULT 1,
  is_deleted BOOLEAN DEFAULT FALSE,
  created_at TIMESTAMPTZ DEFAULT pg_catalog.now(),
  updated_at TIMESTAMPTZ DEFAULT pg_catalog.now(),
  CONSTRAINT sync_folders_user_id_sync_id_key UNIQUE (user_id, sync_id)
);

CREATE TABLE IF NOT EXISTS public.sync_conversations (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  sync_id TEXT NOT NULL,
  encrypted_data TEXT NOT NULL,
  nonce TEXT NOT NULL,
  revision INTEGER NOT NULL DEFAULT 1,
  is_deleted BOOLEAN DEFAULT FALSE,
  created_at TIMESTAMPTZ DEFAULT pg_catalog.now(),
  updated_at TIMESTAMPTZ DEFAULT pg_catalog.now(),
  CONSTRAINT sync_conversations_user_id_sync_id_key
    UNIQUE (user_id, sync_id)
);

CREATE TABLE IF NOT EXISTS public.sync_messages (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  conversation_sync_id TEXT NOT NULL,
  sync_id TEXT NOT NULL,
  encrypted_data TEXT NOT NULL,
  nonce TEXT NOT NULL,
  revision INTEGER NOT NULL DEFAULT 1,
  is_deleted BOOLEAN DEFAULT FALSE,
  created_at TIMESTAMPTZ DEFAULT pg_catalog.now(),
  updated_at TIMESTAMPTZ DEFAULT pg_catalog.now(),
  CONSTRAINT sync_messages_user_id_sync_id_key UNIQUE (user_id, sync_id)
);

CREATE TABLE IF NOT EXISTS public.sync_attachments (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  message_sync_id TEXT NOT NULL,
  sync_id TEXT NOT NULL,
  encrypted_metadata TEXT NOT NULL,
  nonce TEXT NOT NULL,
  storage_path TEXT,
  file_size INTEGER,
  is_deleted BOOLEAN DEFAULT FALSE,
  created_at TIMESTAMPTZ DEFAULT pg_catalog.now(),
  updated_at TIMESTAMPTZ DEFAULT pg_catalog.now(),
  CONSTRAINT sync_attachments_user_id_sync_id_key
    UNIQUE (user_id, sync_id)
);

-- Repair a dashboard-created table that exists but lacks a baseline column.
-- Potentially populated columns remain nullable in this repair path so the
-- migration never rewrites or rejects existing data.
ALTER TABLE public.user_sync_profiles
  ADD COLUMN IF NOT EXISTS id UUID,
  ADD COLUMN IF NOT EXISTS encryption_salt TEXT,
  ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT pg_catalog.now(),
  ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT pg_catalog.now(),
  ADD COLUMN IF NOT EXISTS last_sync_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS device_count INTEGER DEFAULT 1,
  ADD COLUMN IF NOT EXISTS sync_version INTEGER DEFAULT 1,
  ADD COLUMN IF NOT EXISTS failed_decryption_attempts INTEGER DEFAULT 0,
  ADD COLUMN IF NOT EXISTS verifier_ciphertext TEXT,
  ADD COLUMN IF NOT EXISTS verifier_nonce TEXT,
  ADD COLUMN IF NOT EXISTS is_deleted BOOLEAN DEFAULT FALSE,
  ADD COLUMN IF NOT EXISTS encrypted_api_keys TEXT,
  ADD COLUMN IF NOT EXISTS api_keys_nonce TEXT,
  ADD COLUMN IF NOT EXISTS encrypted_model_settings TEXT,
  ADD COLUMN IF NOT EXISTS model_settings_nonce TEXT,
  ADD COLUMN IF NOT EXISTS encrypted_web_search_settings TEXT,
  ADD COLUMN IF NOT EXISTS web_search_settings_nonce TEXT,
  ADD COLUMN IF NOT EXISTS encrypted_title_gen_settings TEXT,
  ADD COLUMN IF NOT EXISTS title_gen_settings_nonce TEXT,
  ADD COLUMN IF NOT EXISTS encrypted_system_prompts TEXT,
  ADD COLUMN IF NOT EXISTS system_prompts_nonce TEXT,
  ADD COLUMN IF NOT EXISTS encrypted_chat_retention_settings TEXT,
  ADD COLUMN IF NOT EXISTS chat_retention_settings_nonce TEXT;

ALTER TABLE public.sync_folders
  ADD COLUMN IF NOT EXISTS id UUID DEFAULT gen_random_uuid(),
  ADD COLUMN IF NOT EXISTS user_id UUID,
  ADD COLUMN IF NOT EXISTS sync_id TEXT,
  ADD COLUMN IF NOT EXISTS encrypted_data TEXT,
  ADD COLUMN IF NOT EXISTS nonce TEXT,
  ADD COLUMN IF NOT EXISTS revision INTEGER DEFAULT 1,
  ADD COLUMN IF NOT EXISTS is_deleted BOOLEAN DEFAULT FALSE,
  ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT pg_catalog.now(),
  ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT pg_catalog.now();

ALTER TABLE public.sync_conversations
  ADD COLUMN IF NOT EXISTS id UUID DEFAULT gen_random_uuid(),
  ADD COLUMN IF NOT EXISTS user_id UUID,
  ADD COLUMN IF NOT EXISTS sync_id TEXT,
  ADD COLUMN IF NOT EXISTS encrypted_data TEXT,
  ADD COLUMN IF NOT EXISTS nonce TEXT,
  ADD COLUMN IF NOT EXISTS revision INTEGER DEFAULT 1,
  ADD COLUMN IF NOT EXISTS is_deleted BOOLEAN DEFAULT FALSE,
  ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT pg_catalog.now(),
  ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT pg_catalog.now();

ALTER TABLE public.sync_messages
  ADD COLUMN IF NOT EXISTS id UUID DEFAULT gen_random_uuid(),
  ADD COLUMN IF NOT EXISTS user_id UUID,
  ADD COLUMN IF NOT EXISTS conversation_sync_id TEXT,
  ADD COLUMN IF NOT EXISTS sync_id TEXT,
  ADD COLUMN IF NOT EXISTS encrypted_data TEXT,
  ADD COLUMN IF NOT EXISTS nonce TEXT,
  ADD COLUMN IF NOT EXISTS revision INTEGER DEFAULT 1,
  ADD COLUMN IF NOT EXISTS is_deleted BOOLEAN DEFAULT FALSE,
  ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT pg_catalog.now(),
  ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT pg_catalog.now();

ALTER TABLE public.sync_attachments
  ADD COLUMN IF NOT EXISTS id UUID DEFAULT gen_random_uuid(),
  ADD COLUMN IF NOT EXISTS user_id UUID,
  ADD COLUMN IF NOT EXISTS message_sync_id TEXT,
  ADD COLUMN IF NOT EXISTS sync_id TEXT,
  ADD COLUMN IF NOT EXISTS encrypted_metadata TEXT,
  ADD COLUMN IF NOT EXISTS nonce TEXT,
  ADD COLUMN IF NOT EXISTS storage_path TEXT,
  ADD COLUMN IF NOT EXISTS file_size INTEGER,
  ADD COLUMN IF NOT EXISTS is_deleted BOOLEAN DEFAULT FALSE,
  ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ DEFAULT pg_catalog.now(),
  ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT pg_catalog.now();

CREATE UNIQUE INDEX IF NOT EXISTS user_sync_profiles_pkey
  ON public.user_sync_profiles (id);
CREATE UNIQUE INDEX IF NOT EXISTS sync_folders_user_id_sync_id_key
  ON public.sync_folders (user_id, sync_id);
CREATE UNIQUE INDEX IF NOT EXISTS sync_conversations_user_id_sync_id_key
  ON public.sync_conversations (user_id, sync_id);
CREATE UNIQUE INDEX IF NOT EXISTS sync_messages_user_id_sync_id_key
  ON public.sync_messages (user_id, sync_id);
CREATE UNIQUE INDEX IF NOT EXISTS sync_attachments_user_id_sync_id_key
  ON public.sync_attachments (user_id, sync_id);

CREATE INDEX IF NOT EXISTS idx_sync_folders_updated
  ON public.sync_folders (user_id, updated_at);
CREATE INDEX IF NOT EXISTS idx_sync_conversations_updated
  ON public.sync_conversations (user_id, updated_at);
CREATE INDEX IF NOT EXISTS idx_sync_messages_updated
  ON public.sync_messages (user_id, updated_at);
CREATE INDEX IF NOT EXISTS idx_sync_messages_conversation
  ON public.sync_messages (user_id, conversation_sync_id);
CREATE INDEX IF NOT EXISTS idx_sync_attachments_message
  ON public.sync_attachments (user_id, message_sync_id);

ALTER TABLE public.user_sync_profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sync_folders ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sync_conversations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sync_messages ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sync_attachments ENABLE ROW LEVEL SECURITY;

-- ---------------------------------------------------------------------------
-- app_logs
--
-- Like the five sync tables above, this was created by hand in the Supabase
-- dashboard and by no migration, so a fresh database aborted at
-- 20250124_app_logs_rls_policies.sql (`relation "app_logs" does not exist`).
-- 20260528 and 20260722130000 reference it too. Shape taken from production.
-- Verified by supabase/functions/_shared/migration_chain_test.ts.
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS public.app_logs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  created_at TIMESTAMPTZ DEFAULT now(),
  level TEXT NOT NULL,
  message TEXT NOT NULL,
  error TEXT,
  stack_trace TEXT,
  device_id TEXT,
  device_model TEXT,
  os_version TEXT,
  app_version TEXT,
  extra_data JSONB
);

CREATE INDEX IF NOT EXISTS idx_app_logs_created_at
  ON public.app_logs (created_at DESC);
CREATE INDEX IF NOT EXISTS idx_app_logs_level
  ON public.app_logs (level);
CREATE INDEX IF NOT EXISTS idx_app_logs_device_id
  ON public.app_logs (device_id);

-- ---------------------------------------------------------------------------
-- Deliberately NO row-level security policies in this file.
--
-- An earlier revision created baseline owner policies here. Ten of them
-- collided with 20260227_fix_sync_rls_policies.sql, which issues bare
-- CREATE POLICY statements with no preceding DROP, across sync_folders,
-- sync_conversations, sync_messages and sync_attachments. Production never hit
-- this because this file never applies there, but a fresh database aborted with
-- `policy "Users can view own folders" for table "sync_folders" already
-- exists`. Proven by supabase/functions/_shared/migration_chain_test.ts.
--
-- The three user_sync_profiles policies were additionally named "...own
-- profile" while production's (from 20260721120000) are "...own sync profile".
-- That name drift turns out to be harmless on its own — 20260721120000 bulk-
-- drops every existing policy on the table before recreating the canonical set
-- (see its DO block around line 1513) — but the policies are redundant here
-- regardless, so they go with the rest.
--
-- RLS is enabled above; the real policies arrive with the migrations that own
-- them (20260226, 20260227, 20260524, 20260528, 20260721120000, 20260724120000).
-- Between this file and those, the tables are enabled-with-no-policy, i.e.
-- deny-all, which is the correct posture for a database still being built.
-- ---------------------------------------------------------------------------
