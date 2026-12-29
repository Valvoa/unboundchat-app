-- SPDX-License-Identifier: MIT
-- Encrypted runtime-v2 entities. Projects use sync_folders and need no table.
-- The server sees routing IDs and opaque blob keys, never user content.
BEGIN;
-- Abort instead of queueing behind live traffic: the auth.users FKs take a
-- SHARE ROW EXCLUSIVE lock on auth.users until COMMIT.
SET LOCAL lock_timeout = '5s';

CREATE TABLE public.sync_agent_skills (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  sync_id TEXT NOT NULL,
  encrypted_data TEXT NOT NULL,
  nonce TEXT NOT NULL,
  is_deleted BOOLEAN NOT NULL DEFAULT FALSE,
  revision INTEGER NOT NULL DEFAULT 1,
  base_revision INTEGER,
  change_seq BIGINT NOT NULL CHECK (change_seq > 0),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (user_id, sync_id)
);

CREATE TABLE public.sync_agent_skill_files (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  sync_id TEXT NOT NULL,
  skill_sync_id TEXT NOT NULL,
  encrypted_data TEXT NOT NULL,
  nonce TEXT NOT NULL,
  is_deleted BOOLEAN NOT NULL DEFAULT FALSE,
  revision INTEGER NOT NULL DEFAULT 1,
  base_revision INTEGER,
  change_seq BIGINT NOT NULL CHECK (change_seq > 0),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (user_id, sync_id)
);

CREATE TABLE public.sync_tasks (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  sync_id TEXT NOT NULL,
  conversation_sync_id TEXT,
  encrypted_data TEXT NOT NULL,
  nonce TEXT NOT NULL,
  is_deleted BOOLEAN NOT NULL DEFAULT FALSE,
  revision INTEGER NOT NULL DEFAULT 1,
  base_revision INTEGER,
  change_seq BIGINT NOT NULL CHECK (change_seq > 0),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (user_id, sync_id)
);

CREATE TABLE public.sync_workspace_files (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  sync_id TEXT NOT NULL,
  project_sync_id TEXT,
  conversation_sync_id TEXT,
  blob_path TEXT,
  encrypted_data TEXT NOT NULL,
  nonce TEXT NOT NULL,
  is_deleted BOOLEAN NOT NULL DEFAULT FALSE,
  revision INTEGER NOT NULL DEFAULT 1,
  base_revision INTEGER,
  change_seq BIGINT NOT NULL CHECK (change_seq > 0),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (user_id, sync_id),
  -- Defense in depth: sync-blob-storage already confines keys to the caller's
  -- prefix; the row must not be able to point anywhere else either.
  CONSTRAINT sync_workspace_files_blob_path_owned CHECK (
    blob_path IS NULL OR (
      pg_catalog.starts_with(blob_path, user_id::TEXT || '/workspace/')
      AND pg_catalog.strpos(blob_path, '..') = 0
      AND pg_catalog.length(blob_path) <= 1024
    )
  )
);

DO $$
DECLARE entity TEXT;
BEGIN
  FOREACH entity IN ARRAY ARRAY[
    'sync_agent_skills', 'sync_agent_skill_files',
    'sync_tasks', 'sync_workspace_files'
  ] LOOP
    EXECUTE format('CREATE INDEX %I ON public.%I (user_id, change_seq, sync_id)',
      entity || '_change_idx', entity);
    EXECUTE format('CREATE INDEX %I ON public.%I (user_id, updated_at)',
      entity || '_updated_idx', entity);
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', entity);
    EXECUTE format('ALTER TABLE public.%I FORCE ROW LEVEL SECURITY', entity);
    -- Same predicates as the six production sync tables (20260721120000 as
    -- hoisted by 20260803120000). SELECT must not call the VOLATILE,
    -- row-writing is_current_sync_session_generation: PostgREST runs GET in a
    -- READ ONLY transaction.
    EXECUTE format(
      'CREATE POLICY %I ON public.%I FOR SELECT TO authenticated USING '
      || '(user_id = (SELECT auth.uid()) '
      || 'AND (SELECT public.is_sync_read_format_compatible((SELECT auth.uid()))))',
      entity || '_select', entity);
    EXECUTE format(
      'CREATE POLICY %I ON public.%I FOR INSERT TO authenticated WITH CHECK '
      || '(user_id = (SELECT auth.uid()) '
      || 'AND (SELECT public.can_user_sync((SELECT auth.uid()))) '
      || 'AND (SELECT public.is_sync_profile_active((SELECT auth.uid()))))',
      entity || '_insert', entity);
    EXECUTE format(
      'CREATE POLICY %I ON public.%I FOR UPDATE TO authenticated USING '
      || '(user_id = (SELECT auth.uid()) '
      || 'AND (SELECT public.is_sync_read_format_compatible((SELECT auth.uid()))) '
      || 'AND (SELECT public.is_sync_profile_active((SELECT auth.uid())))) '
      || 'WITH CHECK '
      || '(user_id = (SELECT auth.uid()) '
      || 'AND (SELECT public.can_user_sync((SELECT auth.uid()))) '
      || 'AND (SELECT public.is_sync_profile_active((SELECT auth.uid()))))',
      entity || '_update', entity);
    EXECUTE format(
      'CREATE POLICY %I ON public.%I FOR DELETE TO authenticated USING '
      || '(user_id = (SELECT auth.uid()) '
      || 'AND (SELECT public.is_sync_read_format_compatible((SELECT auth.uid()))) '
      || 'AND (SELECT public.is_current_sync_session_generation((SELECT auth.uid()))))',
      entity || '_delete', entity);
    -- Supabase default privileges grant ALL (incl. TRUNCATE) to anon and
    -- authenticated on new public tables; keep only what sync needs.
    EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC, anon, authenticated', entity);
    EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON public.%I TO authenticated', entity);
    EXECUTE format(
      'CREATE TRIGGER %I BEFORE INSERT OR UPDATE ON public.%I '
      || 'FOR EACH ROW EXECUTE FUNCTION public.sync_apply_mutable_row_invariants()',
      entity || '_invariants', entity);
    EXECUTE format(
      'CREATE TRIGGER %I AFTER INSERT ON public.%I '
      || 'FOR EACH ROW EXECUTE FUNCTION public.sync_enforce_create_base_revision()',
      entity || '_create_base', entity);
    EXECUTE format(
      'CREATE TRIGGER %I BEFORE INSERT OR UPDATE OF encrypted_data ON public.%I '
      || 'FOR EACH ROW EXECUTE FUNCTION public.guard_sync_row_ciphertext_format(''encrypted_data'')',
      entity || '_ciphertext', entity);
    EXECUTE format(
      'CREATE TRIGGER trigger_00_sync_change_head_prelock '
      || 'BEFORE INSERT OR UPDATE ON public.%I FOR EACH STATEMENT '
      || 'EXECUTE FUNCTION public.sync_prelock_change_head()', entity);
    EXECUTE format(
      'CREATE TRIGGER trigger_zz_sync_change_seq '
      || 'BEFORE INSERT OR UPDATE ON public.%I FOR EACH ROW '
      || 'EXECUTE FUNCTION public.sync_assign_change_seq()', entity);
    EXECUTE format(
      'CREATE TRIGGER reject_account_deletion_writes '
      || 'BEFORE INSERT OR UPDATE ON public.%I FOR EACH ROW '
      || 'EXECUTE FUNCTION public.reject_sync_write_during_account_deletion()', entity);
  END LOOP;
END;
$$;

CREATE INDEX sync_agent_skill_files_parent_idx
  ON public.sync_agent_skill_files (user_id, skill_sync_id);
CREATE INDEX sync_tasks_conversation_idx
  ON public.sync_tasks (user_id, conversation_sync_id)
  WHERE conversation_sync_id IS NOT NULL;
CREATE INDEX sync_workspace_files_project_idx
  ON public.sync_workspace_files (user_id, project_sync_id)
  WHERE project_sync_id IS NOT NULL;
CREATE INDEX sync_workspace_files_conversation_idx
  ON public.sync_workspace_files (user_id, conversation_sync_id)
  WHERE conversation_sync_id IS NOT NULL;

-- Keep ciphertext migrations and account deletion aware of the new tables.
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
    public.sync_agent_skills,
    public.sync_agent_skill_files,
    public.sync_tasks,
    public.sync_workspace_files,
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
    'sync_agent_skills',
    'sync_agent_skill_files',
    'sync_tasks',
    'sync_workspace_files',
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
  IF p_table_name = 'sync_workspace_files' THEN
    EXECUTE pg_catalog.format(
      'UPDATE public.%I '
      'SET encrypted_data = $1, nonce = $2, blob_path = $3 '
      'WHERE user_id = $4 AND sync_id = $5 AND revision = $6 '
      'RETURNING sync_id',
      p_table_name
    )
    INTO rewritten_sync_id
    USING p_ciphertext, p_nonce, p_storage_path,
      current_user_id, p_sync_id, p_expected_revision;
  ELSIF p_table_name = 'sync_attachments' THEN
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
    public.sync_agent_skills,
    public.sync_agent_skill_files,
    public.sync_tasks,
    public.sync_workspace_files,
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
    'sync_agent_skills',
    'sync_agent_skill_files',
    'sync_tasks',
    'sync_workspace_files',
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
  IF EXISTS (
    SELECT 1 FROM public.sync_workspace_files
    WHERE user_id = current_user_id AND blob_path IS NOT NULL
      AND blob_path NOT LIKE current_user_id::TEXT || '/workspace/%/v2/file.bin'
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
    'sync_agent_skills',
    'sync_agent_skill_files',
    'sync_tasks',
    'sync_workspace_files',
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
  IF p_table_name = 'sync_workspace_files' THEN
    EXECUTE pg_catalog.format(
      'UPDATE public.%I SET encrypted_data = $1, nonce = $2, '
      'blob_path = $3 WHERE user_id = $4 AND sync_id = $5 '
      'AND revision = $6 RETURNING sync_id', p_table_name
    ) INTO rewritten_sync_id
    USING p_ciphertext, p_nonce, p_storage_path,
      current_user_id, p_sync_id, p_expected_revision;
  ELSIF p_table_name = 'sync_attachments' THEN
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
    public.sync_agent_skills,
    public.sync_agent_skill_files,
    public.sync_tasks,
    public.sync_workspace_files,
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
    'sync_agent_skills',
    'sync_agent_skill_files',
    'sync_tasks',
    'sync_workspace_files',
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
  IF EXISTS (
    SELECT 1 FROM public.sync_workspace_files
    WHERE user_id = current_user_id AND blob_path IS NOT NULL
      AND blob_path NOT LIKE current_user_id::TEXT || '/workspace/%/v3/file.bin'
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
    'sync_agent_memories', 'sync_agent_runs',
    'sync_agent_skills', 'sync_agent_skill_files', 'sync_tasks', 'sync_workspace_files', 'sync_cost_events',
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
    'user_sync_change_heads',
    'sync_version_increment_ledger',
    'sync_subscription_refresh_allowances', 'user_ssh_authority'
  ];
  survivor_tables CONSTANT TEXT[] := ARRAY[
    'account_deletion_receipts', 'account_deletion_tombstones',
    'admin_operation_events',
    'account_deletion_hermes_frozen_authority', 'account_deletion_hermes_v2_proofs'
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
  deletion public.account_deletion_receipts%ROWTYPE;
  target_user_id UUID;
  current_table TEXT;
  owner_column TEXT;
  deleted_count BIGINT;
  residual_count BIGINT;
  authority_time TIMESTAMPTZ;
  batch_size CONSTANT INTEGER := 500;
  complete BOOLEAN := TRUE;
  counts JSONB := '{}'::JSONB;
  residuals JSONB := '{}'::JSONB;
BEGIN
  PERFORM public.require_account_deletion_service_role();
  PERFORM public.assert_account_deletion_catalog_allowlist();
  SELECT receipt.* INTO deletion
  FROM public.account_deletion_receipts AS receipt
  WHERE receipt.operation_id = p_operation_id
  FOR UPDATE;
  authority_time := pg_catalog.clock_timestamp();
  IF deletion.operation_id IS NULL
     OR deletion.status NOT IN ('relational', 'verifying')
     OR p_lease_token IS NULL OR deletion.lease_token IS NULL
     OR deletion.lease_token IS DISTINCT FROM p_lease_token
     OR deletion.lease_expires_at IS NULL
     OR deletion.lease_expires_at <= authority_time THEN
    RAISE EXCEPTION 'deletion_lease_lost' USING ERRCODE = '40001';
  END IF;
  target_user_id := deletion.user_id;

  FOREACH current_table IN ARRAY ARRAY[
    'sync_attachments', 'sync_tool_data', 'sync_agent_memories',
    'sync_agent_runs',
    'sync_agent_skills', 'sync_agent_skill_files', 'sync_tasks', 'sync_workspace_files',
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
    'user_sync_change_heads', 'sync_version_increment_ledger',
    'sync_subscription_refresh_allowances', 'user_ssh_authority',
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
    'sync_agent_skills', 'sync_agent_skill_files', 'sync_tasks', 'sync_workspace_files',
    'sync_messages', 'sync_conversations', 'sync_folders', 'sync_cost_events',
    'revenuecat_webhook_events', 'user_subscriptions', 'user_devices',
    'sync_session_reset_generations', 'sync_session_ciphertext_capabilities',
    'sync_encryption_reset_guards', 'sync_account_ciphertext_epochs',
    'ai_content_reports', 'developer_contacts', 'app_logs',
    'user_sync_change_heads', 'sync_version_increment_ledger',
    'sync_subscription_refresh_allowances', 'user_ssh_authority',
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


REVOKE ALL ON FUNCTION public.assert_account_deletion_catalog_allowlist()
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.assert_account_deletion_catalog_allowlist()
  TO service_role;
REVOKE ALL ON FUNCTION public.delete_account_relational_data(UUID, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.delete_account_relational_data(UUID, UUID)
  TO service_role;
REVOKE ALL ON FUNCTION public.account_deletion_relational_residuals(UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.account_deletion_relational_residuals(UUID)
  TO service_role;

-- Preflight md5(prosrc) of the existing production body: ab6bc4286b72c87429bf7098f3d941d0.
CREATE OR REPLACE FUNCTION public.wipe_own_sync_data(
  p_reset_nonce TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_user_id UUID := auth.uid();
  reset_nonce_bytes BYTEA;
  reset_nonce_out TEXT;
  next_reset_generation BIGINT;
  previous_reset_generation BIGINT;
  pending_reset public.sync_encryption_reset_guards%ROWTYPE;
  attachments_deleted BIGINT := 0;
  tool_data_deleted BIGINT := 0;
  agent_memories_deleted BIGINT := 0;
  agent_runs_deleted BIGINT := 0;
  agent_skills_deleted BIGINT := 0;
  agent_skill_files_deleted BIGINT := 0;
  tasks_deleted BIGINT := 0;
  workspace_files_deleted BIGINT := 0;
  cost_events_deleted BIGINT := 0;
  messages_deleted BIGINT := 0;
  conversations_deleted BIGINT := 0;
  folders_deleted BIGINT := 0;
BEGIN
  IF current_user_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated';
  END IF;

  LOCK TABLE
    public.sync_attachments,
    public.sync_tool_data,
    public.sync_agent_memories,
    public.sync_agent_runs,
    public.sync_agent_skills,
    public.sync_agent_skill_files,
    public.sync_tasks,
    public.sync_workspace_files,
    public.sync_cost_events,
    public.sync_messages,
    public.sync_conversations,
    public.sync_folders,
    public.user_sync_profiles
  IN SHARE ROW EXCLUSIVE MODE;

  SELECT reset_guard.*
  INTO pending_reset
  FROM public.sync_encryption_reset_guards AS reset_guard
  WHERE reset_guard.user_id = current_user_id
  FOR UPDATE;

  IF FOUND THEN
    IF p_reset_nonce IS NULL THEN
      RAISE EXCEPTION 'A sync encryption reset is already pending';
    END IF;
    BEGIN
      reset_nonce_bytes := pg_catalog.decode(p_reset_nonce, 'base64');
    EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION 'Reset capability does not match the pending wipe';
    END;
    IF extensions.digest(reset_nonce_bytes, 'sha256')
       IS DISTINCT FROM pending_reset.nonce_hash THEN
      RAISE EXCEPTION 'Reset capability does not match the pending wipe';
    END IF;
    next_reset_generation := pending_reset.reset_generation;
    previous_reset_generation := next_reset_generation - 1;
    reset_nonce_out := p_reset_nonce;
  ELSE
    IF NOT public.is_current_sync_session_generation(current_user_id) THEN
      RAISE EXCEPTION 'Stale sync reset generation';
    END IF;
    IF p_reset_nonce IS NOT NULL THEN
      RAISE EXCEPTION 'No matching reset is pending';
    END IF;
    SELECT COALESCE(profile.reset_generation, 0)
    INTO previous_reset_generation
    FROM public.user_sync_profiles AS profile
    WHERE profile.id = current_user_id;
    previous_reset_generation := COALESCE(previous_reset_generation, 0);
    next_reset_generation := previous_reset_generation + 1;
    reset_nonce_bytes := extensions.gen_random_bytes(32);
    reset_nonce_out := pg_catalog.encode(reset_nonce_bytes, 'base64');

    INSERT INTO public.sync_encryption_reset_guards (
      user_id,
      reset_generation,
      nonce_hash,
      created_at
    ) VALUES (
      current_user_id,
      next_reset_generation,
      extensions.digest(reset_nonce_bytes, 'sha256'),
      pg_catalog.now()
    );

    INSERT INTO public.sync_session_reset_generations (
      session_id,
      user_id,
      reset_generation
    )
    SELECT session.id, current_user_id, previous_reset_generation
    FROM auth.sessions AS session
    WHERE session.user_id = current_user_id
    ON CONFLICT (session_id) DO NOTHING;
  END IF;

  DELETE FROM public.sync_attachments WHERE user_id = current_user_id;
  GET DIAGNOSTICS attachments_deleted = ROW_COUNT;
  DELETE FROM public.sync_tool_data WHERE user_id = current_user_id;
  GET DIAGNOSTICS tool_data_deleted = ROW_COUNT;
  DELETE FROM public.sync_agent_memories WHERE user_id = current_user_id;
  GET DIAGNOSTICS agent_memories_deleted = ROW_COUNT;
  DELETE FROM public.sync_agent_runs WHERE user_id = current_user_id;
  GET DIAGNOSTICS agent_runs_deleted = ROW_COUNT;
  DELETE FROM public.sync_agent_skill_files WHERE user_id = current_user_id;
  GET DIAGNOSTICS agent_skill_files_deleted = ROW_COUNT;
  DELETE FROM public.sync_agent_skills WHERE user_id = current_user_id;
  GET DIAGNOSTICS agent_skills_deleted = ROW_COUNT;
  DELETE FROM public.sync_tasks WHERE user_id = current_user_id;
  GET DIAGNOSTICS tasks_deleted = ROW_COUNT;
  DELETE FROM public.sync_workspace_files WHERE user_id = current_user_id;
  GET DIAGNOSTICS workspace_files_deleted = ROW_COUNT;
  DELETE FROM public.sync_cost_events WHERE user_id = current_user_id;
  GET DIAGNOSTICS cost_events_deleted = ROW_COUNT;
  DELETE FROM public.sync_messages WHERE user_id = current_user_id;
  GET DIAGNOSTICS messages_deleted = ROW_COUNT;
  DELETE FROM public.sync_conversations WHERE user_id = current_user_id;
  GET DIAGNOSTICS conversations_deleted = ROW_COUNT;
  DELETE FROM public.sync_folders WHERE user_id = current_user_id;
  GET DIAGNOSTICS folders_deleted = ROW_COUNT;

  PERFORM pg_catalog.set_config(
    'unboundchat.sync_encryption_transition',
    'wipe',
    TRUE
  );

  UPDATE public.user_sync_profiles
  SET encryption_salt = 'DELETED',
      is_deleted = TRUE,
      sync_version = 0,
      reset_generation = next_reset_generation,
      failed_decryption_attempts = 0,
      verifier_ciphertext = NULL,
      verifier_nonce = NULL,
      encrypted_api_keys = NULL,
      api_keys_nonce = NULL,
      encrypted_model_settings = NULL,
      model_settings_nonce = NULL,
      encrypted_web_search_settings = NULL,
      web_search_settings_nonce = NULL,
      encrypted_title_gen_settings = NULL,
      title_gen_settings_nonce = NULL,
      encrypted_system_prompts = NULL,
      system_prompts_nonce = NULL,
      encrypted_chat_retention_settings = NULL,
      chat_retention_settings_nonce = NULL,
      last_sync_at = NULL,
      updated_at = pg_catalog.now()
  WHERE id = current_user_id;

  PERFORM pg_catalog.set_config(
    'unboundchat.sync_encryption_transition',
    '',
    TRUE
  );

  RETURN pg_catalog.jsonb_build_object(
    'attachments_deleted', attachments_deleted,
    'tool_data_deleted', tool_data_deleted,
    'agent_memories_deleted', agent_memories_deleted,
    'agent_runs_deleted', agent_runs_deleted,
    'agent_skills_deleted', agent_skills_deleted,
    'agent_skill_files_deleted', agent_skill_files_deleted,
    'tasks_deleted', tasks_deleted,
    'workspace_files_deleted', workspace_files_deleted,
    'cost_events_deleted', cost_events_deleted,
    'messages_deleted', messages_deleted,
    'conversations_deleted', conversations_deleted,
    'folders_deleted', folders_deleted,
    'reset_generation', next_reset_generation,
    'reset_nonce', reset_nonce_out
  );
END;
$$;

COMMIT;
