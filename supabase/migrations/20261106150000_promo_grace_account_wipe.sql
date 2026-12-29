-- SPDX-License-Identifier: MIT
-- Preserve bounded promo recovery without retaining the Pro entitlement.
-- Replace runtime wipe table locks only after all row writers share admission.
-- No table, column, index, entitlement duration or reset protocol changes.
BEGIN;
SET LOCAL lock_timeout = '5s';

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
  request_platform TEXT;
BEGIN
  IF current_user_id IS NULL OR current_user_id <> check_user_id THEN
    RETURN FALSE;
  END IF;

  IF NOT public.is_sync_write_format_compatible(check_user_id) THEN
    RETURN FALSE;
  END IF;

  -- Apple pure-BYOK grant. Placed after the write-format guard so format
  -- compatibility and every revision guard still apply to Apple writes, and
  -- before the user_subscriptions SELECT so an Apple account with no
  -- subscription row at all is granted instead of hitting `IF NOT FOUND`.
  --
  -- request.headers is unset outside a PostgREST request (cron, psql,
  -- service-role jobs) and may hold a non-JSON value, so the cast is guarded:
  -- a raising cast must not turn into a denial of service for the whole gate.
  BEGIN
    request_platform :=
      pg_catalog.current_setting('request.headers', TRUE)::pg_catalog.json
        ->> 'x-unbound-platform';
  EXCEPTION WHEN OTHERS THEN
    request_platform := NULL;
  END;

  -- Exact match only. No trimming, no case folding: the client sends one of a
  -- fixed vocabulary verbatim, and anything else — including 'IOS', ' ios ' or
  -- arbitrary attacker-supplied text — is not a platform this branch knows.
  IF request_platform IN ('ios', 'macos')
     AND public.apple_byok_free_sync_enabled() THEN
    RETURN TRUE;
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

  -- Trial branch. A concrete, unexpired trial_expires_at now grants sync for
  -- any plan_id, because RevenueCat pins plan_id to 'free' for every
  -- non-paying account. status is still checked, so a lapsed paid subscriber
  -- ('expired') falls through to the grace branch below instead of silently
  -- reviving an old trial.
  --
  -- The open-ended trial_expires_at IS NULL case stays restricted to
  -- plan_id = 'trial'. That shape only exists on grandfathered pre-RevenueCat
  -- rows and already passed this gate; admitting it for any plan_id would turn
  -- a legacy quirk into an unbounded entitlement.
  IF sub.trial_started_at IS NOT NULL
     AND sub.status IN ('none', 'active')
     AND (
       sub.trial_expires_at > pg_catalog.now()
       OR (sub.trial_expires_at IS NULL AND sub.plan_id = 'trial')
     )
  THEN
    RETURN TRUE;
  END IF;

  IF has_verified_expired_billing AND
     sub.subscription_expires_at + INTERVAL '7 days' > pg_catalog.now() THEN
    RETURN TRUE;
  END IF;

  -- The grace anchor is independent of the active entitlement flag.
  IF sub.promo_access_expires_at IS NOT NULL AND
     sub.promo_access_expires_at <= pg_catalog.now() AND
     sub.promo_access_expires_at + INTERVAL '7 days' > pg_catalog.now() THEN
    RETURN TRUE;
  END IF;

  RETURN FALSE;
END;
$$;

CREATE OR REPLACE FUNCTION public.revoke_promo_access(target_user_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  UPDATE public.user_subscriptions
  SET
    has_promo_access = FALSE,
    promo_access_reason = NULL,
    -- Never extend an already expired or previously revoked promo. An
    -- open-ended/future active grant ends now; no-promo rows gain no grace.
    promo_access_expires_at = CASE WHEN has_promo_access THEN
      LEAST(COALESCE(promo_access_expires_at, pg_catalog.now()), pg_catalog.now())
      ELSE promo_access_expires_at END,
    updated_at = pg_catalog.now()
  WHERE user_id = target_user_id;

  RETURN TRUE;
END;
$$;

CREATE OR REPLACE FUNCTION public.revoke_promo_access_by_email(user_email TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE target_user_id UUID;
BEGIN
  SELECT id INTO target_user_id FROM auth.users WHERE email = user_email;
  IF target_user_id IS NULL THEN
    RAISE EXCEPTION 'Promo target not found';
  END IF;
  RETURN public.revoke_promo_access(target_user_id);
END;
$$;

-- Row fencing also covers privileged maintenance, deletes, owner changes,
-- profile updates outside the identity trigger's column list, and empty-account
-- first inserts. Reentrant admission keeps cascades in the same transaction.
CREATE FUNCTION private.guard_sync_owner_write_admission()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE old_owner UUID; new_owner UUID;
BEGIN
  IF TG_OP <> 'INSERT' THEN
    IF TG_TABLE_NAME = 'user_sync_profiles' THEN old_owner := OLD.id;
    ELSE old_owner := OLD.user_id; END IF;
  END IF;
  IF TG_OP <> 'DELETE' THEN
    IF TG_TABLE_NAME = 'user_sync_profiles' THEN new_owner := NEW.id;
    ELSE new_owner := NEW.user_id; END IF;
  END IF;
  PERFORM private.try_sync_owner_admission(ARRAY[old_owner, new_owner]);
  IF TG_OP = 'DELETE' THEN RETURN OLD; ELSE RETURN NEW; END IF;
END;
$$;
REVOKE ALL ON FUNCTION private.guard_sync_owner_write_admission()
  FROM PUBLIC, anon, authenticated, service_role;

DO $$
DECLARE entity TEXT;
BEGIN
  FOREACH entity IN ARRAY ARRAY[
    'sync_attachments', 'sync_tool_data', 'sync_agent_memories',
    'sync_agent_runs', 'sync_agent_skills', 'sync_agent_skill_files',
    'sync_conversation_preferences', 'sync_tasks', 'sync_workspace_files',
    'sync_cost_events', 'sync_messages', 'sync_conversations', 'sync_folders',
    'user_sync_profiles', 'sync_encryption_reset_guards'
  ] LOOP
    EXECUTE pg_catalog.format(
      'CREATE TRIGGER aa_sync_owner_write_admission '
      'BEFORE INSERT OR UPDATE OR DELETE ON public.%I FOR EACH ROW '
      'EXECUTE FUNCTION private.guard_sync_owner_write_admission()', entity);
  END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION public.sync_prelock_change_head()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  current_user_id UUID := auth.uid();
BEGIN
  IF current_user_id IS NULL THEN
    -- Administrative writers fall back to the row-trigger lock below.
    -- Multi-user maintenance must lock head rows in user_id order itself or
    -- handle and retry SQLSTATE 40P01.
    RETURN NULL;
  END IF;

  -- Acquire admission before waiting for the per-account sequence head.
  PERFORM private.try_sync_owner_admission(ARRAY[current_user_id]);

  INSERT INTO public.user_sync_change_heads (user_id)
  VALUES (current_user_id)
  ON CONFLICT (user_id) DO NOTHING;

  PERFORM 1
  FROM public.user_sync_change_heads AS head
  WHERE head.user_id = current_user_id
  FOR UPDATE;

  RETURN NULL;
END;
$function$;

-- Retains the current RPC deletion inventory and nonce/generation protocol.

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
  PERFORM private.try_sync_owner_admission(ARRAY[current_user_id]);

  -- Every row writer takes the same transaction-scoped owner fence.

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
  DELETE FROM public.sync_conversation_preferences WHERE user_id = current_user_id;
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

-- Retains the released direct-tombstone protocol and identity guards.

CREATE OR REPLACE FUNCTION public.guard_sync_profile_encryption_identity()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  transition_name TEXT := COALESCE(
    pg_catalog.current_setting(
      'unboundchat.sync_encryption_transition',
      TRUE
    ),
    ''
  );
  decoded_salt BYTEA;
  verifier_changed BOOLEAN;
  legacy_initialization_enabled BOOLEAN;
  deletion_state_changed BOOLEAN;
  settings_changed BOOLEAN;
BEGIN
  IF TG_OP='INSERT' THEN
    PERFORM private.try_sync_owner_admission(ARRAY[NEW.id]);
  ELSE
    PERFORM private.try_sync_owner_admission(ARRAY[OLD.id,NEW.id]);
  END IF;
  IF TG_OP = 'INSERT' THEN
    IF transition_name = '' THEN
      IF EXISTS (
        SELECT 1
        FROM public.sync_encryption_reset_guards AS reset_guard
        WHERE reset_guard.user_id = NEW.id
      ) THEN
        RAISE EXCEPTION 'Explicit encryption reset initialization required';
      END IF;

      SELECT config.legacy_profile_initialization_enabled
      INTO legacy_initialization_enabled
      FROM public.sync_encryption_rollout_config AS config
      WHERE config.singleton = TRUE;
      IF COALESCE(legacy_initialization_enabled, FALSE) = FALSE THEN
        RAISE EXCEPTION 'Legacy encryption initialization is disabled';
      END IF;
    END IF;

    IF NEW.encryption_salt IS NULL
       OR pg_catalog.btrim(NEW.encryption_salt) = ''
       OR NEW.encryption_salt = 'DELETED'
       OR pg_catalog.length(NEW.encryption_salt) > 128
       OR COALESCE(NEW.is_deleted, FALSE) = TRUE THEN
      RAISE EXCEPTION 'Invalid encryption salt';
    END IF;

    BEGIN
      decoded_salt := pg_catalog.decode(NEW.encryption_salt, 'base64');
    EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION 'Invalid encryption salt';
    END;
    IF pg_catalog.octet_length(decoded_salt) NOT IN (16, 32) THEN
      RAISE EXCEPTION 'Invalid encryption salt';
    END IF;

    IF NULLIF(pg_catalog.btrim(NEW.verifier_ciphertext), '') IS NOT NULL
       OR NULLIF(pg_catalog.btrim(NEW.verifier_nonce), '') IS NOT NULL THEN
      IF NEW.verifier_ciphertext IS NULL
         OR pg_catalog.btrim(NEW.verifier_ciphertext) = ''
         OR pg_catalog.length(NEW.verifier_ciphertext) > 8192
         OR NEW.verifier_nonce IS NULL
         OR pg_catalog.btrim(NEW.verifier_nonce) = ''
         OR pg_catalog.length(NEW.verifier_nonce) > 1024 THEN
        RAISE EXCEPTION 'Invalid passphrase verifier';
      END IF;
    END IF;
    RETURN NEW;
  END IF;

  verifier_changed :=
    NEW.verifier_ciphertext IS DISTINCT FROM OLD.verifier_ciphertext
    OR NEW.verifier_nonce IS DISTINCT FROM OLD.verifier_nonce;
  deletion_state_changed :=
    COALESCE(NEW.is_deleted, FALSE)
    IS DISTINCT FROM COALESCE(OLD.is_deleted, FALSE);
  settings_changed :=
    NEW.encrypted_api_keys IS DISTINCT FROM OLD.encrypted_api_keys
    OR NEW.api_keys_nonce IS DISTINCT FROM OLD.api_keys_nonce
    OR NEW.encrypted_model_settings IS DISTINCT FROM OLD.encrypted_model_settings
    OR NEW.model_settings_nonce IS DISTINCT FROM OLD.model_settings_nonce
    OR NEW.encrypted_web_search_settings
       IS DISTINCT FROM OLD.encrypted_web_search_settings
    OR NEW.web_search_settings_nonce
       IS DISTINCT FROM OLD.web_search_settings_nonce
    OR NEW.encrypted_title_gen_settings
       IS DISTINCT FROM OLD.encrypted_title_gen_settings
    OR NEW.title_gen_settings_nonce IS DISTINCT FROM OLD.title_gen_settings_nonce
    OR NEW.encrypted_system_prompts
       IS DISTINCT FROM OLD.encrypted_system_prompts
    OR NEW.system_prompts_nonce IS DISTINCT FROM OLD.system_prompts_nonce
    OR NEW.encrypted_chat_retention_settings
       IS DISTINCT FROM OLD.encrypted_chat_retention_settings
    OR NEW.chat_retention_settings_nonce
       IS DISTINCT FROM OLD.chat_retention_settings_nonce;

  -- Released clients wipe by writing the direct tombstone. Preserve that
  -- protocol during rollout, but turn the write into the same atomic boundary
  -- as the RPC. Its nonce is deliberately never disclosed, so it can retire
  -- data but cannot reinitialize the encryption identity.
  IF transition_name = ''
     AND COALESCE(OLD.is_deleted, FALSE) = FALSE
     AND COALESCE(NEW.is_deleted, FALSE) = TRUE
     AND NEW.encryption_salt IS NOT DISTINCT FROM 'DELETED'
     AND NEW.sync_version IS NOT DISTINCT FROM 0 THEN
    IF NOT public.is_current_sync_session_generation(OLD.id) THEN
      RAISE EXCEPTION 'Stale sync reset generation';
    END IF;

  -- Every row writer takes the same transaction-scoped owner fence.

    DELETE FROM public.sync_attachments WHERE user_id = OLD.id;
    DELETE FROM public.sync_tool_data WHERE user_id = OLD.id;
    DELETE FROM public.sync_agent_memories WHERE user_id = OLD.id;
    DELETE FROM public.sync_cost_events WHERE user_id = OLD.id;
    DELETE FROM public.sync_messages WHERE user_id = OLD.id;
    DELETE FROM public.sync_conversations WHERE user_id = OLD.id;
    DELETE FROM public.sync_folders WHERE user_id = OLD.id;

    INSERT INTO public.sync_encryption_reset_guards AS reset_guard (
      user_id,
      reset_generation,
      nonce_hash,
      created_at
    ) VALUES (
      OLD.id,
      OLD.reset_generation + 1,
      extensions.digest(extensions.gen_random_bytes(32), 'sha256'),
      pg_catalog.now()
    )
    ON CONFLICT (user_id) DO NOTHING;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'A sync encryption reset is already pending';
    END IF;

    INSERT INTO public.sync_session_reset_generations (
      session_id,
      user_id,
      reset_generation
    )
    SELECT session.id, OLD.id, OLD.reset_generation
    FROM auth.sessions AS session
    WHERE session.user_id = OLD.id
    ON CONFLICT (session_id) DO NOTHING;

    NEW.reset_generation := OLD.reset_generation + 1;
    NEW.failed_decryption_attempts := 0;
    NEW.verifier_ciphertext := NULL;
    NEW.verifier_nonce := NULL;
    NEW.encrypted_api_keys := NULL;
    NEW.api_keys_nonce := NULL;
    NEW.encrypted_model_settings := NULL;
    NEW.model_settings_nonce := NULL;
    NEW.encrypted_web_search_settings := NULL;
    NEW.web_search_settings_nonce := NULL;
    NEW.encrypted_title_gen_settings := NULL;
    NEW.title_gen_settings_nonce := NULL;
    NEW.encrypted_system_prompts := NULL;
    NEW.system_prompts_nonce := NULL;
    NEW.encrypted_chat_retention_settings := NULL;
    NEW.chat_retention_settings_nonce := NULL;
    NEW.last_sync_at := NULL;
    NEW.updated_at := pg_catalog.now();
    RETURN NEW;
  END IF;

  IF transition_name = 'wipe' THEN
    IF COALESCE(NEW.is_deleted, FALSE) = FALSE
       OR NEW.encryption_salt IS DISTINCT FROM 'DELETED'
       OR NEW.sync_version IS DISTINCT FROM 0
       OR NEW.verifier_ciphertext IS NOT NULL
       OR NEW.verifier_nonce IS NOT NULL THEN
      RAISE EXCEPTION 'Invalid encryption identity wipe tombstone';
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.reset_generation IS DISTINCT FROM OLD.reset_generation THEN
    RAISE EXCEPTION 'Reset generation cannot be changed directly';
  END IF;

  IF settings_changed
     AND OLD.reset_generation > 0
     AND NOT public.is_current_sync_session_generation(OLD.id) THEN
    RAISE EXCEPTION 'Stale sync reset generation';
  END IF;

  IF NEW.encryption_salt IS NOT DISTINCT FROM OLD.encryption_salt
     AND NOT verifier_changed
     AND NOT deletion_state_changed
     AND NOT settings_changed THEN
    RETURN NEW;
  END IF;



  IF transition_name = '' AND deletion_state_changed THEN
    RAISE EXCEPTION 'Encryption identity deletion state cannot be changed';
  END IF;
  IF transition_name = 'initialize' THEN
    IF COALESCE(OLD.is_deleted, FALSE) = TRUE
       OR OLD.encryption_salt = 'DELETED' THEN
      RAISE EXCEPTION 'Deleted encryption identity cannot be reactivated';
    END IF;
    IF OLD.encryption_salt IS NOT NULL
       AND pg_catalog.btrim(OLD.encryption_salt) <> ''
       AND OLD.encryption_salt <> 'DELETED'
       AND (
         NEW.encryption_salt IS DISTINCT FROM OLD.encryption_salt
         OR NOT (
           (
             NULLIF(pg_catalog.btrim(OLD.verifier_ciphertext), '') IS NULL
             AND NULLIF(pg_catalog.btrim(OLD.verifier_nonce), '') IS NULL
           )
           OR (
             NEW.verifier_ciphertext IS NOT DISTINCT FROM OLD.verifier_ciphertext
             AND NEW.verifier_nonce IS NOT DISTINCT FROM OLD.verifier_nonce
           )
         )
       ) THEN
      RAISE EXCEPTION 'Existing encryption identity cannot be replaced';
    END IF;
  ELSIF transition_name = 'migrate' THEN
    IF NEW.encryption_salt IS DISTINCT FROM OLD.encryption_salt
       OR deletion_state_changed THEN
      RAISE EXCEPTION 'Encryption migration cannot replace identity ownership';
    END IF;
  ELSE
    IF NEW.encryption_salt IS DISTINCT FROM OLD.encryption_salt
       AND COALESCE(OLD.is_deleted, FALSE) = FALSE
       AND (
         OLD.encryption_salt IS NULL
         OR pg_catalog.btrim(OLD.encryption_salt) = ''
       ) THEN
      SELECT config.legacy_profile_initialization_enabled
      INTO legacy_initialization_enabled
      FROM public.sync_encryption_rollout_config AS config
      WHERE config.singleton = TRUE;

      IF COALESCE(legacy_initialization_enabled, FALSE) = FALSE THEN
        RAISE EXCEPTION 'Legacy encryption initialization is disabled';
      END IF;
    END IF;
    IF NEW.encryption_salt IS DISTINCT FROM OLD.encryption_salt
       AND NOT (
         COALESCE(OLD.is_deleted, FALSE) = FALSE
         AND (
           OLD.encryption_salt IS NULL
           OR pg_catalog.btrim(OLD.encryption_salt) = ''
         )
       ) THEN
      RAISE EXCEPTION 'Existing encryption identity cannot be replaced';
    END IF;

    IF verifier_changed
       AND NOT (
         NULLIF(pg_catalog.btrim(OLD.verifier_ciphertext), '') IS NULL
         AND NULLIF(pg_catalog.btrim(OLD.verifier_nonce), '') IS NULL
       ) THEN
      RAISE EXCEPTION 'Existing encryption identity cannot be replaced';
    END IF;
  END IF;

  IF NEW.encryption_salt IS NULL
     OR pg_catalog.btrim(NEW.encryption_salt) = ''
     OR NEW.encryption_salt = 'DELETED'
     OR pg_catalog.length(NEW.encryption_salt) > 128
     OR COALESCE(NEW.is_deleted, FALSE) = TRUE THEN
    RAISE EXCEPTION 'Invalid encryption salt';
  END IF;

  BEGIN
    decoded_salt := pg_catalog.decode(NEW.encryption_salt, 'base64');
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Invalid encryption salt';
  END;

  IF pg_catalog.octet_length(decoded_salt) NOT IN (16, 32) THEN
    RAISE EXCEPTION 'Invalid encryption salt';
  END IF;

  IF transition_name = 'initialize' OR verifier_changed THEN
    IF NEW.verifier_ciphertext IS NULL
       OR pg_catalog.btrim(NEW.verifier_ciphertext) = ''
       OR pg_catalog.length(NEW.verifier_ciphertext) > 8192
       OR NEW.verifier_nonce IS NULL
       OR pg_catalog.btrim(NEW.verifier_nonce) = ''
       OR pg_catalog.length(NEW.verifier_nonce) > 1024 THEN
      RAISE EXCEPTION 'Invalid passphrase verifier';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

COMMIT;
