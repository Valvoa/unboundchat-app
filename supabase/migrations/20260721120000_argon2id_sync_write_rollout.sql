-- SPDX-License-Identifier: MIT
-- Account-scoped, resumable cutover from legacy PBKDF2 sync ciphertext to
-- Argon2id-derived v2 ciphertext. The administrator gate defaults off. Once
-- enabled, legacy clients may read stable v1 accounts, but cannot write. A v2
-- client freezes one account, rewrites its complete ciphertext inventory, and
-- atomically advances that account to epoch 2.
ALTER TABLE public.sync_encryption_rollout_config
  ADD COLUMN IF NOT EXISTS argon2id_sync_writes_enabled BOOLEAN NOT NULL DEFAULT FALSE,
  ADD COLUMN IF NOT EXISTS argon2id_sync_writes_enabled_at TIMESTAMPTZ;

UPDATE public.sync_encryption_rollout_config
SET argon2id_sync_writes_enabled_at = COALESCE(updated_at, pg_catalog.now())
WHERE argon2id_sync_writes_enabled
  AND argon2id_sync_writes_enabled_at IS NULL;

CREATE OR REPLACE FUNCTION public.guard_argon2id_sync_rollout()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF OLD.argon2id_sync_writes_enabled
     AND NOT NEW.argon2id_sync_writes_enabled THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514',
      MESSAGE = 'ARGON2ID_SYNC_ROLLOUT_CANNOT_BE_DISABLED';
  END IF;
  IF NOT OLD.argon2id_sync_writes_enabled
     AND NEW.argon2id_sync_writes_enabled THEN
    NEW.argon2id_sync_writes_enabled_at := pg_catalog.now();
  ELSIF OLD.argon2id_sync_writes_enabled THEN
    NEW.argon2id_sync_writes_enabled_at :=
      OLD.argon2id_sync_writes_enabled_at;
  END IF;
  NEW.updated_at := pg_catalog.now();
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.guard_argon2id_sync_rollout()
  FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS guard_argon2id_sync_rollout
  ON public.sync_encryption_rollout_config;
CREATE TRIGGER guard_argon2id_sync_rollout
BEFORE UPDATE OF argon2id_sync_writes_enabled
ON public.sync_encryption_rollout_config
FOR EACH ROW EXECUTE FUNCTION public.guard_argon2id_sync_rollout();

CREATE TABLE IF NOT EXISTS public.sync_session_ciphertext_capabilities (
  session_id UUID PRIMARY KEY,
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  max_format_version INTEGER NOT NULL CHECK (max_format_version BETWEEN 1 AND 2),
  registered_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

CREATE INDEX IF NOT EXISTS sync_session_ciphertext_capabilities_user_id_idx
  ON public.sync_session_ciphertext_capabilities (user_id);

ALTER TABLE public.sync_session_ciphertext_capabilities ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.sync_session_ciphertext_capabilities
  FROM PUBLIC, anon, authenticated;

CREATE TABLE IF NOT EXISTS public.sync_account_ciphertext_epochs (
  user_id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  ciphertext_version INTEGER NOT NULL DEFAULT 1
    CHECK (ciphertext_version BETWEEN 1 AND 2),
  migration_state TEXT NOT NULL DEFAULT 'stable'
    CHECK (migration_state IN ('stable', 'migrating')),
  migration_session_id UUID,
  migration_started_at TIMESTAMPTZ,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  CHECK (
    (migration_state = 'stable'
      AND migration_session_id IS NULL
      AND migration_started_at IS NULL)
    OR
    (migration_state = 'migrating'
      AND ciphertext_version = 1
      AND migration_session_id IS NOT NULL
      AND migration_started_at IS NOT NULL)
  )
);

ALTER TABLE public.sync_account_ciphertext_epochs ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.sync_account_ciphertext_epochs
  FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.sync_current_session_id()
RETURNS UUID
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RETURN NULLIF(auth.jwt() ->> 'session_id', '')::UUID;
EXCEPTION WHEN OTHERS THEN
  RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION public.sync_current_session_id()
  FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.is_sync_ciphertext_generation_authorized(
  check_user_id UUID
)
RETURNS BOOLEAN
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_session_id UUID;
  profile_generation BIGINT;
  bound_generation BIGINT;
BEGIN
  IF auth.uid() IS NULL OR auth.uid() <> check_user_id THEN
    RETURN FALSE;
  END IF;
  BEGIN
    current_session_id := NULLIF(auth.jwt() ->> 'session_id', '')::UUID;
  EXCEPTION WHEN OTHERS THEN
    RETURN FALSE;
  END;
  IF current_session_id IS NULL THEN
    RETURN FALSE;
  END IF;

  SELECT profile.reset_generation
  INTO profile_generation
  FROM public.user_sync_profiles AS profile
  WHERE profile.id = check_user_id;
  IF NOT FOUND THEN
    RETURN TRUE;
  END IF;

  SELECT binding.reset_generation
  INTO bound_generation
  FROM public.sync_session_reset_generations AS binding
  WHERE binding.session_id = current_session_id
    AND binding.user_id = check_user_id;
  RETURN NOT FOUND OR bound_generation = profile_generation;
END;
$$;

REVOKE ALL ON FUNCTION public.is_sync_ciphertext_generation_authorized(UUID)
  FROM PUBLIC, anon, authenticated;
CREATE OR REPLACE FUNCTION public.is_sync_ciphertext_generation_bound_current(
  check_user_id UUID
)
RETURNS BOOLEAN
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_session_id UUID;
  profile_generation BIGINT;
  bound_generation BIGINT;
BEGIN
  IF auth.uid() IS NULL OR auth.uid() <> check_user_id THEN
    RETURN FALSE;
  END IF;
  BEGIN
    current_session_id := NULLIF(auth.jwt() ->> 'session_id', '')::UUID;
  EXCEPTION WHEN OTHERS THEN
    RETURN FALSE;
  END;
  IF current_session_id IS NULL THEN
    RETURN FALSE;
  END IF;

  SELECT profile.reset_generation
  INTO profile_generation
  FROM public.user_sync_profiles AS profile
  WHERE profile.id = check_user_id;
  IF NOT FOUND THEN
    RETURN TRUE;
  END IF;

  SELECT binding.reset_generation
  INTO bound_generation
  FROM public.sync_session_reset_generations AS binding
  WHERE binding.session_id = current_session_id
    AND binding.user_id = check_user_id;
  RETURN FOUND AND bound_generation = profile_generation;
END;
$$;

REVOKE ALL ON FUNCTION public.is_sync_ciphertext_generation_bound_current(UUID)
  FROM PUBLIC, anon, authenticated;
CREATE OR REPLACE FUNCTION public.lock_sync_ciphertext_account(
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
  LOCK TABLE public.user_sync_profiles IN ROW EXCLUSIVE MODE;
  PERFORM 1
  FROM public.user_sync_profiles
  WHERE id = check_user_id
  FOR SHARE;
  RETURN FOUND;
END;
$$;

REVOKE ALL ON FUNCTION public.lock_sync_ciphertext_account(UUID)
  FROM PUBLIC, anon, authenticated;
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

REVOKE ALL ON FUNCTION public.lock_sync_ciphertext_activation(UUID)
  FROM PUBLIC, anon, authenticated;





CREATE OR REPLACE FUNCTION public.clear_sync_ciphertext_epoch_on_profile_reset()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.is_deleted = TRUE OR NEW.encryption_salt = 'DELETED' THEN
    DELETE FROM public.sync_account_ciphertext_epochs
    WHERE user_id = NEW.id;
    DELETE FROM public.sync_session_ciphertext_capabilities
    WHERE user_id = NEW.id;
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.clear_sync_ciphertext_epoch_on_profile_reset()
  FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS clear_sync_ciphertext_epoch_on_profile_reset
  ON public.user_sync_profiles;
CREATE TRIGGER clear_sync_ciphertext_epoch_on_profile_reset
AFTER UPDATE OF encryption_salt, is_deleted ON public.user_sync_profiles
FOR EACH ROW EXECUTE FUNCTION public.clear_sync_ciphertext_epoch_on_profile_reset();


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
     OR format_version NOT BETWEEN 1 AND 2 THEN
    RETURN NULL;
  END IF;

  INSERT INTO public.sync_session_ciphertext_capabilities AS capability (
    session_id,
    user_id,
    max_format_version,
    registered_at
  ) VALUES (
    current_session_id,
    current_user_id,
    format_version,
    pg_catalog.now()
  )
  ON CONFLICT (session_id) DO UPDATE
    SET user_id = EXCLUDED.user_id,
        max_format_version = GREATEST(
          capability.max_format_version,
          EXCLUDED.max_format_version
        ),
        registered_at = EXCLUDED.registered_at;

  RETURN current_session_id;
END;
$$;

REVOKE ALL ON FUNCTION public.register_sync_ciphertext_capability(UUID, INTEGER)
  FROM PUBLIC, anon, authenticated;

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
  IF current_user_id IS NULL THEN
    RETURN FALSE;
  END IF;
  profile_exists := public.lock_sync_ciphertext_account(current_user_id);
  IF profile_exists
     AND NOT public.is_current_sync_session_generation(current_user_id) THEN
    RETURN FALSE;
  END IF;

  current_session_id := public.register_sync_ciphertext_capability(
    current_user_id,
    2
  );
  IF current_session_id IS NULL THEN
    RETURN FALSE;
  END IF;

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
  IF epoch.migration_started_at < pg_catalog.now() - INTERVAL '30 minutes' THEN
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

REVOKE ALL ON FUNCTION public.bootstrap_sync_ciphertext_session()
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.bootstrap_sync_ciphertext_session()
  TO authenticated;

CREATE OR REPLACE FUNCTION public.sync_session_supports_ciphertext_format(
  check_user_id UUID,
  required_version INTEGER
)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT auth.uid() = check_user_id
    AND EXISTS (
      SELECT 1
      FROM public.sync_session_ciphertext_capabilities AS capability
      WHERE capability.session_id = public.sync_current_session_id()
        AND capability.user_id = check_user_id
        AND capability.max_format_version >= required_version
    );
$$;

REVOKE ALL ON FUNCTION public.sync_session_supports_ciphertext_format(UUID, INTEGER)
  FROM PUBLIC, anon, authenticated;


CREATE OR REPLACE FUNCTION public.activate_argon2id_sync_write_capability()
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
  epoch_exists BOOLEAN;
  rollout_enabled BOOLEAN := FALSE;
  rollout_enabled_at TIMESTAMPTZ;
  epoch public.sync_account_ciphertext_epochs%ROWTYPE;
BEGIN
  IF current_user_id IS NULL THEN
    RETURN FALSE;
  END IF;
  profile_exists := public.lock_sync_ciphertext_activation(current_user_id);
  IF NOT public.is_sync_ciphertext_generation_bound_current(current_user_id) THEN
    RETURN FALSE;
  END IF;

  current_session_id := public.register_sync_ciphertext_capability(
    current_user_id,
    2
  );
  IF current_session_id IS NULL THEN
    RETURN FALSE;
  END IF;

  SELECT * INTO epoch
  FROM public.sync_account_ciphertext_epochs
  WHERE user_id = current_user_id
  FOR UPDATE;
  epoch_exists := FOUND;
  IF epoch_exists
     AND epoch.ciphertext_version = 2
     AND epoch.migration_state = 'stable' THEN
    RETURN TRUE;
  END IF;
  IF epoch_exists AND epoch.migration_state = 'migrating' THEN
    RETURN epoch.migration_session_id = current_session_id;
  END IF;

  SELECT
    config.argon2id_sync_writes_enabled,
    config.argon2id_sync_writes_enabled_at
  INTO rollout_enabled, rollout_enabled_at
  FROM public.sync_encryption_rollout_config AS config
  WHERE config.singleton = TRUE;
  IF NOT COALESCE(rollout_enabled, FALSE) THEN
    RETURN FALSE;
  END IF;

  IF NOT profile_exists
     AND rollout_enabled_at IS NOT NULL
     AND rollout_enabled_at <= pg_catalog.now() - INTERVAL '20 minutes' THEN
    IF epoch_exists THEN
      UPDATE public.sync_account_ciphertext_epochs
      SET migration_state = 'migrating',
          migration_session_id = current_session_id,
          migration_started_at = pg_catalog.now(),
          updated_at = pg_catalog.now()
      WHERE user_id = current_user_id;
    ELSE
      INSERT INTO public.sync_account_ciphertext_epochs (
        user_id,
        ciphertext_version,
        migration_state,
        migration_session_id,
        migration_started_at,
        updated_at
      ) VALUES (
        current_user_id,
        1,
        'migrating',
        current_session_id,
        pg_catalog.now(),
        pg_catalog.now()
      );
    END IF;
  END IF;
  RETURN TRUE;
END;
$$;

REVOKE ALL ON FUNCTION public.activate_argon2id_sync_write_capability()
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.activate_argon2id_sync_write_capability()
  TO authenticated;

CREATE OR REPLACE FUNCTION public.begin_argon2id_sync_ciphertext_migration()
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
    current_user_id,
    2
  );
  IF current_session_id IS NULL THEN
    RETURN pg_catalog.jsonb_build_object('status', 'denied');
  END IF;

  SELECT
    config.argon2id_sync_writes_enabled,
    config.argon2id_sync_writes_enabled_at
  INTO rollout_enabled, rollout_enabled_at
  FROM public.sync_encryption_rollout_config AS config
  WHERE config.singleton = TRUE;

  SELECT * INTO epoch
  FROM public.sync_account_ciphertext_epochs
  WHERE user_id = current_user_id
  FOR UPDATE;
  epoch_exists := FOUND;

  IF epoch_exists
     AND epoch.ciphertext_version = 2
     AND epoch.migration_state = 'stable' THEN
    RETURN pg_catalog.jsonb_build_object('status', 'ready');
  END IF;

  IF epoch_exists AND epoch.migration_state = 'migrating' THEN
    IF epoch.migration_session_id = current_session_id
       OR epoch.migration_started_at < pg_catalog.now() - INTERVAL '30 minutes' THEN
      UPDATE public.sync_account_ciphertext_epochs
      SET migration_session_id = current_session_id,
          migration_started_at = pg_catalog.now(),
          updated_at = pg_catalog.now()
      WHERE user_id = current_user_id;
      RETURN pg_catalog.jsonb_build_object('status', 'migrate');
    END IF;
    RETURN pg_catalog.jsonb_build_object('status', 'wait');
  END IF;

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
    WHERE user_id = current_user_id;
  ELSE
    INSERT INTO public.sync_account_ciphertext_epochs (
      user_id,
      ciphertext_version,
      migration_state,
      migration_session_id,
      migration_started_at,
      updated_at
    ) VALUES (
      current_user_id,
      1,
      'migrating',
      current_session_id,
      pg_catalog.now(),
      pg_catalog.now()
    );
  END IF;
  RETURN pg_catalog.jsonb_build_object('status', 'migrate');
END;
$$;

REVOKE ALL ON FUNCTION public.begin_argon2id_sync_ciphertext_migration()
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.begin_argon2id_sync_ciphertext_migration()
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
  profile_requires_v2 BOOLEAN := FALSE;
  epoch public.sync_account_ciphertext_epochs%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR auth.uid() <> check_user_id THEN
    RETURN FALSE;
  END IF;
  IF NOT public.is_sync_ciphertext_generation_authorized(check_user_id) THEN
    RETURN FALSE;
  END IF;

  SELECT * INTO epoch
  FROM public.sync_account_ciphertext_epochs
  WHERE user_id = check_user_id;
  IF NOT FOUND
     OR (epoch.ciphertext_version = 1 AND epoch.migration_state = 'stable') THEN
    SELECT EXISTS (
      SELECT 1
      FROM public.user_sync_profiles AS profile
      WHERE profile.id = check_user_id
        AND (
          profile.verifier_ciphertext LIKE 'v2:%'
          OR profile.encrypted_api_keys LIKE 'v2:%'
          OR profile.encrypted_model_settings LIKE 'v2:%'
          OR profile.encrypted_web_search_settings LIKE 'v2:%'
          OR profile.encrypted_title_gen_settings LIKE 'v2:%'
          OR profile.encrypted_system_prompts LIKE 'v2:%'
          OR profile.encrypted_chat_retention_settings LIKE 'v2:%'
        )
    ) INTO profile_requires_v2;
    RETURN NOT profile_requires_v2
      OR public.sync_session_supports_ciphertext_format(check_user_id, 2);
  END IF;

  IF NOT public.sync_session_supports_ciphertext_format(check_user_id, 2) THEN
    RETURN FALSE;
  END IF;

  RETURN (epoch.ciphertext_version = 2 AND epoch.migration_state = 'stable')
    OR (
      epoch.migration_state = 'migrating'
      AND epoch.migration_session_id = public.sync_current_session_id()
    );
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
  rollout_enabled BOOLEAN := FALSE;
  epoch public.sync_account_ciphertext_epochs%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR auth.uid() <> check_user_id THEN
    RETURN FALSE;
  END IF;
  IF NOT public.is_sync_ciphertext_generation_authorized(check_user_id) THEN
    RETURN FALSE;
  END IF;

  SELECT * INTO epoch
  FROM public.sync_account_ciphertext_epochs
  WHERE user_id = check_user_id;
  IF NOT FOUND OR (epoch.ciphertext_version = 1 AND epoch.migration_state = 'stable') THEN
    SELECT config.argon2id_sync_writes_enabled
    INTO rollout_enabled
    FROM public.sync_encryption_rollout_config AS config
    WHERE config.singleton = TRUE;
    RETURN NOT COALESCE(rollout_enabled, FALSE);
  END IF;

  IF NOT public.sync_session_supports_ciphertext_format(check_user_id, 2) THEN
    RETURN FALSE;
  END IF;

  RETURN (epoch.ciphertext_version = 2 AND epoch.migration_state = 'stable')
    OR (
      epoch.migration_state = 'migrating'
      AND epoch.migration_session_id = public.sync_current_session_id()
    );
END;
$$;

REVOKE ALL ON FUNCTION public.is_sync_write_format_compatible(UUID)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_sync_write_format_compatible(UUID)
  TO authenticated;

-- Keep the existing function identity so every sync write policy enforces both
-- authoritative entitlement and the account ciphertext epoch.
CREATE OR REPLACE FUNCTION public.can_user_sync(check_user_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  sub RECORD;
  current_user_id UUID := auth.uid();
  has_verified_active_billing BOOLEAN := FALSE;
  has_verified_expired_billing BOOLEAN := FALSE;
BEGIN
  IF current_user_id IS NULL OR current_user_id <> check_user_id THEN
    RETURN FALSE;
  END IF;

  IF NOT public.is_sync_write_format_compatible(check_user_id) THEN
    RETURN FALSE;
  END IF;

  SELECT
    is_pro,
    plan_id,
    status,
    subscription_expires_at,
    has_promo_access,
    promo_access_expires_at,
    trial_expires_at,
    trial_started_at,
    billing_source,
    billing_verified_at,
    revenuecat_product_id,
    revenuecat_entitlement_id,
    revenuecat_environment,
    revenuecat_observed_at_ms
  INTO sub
  FROM public.user_subscriptions
  WHERE user_id = check_user_id;

  IF NOT FOUND THEN
    RETURN FALSE;
  END IF;

  has_verified_active_billing :=
    sub.billing_source = 'revenuecat' AND
    sub.billing_verified_at IS NOT NULL AND
    sub.revenuecat_environment = 'production' AND
    (
      (sub.plan_id = 'pro_monthly' AND
       sub.revenuecat_product_id = 'pro_subscription:monthly-plan')
      OR
      (sub.plan_id = 'pro_yearly' AND
       sub.revenuecat_product_id IN (
         'pro_subscription:yearly-plan',
         'pro_yearly_web'
       ))
    ) AND
    sub.is_pro = TRUE AND
    sub.status IN ('active', 'cancelled', 'grace_period') AND
    sub.revenuecat_entitlement_id = 'UnboundChat Pro' AND
    sub.revenuecat_observed_at_ms IS NOT NULL AND
    sub.revenuecat_observed_at_ms > 0 AND
    sub.subscription_expires_at IS NOT NULL AND
    sub.subscription_expires_at > pg_catalog.now();

  IF has_verified_active_billing THEN
    RETURN TRUE;
  END IF;

  has_verified_expired_billing :=
    sub.billing_source = 'revenuecat' AND
    sub.billing_verified_at IS NOT NULL AND
    sub.revenuecat_environment = 'production' AND
    sub.plan_id = 'free' AND
    sub.is_pro = FALSE AND
    sub.status = 'expired' AND
    sub.revenuecat_product_id IN (
      'pro_subscription:monthly-plan',
      'pro_subscription:yearly-plan',
      'pro_yearly_web'
    ) AND
    sub.revenuecat_entitlement_id = 'UnboundChat Pro' AND
    sub.revenuecat_observed_at_ms IS NOT NULL AND
    sub.revenuecat_observed_at_ms > 0 AND
    sub.subscription_expires_at IS NOT NULL AND
    sub.subscription_expires_at <= pg_catalog.now();

  IF sub.has_promo_access = TRUE AND (
    sub.promo_access_expires_at IS NULL OR
    sub.promo_access_expires_at > pg_catalog.now()
  ) THEN
    RETURN TRUE;
  END IF;

  IF sub.plan_id = 'trial' AND
     sub.status IN ('none', 'active') AND
     sub.trial_started_at IS NOT NULL AND (
       sub.trial_expires_at IS NULL OR
       sub.trial_expires_at > pg_catalog.now()
     ) THEN
    RETURN TRUE;
  END IF;

  IF has_verified_expired_billing AND
     sub.subscription_expires_at + INTERVAL '7 days' > pg_catalog.now() THEN
    RETURN TRUE;
  END IF;

  IF sub.has_promo_access = FALSE AND
     sub.promo_access_expires_at IS NOT NULL AND
     sub.promo_access_expires_at + INTERVAL '7 days' > pg_catalog.now() THEN
    RETURN TRUE;
  END IF;

  RETURN FALSE;
END;
$$;

REVOKE ALL ON FUNCTION public.can_user_sync(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_user_sync(UUID) TO authenticated;

-- Ciphertext rewrapping is not a logical data edit. Preserve revisions and
-- timestamps so pending local edits do not conflict solely with a KDF cutover.
CREATE OR REPLACE FUNCTION public.sync_apply_mutable_row_invariants()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  old_revision INTEGER;
  legacy_null_base_revision_enabled BOOLEAN;
BEGIN
  IF TG_OP = 'INSERT' THEN
    NEW.is_deleted := COALESCE(NEW.is_deleted, FALSE);
    NEW.revision := 1;
    NEW.created_at := COALESCE(NEW.created_at, pg_catalog.now());
    NEW.updated_at := pg_catalog.now();
    RETURN NEW;
  END IF;

  IF NEW.user_id IS DISTINCT FROM OLD.user_id THEN
    RAISE EXCEPTION 'sync row user_id is immutable'
      USING ERRCODE = '23514';
  END IF;
  IF NEW.sync_id IS DISTINCT FROM OLD.sync_id THEN
    RAISE EXCEPTION 'sync row sync_id is immutable'
      USING ERRCODE = '23514';
  END IF;

  IF pg_catalog.current_setting(
    'unboundchat.sync_ciphertext_rewrap',
    TRUE
  ) = 'true' THEN
    IF NOT public.is_sync_write_format_compatible(NEW.user_id) THEN
      RAISE EXCEPTION USING
        ERRCODE = '42501',
        MESSAGE = 'SYNC_MIGRATION_DENIED';
    END IF;
    NEW.is_deleted := OLD.is_deleted;
    NEW.revision := OLD.revision;
    NEW.base_revision := OLD.base_revision;
    NEW.created_at := OLD.created_at;
    NEW.updated_at := OLD.updated_at;
    RETURN NEW;
  END IF;

  old_revision := GREATEST(COALESCE(OLD.revision, 1), 1);
  IF NEW.base_revision IS NULL
    OR NEW.base_revision < 1
    OR (
      OLD.base_revision = -1
      AND NEW.base_revision = OLD.base_revision
    ) THEN
    SELECT config.legacy_null_base_revision_enabled
    INTO legacy_null_base_revision_enabled
    FROM public.sync_revision_rollout_config AS config
    WHERE config.singleton = TRUE;
    IF COALESCE(legacy_null_base_revision_enabled, FALSE) = FALSE THEN
      RAISE EXCEPTION USING
        ERRCODE = '40001',
        MESSAGE = 'SYNC_BASE_REVISION_REQUIRED',
        DETAIL = pg_catalog.format(
          'table=%s stored_revision=%s',
          TG_TABLE_NAME,
          old_revision
        );
    END IF;
  ELSIF NEW.base_revision IS DISTINCT FROM old_revision THEN
    RAISE EXCEPTION USING
      ERRCODE = '40001',
      MESSAGE = 'SYNC_REVISION_CONFLICT',
      DETAIL = pg_catalog.format(
        'table=%s stored_revision=%s base_revision=%s',
        TG_TABLE_NAME,
        old_revision,
        NEW.base_revision
      );
  END IF;

  IF COALESCE(OLD.is_deleted, FALSE)
    AND NOT COALESCE(NEW.is_deleted, FALSE) THEN
    RAISE EXCEPTION USING
      ERRCODE = '40001',
      MESSAGE = 'SYNC_TOMBSTONE_CONFLICT',
      DETAIL = pg_catalog.format(
        'table=%s stored_revision=%s',
        TG_TABLE_NAME,
        old_revision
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

REVOKE ALL ON FUNCTION public.rewrite_sync_ciphertext(
  TEXT, TEXT, INTEGER, TEXT, TEXT, TEXT
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rewrite_sync_ciphertext(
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
  rollout_enabled BOOLEAN := FALSE;
  epoch public.sync_account_ciphertext_epochs%ROWTYPE;
BEGIN
  SELECT * INTO epoch
  FROM public.sync_account_ciphertext_epochs
  WHERE user_id = NEW.user_id;
  IF NOT FOUND
     OR (epoch.ciphertext_version = 1 AND epoch.migration_state = 'stable') THEN
    SELECT config.argon2id_sync_writes_enabled
    INTO rollout_enabled
    FROM public.sync_encryption_rollout_config AS config
    WHERE config.singleton = TRUE;
    IF NOT COALESCE(rollout_enabled, FALSE) THEN
      RETURN NEW;
    END IF;
  END IF;

  IF NOT public.is_sync_write_format_compatible(NEW.user_id) THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'SYNC_CLIENT_UPGRADE_REQUIRED';
  END IF;

  IF ciphertext IS NULL OR ciphertext NOT LIKE 'v2:%' THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514',
      MESSAGE = 'SYNC_CIPHERTEXT_V2_REQUIRED',
      DETAIL = pg_catalog.format('table=%s column=%s', TG_TABLE_NAME, TG_ARGV[0]);
  END IF;

  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.guard_sync_row_ciphertext_format()
  FROM PUBLIC, anon, authenticated;

DO $$
DECLARE
  table_name TEXT;
  ciphertext_column TEXT;
  trigger_name TEXT;
BEGIN
  FOREACH table_name IN ARRAY ARRAY[
    'sync_folders',
    'sync_conversations',
    'sync_messages',
    'sync_tool_data',
    'sync_agent_memories',
    'sync_attachments'
  ] LOOP
    ciphertext_column := CASE
      WHEN table_name = 'sync_attachments' THEN 'encrypted_metadata'
      ELSE 'encrypted_data'
    END;
    trigger_name := 'enforce_' || table_name || '_ciphertext_format';
    EXECUTE pg_catalog.format(
      'DROP TRIGGER IF EXISTS %I ON public.%I',
      trigger_name,
      table_name
    );
    EXECUTE pg_catalog.format(
      'CREATE TRIGGER %I '
      'BEFORE INSERT OR UPDATE OF %I ON public.%I '
      'FOR EACH ROW EXECUTE FUNCTION public.guard_sync_row_ciphertext_format(%L)',
      trigger_name,
      ciphertext_column,
      table_name,
      ciphertext_column
    );
  END LOOP;
END
$$;

CREATE OR REPLACE FUNCTION public.guard_sync_profile_ciphertext_format()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  value TEXT;
  rollout_enabled BOOLEAN := FALSE;
  transition TEXT := pg_catalog.current_setting(
    'unboundchat.sync_encryption_transition',
    TRUE
  );
  epoch public.sync_account_ciphertext_epochs%ROWTYPE;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    NEW.updated_at := pg_catalog.now();
  END IF;
  IF transition = 'wipe' THEN
    RETURN NEW;
  END IF;

  IF transition = 'initialize' THEN
    SELECT config.argon2id_sync_writes_enabled
    INTO rollout_enabled
    FROM public.sync_encryption_rollout_config AS config
    WHERE config.singleton = TRUE;
    IF NOT COALESCE(rollout_enabled, FALSE) THEN
      RETURN NEW;
    END IF;
    IF NOT public.sync_session_supports_ciphertext_format(NEW.id, 2) THEN
      RAISE EXCEPTION USING
        ERRCODE = '42501',
        MESSAGE = 'SYNC_CLIENT_UPGRADE_REQUIRED';
    END IF;
  ELSE
    SELECT * INTO epoch
    FROM public.sync_account_ciphertext_epochs
    WHERE user_id = NEW.id;
    IF NOT FOUND
       OR (epoch.ciphertext_version = 1 AND epoch.migration_state = 'stable') THEN
      SELECT config.argon2id_sync_writes_enabled
      INTO rollout_enabled
      FROM public.sync_encryption_rollout_config AS config
      WHERE config.singleton = TRUE;
      IF NOT COALESCE(rollout_enabled, FALSE) THEN
        RETURN NEW;
      END IF;
      IF NOT public.is_sync_write_format_compatible(NEW.id) THEN
        RAISE EXCEPTION USING
          ERRCODE = '42501',
          MESSAGE = 'SYNC_CLIENT_UPGRADE_REQUIRED';
      END IF;
    ELSE
      IF epoch.migration_state = 'migrating'
         AND transition IS DISTINCT FROM 'migrate' THEN
        RAISE EXCEPTION USING
          ERRCODE = '40001',
          MESSAGE = 'SYNC_CIPHERTEXT_MIGRATION_IN_PROGRESS';
      END IF;

      IF NOT public.is_sync_write_format_compatible(NEW.id) THEN
        RAISE EXCEPTION USING
          ERRCODE = '42501',
          MESSAGE = 'SYNC_CLIENT_UPGRADE_REQUIRED';
      END IF;
    END IF;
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
    IF value IS NOT NULL AND value NOT LIKE 'v2:%' THEN
      RAISE EXCEPTION USING
        ERRCODE = '23514',
        MESSAGE = 'SYNC_CIPHERTEXT_V2_REQUIRED',
        DETAIL = 'table=user_sync_profiles';
    END IF;
  END LOOP;

  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.guard_sync_profile_ciphertext_format()
  FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS enforce_sync_profile_ciphertext_format_insert
  ON public.user_sync_profiles;
CREATE TRIGGER enforce_sync_profile_ciphertext_format_insert
BEFORE INSERT ON public.user_sync_profiles
FOR EACH ROW EXECUTE FUNCTION public.guard_sync_profile_ciphertext_format();

DROP TRIGGER IF EXISTS enforce_sync_profile_ciphertext_format
  ON public.user_sync_profiles;
CREATE TRIGGER enforce_sync_profile_ciphertext_format
BEFORE UPDATE OF
  verifier_ciphertext, verifier_nonce,
  encrypted_api_keys, api_keys_nonce,
  encrypted_model_settings, model_settings_nonce,
  encrypted_web_search_settings, web_search_settings_nonce,
  encrypted_title_gen_settings, title_gen_settings_nonce,
  encrypted_system_prompts, system_prompts_nonce,
  encrypted_chat_retention_settings, chat_retention_settings_nonce
ON public.user_sync_profiles
FOR EACH ROW EXECUTE FUNCTION public.guard_sync_profile_ciphertext_format();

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

REVOKE ALL ON FUNCTION public.complete_argon2id_sync_ciphertext_migration(
  TEXT, TEXT, TIMESTAMPTZ,
  TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT,
  INTEGER
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.complete_argon2id_sync_ciphertext_migration(
  TEXT, TEXT, TIMESTAMPTZ,
  TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT,
  INTEGER
) TO authenticated;

-- Remove every permissive policy on encrypted sync tables before recreating
-- protocol-aware policies. PostgreSQL ORs permissive policies, so leaving one
-- historical dashboard policy would bypass the epoch gate.
DO $$
DECLARE
  table_name TEXT;
  policy_row RECORD;
  label TEXT;
BEGIN
  FOREACH table_name IN ARRAY ARRAY[
    'sync_folders',
    'sync_conversations',
    'sync_messages',
    'sync_tool_data',
    'sync_agent_memories',
    'sync_attachments'
  ] LOOP
    FOR policy_row IN
      SELECT policyname
      FROM pg_catalog.pg_policies
      WHERE schemaname = 'public' AND tablename = table_name
    LOOP
      EXECUTE pg_catalog.format(
        'DROP POLICY IF EXISTS %I ON public.%I',
        policy_row.policyname,
        table_name
      );
    END LOOP;

    label := pg_catalog.replace(table_name, 'sync_', '');
    EXECUTE pg_catalog.format(
      'CREATE POLICY %I ON public.%I FOR SELECT TO authenticated '
      'USING (user_id = (SELECT auth.uid()) '
      'AND public.is_sync_read_format_compatible((SELECT auth.uid())))',
      'Users can view own ' || label,
      table_name
    );
    EXECUTE pg_catalog.format(
      'CREATE POLICY %I ON public.%I FOR INSERT TO authenticated '
      'WITH CHECK (user_id = (SELECT auth.uid()) '
      'AND public.can_user_sync((SELECT auth.uid())) '
      'AND public.is_sync_profile_active((SELECT auth.uid())))',
      'Users can insert own ' || label,
      table_name
    );
    EXECUTE pg_catalog.format(
      'CREATE POLICY %I ON public.%I FOR UPDATE TO authenticated '
      'USING (user_id = (SELECT auth.uid()) '
      'AND public.is_sync_read_format_compatible((SELECT auth.uid())) '
      'AND public.is_sync_profile_active((SELECT auth.uid()))) '
      'WITH CHECK (user_id = (SELECT auth.uid()) '
      'AND public.can_user_sync((SELECT auth.uid())) '
      'AND public.is_sync_profile_active((SELECT auth.uid())))',
      'Users can update own ' || label,
      table_name
    );
    EXECUTE pg_catalog.format(
      'CREATE POLICY %I ON public.%I FOR DELETE TO authenticated '
      'USING (user_id = (SELECT auth.uid()) '
      'AND public.is_sync_read_format_compatible((SELECT auth.uid())) '
      'AND public.is_current_sync_session_generation((SELECT auth.uid())))',
      'Users can delete own ' || label,
      table_name
    );
  END LOOP;
END
$$;

DO $$
DECLARE
  policy_row RECORD;
BEGIN
  FOR policy_row IN
    SELECT policyname
    FROM pg_catalog.pg_policies
    WHERE schemaname = 'public'
      AND tablename = 'user_sync_profiles'
  LOOP
    EXECUTE pg_catalog.format(
      'DROP POLICY IF EXISTS %I ON public.user_sync_profiles',
      policy_row.policyname
    );
  END LOOP;
END
$$;

CREATE POLICY "Users can view own sync profile"
  ON public.user_sync_profiles FOR SELECT TO authenticated
  USING (
    id = (SELECT auth.uid())
    AND public.is_sync_read_format_compatible((SELECT auth.uid()))
  );
CREATE POLICY "Users can insert own sync profile"
  ON public.user_sync_profiles FOR INSERT TO authenticated
  WITH CHECK (
    id = (SELECT auth.uid())
    AND public.can_user_sync((SELECT auth.uid()))
  );
CREATE POLICY "Users can update own sync profile"
  ON public.user_sync_profiles FOR UPDATE TO authenticated
  USING (
    id = (SELECT auth.uid())
    AND public.is_current_sync_session_generation((SELECT auth.uid()))
  )
  WITH CHECK (
    id = (SELECT auth.uid())
    AND public.is_current_sync_session_generation((SELECT auth.uid()))
  );

DO $$
DECLARE
  policy_row RECORD;
BEGIN
  FOR policy_row IN
    SELECT policyname
    FROM pg_catalog.pg_policies
    WHERE schemaname = 'storage'
      AND tablename = 'objects'
      AND (
        COALESCE(qual, '') LIKE '%sync-attachments%'
        OR COALESCE(with_check, '') LIKE '%sync-attachments%'
      )
  LOOP
    EXECUTE pg_catalog.format(
      'DROP POLICY IF EXISTS %I ON storage.objects',
      policy_row.policyname
    );
  END LOOP;
END
$$;

CREATE POLICY "Users can download own sync attachments"
  ON storage.objects FOR SELECT TO authenticated
  USING (
    bucket_id = 'sync-attachments'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::TEXT
    AND public.is_sync_read_format_compatible((SELECT auth.uid()))
  );
CREATE POLICY "Users can upload own sync attachments"
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'sync-attachments'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::TEXT
    AND public.can_user_sync((SELECT auth.uid()))
    AND public.is_sync_profile_active((SELECT auth.uid()))
  );
CREATE POLICY "Users can update own sync attachments"
  ON storage.objects FOR UPDATE TO authenticated
  USING (
    bucket_id = 'sync-attachments'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::TEXT
    AND public.is_sync_read_format_compatible((SELECT auth.uid()))
  )
  WITH CHECK (
    bucket_id = 'sync-attachments'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::TEXT
    AND public.can_user_sync((SELECT auth.uid()))
    AND public.is_sync_profile_active((SELECT auth.uid()))
  );
CREATE POLICY "Users can delete own sync attachments"
  ON storage.objects FOR DELETE TO authenticated
  USING (
    bucket_id = 'sync-attachments'
    AND (storage.foldername(name))[1] = (SELECT auth.uid())::TEXT
    AND public.is_sync_read_format_compatible((SELECT auth.uid()))
    AND public.is_current_sync_session_generation((SELECT auth.uid()))
  );
