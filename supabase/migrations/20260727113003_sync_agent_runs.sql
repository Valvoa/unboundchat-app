-- SPDX-License-Identifier: MIT
-- Migration: Sync Agent Runs
-- Date: 2026-07-27
-- Purpose: Server-side sync storage for terminal agent runs. Each row carries
--          an E2E-encrypted agent-run payload with its embedded steps; only IDs,
--          sync metadata, and the nullable conversation_sync_id routing key are
--          visible to the server.
--
-- Deliberate deviation from sync_agent_memories: there is NO conversation-delete
-- cascade trigger. The client nulls agent_runs.conversationId when a conversation
-- is deleted and keeps the completed run, so a server cascade would tombstone a
-- run that the client intentionally preserves.
--
-- Audit note: the one-time revision/argon2id/AAD repair and registration blocks
-- in 20260720080000, 20260721120000, and 20260721200000 enumerate only tables
-- that could already contain legacy rows. This new table starts empty, so those
-- historical repair statements need no equivalent. Those migrations also define
-- live ciphertext-rollout functions; their current bodies are replaced below so
-- future v1 -> v2 and v2 -> v3 transitions include sync_agent_runs.

-- ============================================================================
-- TABLE AND INDEXES
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.sync_agent_runs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  sync_id TEXT NOT NULL,
  conversation_sync_id TEXT NULL,
  encrypted_data TEXT NOT NULL,
  nonce TEXT NOT NULL,
  is_deleted BOOLEAN NOT NULL DEFAULT FALSE,
  revision BIGINT NOT NULL DEFAULT 1,
  base_revision BIGINT,
  change_seq BIGINT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT sync_agent_runs_change_seq_positive CHECK (change_seq > 0),
  UNIQUE (user_id, sync_id)
);

CREATE INDEX IF NOT EXISTS idx_sync_agent_runs_updated
  ON public.sync_agent_runs (user_id, updated_at);

CREATE INDEX IF NOT EXISTS idx_sync_agent_runs_conversation
  ON public.sync_agent_runs (user_id, conversation_sync_id)
  WHERE conversation_sync_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_sync_agent_runs_user_change_seq_sync_id
  ON public.sync_agent_runs (user_id, change_seq, sync_id);

-- ============================================================================
-- ROW LEVEL SECURITY
-- ============================================================================

ALTER TABLE public.sync_agent_runs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sync_agent_runs FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can select own agent runs"
  ON public.sync_agent_runs;
CREATE POLICY "Users can select own agent runs" ON public.sync_agent_runs
  FOR SELECT
  TO authenticated
  USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can insert own agent runs"
  ON public.sync_agent_runs;
CREATE POLICY "Users can insert own agent runs" ON public.sync_agent_runs
  FOR INSERT
  TO authenticated
  WITH CHECK (auth.uid() = user_id AND public.can_user_sync(auth.uid()));

DROP POLICY IF EXISTS "Users can update own agent runs"
  ON public.sync_agent_runs;
CREATE POLICY "Users can update own agent runs" ON public.sync_agent_runs
  FOR UPDATE
  TO authenticated
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id AND public.can_user_sync(auth.uid()));

DROP POLICY IF EXISTS "Users can delete own agent runs"
  ON public.sync_agent_runs;
CREATE POLICY "Users can delete own agent runs" ON public.sync_agent_runs
  FOR DELETE
  TO authenticated
  USING (auth.uid() = user_id);

-- ============================================================================
-- PER-TABLE TRIGGERS
-- ============================================================================

-- Mutable revision/tombstone invariants, including the current strict-rollout
-- behavior from 20260725100000_harden_mutable_sync_revision_rollout.sql.
DROP TRIGGER IF EXISTS trigger_sync_agent_runs_invariants
  ON public.sync_agent_runs;
CREATE TRIGGER trigger_sync_agent_runs_invariants
  BEFORE INSERT OR UPDATE ON public.sync_agent_runs
  FOR EACH ROW
  EXECUTE FUNCTION public.sync_apply_mutable_row_invariants();

-- 20260720080000 registers this companion trigger for every mutable entity.
DROP TRIGGER IF EXISTS trigger_sync_agent_runs_create_base_revision
  ON public.sync_agent_runs;
CREATE TRIGGER trigger_sync_agent_runs_create_base_revision
  AFTER INSERT ON public.sync_agent_runs
  FOR EACH ROW
  EXECUTE FUNCTION public.sync_enforce_create_base_revision();

-- Keep non-null routing references pointed at an active conversation. This does
-- not cascade deletion; a retained run remains valid after the client nulls it.
DROP TRIGGER IF EXISTS trigger_00_sync_agent_runs_parent_admission
  ON public.sync_agent_runs;
CREATE TRIGGER trigger_00_sync_agent_runs_parent_admission
  BEFORE INSERT OR UPDATE ON public.sync_agent_runs
  FOR EACH ROW
  EXECUTE FUNCTION public.sync_enforce_active_conversation_parent();

-- Enforce the account's live ciphertext generation on new and rewritten rows.
DROP TRIGGER IF EXISTS enforce_sync_agent_runs_ciphertext_format
  ON public.sync_agent_runs;
CREATE TRIGGER enforce_sync_agent_runs_ciphertext_format
  BEFORE INSERT OR UPDATE OF encrypted_data ON public.sync_agent_runs
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_sync_row_ciphertext_format('encrypted_data');

-- Cursor-v2 assignment uses the same statement prelock and row allocator as the
-- six tables registered by 20260724140000_sync_change_seq_v2.sql.
DROP TRIGGER IF EXISTS trigger_00_sync_change_head_prelock
  ON public.sync_agent_runs;
CREATE TRIGGER trigger_00_sync_change_head_prelock
  BEFORE INSERT OR UPDATE ON public.sync_agent_runs
  FOR EACH STATEMENT
  EXECUTE FUNCTION public.sync_prelock_change_head();

DROP TRIGGER IF EXISTS trigger_zz_sync_change_seq
  ON public.sync_agent_runs;
CREATE TRIGGER trigger_zz_sync_change_seq
  BEFORE INSERT OR UPDATE ON public.sync_agent_runs
  FOR EACH ROW
  EXECUTE FUNCTION public.sync_assign_change_seq();

-- Account deletion must reject writes that race the saga.
DROP TRIGGER IF EXISTS reject_account_deletion_writes
  ON public.sync_agent_runs;
CREATE TRIGGER reject_account_deletion_writes
  BEFORE INSERT OR UPDATE ON public.sync_agent_runs
  FOR EACH ROW
  EXECUTE FUNCTION public.reject_sync_write_during_account_deletion();

-- ============================================================================
-- LIVE CIPHERTEXT-ROLLOUT FUNCTIONS
-- ============================================================================
-- Bodies copied from the latest definitions in 20260721120000 and
-- 20260721200000. Only sync_agent_runs table-list entries are added.

CREATE OR REPLACE FUNCTION public.lock_sync_ciphertext_activation(
  check_user_id UUID
)
RETURNS BOOLEAN
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF auth.uid() IS NULL OR auth.uid() <> check_user_id THEN
    RETURN FALSE;
  END IF;
  LOCK TABLE
    public.sync_attachments,
    public.sync_tool_data,
    public.sync_agent_memories,
    public.sync_agent_runs,
    public.sync_messages,
    public.sync_conversations,
    public.sync_folders,
    public.user_sync_profiles
  IN SHARE MODE;
  RETURN EXISTS (
    SELECT 1
    FROM public.user_sync_profiles
    WHERE id = check_user_id
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.rewrite_sync_ciphertext(
  p_table_name TEXT,
  p_sync_id TEXT,
  p_expected_revision INTEGER,
  p_ciphertext TEXT,
  p_nonce TEXT,
  p_storage_path TEXT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_user_id UUID := auth.uid();
  current_session_id UUID := public.sync_current_session_id();
  epoch public.sync_account_ciphertext_epochs%ROWTYPE;
  rewritten_sync_id TEXT;
BEGIN
  IF current_user_id IS NULL
     OR current_session_id IS NULL
     OR p_table_name NOT IN (
       'sync_folders',
       'sync_conversations',
       'sync_messages',
       'sync_tool_data',
       'sync_agent_memories',
       'sync_agent_runs',
       'sync_attachments'
     )
     OR p_sync_id IS NULL
     OR p_expected_revision IS NULL
     OR p_expected_revision < 1
     OR p_ciphertext IS NULL
     OR p_ciphertext NOT LIKE 'v2:%'
     OR p_nonce IS NULL
     OR pg_catalog.length(p_nonce) = 0 THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;
  EXECUTE pg_catalog.format(
    'LOCK TABLE public.%I IN ROW EXCLUSIVE MODE',
    p_table_name
  );
  PERFORM public.lock_sync_ciphertext_account(current_user_id);
  IF NOT public.is_sync_ciphertext_generation_bound_current(current_user_id) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;

  SELECT * INTO epoch
  FROM public.sync_account_ciphertext_epochs
  WHERE user_id = current_user_id;
  IF NOT FOUND
     OR epoch.migration_state <> 'migrating'
     OR epoch.migration_session_id <> current_session_id
     OR NOT public.sync_session_supports_ciphertext_format(current_user_id, 2) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;

  PERFORM pg_catalog.set_config(
    'unboundchat.sync_ciphertext_rewrap',
    'true',
    TRUE
  );
  IF p_table_name = 'sync_attachments' THEN
    EXECUTE pg_catalog.format(
      'UPDATE public.%I '
      'SET encrypted_metadata = $1, nonce = $2, storage_path = $3 '
      'WHERE user_id = $4 AND sync_id = $5 AND revision = $6 '
      'RETURNING sync_id',
      p_table_name
    )
    INTO rewritten_sync_id
    USING p_ciphertext, p_nonce, p_storage_path,
      current_user_id, p_sync_id, p_expected_revision;
  ELSE
    EXECUTE pg_catalog.format(
      'UPDATE public.%I '
      'SET encrypted_data = $1, nonce = $2 '
      'WHERE user_id = $3 AND sync_id = $4 AND revision = $5 '
      'RETURNING sync_id',
      p_table_name
    )
    INTO rewritten_sync_id
    USING p_ciphertext, p_nonce,
      current_user_id, p_sync_id, p_expected_revision;
  END IF;
  PERFORM pg_catalog.set_config(
    'unboundchat.sync_ciphertext_rewrap',
    '',
    TRUE
  );
  RETURN rewritten_sync_id IS NOT NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.complete_argon2id_sync_ciphertext_migration(
  p_verifier_ciphertext TEXT,
  p_verifier_nonce TEXT,
  p_profile_updated_at TIMESTAMPTZ,
  p_encrypted_api_keys TEXT,
  p_api_keys_nonce TEXT,
  p_encrypted_model_settings TEXT,
  p_model_settings_nonce TEXT,
  p_encrypted_web_search_settings TEXT,
  p_web_search_settings_nonce TEXT,
  p_encrypted_title_gen_settings TEXT,
  p_title_gen_settings_nonce TEXT,
  p_encrypted_system_prompts TEXT,
  p_system_prompts_nonce TEXT,
  p_encrypted_chat_retention_settings TEXT,
  p_chat_retention_settings_nonce TEXT,
  p_legacy_blob_count INTEGER
)
RETURNS BOOLEAN
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_user_id UUID := auth.uid();
  current_session_id UUID := public.sync_current_session_id();
  epoch public.sync_account_ciphertext_epochs%ROWTYPE;
  table_name TEXT;
  ciphertext_column TEXT;
  has_legacy BOOLEAN;
  value TEXT;
BEGIN
  IF current_user_id IS NULL OR current_session_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;
  LOCK TABLE
    public.sync_attachments,
    public.sync_tool_data,
    public.sync_agent_memories,
    public.sync_agent_runs,
    public.sync_messages,
    public.sync_conversations,
    public.sync_folders
  IN SHARE ROW EXCLUSIVE MODE;
  PERFORM public.lock_sync_ciphertext_account(current_user_id);
  IF NOT public.is_sync_ciphertext_generation_bound_current(current_user_id) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;

  SELECT * INTO epoch
  FROM public.sync_account_ciphertext_epochs
  WHERE user_id = current_user_id
  FOR UPDATE;
  IF NOT FOUND
     OR epoch.migration_state <> 'migrating'
     OR epoch.migration_session_id <> current_session_id
     OR NOT public.sync_session_supports_ciphertext_format(current_user_id, 2) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;

  IF p_legacy_blob_count IS DISTINCT FROM 0 THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514',
      MESSAGE = 'LEGACY_SYNC_BLOB_REMAINS';
  END IF;


  FOREACH table_name IN ARRAY ARRAY[
    'sync_folders',
    'sync_conversations',
    'sync_messages',
    'sync_tool_data',
    'sync_agent_memories',
    'sync_agent_runs',
    'sync_attachments'
  ] LOOP
    ciphertext_column := CASE
      WHEN table_name = 'sync_attachments' THEN 'encrypted_metadata'
      ELSE 'encrypted_data'
    END;
    EXECUTE pg_catalog.format(
      'SELECT EXISTS ('
      'SELECT 1 FROM public.%I '
      'WHERE user_id = $1 AND (%I IS NULL OR %I NOT LIKE ''v2:%%'')'
      ')',
      table_name,
      ciphertext_column,
      ciphertext_column
    ) INTO has_legacy USING current_user_id;
    IF has_legacy THEN
      RAISE EXCEPTION USING
        ERRCODE = '23514',
        MESSAGE = 'LEGACY_SYNC_CIPHERTEXT_REMAINS',
        DETAIL = pg_catalog.format('table=%s', table_name);
    END IF;
  END LOOP;

  IF EXISTS (
    SELECT 1
    FROM public.sync_attachments
    WHERE user_id = current_user_id
      AND storage_path IS NOT NULL
      AND storage_path NOT LIKE current_user_id::TEXT || '/%/v2/file.bin'
  ) THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514',
      MESSAGE = 'LEGACY_SYNC_BLOB_PATH_REMAINS';
  END IF;

  FOREACH value IN ARRAY ARRAY[
    p_verifier_ciphertext,
    p_encrypted_api_keys,
    p_encrypted_model_settings,
    p_encrypted_web_search_settings,
    p_encrypted_title_gen_settings,
    p_encrypted_system_prompts,
    p_encrypted_chat_retention_settings
  ] LOOP
    IF value IS NOT NULL AND value NOT LIKE 'v2:%' THEN
      RAISE EXCEPTION USING
        ERRCODE = '23514',
        MESSAGE = 'LEGACY_SYNC_PROFILE_CIPHERTEXT_REMAINS';
    END IF;
  END LOOP;

  IF p_verifier_ciphertext IS NULL OR p_verifier_nonce IS NULL THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514',
      MESSAGE = 'SYNC_MIGRATION_VERIFIER_REQUIRED';
  END IF;

  IF (p_encrypted_api_keys IS NULL) <> (p_api_keys_nonce IS NULL)
     OR (p_encrypted_model_settings IS NULL) <> (p_model_settings_nonce IS NULL)
     OR (p_encrypted_web_search_settings IS NULL) <> (p_web_search_settings_nonce IS NULL)
     OR (p_encrypted_title_gen_settings IS NULL) <> (p_title_gen_settings_nonce IS NULL)
     OR (p_encrypted_system_prompts IS NULL) <> (p_system_prompts_nonce IS NULL)
     OR (p_encrypted_chat_retention_settings IS NULL) <>
        (p_chat_retention_settings_nonce IS NULL) THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514',
      MESSAGE = 'SYNC_MIGRATION_PROFILE_PAIR_INVALID';
  END IF;

  PERFORM pg_catalog.set_config(
    'unboundchat.sync_encryption_transition',
    'migrate',
    TRUE
  );

  UPDATE public.user_sync_profiles
  SET verifier_ciphertext = p_verifier_ciphertext,
      verifier_nonce = p_verifier_nonce,
      encrypted_api_keys = p_encrypted_api_keys,
      api_keys_nonce = p_api_keys_nonce,
      encrypted_model_settings = p_encrypted_model_settings,
      model_settings_nonce = p_model_settings_nonce,
      encrypted_web_search_settings = p_encrypted_web_search_settings,
      web_search_settings_nonce = p_web_search_settings_nonce,
      encrypted_title_gen_settings = p_encrypted_title_gen_settings,
      title_gen_settings_nonce = p_title_gen_settings_nonce,
      encrypted_system_prompts = p_encrypted_system_prompts,
      system_prompts_nonce = p_system_prompts_nonce,
      encrypted_chat_retention_settings = p_encrypted_chat_retention_settings,
      chat_retention_settings_nonce = p_chat_retention_settings_nonce,
      updated_at = pg_catalog.now()
  WHERE id = current_user_id
    AND COALESCE(is_deleted, FALSE) = FALSE
    AND updated_at = p_profile_updated_at;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514',
      MESSAGE = 'SYNC_MIGRATION_PROFILE_REQUIRED';
  END IF;

  UPDATE public.sync_account_ciphertext_epochs
  SET ciphertext_version = 2,
      migration_state = 'stable',
      migration_session_id = NULL,
      migration_started_at = NULL,
      updated_at = pg_catalog.now()
  WHERE user_id = current_user_id;

  PERFORM pg_catalog.set_config(
    'unboundchat.sync_encryption_transition',
    '',
    TRUE
  );
  RETURN TRUE;
END;
$$;

CREATE OR REPLACE FUNCTION public.rewrite_sync_ciphertext_v3(
  p_table_name TEXT,
  p_sync_id TEXT,
  p_expected_revision INTEGER,
  p_ciphertext TEXT,
  p_nonce TEXT,
  p_storage_path TEXT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_user_id UUID := auth.uid();
  current_session_id UUID := public.sync_current_session_id();
  epoch public.sync_account_ciphertext_epochs%ROWTYPE;
  rewritten_sync_id TEXT;
BEGIN
  IF current_user_id IS NULL OR current_session_id IS NULL
     OR p_table_name NOT IN (
       'sync_folders', 'sync_conversations', 'sync_messages',
       'sync_tool_data', 'sync_agent_memories', 'sync_agent_runs',
       'sync_attachments'
     )
     OR p_sync_id IS NULL OR p_expected_revision IS NULL
     OR p_expected_revision < 1
     OR p_ciphertext IS NULL OR p_ciphertext NOT LIKE 'v3:%'
     OR NULLIF(pg_catalog.btrim(p_nonce), '') IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;
  EXECUTE pg_catalog.format(
    'LOCK TABLE public.%I IN ROW EXCLUSIVE MODE', p_table_name
  );
  PERFORM public.lock_sync_ciphertext_account(current_user_id);
  IF NOT public.is_sync_ciphertext_generation_bound_current(current_user_id) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;
  SELECT * INTO epoch
  FROM public.sync_account_ciphertext_epochs
  WHERE user_id = current_user_id;
  IF NOT FOUND OR epoch.ciphertext_version <> 2
     OR epoch.migration_state <> 'migrating'
     OR epoch.migration_session_id <> current_session_id
     OR NOT public.sync_session_supports_ciphertext_format(current_user_id, 3)
  THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;

  PERFORM pg_catalog.set_config('unboundchat.sync_ciphertext_rewrap', 'true', TRUE);
  IF p_table_name = 'sync_attachments' THEN
    EXECUTE pg_catalog.format(
      'UPDATE public.%I SET encrypted_metadata = $1, nonce = $2, '
      'storage_path = $3 WHERE user_id = $4 AND sync_id = $5 '
      'AND revision = $6 RETURNING sync_id', p_table_name
    ) INTO rewritten_sync_id
    USING p_ciphertext, p_nonce, p_storage_path,
      current_user_id, p_sync_id, p_expected_revision;
  ELSE
    EXECUTE pg_catalog.format(
      'UPDATE public.%I SET encrypted_data = $1, nonce = $2 '
      'WHERE user_id = $3 AND sync_id = $4 AND revision = $5 '
      'RETURNING sync_id', p_table_name
    ) INTO rewritten_sync_id
    USING p_ciphertext, p_nonce,
      current_user_id, p_sync_id, p_expected_revision;
  END IF;
  PERFORM pg_catalog.set_config('unboundchat.sync_ciphertext_rewrap', '', TRUE);
  RETURN rewritten_sync_id IS NOT NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.complete_aad_sync_ciphertext_migration(
  p_verifier_ciphertext TEXT,
  p_verifier_nonce TEXT,
  p_profile_updated_at TIMESTAMPTZ,
  p_encrypted_api_keys TEXT,
  p_api_keys_nonce TEXT,
  p_encrypted_model_settings TEXT,
  p_model_settings_nonce TEXT,
  p_encrypted_web_search_settings TEXT,
  p_web_search_settings_nonce TEXT,
  p_encrypted_title_gen_settings TEXT,
  p_title_gen_settings_nonce TEXT,
  p_encrypted_system_prompts TEXT,
  p_system_prompts_nonce TEXT,
  p_encrypted_chat_retention_settings TEXT,
  p_chat_retention_settings_nonce TEXT,
  p_legacy_blob_count INTEGER
)
RETURNS BOOLEAN
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_user_id UUID := auth.uid();
  current_session_id UUID := public.sync_current_session_id();
  epoch public.sync_account_ciphertext_epochs%ROWTYPE;
  table_name TEXT;
  ciphertext_column TEXT;
  has_legacy BOOLEAN;
  value TEXT;
BEGIN
  IF current_user_id IS NULL OR current_session_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;
  LOCK TABLE
    public.sync_attachments,
    public.sync_tool_data,
    public.sync_agent_memories,
    public.sync_agent_runs,
    public.sync_messages,
    public.sync_conversations,
    public.sync_folders
  IN SHARE ROW EXCLUSIVE MODE;
  PERFORM public.lock_sync_ciphertext_account(current_user_id);
  IF NOT public.is_sync_ciphertext_generation_bound_current(current_user_id) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;
  SELECT * INTO epoch
  FROM public.sync_account_ciphertext_epochs
  WHERE user_id = current_user_id
  FOR UPDATE;
  IF NOT FOUND OR epoch.ciphertext_version <> 2
     OR epoch.migration_state <> 'migrating'
     OR epoch.migration_session_id <> current_session_id
     OR NOT public.sync_session_supports_ciphertext_format(current_user_id, 3)
  THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;
  IF p_legacy_blob_count IS DISTINCT FROM 0 THEN
    RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'LEGACY_SYNC_BLOB_REMAINS';
  END IF;

  FOREACH table_name IN ARRAY ARRAY[
    'sync_folders', 'sync_conversations', 'sync_messages',
    'sync_tool_data', 'sync_agent_memories', 'sync_agent_runs',
    'sync_attachments'
  ] LOOP
    ciphertext_column := CASE WHEN table_name = 'sync_attachments'
      THEN 'encrypted_metadata' ELSE 'encrypted_data' END;
    EXECUTE pg_catalog.format(
      'SELECT EXISTS (SELECT 1 FROM public.%I WHERE user_id = $1 '
      'AND (%I IS NULL OR %I NOT LIKE ''v3:%%''))',
      table_name, ciphertext_column, ciphertext_column
    ) INTO has_legacy USING current_user_id;
    IF has_legacy THEN
      RAISE EXCEPTION USING
        ERRCODE = '23514',
        MESSAGE = 'LEGACY_SYNC_CIPHERTEXT_REMAINS',
        DETAIL = pg_catalog.format('table=%s', table_name);
    END IF;
  END LOOP;
  IF EXISTS (
    SELECT 1 FROM public.sync_attachments
    WHERE user_id = current_user_id AND storage_path IS NOT NULL
      AND storage_path NOT LIKE current_user_id::TEXT || '/%/v3/file.bin'
  ) THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514', MESSAGE = 'LEGACY_SYNC_BLOB_PATH_REMAINS';
  END IF;
  FOREACH value IN ARRAY ARRAY[
    p_verifier_ciphertext,
    p_encrypted_api_keys,
    p_encrypted_model_settings,
    p_encrypted_web_search_settings,
    p_encrypted_title_gen_settings,
    p_encrypted_system_prompts,
    p_encrypted_chat_retention_settings
  ] LOOP
    IF value IS NOT NULL AND value NOT LIKE 'v3:%' THEN
      RAISE EXCEPTION USING
        ERRCODE = '23514', MESSAGE = 'LEGACY_SYNC_PROFILE_CIPHERTEXT_REMAINS';
    END IF;
  END LOOP;
  IF p_verifier_ciphertext IS NULL OR p_verifier_nonce IS NULL THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514', MESSAGE = 'SYNC_MIGRATION_VERIFIER_REQUIRED';
  END IF;
  IF (p_encrypted_api_keys IS NULL) <> (p_api_keys_nonce IS NULL)
     OR (p_encrypted_model_settings IS NULL) <> (p_model_settings_nonce IS NULL)
     OR (p_encrypted_web_search_settings IS NULL) <>
        (p_web_search_settings_nonce IS NULL)
     OR (p_encrypted_title_gen_settings IS NULL) <>
        (p_title_gen_settings_nonce IS NULL)
     OR (p_encrypted_system_prompts IS NULL) <>
        (p_system_prompts_nonce IS NULL)
     OR (p_encrypted_chat_retention_settings IS NULL) <>
        (p_chat_retention_settings_nonce IS NULL) THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514', MESSAGE = 'SYNC_MIGRATION_PROFILE_PAIR_INVALID';
  END IF;

  PERFORM pg_catalog.set_config(
    'unboundchat.sync_encryption_transition', 'migrate', TRUE
  );
  UPDATE public.user_sync_profiles
  SET verifier_ciphertext = p_verifier_ciphertext,
      verifier_nonce = p_verifier_nonce,
      encrypted_api_keys = p_encrypted_api_keys,
      api_keys_nonce = p_api_keys_nonce,
      encrypted_model_settings = p_encrypted_model_settings,
      model_settings_nonce = p_model_settings_nonce,
      encrypted_web_search_settings = p_encrypted_web_search_settings,
      web_search_settings_nonce = p_web_search_settings_nonce,
      encrypted_title_gen_settings = p_encrypted_title_gen_settings,
      title_gen_settings_nonce = p_title_gen_settings_nonce,
      encrypted_system_prompts = p_encrypted_system_prompts,
      system_prompts_nonce = p_system_prompts_nonce,
      encrypted_chat_retention_settings = p_encrypted_chat_retention_settings,
      chat_retention_settings_nonce = p_chat_retention_settings_nonce,
      updated_at = pg_catalog.now()
  WHERE id = current_user_id
    AND COALESCE(is_deleted, FALSE) = FALSE
    AND updated_at = p_profile_updated_at;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514', MESSAGE = 'SYNC_MIGRATION_PROFILE_REQUIRED';
  END IF;
  UPDATE public.sync_account_ciphertext_epochs
  SET ciphertext_version = 3,
      migration_state = 'stable',
      migration_session_id = NULL,
      migration_started_at = NULL,
      updated_at = pg_catalog.now()
  WHERE user_id = current_user_id
    AND ciphertext_version = 2
    AND migration_state = 'migrating'
    AND migration_session_id = current_session_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
  END IF;
  PERFORM pg_catalog.set_config(
    'unboundchat.sync_encryption_transition', '', TRUE
  );
  RETURN TRUE;
END;
$$;

-- ============================================================================
-- CHANGE HORIZON
-- ============================================================================
-- Current body copied unchanged from 20260724140000_sync_change_seq_v2.sql.
-- The new table participates through the two assignment triggers above, which
-- advance the shared user_sync_change_heads row transactionally.

CREATE OR REPLACE FUNCTION public.get_sync_change_horizon()
RETURNS TABLE (
  protocol_version INTEGER,
  committed_head BIGINT,
  backfill_head BIGINT
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  current_user_id UUID := auth.uid();
BEGIN
  IF current_user_id IS NULL THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'AUTHENTICATION_REQUIRED';
  END IF;

  RETURN QUERY
  SELECT
    2,
    COALESCE(head.committed_head, 0),
    COALESCE(head.backfill_head, 0)
  FROM (VALUES (1)) AS singleton(value)
  LEFT JOIN public.user_sync_change_heads AS head
    ON head.user_id = current_user_id;
END;
$function$;

-- ============================================================================
-- DELETE-USER SAGA
-- ============================================================================
-- Current bodies copied from 20260722010000 and, for the verification-capable
-- delete sweep, 20260724160000. Only sync_agent_runs inventory entries are added.

CREATE OR REPLACE FUNCTION public.assert_account_deletion_catalog_allowlist()
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  unknown_table TEXT;
  allowed_tables CONSTANT TEXT[] := ARRAY[
    'profiles', 'user_sync_profiles', 'sync_folders', 'sync_conversations',
    'sync_messages', 'sync_attachments', 'sync_tool_data',
    'sync_agent_memories', 'sync_agent_runs', 'sync_cost_events',
    'user_subscriptions',
    'user_devices', 'sync_encryption_reset_guards',
    'sync_session_reset_generations', 'sync_session_ciphertext_capabilities',
    'sync_account_ciphertext_epochs', 'revenuecat_webhook_events',
    'ai_content_reports', 'developer_contacts', 'app_logs',
    -- Created by 20260724140000 (cursor v2). It carries user_id and an
    -- auth.users FK, so omitting it makes this assertion raise
    -- `unallowlisted_user_table` and every account deletion fails before it
    -- starts. Listing it here is safe whether or not cursor v2 has deployed:
    -- the assertion only inspects tables that actually exist.
    'user_sync_change_heads'
  ];
  survivor_tables CONSTANT TEXT[] := ARRAY[
    'account_deletion_receipts', 'account_deletion_tombstones',
    'admin_operation_events'
  ];
BEGIN
  PERFORM public.require_account_deletion_service_role();
  SELECT column_info.table_name INTO unknown_table
  FROM information_schema.columns AS column_info
  JOIN information_schema.tables AS table_info
    ON table_info.table_schema = column_info.table_schema
   AND table_info.table_name = column_info.table_name
  WHERE column_info.table_schema = 'public'
    AND table_info.table_type = 'BASE TABLE'
    AND column_info.column_name = 'user_id'
    AND NOT (column_info.table_name = ANY(allowed_tables || survivor_tables))
  ORDER BY column_info.table_name
  LIMIT 1;
  IF unknown_table IS NOT NULL THEN
    RAISE EXCEPTION 'unallowlisted_user_table'
      USING ERRCODE = 'P0001', DETAIL = unknown_table;
  END IF;

  SELECT relation.relname INTO unknown_table
  FROM pg_catalog.pg_constraint AS constraint_info
  JOIN pg_catalog.pg_class AS relation
    ON relation.oid = constraint_info.conrelid
  JOIN pg_catalog.pg_namespace AS namespace
    ON namespace.oid = relation.relnamespace
  WHERE constraint_info.contype = 'f'
    AND constraint_info.confrelid = 'auth.users'::pg_catalog.regclass
    AND namespace.nspname = 'public'
    AND NOT (relation.relname = ANY(allowed_tables || survivor_tables))
  ORDER BY relation.relname
  LIMIT 1;
  IF unknown_table IS NOT NULL THEN
    RAISE EXCEPTION 'unallowlisted_auth_user_table'
      USING ERRCODE = 'P0001', DETAIL = unknown_table;
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.delete_account_relational_data(
  p_operation_id UUID,
  p_lease_token UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target_user_id UUID;
  current_table TEXT;
  owner_column TEXT;
  deleted_count BIGINT;
  residual_count BIGINT;
  batch_size CONSTANT INTEGER := 500;
  complete BOOLEAN := TRUE;
  counts JSONB := '{}'::JSONB;
  residuals JSONB := '{}'::JSONB;
BEGIN
  PERFORM public.require_account_deletion_service_role();
  PERFORM public.assert_account_deletion_catalog_allowlist();
  SELECT receipt.user_id INTO target_user_id
  FROM public.account_deletion_receipts AS receipt
  WHERE receipt.operation_id = p_operation_id
    AND receipt.status IN ('relational', 'verifying')
    AND receipt.lease_token = p_lease_token
    AND receipt.lease_expires_at > pg_catalog.now()
  FOR UPDATE;
  IF target_user_id IS NULL THEN
    RAISE EXCEPTION 'deletion_lease_lost' USING ERRCODE = '40001';
  END IF;

  FOREACH current_table IN ARRAY ARRAY[
    'sync_attachments', 'sync_tool_data', 'sync_agent_memories',
    'sync_agent_runs',
    'sync_messages', 'sync_conversations', 'sync_folders', 'sync_cost_events',
    'revenuecat_webhook_events', 'user_subscriptions', 'user_devices',
    'sync_session_reset_generations', 'sync_session_ciphertext_capabilities',
    'sync_encryption_reset_guards', 'sync_account_ciphertext_epochs',
    'ai_content_reports', 'developer_contacts', 'app_logs',
    -- Cursor v2's per-user head. Its auth.users FK is ON DELETE CASCADE, so
    -- the row would eventually go anyway, but the sweep deletes and then
    -- residual-verifies every allowlisted table, and a table it never visits
    -- can never be proven empty. The to_regclass guard below skips it
    -- harmlessly while cursor v2 is still undeployed.
    'user_sync_change_heads',
    'user_sync_profiles', 'profiles'
  ] LOOP
    IF pg_catalog.to_regclass('public.' || current_table) IS NULL THEN
      counts := counts || pg_catalog.jsonb_build_object(current_table, 0);
      residuals := residuals || pg_catalog.jsonb_build_object(current_table, 0);
      CONTINUE;
    END IF;
    owner_column := CASE WHEN current_table IN ('user_sync_profiles', 'profiles')
      THEN 'id' ELSE 'user_id' END;
    IF NOT EXISTS (
      SELECT 1 FROM information_schema.columns AS column_info
      WHERE column_info.table_schema = 'public'
        AND column_info.table_name = current_table
        AND column_info.column_name = owner_column
    ) THEN
      IF current_table = 'app_logs' THEN
        counts := counts || pg_catalog.jsonb_build_object(current_table, 0);
        residuals := residuals || pg_catalog.jsonb_build_object(current_table, 0);
        CONTINUE;
      END IF;
      RAISE EXCEPTION 'deletion_owner_column_missing'
        USING ERRCODE = 'P0001', DETAIL = current_table;
    END IF;
    IF current_table = 'app_logs' THEN
      EXECUTE pg_catalog.format(
        'WITH deletion_batch AS ('
        '  SELECT ctid FROM public.%I WHERE %I = $1::TEXT LIMIT $2'
        '), deleted AS ('
        '  DELETE FROM public.%I AS target USING deletion_batch '
        '  WHERE target.ctid = deletion_batch.ctid RETURNING 1'
        ') SELECT count(*) FROM deleted',
        current_table, owner_column, current_table
      ) INTO deleted_count USING target_user_id, batch_size;
      EXECUTE pg_catalog.format(
        'SELECT count(*) FROM ('
        '  SELECT 1 FROM public.%I WHERE %I = $1::TEXT LIMIT 1'
        ') AS bounded_residual',
        current_table, owner_column
      ) INTO residual_count USING target_user_id;
    ELSE
      EXECUTE pg_catalog.format(
        'WITH deletion_batch AS ('
        '  SELECT ctid FROM public.%I WHERE %I = $1 LIMIT $2'
        '), deleted AS ('
        '  DELETE FROM public.%I AS target USING deletion_batch '
        '  WHERE target.ctid = deletion_batch.ctid RETURNING 1'
        ') SELECT count(*) FROM deleted',
        current_table, owner_column, current_table
      ) INTO deleted_count USING target_user_id, batch_size;
      EXECUTE pg_catalog.format(
        'SELECT count(*) FROM ('
        '  SELECT 1 FROM public.%I WHERE %I = $1 LIMIT 1'
        ') AS bounded_residual',
        current_table, owner_column
      ) INTO residual_count USING target_user_id;
    END IF;
    counts := counts || pg_catalog.jsonb_build_object(current_table, deleted_count);
    residuals := residuals
      || pg_catalog.jsonb_build_object(current_table, residual_count);
    complete := complete AND residual_count = 0;
  END LOOP;
  RETURN pg_catalog.jsonb_build_object(
    'complete', complete,
    'deleted', counts,
    'residuals', residuals
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.account_deletion_relational_residuals(
  p_operation_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target_user_id UUID;
  current_table TEXT;
  owner_column TEXT;
  residual_count BIGINT;
  counts JSONB := '{}'::JSONB;
BEGIN
  PERFORM public.require_account_deletion_service_role();
  PERFORM public.assert_account_deletion_catalog_allowlist();
  SELECT user_id INTO target_user_id
  FROM public.account_deletion_receipts
  WHERE operation_id = p_operation_id;
  IF target_user_id IS NULL THEN
    RAISE EXCEPTION 'deletion_operation_missing' USING ERRCODE = '22023';
  END IF;
  FOREACH current_table IN ARRAY ARRAY[
    'sync_attachments', 'sync_tool_data', 'sync_agent_memories',
    'sync_agent_runs',
    'sync_messages', 'sync_conversations', 'sync_folders', 'sync_cost_events',
    'revenuecat_webhook_events', 'user_subscriptions', 'user_devices',
    'sync_session_reset_generations', 'sync_session_ciphertext_capabilities',
    'sync_encryption_reset_guards', 'sync_account_ciphertext_epochs',
    'ai_content_reports', 'developer_contacts', 'app_logs',
    'user_sync_profiles', 'profiles'
  ] LOOP
    IF pg_catalog.to_regclass('public.' || current_table) IS NULL THEN
      counts := counts || pg_catalog.jsonb_build_object(current_table, 0);
      CONTINUE;
    END IF;
    owner_column := CASE WHEN current_table IN ('user_sync_profiles', 'profiles')
      THEN 'id' ELSE 'user_id' END;
    IF NOT EXISTS (
      SELECT 1 FROM information_schema.columns AS column_info
      WHERE column_info.table_schema = 'public'
        AND column_info.table_name = current_table
        AND column_info.column_name = owner_column
    ) THEN
      IF current_table = 'app_logs' THEN
        counts := counts || pg_catalog.jsonb_build_object(current_table, 0);
        CONTINUE;
      END IF;
      RAISE EXCEPTION 'deletion_owner_column_missing'
        USING ERRCODE = 'P0001', DETAIL = current_table;
    END IF;
    IF current_table = 'app_logs' THEN
      EXECUTE pg_catalog.format(
        'SELECT count(*) FROM ('
        '  SELECT 1 FROM public.%I WHERE %I = $1::TEXT LIMIT 1'
        ') AS bounded_residual',
        current_table, owner_column
      ) INTO residual_count USING target_user_id;
    ELSE
      EXECUTE pg_catalog.format(
        'SELECT count(*) FROM ('
        '  SELECT 1 FROM public.%I WHERE %I = $1 LIMIT 1'
        ') AS bounded_residual',
        current_table, owner_column
      ) INTO residual_count USING target_user_id;
    END IF;
    counts := counts || pg_catalog.jsonb_build_object(current_table, residual_count);
  END LOOP;
  RETURN counts;
END;
$$;

-- The fourth saga inventory in 20260722010000 is a one-time trigger-registration
-- DO block rather than a function. Register its current behavior standalone.
-- The reject_account_deletion_writes trigger above is that per-table equivalent.
