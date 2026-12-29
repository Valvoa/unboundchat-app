-- SPDX-License-Identifier: MIT
-- Raise permanent sync revision conflicts with a non-retryable SQLSTATE.
--
-- A stale base_revision is a permanent client-data conflict: every retry
-- reproduces it. PostgREST runs requests through hasql-transaction, which repeats
-- a transaction that fails with SQLSTATE 40001 (serialization_failure) without a
-- bound, even after the client has gone.
--
-- These conflicts are therefore raised with ERRCODE 'PT409'. PostgREST reserves
-- the 'PTnnn' prefix for "respond with HTTP nnn", so PT409 surfaces as a plain
-- HTTP 409 Conflict, is never retried, and matches the code this repository
-- already uses for the same situation in
-- 20260920010000_sync_blob_upload_reset_generation.sql.
--
-- Compatibility: MESSAGE, DETAIL and HINT are byte-identical to the previous
-- definitions. Clients classify these failures by matching the message text
-- ('SYNC_REVISION_CONFLICT') and accept both '40001' and 'PT409', so that a
-- client can talk to an old or a new server.
--
-- Scope: only conflicts that a retry can never resolve are re-coded. Genuinely
-- transient 40001 sites are deliberately left alone:
--   * 'SYNC_CIPHERTEXT_MIGRATION_IN_PROGRESS' in
--     guard_sync_profile_ciphertext_format: a rewrap is in flight and the
--     write becomes valid once it settles.
--   * 'deletion_lease_lost' / 'deletion_lease_or_checkpoint_lost' in the
--     account-deletion saga (20260722010000, 20260724160000, 20260727113003,
--     20260907000716, 20260910051751): a lost lease is a real concurrency
--     race between saga workers, and re-reading the checkpoint is the correct
--     response.
--
-- Each function below is the current definition copied verbatim from its
-- latest defining migration, with the ERRCODE literal as the only change:
--   * sync_apply_mutable_row_invariants
--       <- 20260725100000_harden_mutable_sync_revision_rollout.sql
--   * sync_enforce_create_base_revision
--       <- 20260720080000_sync_revision_conflict_guards.sql
--   * guard_sync_profile_ciphertext_format
--       <- 20260721200000_sync_ciphertext_aad_v3.sql














BEGIN;

CREATE OR REPLACE FUNCTION public.sync_apply_mutable_row_invariants()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  old_revision INTEGER;
  legacy_null_base_revision_enabled BOOLEAN;
  strict_mutable_base_revision_enabled BOOLEAN;
  epoch_version INTEGER;
BEGIN
  IF TG_OP = 'INSERT' THEN
    NEW.is_deleted := COALESCE(NEW.is_deleted, FALSE);
    NEW.revision := 1;
    NEW.created_at := COALESCE(NEW.created_at, pg_catalog.now());
    NEW.updated_at := pg_catalog.now();
    RETURN NEW;
  END IF;
  IF NEW.user_id IS DISTINCT FROM OLD.user_id THEN
    RAISE EXCEPTION 'sync row user_id is immutable' USING ERRCODE = '23514';
  END IF;
  IF NEW.sync_id IS DISTINCT FROM OLD.sync_id THEN
    RAISE EXCEPTION 'sync row sync_id is immutable' USING ERRCODE = '23514';
  END IF;
  IF pg_catalog.current_setting('unboundchat.sync_ciphertext_rewrap', TRUE)
     = 'true' THEN
    IF NOT public.is_sync_write_format_compatible(NEW.user_id) THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'SYNC_MIGRATION_DENIED';
    END IF;
    NEW.is_deleted := OLD.is_deleted;
    NEW.revision := OLD.revision;
    NEW.base_revision := OLD.base_revision;
    NEW.created_at := OLD.created_at;
    NEW.updated_at := OLD.updated_at;
    RETURN NEW;
  END IF;
  IF pg_catalog.current_setting('unboundchat.sync_aad_server_cascade', TRUE)
     = 'true' THEN
    SELECT ciphertext_version INTO epoch_version
    FROM public.sync_account_ciphertext_epochs
    WHERE user_id = NEW.user_id AND migration_state = 'stable';
    IF epoch_version = 3 THEN
      NEW.is_deleted := COALESCE(NEW.is_deleted, OLD.is_deleted, FALSE);
      NEW.revision := OLD.revision;
      NEW.base_revision := OLD.base_revision;
      NEW.created_at := OLD.created_at;
      NEW.updated_at := pg_catalog.now();
      RETURN NEW;
    END IF;
  END IF;
  SELECT ciphertext_version +
    CASE WHEN migration_state = 'migrating' THEN 1 ELSE 0 END
  INTO epoch_version
  FROM public.sync_account_ciphertext_epochs
  WHERE user_id = NEW.user_id;

  old_revision := GREATEST(COALESCE(OLD.revision, 1), 1);
  IF NEW.base_revision IS NULL
     OR NEW.base_revision < 1
     OR (
       OLD.base_revision = -1
       AND NEW.base_revision = OLD.base_revision
     ) THEN
    SELECT
      config.legacy_null_base_revision_enabled,
      config.strict_mutable_base_revision_enabled
    INTO
      legacy_null_base_revision_enabled,
      strict_mutable_base_revision_enabled
    FROM public.sync_revision_rollout_config AS config
    WHERE config.singleton = TRUE;

    IF COALESCE(strict_mutable_base_revision_enabled, FALSE) THEN
      RAISE EXCEPTION USING
        ERRCODE = 'PT409', MESSAGE = 'SYNC_REVISION_CONFLICT',
        DETAIL = pg_catalog.format(
          'table=%s stored_revision=%s base_revision=%s',
          TG_TABLE_NAME,
          old_revision,
          COALESCE(NEW.base_revision::TEXT, 'NULL')
        );
    END IF;
    IF epoch_version >= 3
       OR COALESCE(legacy_null_base_revision_enabled, FALSE) = FALSE THEN
      RAISE EXCEPTION USING
        ERRCODE = 'PT409', MESSAGE = 'SYNC_BASE_REVISION_REQUIRED',
        DETAIL = pg_catalog.format(
          'table=%s stored_revision=%s', TG_TABLE_NAME, old_revision
        );
    END IF;
  ELSIF NEW.base_revision IS DISTINCT FROM old_revision THEN
    RAISE EXCEPTION USING
      ERRCODE = 'PT409', MESSAGE = 'SYNC_REVISION_CONFLICT',
      DETAIL = pg_catalog.format(
        'table=%s stored_revision=%s base_revision=%s',
        TG_TABLE_NAME, old_revision, NEW.base_revision
      );
  END IF;
  IF COALESCE(OLD.is_deleted, FALSE)
     AND NOT COALESCE(NEW.is_deleted, FALSE) THEN
    RAISE EXCEPTION USING
      ERRCODE = 'PT409', MESSAGE = 'SYNC_TOMBSTONE_CONFLICT',
      DETAIL = pg_catalog.format(
        'table=%s stored_revision=%s', TG_TABLE_NAME, old_revision
      );
  END IF;
  NEW.is_deleted := COALESCE(NEW.is_deleted, FALSE);
  NEW.revision := old_revision + 1;
  NEW.base_revision := NULL;
  NEW.created_at := OLD.created_at;
  NEW.updated_at := pg_catalog.now();
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.sync_apply_mutable_row_invariants()
  FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.sync_enforce_create_base_revision()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  legacy_null_base_revision_enabled BOOLEAN;
BEGIN
  -- AFTER INSERT runs only when an upsert actually creates a row. A BEFORE
  -- INSERT check cannot distinguish that case from ON CONFLICT DO UPDATE.
  IF NEW.base_revision IS NULL THEN
    SELECT config.legacy_null_base_revision_enabled
    INTO legacy_null_base_revision_enabled
    FROM public.sync_revision_rollout_config AS config
    WHERE config.singleton = TRUE;
    IF COALESCE(legacy_null_base_revision_enabled, FALSE) = FALSE THEN
      RAISE EXCEPTION USING
        ERRCODE = 'PT409',
        MESSAGE = 'SYNC_BASE_REVISION_REQUIRED',
        DETAIL = pg_catalog.format(
          'table=%s create_base_revision=NULL',
          TG_TABLE_NAME
        );
    END IF;
  ELSIF NEW.base_revision <> -1 THEN
    RAISE EXCEPTION USING
      ERRCODE = 'PT409',
      MESSAGE = 'SYNC_REVISION_CONFLICT',
      DETAIL = pg_catalog.format(
        'table=%s create_base_revision=%s',
        TG_TABLE_NAME,
        NEW.base_revision
      );
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.guard_sync_profile_ciphertext_format()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  value TEXT;
  transition TEXT := pg_catalog.current_setting(
    'unboundchat.sync_encryption_transition', TRUE
  );
  required_version INTEGER := 1;
  argon_rollout_enabled BOOLEAN := FALSE;
  epoch public.sync_account_ciphertext_epochs%ROWTYPE;
  pair_index INTEGER;
  pair_changed BOOLEAN;
  column_names TEXT[] := ARRAY[
    'encrypted_api_keys',
    'encrypted_model_settings',
    'encrypted_web_search_settings',
    'encrypted_title_gen_settings',
    'encrypted_system_prompts',
    'encrypted_chat_retention_settings'
  ];
  old_ciphertexts TEXT[];
  old_nonces TEXT[];
  old_revisions BIGINT[];
  new_ciphertexts TEXT[];
  new_nonces TEXT[];
  new_revisions BIGINT[];
BEGIN
  IF TG_OP = 'UPDATE' THEN NEW.updated_at := pg_catalog.now(); END IF;
  IF transition = 'wipe' THEN RETURN NEW; END IF;
  SELECT * INTO epoch
  FROM public.sync_account_ciphertext_epochs
  WHERE user_id = NEW.id;
  IF FOUND THEN
    required_version := epoch.ciphertext_version +
      CASE WHEN epoch.migration_state = 'migrating' THEN 1 ELSE 0 END;
    IF epoch.migration_state = 'migrating'
       AND transition IS DISTINCT FROM 'migrate' THEN
      RAISE EXCEPTION USING
        ERRCODE = '40001', MESSAGE = 'SYNC_CIPHERTEXT_MIGRATION_IN_PROGRESS';
    END IF;
  ELSE
    SELECT config.argon2id_sync_writes_enabled
    INTO argon_rollout_enabled
    FROM public.sync_encryption_rollout_config AS config
    WHERE config.singleton = TRUE;
    IF COALESCE(argon_rollout_enabled, FALSE) THEN required_version := 2; END IF;
  END IF;
  IF transition IS DISTINCT FROM 'initialize'
     AND NOT public.is_sync_write_format_compatible(NEW.id) THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501', MESSAGE = 'SYNC_CLIENT_UPGRADE_REQUIRED';
  END IF;
  IF transition = 'initialize'
     AND required_version > 1
     AND NOT public.sync_session_supports_ciphertext_format(
       NEW.id, required_version
     ) THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501', MESSAGE = 'SYNC_CLIENT_UPGRADE_REQUIRED';
  END IF;
  new_ciphertexts := ARRAY[
    NEW.encrypted_api_keys,
    NEW.encrypted_model_settings,
    NEW.encrypted_web_search_settings,
    NEW.encrypted_title_gen_settings,
    NEW.encrypted_system_prompts,
    NEW.encrypted_chat_retention_settings
  ];
  new_nonces := ARRAY[
    NEW.api_keys_nonce,
    NEW.model_settings_nonce,
    NEW.web_search_settings_nonce,
    NEW.title_gen_settings_nonce,
    NEW.system_prompts_nonce,
    NEW.chat_retention_settings_nonce
  ];
  new_revisions := ARRAY[
    NEW.api_keys_revision,
    NEW.model_settings_revision,
    NEW.web_search_settings_revision,
    NEW.title_gen_settings_revision,
    NEW.system_prompts_revision,
    NEW.chat_retention_settings_revision
  ];
  IF TG_OP = 'INSERT' THEN
    FOR pair_index IN 1..pg_catalog.array_length(new_ciphertexts, 1) LOOP
      IF (new_ciphertexts[pair_index] IS NULL) IS DISTINCT FROM
         (new_nonces[pair_index] IS NULL) THEN
        RAISE EXCEPTION USING
          ERRCODE = '23514',
          MESSAGE = 'SYNC_PROFILE_CIPHERTEXT_PAIR_INCOMPLETE',
          DETAIL = column_names[pair_index];
      END IF;
      IF new_revisions[pair_index] <> 0 THEN
        RAISE EXCEPTION USING
          ERRCODE = '23514',
          MESSAGE = 'SYNC_PROFILE_REVISION_CONFLICT',
          DETAIL = column_names[pair_index];
      END IF;
    END LOOP;
  ELSE
    old_ciphertexts := ARRAY[
      OLD.encrypted_api_keys,
      OLD.encrypted_model_settings,
      OLD.encrypted_web_search_settings,
      OLD.encrypted_title_gen_settings,
      OLD.encrypted_system_prompts,
      OLD.encrypted_chat_retention_settings
    ];
    old_nonces := ARRAY[
      OLD.api_keys_nonce,
      OLD.model_settings_nonce,
      OLD.web_search_settings_nonce,
      OLD.title_gen_settings_nonce,
      OLD.system_prompts_nonce,
      OLD.chat_retention_settings_nonce
    ];
    old_revisions := ARRAY[
      OLD.api_keys_revision,
      OLD.model_settings_revision,
      OLD.web_search_settings_revision,
      OLD.title_gen_settings_revision,
      OLD.system_prompts_revision,
      OLD.chat_retention_settings_revision
    ];
    FOR pair_index IN 1..pg_catalog.array_length(new_ciphertexts, 1) LOOP
      IF (new_ciphertexts[pair_index] IS NULL) IS DISTINCT FROM
         (new_nonces[pair_index] IS NULL) THEN
        RAISE EXCEPTION USING
          ERRCODE = '23514',
          MESSAGE = 'SYNC_PROFILE_CIPHERTEXT_PAIR_INCOMPLETE',
          DETAIL = column_names[pair_index];
      END IF;
      pair_changed :=
        new_ciphertexts[pair_index] IS DISTINCT FROM
          old_ciphertexts[pair_index]
        OR new_nonces[pair_index] IS DISTINCT FROM old_nonces[pair_index];
      IF transition = 'migrate' THEN
        IF new_revisions[pair_index] IS DISTINCT FROM
           old_revisions[pair_index] THEN
          RAISE EXCEPTION USING
            ERRCODE = 'PT409',
            MESSAGE = 'SYNC_PROFILE_REVISION_CONFLICT',
            DETAIL = column_names[pair_index];
        END IF;
      ELSIF pair_changed AND required_version >= 3 THEN
        IF new_revisions[pair_index] IS DISTINCT FROM
           old_revisions[pair_index] + 1 THEN
          RAISE EXCEPTION USING
            ERRCODE = 'PT409',
            MESSAGE = 'SYNC_PROFILE_REVISION_CONFLICT',
            DETAIL = column_names[pair_index];
        END IF;
      ELSIF pair_changed THEN
        IF new_revisions[pair_index] IS DISTINCT FROM old_revisions[pair_index]
           AND new_revisions[pair_index] IS DISTINCT FROM
             old_revisions[pair_index] + 1 THEN
          RAISE EXCEPTION USING
            ERRCODE = 'PT409',
            MESSAGE = 'SYNC_PROFILE_REVISION_CONFLICT',
            DETAIL = column_names[pair_index];
        END IF;
      ELSIF new_revisions[pair_index] IS DISTINCT FROM
            old_revisions[pair_index] THEN
        RAISE EXCEPTION USING
          ERRCODE = 'PT409',
          MESSAGE = 'SYNC_PROFILE_REVISION_CONFLICT',
          DETAIL = column_names[pair_index];
      END IF;
    END LOOP;
  END IF;
  FOREACH value IN ARRAY ARRAY[
    NEW.verifier_ciphertext,
    NEW.encrypted_api_keys,
    NEW.encrypted_model_settings,
    NEW.encrypted_web_search_settings,
    NEW.encrypted_title_gen_settings,
    NEW.encrypted_system_prompts,
    NEW.encrypted_chat_retention_settings
  ] LOOP
    IF value IS NOT NULL AND (
      (required_version = 3 AND value NOT LIKE 'v3:%') OR
      (required_version = 2 AND value NOT LIKE 'v2:%') OR
      (required_version = 1 AND value LIKE 'v_:%')
    ) THEN
      RAISE EXCEPTION USING
        ERRCODE = '23514',
        MESSAGE = CASE WHEN required_version = 3
          THEN 'SYNC_CIPHERTEXT_V3_REQUIRED'
          WHEN required_version = 2 THEN 'SYNC_CIPHERTEXT_V2_REQUIRED'
          ELSE 'SYNC_CIPHERTEXT_V1_REQUIRED' END,
        DETAIL = 'table=user_sync_profiles';
    END IF;
  END LOOP;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.guard_sync_profile_ciphertext_format()
  FROM PUBLIC, anon, authenticated;

COMMIT;
