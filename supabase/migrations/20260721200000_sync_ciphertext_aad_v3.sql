-- SPDX-License-Identifier: MIT
-- Bind sync ciphertext to its owning account, logical domain, stable row id,
-- and wire revision. This extends (and deliberately does not edit) the P140
-- Argon2id rollout with an independently controlled account epoch 3.

ALTER TABLE public.sync_encryption_rollout_config
  ADD COLUMN IF NOT EXISTS aad_sync_writes_enabled BOOLEAN NOT NULL
    DEFAULT FALSE,
  ADD COLUMN IF NOT EXISTS aad_sync_writes_enabled_at TIMESTAMPTZ;

ALTER TABLE public.user_sync_profiles
  ADD COLUMN IF NOT EXISTS api_keys_revision BIGINT NOT NULL DEFAULT 0
    CHECK (api_keys_revision >= 0),
  ADD COLUMN IF NOT EXISTS model_settings_revision BIGINT NOT NULL DEFAULT 0
    CHECK (model_settings_revision >= 0),
  ADD COLUMN IF NOT EXISTS web_search_settings_revision BIGINT NOT NULL DEFAULT 0
    CHECK (web_search_settings_revision >= 0),
  ADD COLUMN IF NOT EXISTS title_gen_settings_revision BIGINT NOT NULL DEFAULT 0
    CHECK (title_gen_settings_revision >= 0),
  ADD COLUMN IF NOT EXISTS system_prompts_revision BIGINT NOT NULL DEFAULT 0
    CHECK (system_prompts_revision >= 0),
  ADD COLUMN IF NOT EXISTS chat_retention_settings_revision BIGINT NOT NULL
    DEFAULT 0 CHECK (chat_retention_settings_revision >= 0);

CREATE OR REPLACE FUNCTION public.guard_aad_sync_rollout()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  legacy_revision_writes_enabled BOOLEAN;
BEGIN
  IF OLD.aad_sync_writes_enabled
     AND NOT NEW.aad_sync_writes_enabled THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514',
      MESSAGE = 'AAD_SYNC_ROLLOUT_CANNOT_BE_DISABLED';
  END IF;
  IF NOT OLD.aad_sync_writes_enabled
     AND NEW.aad_sync_writes_enabled THEN
    SELECT config.legacy_null_base_revision_enabled
    INTO legacy_revision_writes_enabled
    FROM public.sync_revision_rollout_config AS config
    WHERE config.singleton = TRUE;
    IF COALESCE(legacy_revision_writes_enabled, TRUE) THEN
      RAISE EXCEPTION USING
        ERRCODE = '23514',
        MESSAGE = 'AAD_SYNC_ROLLOUT_REQUIRES_STRICT_REVISIONS';
    END IF;
    NEW.aad_sync_writes_enabled_at := pg_catalog.now();
  ELSIF OLD.aad_sync_writes_enabled_at IS NOT NULL
     AND NEW.aad_sync_writes_enabled_at IS DISTINCT FROM
       OLD.aad_sync_writes_enabled_at THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514',
      MESSAGE = 'AAD_SYNC_ROLLOUT_TIMESTAMP_IMMUTABLE';
  END IF;
  IF NOT NEW.aad_sync_writes_enabled
     AND NEW.aad_sync_writes_enabled_at IS NOT NULL THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514',
      MESSAGE = 'AAD_SYNC_ROLLOUT_TIMESTAMP_REQUIRES_ENABLE';
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.guard_aad_sync_rollout()
  FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS guard_aad_sync_rollout
  ON public.sync_encryption_rollout_config;
CREATE TRIGGER guard_aad_sync_rollout
BEFORE UPDATE OF aad_sync_writes_enabled, aad_sync_writes_enabled_at
ON public.sync_encryption_rollout_config
FOR EACH ROW EXECUTE FUNCTION public.guard_aad_sync_rollout();

ALTER TABLE public.sync_session_ciphertext_capabilities
  DROP CONSTRAINT IF EXISTS
    sync_session_ciphertext_capabilities_max_format_version_check;
ALTER TABLE public.sync_session_ciphertext_capabilities
  ADD CONSTRAINT sync_session_ciphertext_capabilities_max_format_version_check
  CHECK (max_format_version BETWEEN 1 AND 3);

ALTER TABLE public.sync_account_ciphertext_epochs
  DROP CONSTRAINT IF EXISTS
    sync_account_ciphertext_epochs_ciphertext_version_check,
  DROP CONSTRAINT IF EXISTS sync_account_ciphertext_epochs_check;
ALTER TABLE public.sync_account_ciphertext_epochs
  ADD CONSTRAINT sync_account_ciphertext_epochs_ciphertext_version_check
    CHECK (ciphertext_version BETWEEN 1 AND 3),
  ADD CONSTRAINT sync_account_ciphertext_epochs_check CHECK (
    (migration_state = 'stable'
      AND migration_session_id IS NULL
      AND migration_started_at IS NULL)
    OR
    (migration_state = 'migrating'
      AND ciphertext_version IN (1, 2)
      AND migration_session_id IS NOT NULL
      AND migration_started_at IS NOT NULL)
  );

CREATE OR REPLACE FUNCTION public.register_sync_ciphertext_capability(
  check_user_id UUID,
  format_version INTEGER
)
RETURNS UUID
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_user_id UUID := auth.uid();
  current_session_id UUID := public.sync_current_session_id();
BEGIN
  IF current_user_id IS NULL
     OR current_user_id <> check_user_id
     OR current_session_id IS NULL
     OR format_version NOT BETWEEN 1 AND 3 THEN
    RETURN NULL;
  END IF;

  INSERT INTO public.sync_session_ciphertext_capabilities AS capability (
    session_id, user_id, max_format_version, registered_at
  ) VALUES (
    current_session_id, current_user_id, format_version, pg_catalog.now()
  )
  ON CONFLICT (session_id) DO UPDATE
    SET user_id = EXCLUDED.user_id,
        max_format_version = EXCLUDED.max_format_version,
        registered_at = EXCLUDED.registered_at;
  RETURN current_session_id;
END;
$$;

REVOKE ALL ON FUNCTION public.register_sync_ciphertext_capability(UUID, INTEGER)
  FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.activate_argon2id_sync_write_capability_for_format(
  format_version INTEGER
)
RETURNS BOOLEAN
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_user_id UUID := auth.uid();
  current_session_id UUID;
  rollout_enabled BOOLEAN := FALSE;
  epoch public.sync_account_ciphertext_epochs%ROWTYPE;
BEGIN
  IF current_user_id IS NULL THEN RETURN FALSE; END IF;
  PERFORM public.lock_sync_ciphertext_activation(current_user_id);
  IF NOT public.is_sync_ciphertext_generation_bound_current(current_user_id) THEN
    RETURN FALSE;
  END IF;
  current_session_id := public.register_sync_ciphertext_capability(
    current_user_id, format_version
  );
  IF current_session_id IS NULL THEN RETURN FALSE; END IF;
  SELECT * INTO epoch
  FROM public.sync_account_ciphertext_epochs
  WHERE user_id = current_user_id
  FOR UPDATE;
  IF FOUND AND epoch.ciphertext_version >= 2 THEN
    RETURN public.sync_session_supports_ciphertext_format(
      current_user_id,
      epoch.ciphertext_version +
        CASE WHEN epoch.migration_state = 'migrating' THEN 1 ELSE 0 END
    ) AND (
      epoch.migration_state = 'stable'
      OR epoch.migration_session_id = current_session_id
    );
  END IF;
  SELECT config.argon2id_sync_writes_enabled INTO rollout_enabled
  FROM public.sync_encryption_rollout_config AS config
  WHERE config.singleton = TRUE;
  RETURN COALESCE(rollout_enabled, FALSE);
END;
$$;

REVOKE ALL ON FUNCTION
  public.activate_argon2id_sync_write_capability_for_format(INTEGER)
  FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.activate_argon2id_sync_write_capability()
RETURNS BOOLEAN
LANGUAGE sql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT public.activate_argon2id_sync_write_capability_for_format(2);
$$;

CREATE OR REPLACE FUNCTION public.activate_argon2id_sync_write_capability_v3()
RETURNS BOOLEAN
LANGUAGE sql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT public.activate_argon2id_sync_write_capability_for_format(3);
$$;

REVOKE ALL ON FUNCTION public.activate_argon2id_sync_write_capability()
  FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.activate_argon2id_sync_write_capability_v3()
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.activate_argon2id_sync_write_capability()
  TO authenticated;
GRANT EXECUTE ON FUNCTION public.activate_argon2id_sync_write_capability_v3()
  TO authenticated;

CREATE OR REPLACE FUNCTION public.begin_argon2id_sync_ciphertext_migration_for_format(
  format_version INTEGER
)
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_user_id UUID := auth.uid();
  current_session_id UUID;
  rollout_enabled BOOLEAN := FALSE;
  rollout_enabled_at TIMESTAMPTZ;
  epoch_exists BOOLEAN;
  epoch public.sync_account_ciphertext_epochs%ROWTYPE;
BEGIN
  IF current_user_id IS NULL THEN
    RETURN pg_catalog.jsonb_build_object('status', 'denied');
  END IF;
  PERFORM public.lock_sync_ciphertext_activation(current_user_id);
  IF NOT public.is_sync_ciphertext_generation_bound_current(current_user_id) THEN
    RETURN pg_catalog.jsonb_build_object('status', 'denied');
  END IF;
  current_session_id := public.register_sync_ciphertext_capability(
    current_user_id, format_version
  );
  IF current_session_id IS NULL THEN
    RETURN pg_catalog.jsonb_build_object('status', 'denied');
  END IF;
  SELECT * INTO epoch
  FROM public.sync_account_ciphertext_epochs
  WHERE user_id = current_user_id
  FOR UPDATE;
  epoch_exists := FOUND;
  IF epoch_exists AND epoch.ciphertext_version >= 2 THEN
    IF NOT public.sync_session_supports_ciphertext_format(
      current_user_id,
      epoch.ciphertext_version +
        CASE WHEN epoch.migration_state = 'migrating' THEN 1 ELSE 0 END
    ) THEN
      RETURN pg_catalog.jsonb_build_object('status', 'denied');
    END IF;
    IF epoch.migration_state = 'stable'
       OR epoch.migration_session_id = current_session_id
       OR epoch.migration_started_at <
          pg_catalog.now() - INTERVAL '30 minutes' THEN
      RETURN pg_catalog.jsonb_build_object('status', 'ready');
    END IF;
    RETURN pg_catalog.jsonb_build_object('status', 'wait');
  END IF;
  IF epoch_exists AND epoch.migration_state = 'migrating' THEN
    IF epoch.migration_session_id = current_session_id
       OR epoch.migration_started_at <
          pg_catalog.now() - INTERVAL '30 minutes' THEN
      UPDATE public.sync_account_ciphertext_epochs
      SET migration_session_id = current_session_id,
          migration_started_at = pg_catalog.now(),
          updated_at = pg_catalog.now()
      WHERE user_id = current_user_id;
      RETURN pg_catalog.jsonb_build_object('status', 'migrate');
    END IF;
    RETURN pg_catalog.jsonb_build_object('status', 'wait');
  END IF;
  SELECT config.argon2id_sync_writes_enabled,
         config.argon2id_sync_writes_enabled_at
  INTO rollout_enabled, rollout_enabled_at
  FROM public.sync_encryption_rollout_config AS config
  WHERE config.singleton = TRUE;
  IF NOT COALESCE(rollout_enabled, FALSE) THEN
    RETURN pg_catalog.jsonb_build_object('status', 'disabled');
  END IF;
  IF rollout_enabled_at IS NULL
     OR rollout_enabled_at > pg_catalog.now() - INTERVAL '20 minutes' THEN
    RETURN pg_catalog.jsonb_build_object('status', 'quiescing');
  END IF;
  IF epoch_exists THEN
    UPDATE public.sync_account_ciphertext_epochs
    SET migration_state = 'migrating',
        migration_session_id = current_session_id,
        migration_started_at = pg_catalog.now(),
        updated_at = pg_catalog.now()
    WHERE user_id = current_user_id AND ciphertext_version = 1;
  ELSE
    INSERT INTO public.sync_account_ciphertext_epochs (
      user_id, ciphertext_version, migration_state,
      migration_session_id, migration_started_at, updated_at
    ) VALUES (
      current_user_id, 1, 'migrating', current_session_id,
      pg_catalog.now(), pg_catalog.now()
    );
  END IF;
  RETURN pg_catalog.jsonb_build_object('status', 'migrate');
END;
$$;

REVOKE ALL ON FUNCTION
  public.begin_argon2id_sync_ciphertext_migration_for_format(INTEGER)
  FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.begin_argon2id_sync_ciphertext_migration()
RETURNS JSONB
LANGUAGE sql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT public.begin_argon2id_sync_ciphertext_migration_for_format(2);
$$;

CREATE OR REPLACE FUNCTION public.begin_argon2id_sync_ciphertext_migration_v3()
RETURNS JSONB
LANGUAGE sql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT public.begin_argon2id_sync_ciphertext_migration_for_format(3);
$$;

REVOKE ALL ON FUNCTION public.begin_argon2id_sync_ciphertext_migration()
  FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.begin_argon2id_sync_ciphertext_migration_v3()
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.begin_argon2id_sync_ciphertext_migration()
  TO authenticated;
GRANT EXECUTE ON FUNCTION public.begin_argon2id_sync_ciphertext_migration_v3()
  TO authenticated;

-- A retained v2 binary must never attest format 3 or acquire an epoch-3
-- migration lease, including after a downgrade that reuses its auth session.
CREATE OR REPLACE FUNCTION public.bootstrap_sync_ciphertext_session()
RETURNS BOOLEAN
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_user_id UUID := auth.uid();
  current_session_id UUID;
  profile_exists BOOLEAN;
  epoch public.sync_account_ciphertext_epochs%ROWTYPE;
BEGIN
  IF current_user_id IS NULL THEN RETURN FALSE; END IF;
  profile_exists := public.lock_sync_ciphertext_account(current_user_id);
  IF profile_exists
     AND NOT public.is_current_sync_session_generation(current_user_id) THEN
    RETURN FALSE;
  END IF;
  current_session_id := public.register_sync_ciphertext_capability(
    current_user_id, 2
  );
  IF current_session_id IS NULL THEN RETURN FALSE; END IF;

  SELECT * INTO epoch
  FROM public.sync_account_ciphertext_epochs
  WHERE user_id = current_user_id
  FOR UPDATE;
  IF NOT FOUND THEN RETURN TRUE; END IF;
  IF epoch.migration_state = 'stable' THEN
    RETURN epoch.ciphertext_version <= 2;
  END IF;
  IF epoch.ciphertext_version >= 2 THEN RETURN FALSE; END IF;
  IF epoch.migration_session_id = current_session_id THEN RETURN TRUE; END IF;
  IF epoch.migration_started_at < pg_catalog.now() - INTERVAL '30 minutes' THEN
    UPDATE public.sync_account_ciphertext_epochs
    SET migration_session_id = current_session_id,
        migration_started_at = pg_catalog.now(),
        updated_at = pg_catalog.now()
    WHERE user_id = current_user_id AND ciphertext_version = 1;
    RETURN FOUND;
  END IF;
  RETURN FALSE;
END;
$$;

REVOKE ALL ON FUNCTION public.bootstrap_sync_ciphertext_session()
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.bootstrap_sync_ciphertext_session()
  TO authenticated;

-- Keep the P140 bootstrap identity for v2 clients. Only this new RPC may
-- attest format 3, so an old binary can never be upgraded by server inference.
CREATE OR REPLACE FUNCTION public.bootstrap_sync_ciphertext_session_v3()
RETURNS BOOLEAN
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_user_id UUID := auth.uid();
  current_session_id UUID;
  profile_exists BOOLEAN;
  epoch public.sync_account_ciphertext_epochs%ROWTYPE;
BEGIN
  IF current_user_id IS NULL THEN RETURN FALSE; END IF;
  profile_exists := public.lock_sync_ciphertext_account(current_user_id);
  IF profile_exists
     AND NOT public.is_current_sync_session_generation(current_user_id) THEN
    RETURN FALSE;
  END IF;
  current_session_id := public.register_sync_ciphertext_capability(
    current_user_id, 3
  );
  IF current_session_id IS NULL THEN RETURN FALSE; END IF;

  SELECT * INTO epoch
  FROM public.sync_account_ciphertext_epochs
  WHERE user_id = current_user_id
  FOR UPDATE;
  IF NOT FOUND OR epoch.migration_state = 'stable' THEN
    RETURN TRUE;
  END IF;
  IF epoch.migration_session_id = current_session_id THEN
    RETURN TRUE;
  END IF;
  IF epoch.migration_started_at < pg_catalog.now() - INTERVAL '30 minutes'
     AND public.sync_session_supports_ciphertext_format(
       current_user_id, epoch.ciphertext_version + 1
     ) THEN
    UPDATE public.sync_account_ciphertext_epochs
    SET migration_session_id = current_session_id,
        migration_started_at = pg_catalog.now(),
        updated_at = pg_catalog.now()
    WHERE user_id = current_user_id;
    RETURN TRUE;
  END IF;
  RETURN FALSE;
END;
$$;

REVOKE ALL ON FUNCTION public.bootstrap_sync_ciphertext_session_v3()
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.bootstrap_sync_ciphertext_session_v3()
  TO authenticated;

CREATE OR REPLACE FUNCTION public.activate_aad_sync_write_capability()
RETURNS BOOLEAN
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_user_id UUID := auth.uid();
  current_session_id UUID;
  epoch public.sync_account_ciphertext_epochs%ROWTYPE;
BEGIN
  IF current_user_id IS NULL THEN RETURN FALSE; END IF;
  PERFORM public.lock_sync_ciphertext_account(current_user_id);
  IF NOT public.is_sync_ciphertext_generation_bound_current(current_user_id) THEN
    RETURN FALSE;
  END IF;
  current_session_id := public.register_sync_ciphertext_capability(
    current_user_id, 3
  );
  IF current_session_id IS NULL THEN RETURN FALSE; END IF;
  SELECT * INTO epoch
  FROM public.sync_account_ciphertext_epochs
  WHERE user_id = current_user_id
  FOR UPDATE;
  IF NOT FOUND THEN RETURN FALSE; END IF;
  RETURN (epoch.ciphertext_version = 3 AND epoch.migration_state = 'stable')
    OR (
      epoch.ciphertext_version = 2
      AND epoch.migration_state = 'migrating'
      AND epoch.migration_session_id = current_session_id
    );
END;
$$;

REVOKE ALL ON FUNCTION public.activate_aad_sync_write_capability()
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.activate_aad_sync_write_capability()
  TO authenticated;

CREATE OR REPLACE FUNCTION public.begin_aad_sync_ciphertext_migration()
RETURNS JSONB
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_user_id UUID := auth.uid();
  current_session_id UUID;
  rollout_enabled BOOLEAN := FALSE;
  rollout_enabled_at TIMESTAMPTZ;
  epoch public.sync_account_ciphertext_epochs%ROWTYPE;
BEGIN
  IF current_user_id IS NULL THEN
    RETURN pg_catalog.jsonb_build_object('status', 'denied');
  END IF;
  PERFORM public.lock_sync_ciphertext_activation(current_user_id);
  IF NOT public.is_sync_ciphertext_generation_bound_current(current_user_id) THEN
    RETURN pg_catalog.jsonb_build_object('status', 'denied');
  END IF;
  current_session_id := public.register_sync_ciphertext_capability(
    current_user_id, 3
  );
  IF current_session_id IS NULL THEN
    RETURN pg_catalog.jsonb_build_object('status', 'denied');
  END IF;

  SELECT config.aad_sync_writes_enabled,
         config.aad_sync_writes_enabled_at
  INTO rollout_enabled, rollout_enabled_at
  FROM public.sync_encryption_rollout_config AS config
  WHERE config.singleton = TRUE;

  SELECT * INTO epoch
  FROM public.sync_account_ciphertext_epochs
  WHERE user_id = current_user_id
  FOR UPDATE;
  IF NOT FOUND OR epoch.ciphertext_version < 2 THEN
    RETURN pg_catalog.jsonb_build_object('status', 'denied');
  END IF;
  IF epoch.ciphertext_version = 3
     AND epoch.migration_state = 'stable' THEN
    RETURN pg_catalog.jsonb_build_object('status', 'ready');
  END IF;
  IF epoch.ciphertext_version = 2
     AND epoch.migration_state = 'migrating' THEN
    IF epoch.migration_session_id = current_session_id
       OR epoch.migration_started_at <
          pg_catalog.now() - INTERVAL '30 minutes' THEN
      UPDATE public.sync_account_ciphertext_epochs
      SET migration_session_id = current_session_id,
          migration_started_at = pg_catalog.now(),
          updated_at = pg_catalog.now()
      WHERE user_id = current_user_id;
      RETURN pg_catalog.jsonb_build_object('status', 'migrate');
    END IF;
    RETURN pg_catalog.jsonb_build_object('status', 'wait');
  END IF;
  IF epoch.migration_state <> 'stable'
     OR epoch.ciphertext_version <> 2 THEN
    RETURN pg_catalog.jsonb_build_object('status', 'denied');
  END IF;
  IF NOT COALESCE(rollout_enabled, FALSE) THEN
    RETURN pg_catalog.jsonb_build_object('status', 'disabled');
  END IF;
  IF rollout_enabled_at IS NULL
     OR rollout_enabled_at > pg_catalog.now() - INTERVAL '20 minutes' THEN
    RETURN pg_catalog.jsonb_build_object('status', 'quiescing');
  END IF;

  UPDATE public.sync_account_ciphertext_epochs
  SET migration_state = 'migrating',
      migration_session_id = current_session_id,
      migration_started_at = pg_catalog.now(),
      updated_at = pg_catalog.now()
  WHERE user_id = current_user_id
    AND ciphertext_version = 2
    AND migration_state = 'stable';
  IF NOT FOUND THEN
    RETURN pg_catalog.jsonb_build_object('status', 'denied');
  END IF;
  RETURN pg_catalog.jsonb_build_object('status', 'migrate');
END;
$$;

REVOKE ALL ON FUNCTION public.begin_aad_sync_ciphertext_migration()
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.begin_aad_sync_ciphertext_migration()
  TO authenticated;

CREATE OR REPLACE FUNCTION public.is_sync_read_format_compatible(
  check_user_id UUID
)
RETURNS BOOLEAN
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  profile_required_version INTEGER := 1;
  epoch public.sync_account_ciphertext_epochs%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR auth.uid() <> check_user_id THEN RETURN FALSE; END IF;
  IF NOT public.is_sync_ciphertext_generation_authorized(check_user_id) THEN
    RETURN FALSE;
  END IF;
  SELECT * INTO epoch
  FROM public.sync_account_ciphertext_epochs
  WHERE user_id = check_user_id;
  IF NOT FOUND
     OR (epoch.ciphertext_version = 1 AND epoch.migration_state = 'stable') THEN
    SELECT CASE
      WHEN EXISTS (
        SELECT 1 FROM public.user_sync_profiles AS profile
        WHERE profile.id = check_user_id AND (
          profile.verifier_ciphertext LIKE 'v3:%'
          OR profile.encrypted_api_keys LIKE 'v3:%'
          OR profile.encrypted_model_settings LIKE 'v3:%'
          OR profile.encrypted_web_search_settings LIKE 'v3:%'
          OR profile.encrypted_title_gen_settings LIKE 'v3:%'
          OR profile.encrypted_system_prompts LIKE 'v3:%'
          OR profile.encrypted_chat_retention_settings LIKE 'v3:%'
        )
      ) THEN 3
      WHEN EXISTS (
        SELECT 1 FROM public.user_sync_profiles AS profile
        WHERE profile.id = check_user_id AND (
          profile.verifier_ciphertext LIKE 'v2:%'
          OR profile.encrypted_api_keys LIKE 'v2:%'
          OR profile.encrypted_model_settings LIKE 'v2:%'
          OR profile.encrypted_web_search_settings LIKE 'v2:%'
          OR profile.encrypted_title_gen_settings LIKE 'v2:%'
          OR profile.encrypted_system_prompts LIKE 'v2:%'
          OR profile.encrypted_chat_retention_settings LIKE 'v2:%'
        )
      ) THEN 2 ELSE 1 END
    INTO profile_required_version;
    RETURN profile_required_version = 1 OR
      public.sync_session_supports_ciphertext_format(
        check_user_id, profile_required_version
      );
  END IF;
  IF NOT public.sync_session_supports_ciphertext_format(
    check_user_id,
    epoch.ciphertext_version +
      CASE WHEN epoch.migration_state = 'migrating' THEN 1 ELSE 0 END
  ) THEN
    RETURN FALSE;
  END IF;
  RETURN epoch.migration_state = 'stable'
    OR epoch.migration_session_id = public.sync_current_session_id();
END;
$$;

REVOKE ALL ON FUNCTION public.is_sync_read_format_compatible(UUID)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_sync_read_format_compatible(UUID)
  TO authenticated;

CREATE OR REPLACE FUNCTION public.is_sync_write_format_compatible(
  check_user_id UUID
)
RETURNS BOOLEAN
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  argon_rollout_enabled BOOLEAN := FALSE;
  aad_rollout_enabled BOOLEAN := FALSE;
  epoch public.sync_account_ciphertext_epochs%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR auth.uid() <> check_user_id THEN RETURN FALSE; END IF;
  IF NOT public.is_sync_ciphertext_generation_authorized(check_user_id) THEN
    RETURN FALSE;
  END IF;
  SELECT * INTO epoch
  FROM public.sync_account_ciphertext_epochs
  WHERE user_id = check_user_id;
  IF NOT FOUND
     OR (epoch.ciphertext_version = 1 AND epoch.migration_state = 'stable') THEN
    SELECT config.argon2id_sync_writes_enabled
    INTO argon_rollout_enabled
    FROM public.sync_encryption_rollout_config AS config
    WHERE config.singleton = TRUE;
    RETURN NOT COALESCE(argon_rollout_enabled, FALSE);
  END IF;
  IF epoch.migration_state = 'migrating' THEN
    RETURN epoch.migration_session_id = public.sync_current_session_id()
      AND public.sync_session_supports_ciphertext_format(
        check_user_id, epoch.ciphertext_version + 1
      );
  END IF;
  IF epoch.ciphertext_version = 2 THEN
    SELECT config.aad_sync_writes_enabled
    INTO aad_rollout_enabled
    FROM public.sync_encryption_rollout_config AS config
    WHERE config.singleton = TRUE;
    RETURN NOT COALESCE(aad_rollout_enabled, FALSE)
      AND public.sync_session_supports_ciphertext_format(check_user_id, 2);
  END IF;
  RETURN epoch.ciphertext_version = 3
    AND public.sync_session_supports_ciphertext_format(check_user_id, 3);
END;
$$;

REVOKE ALL ON FUNCTION public.is_sync_write_format_compatible(UUID)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_sync_write_format_compatible(UUID)
  TO authenticated;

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
       'sync_tool_data', 'sync_agent_memories', 'sync_attachments'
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

REVOKE ALL ON FUNCTION public.rewrite_sync_ciphertext_v3(
  TEXT, TEXT, INTEGER, TEXT, TEXT, TEXT
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rewrite_sync_ciphertext_v3(
  TEXT, TEXT, INTEGER, TEXT, TEXT, TEXT
) TO authenticated;

CREATE OR REPLACE FUNCTION public.guard_sync_row_ciphertext_format()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  ciphertext TEXT := pg_catalog.to_jsonb(NEW) ->> TG_ARGV[0];
  required_version INTEGER := 1;
  argon_rollout_enabled BOOLEAN := FALSE;
  epoch public.sync_account_ciphertext_epochs%ROWTYPE;
BEGIN
  SELECT * INTO epoch
  FROM public.sync_account_ciphertext_epochs
  WHERE user_id = NEW.user_id;
  IF FOUND THEN
    required_version := epoch.ciphertext_version +
      CASE WHEN epoch.migration_state = 'migrating' THEN 1 ELSE 0 END;
  ELSE
    SELECT config.argon2id_sync_writes_enabled
    INTO argon_rollout_enabled
    FROM public.sync_encryption_rollout_config AS config
    WHERE config.singleton = TRUE;
    IF COALESCE(argon_rollout_enabled, FALSE) THEN required_version := 2; END IF;
  END IF;
  IF NOT public.is_sync_write_format_compatible(NEW.user_id) THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501', MESSAGE = 'SYNC_CLIENT_UPGRADE_REQUIRED';
  END IF;
  IF ciphertext IS NULL OR
     (required_version = 3 AND ciphertext NOT LIKE 'v3:%') OR
     (required_version = 2 AND ciphertext NOT LIKE 'v2:%') OR
     (required_version = 1 AND ciphertext LIKE 'v_:%') THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514',
      MESSAGE = CASE WHEN required_version = 3
        THEN 'SYNC_CIPHERTEXT_V3_REQUIRED'
        WHEN required_version = 2 THEN 'SYNC_CIPHERTEXT_V2_REQUIRED'
        ELSE 'SYNC_CIPHERTEXT_V1_REQUIRED' END,
      DETAIL = pg_catalog.format('table=%s column=%s', TG_TABLE_NAME, TG_ARGV[0]);
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.guard_sync_row_ciphertext_format()
  FROM PUBLIC, anon, authenticated;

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
            ERRCODE = '40001',
            MESSAGE = 'SYNC_PROFILE_REVISION_CONFLICT',
            DETAIL = column_names[pair_index];
        END IF;
      ELSIF pair_changed AND required_version >= 3 THEN
        IF new_revisions[pair_index] IS DISTINCT FROM
           old_revisions[pair_index] + 1 THEN
          RAISE EXCEPTION USING
            ERRCODE = '40001',
            MESSAGE = 'SYNC_PROFILE_REVISION_CONFLICT',
            DETAIL = column_names[pair_index];
        END IF;
      ELSIF pair_changed THEN
        IF new_revisions[pair_index] IS DISTINCT FROM old_revisions[pair_index]
           AND new_revisions[pair_index] IS DISTINCT FROM
             old_revisions[pair_index] + 1 THEN
          RAISE EXCEPTION USING
            ERRCODE = '40001',
            MESSAGE = 'SYNC_PROFILE_REVISION_CONFLICT',
            DETAIL = column_names[pair_index];
        END IF;
      ELSIF new_revisions[pair_index] IS DISTINCT FROM
            old_revisions[pair_index] THEN
        RAISE EXCEPTION USING
          ERRCODE = '40001',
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
DROP TRIGGER IF EXISTS enforce_sync_profile_ciphertext_format
  ON public.user_sync_profiles;
CREATE TRIGGER enforce_sync_profile_ciphertext_format
BEFORE UPDATE OF
  verifier_ciphertext, verifier_nonce,
  encrypted_api_keys, api_keys_nonce, api_keys_revision,
  encrypted_model_settings, model_settings_nonce, model_settings_revision,
  encrypted_web_search_settings, web_search_settings_nonce,
    web_search_settings_revision,
  encrypted_title_gen_settings, title_gen_settings_nonce,
    title_gen_settings_revision,
  encrypted_system_prompts, system_prompts_nonce, system_prompts_revision,
  encrypted_chat_retention_settings, chat_retention_settings_nonce,
    chat_retention_settings_revision
ON public.user_sync_profiles
FOR EACH ROW EXECUTE FUNCTION public.guard_sync_profile_ciphertext_format();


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
    'sync_tool_data', 'sync_agent_memories', 'sync_attachments'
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

REVOKE ALL ON FUNCTION public.complete_aad_sync_ciphertext_migration(
  TEXT, TEXT, TIMESTAMPTZ,
  TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT,
  INTEGER
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.complete_aad_sync_ciphertext_migration(
  TEXT, TEXT, TIMESTAMPTZ,
  TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT,
  INTEGER
) TO authenticated;

-- A server cascade cannot synthesize new AAD. At epoch 3 it changes only the
-- server-owned tombstone bit and keeps the child's ciphertext revision stable.
-- Direct client edits and deletes still use the P140 base_revision checks and
-- advance by one with freshly context-bound ciphertext.
CREATE OR REPLACE FUNCTION public.sync_apply_mutable_row_invariants()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  old_revision INTEGER;
  legacy_null_base_revision_enabled BOOLEAN;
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
    IF epoch_version >= 3 THEN
      RAISE EXCEPTION USING
        ERRCODE = '40001', MESSAGE = 'SYNC_BASE_REVISION_REQUIRED',
        DETAIL = pg_catalog.format(
          'table=%s stored_revision=%s', TG_TABLE_NAME, old_revision
        );
    END IF;
    SELECT config.legacy_null_base_revision_enabled
    INTO legacy_null_base_revision_enabled
    FROM public.sync_revision_rollout_config AS config
    WHERE config.singleton = TRUE;
    IF COALESCE(legacy_null_base_revision_enabled, FALSE) = FALSE THEN
      RAISE EXCEPTION USING
        ERRCODE = '40001', MESSAGE = 'SYNC_BASE_REVISION_REQUIRED',
        DETAIL = pg_catalog.format(
          'table=%s stored_revision=%s', TG_TABLE_NAME, old_revision
        );
    END IF;
  ELSIF NEW.base_revision IS DISTINCT FROM old_revision THEN
    RAISE EXCEPTION USING
      ERRCODE = '40001', MESSAGE = 'SYNC_REVISION_CONFLICT',
      DETAIL = pg_catalog.format(
        'table=%s stored_revision=%s base_revision=%s',
        TG_TABLE_NAME, old_revision, NEW.base_revision
      );
  END IF;
  IF COALESCE(OLD.is_deleted, FALSE)
     AND NOT COALESCE(NEW.is_deleted, FALSE) THEN
    RAISE EXCEPTION USING
      ERRCODE = '40001', MESSAGE = 'SYNC_TOMBSTONE_CONFLICT',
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

CREATE OR REPLACE FUNCTION public.cascade_conversation_delete()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.is_deleted AND NOT COALESCE(OLD.is_deleted, FALSE) THEN
    PERFORM pg_catalog.set_config('unboundchat.sync_aad_server_cascade', 'true', TRUE);
    UPDATE public.sync_messages
    SET is_deleted = TRUE,
        base_revision = GREATEST(COALESCE(revision, 1), 1)
    WHERE conversation_sync_id = NEW.sync_id AND user_id = NEW.user_id
      AND COALESCE(is_deleted, FALSE) = FALSE;
    PERFORM pg_catalog.set_config('unboundchat.sync_aad_server_cascade', '', TRUE);
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.cascade_conversation_delete_tool_data()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.is_deleted AND NOT COALESCE(OLD.is_deleted, FALSE) THEN
    PERFORM pg_catalog.set_config('unboundchat.sync_aad_server_cascade', 'true', TRUE);
    UPDATE public.sync_tool_data
    SET is_deleted = TRUE,
        base_revision = GREATEST(COALESCE(revision, 1), 1)
    WHERE conversation_sync_id = NEW.sync_id AND user_id = NEW.user_id
      AND COALESCE(is_deleted, FALSE) = FALSE;
    PERFORM pg_catalog.set_config('unboundchat.sync_aad_server_cascade', '', TRUE);
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.cascade_conversation_delete_agent_memories()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.is_deleted AND NOT COALESCE(OLD.is_deleted, FALSE) THEN
    PERFORM pg_catalog.set_config('unboundchat.sync_aad_server_cascade', 'true', TRUE);
    UPDATE public.sync_agent_memories
    SET is_deleted = TRUE,
        base_revision = GREATEST(COALESCE(revision, 1), 1)
    WHERE conversation_sync_id = NEW.sync_id AND user_id = NEW.user_id
      AND COALESCE(is_deleted, FALSE) = FALSE;
    PERFORM pg_catalog.set_config('unboundchat.sync_aad_server_cascade', '', TRUE);
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.cascade_message_delete()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.is_deleted AND NOT COALESCE(OLD.is_deleted, FALSE) THEN
    PERFORM pg_catalog.set_config('unboundchat.sync_aad_server_cascade', 'true', TRUE);
    UPDATE public.sync_attachments
    SET is_deleted = TRUE,
        base_revision = GREATEST(COALESCE(revision, 1), 1)
    WHERE message_sync_id = NEW.sync_id AND user_id = NEW.user_id
      AND COALESCE(is_deleted, FALSE) = FALSE;
    PERFORM pg_catalog.set_config('unboundchat.sync_aad_server_cascade', '', TRUE);
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.cascade_conversation_delete()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.cascade_message_delete()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.cascade_conversation_delete_tool_data()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.cascade_conversation_delete_agent_memories()
  FROM PUBLIC, anon, authenticated;
