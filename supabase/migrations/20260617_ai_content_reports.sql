-- SPDX-License-Identifier: MIT
-- AI content reports
-- Write-only client table for Google Play AI-generated content flagging.

CREATE TABLE IF NOT EXISTS public.ai_content_reports (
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
  metadata JSONB
);

CREATE INDEX IF NOT EXISTS idx_ai_content_reports_created_at
  ON public.ai_content_reports(created_at DESC);
CREATE INDEX IF NOT EXISTS idx_ai_content_reports_reason
  ON public.ai_content_reports(reason);
CREATE INDEX IF NOT EXISTS idx_ai_content_reports_device
  ON public.ai_content_reports(device_id);
CREATE INDEX IF NOT EXISTS idx_ai_content_reports_provider
  ON public.ai_content_reports(provider);

ALTER TABLE public.ai_content_reports ENABLE ROW LEVEL SECURITY;

CREATE POLICY "anon_insert_ai_content_reports"
  ON public.ai_content_reports
  FOR INSERT TO anon
  WITH CHECK (true);

CREATE POLICY "auth_insert_ai_content_reports"
  ON public.ai_content_reports
  FOR INSERT TO authenticated
  WITH CHECK (true);

CREATE POLICY "service_role_reads_ai_content_reports"
  ON public.ai_content_reports
  FOR SELECT TO service_role
  USING (true);
