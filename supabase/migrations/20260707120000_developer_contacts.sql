-- SPDX-License-Identifier: MIT
-- Developer contacts
-- Write-only client table for the in-app "Contact developer" channel.
-- Supersedes ai_content_reports (content flagging is now one `reason` value);
-- the old table is left in place for its historical rows.

CREATE TABLE IF NOT EXISTS public.developer_contacts (
  id UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  device_id TEXT,
  user_id UUID,
  app_version TEXT,
  platform TEXT,
  os_version TEXT,
  locale TEXT,
  reason TEXT NOT NULL,
  user_note TEXT,
  provider TEXT,
  model_id TEXT,
  conversation_local_id BIGINT,
  message_local_id BIGINT,
  message_role TEXT,
  message_status TEXT,
  content_excerpt TEXT,
  image_url TEXT,
  logs TEXT,
  metadata JSONB
);

CREATE INDEX IF NOT EXISTS idx_developer_contacts_created_at
  ON public.developer_contacts(created_at DESC);
CREATE INDEX IF NOT EXISTS idx_developer_contacts_reason
  ON public.developer_contacts(reason);
CREATE INDEX IF NOT EXISTS idx_developer_contacts_device
  ON public.developer_contacts(device_id);
CREATE INDEX IF NOT EXISTS idx_developer_contacts_provider
  ON public.developer_contacts(provider);

ALTER TABLE public.developer_contacts ENABLE ROW LEVEL SECURITY;

CREATE POLICY "anon_insert_developer_contacts"
  ON public.developer_contacts
  FOR INSERT TO anon
  WITH CHECK (true);

CREATE POLICY "auth_insert_developer_contacts"
  ON public.developer_contacts
  FOR INSERT TO authenticated
  WITH CHECK (true);

CREATE POLICY "service_role_reads_developer_contacts"
  ON public.developer_contacts
  FOR SELECT TO service_role
  USING (true);
