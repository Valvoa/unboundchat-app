// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('sync hardening migration closes client entitlement write paths', () {
    final sql = File(
      'supabase/migrations/20260524_harden_sync_auth_consistency.sql',
    ).readAsStringSync();

    expect(sql, contains('REVOKE INSERT ON public.user_subscriptions'));
    expect(
      sql,
      contains('DROP POLICY IF EXISTS "Users can insert own subscription"'),
    );
    expect(
      sql,
      contains('DROP FUNCTION IF EXISTS public.update_own_subscription'),
    );
    expect(sql, contains('public.start_own_trial'));
    expect(sql, contains('public.is_sync_profile_active(auth.uid())'));
    expect(sql, contains('auth.uid() <> check_user_id'));
  });

  test('launch promo sync grace migration keeps global 7-day sync grace', () {
    final sql = File(
      'supabase/migrations/20260529_launch_promo_sync_grace.sql',
    ).readAsStringSync();

    expect(sql, contains("TIMESTAMP '2026-07-08 23:59:59'"));
    expect(sql, contains('current_user_id <> check_user_id'));
    expect(
      sql,
      contains("sub.status IN ('active', 'cancelled', 'grace_period')"),
    );
    expect(sql, contains("sub.subscription_expires_at + INTERVAL '7 days'"));
    expect(sql, contains("sub.promo_access_expires_at + INTERVAL '7 days'"));
  });

  test('engagement analytics aggregate writes stay behind validated RPCs', () {
    final sql = File(
      'supabase/migrations/20260615_fix_engagement_analytics_rpc_security.sql',
    ).readAsStringSync();

    expect(sql, contains('public.upsert_daily_metric'));
    expect(sql, contains('public.upsert_feature_usage'));
    expect(sql, contains('SECURITY DEFINER'));
    expect(sql, isNot(contains('SECURITY INVOKER')));
    expect(sql, contains("p_field = 'session_count'"));
    expect(sql, contains("p_field = 'total_duration_seconds'"));
    expect(sql, contains("p_field = 'messages_sent'"));
    expect(sql, contains("p_feature_name !~ '^[a-z0-9_:-]{1,128}\$'"));
    expect(sql, contains('DROP POLICY IF EXISTS "anon_insert_dau"'));
    expect(sql, contains('DROP POLICY IF EXISTS "anon_insert_feature"'));
    expect(
      sql,
      contains('CREATE POLICY "Service role manages daily active users"'),
    );
    expect(sql, contains('CREATE POLICY "Service role manages feature usage"'));
    expect(
      sql,
      contains('GRANT EXECUTE ON FUNCTION public.upsert_daily_metric'),
    );
    expect(
      sql,
      contains('GRANT EXECUTE ON FUNCTION public.upsert_feature_usage'),
    );
  });

  test('error-rate anomaly check stays cron-only', () {
    // Supabase grants EXECUTE to anon and authenticated explicitly, so a
    // REVOKE FROM PUBLIC alone leaves the check callable through PostgREST.
    final migrations =
        Directory('supabase/migrations')
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.sql'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    // CREATE OR REPLACE preserves privileges, and COMMENT ON FUNCTION does
    // not change them. Select the latest ACL statement, not a later comment.
    final permissionStatement = RegExp(
      r'(?:REVOKE|GRANT)\s+(?:ALL|EXECUTE)\s+ON FUNCTION '
      r'public\.check_app_logs_error_rate_anomaly\(\)',
    );
    final latest = migrations.lastWhere(
      (f) => permissionStatement.hasMatch(f.readAsStringSync()),
    );
    final sql = latest.readAsStringSync();

    expect(
      sql,
      contains(
        'REVOKE ALL ON FUNCTION public.check_app_logs_error_rate_anomaly()\n'
        '  FROM PUBLIC, anon, authenticated;',
      ),
      reason: '${latest.path} must close the anon and authenticated grants',
    );
    expect(sql, contains('TO service_role;'));
  });

  test('RevenueCat writer migration enforces ordered server-only writes', () {
    final sql = File(
      'supabase/migrations/20260719184200_revenuecat_writer_hardening.sql',
    ).readAsStringSync();

    expect(
      sql,
      contains('DROP FUNCTION IF EXISTS public.update_own_subscription'),
    );
    expect(sql, contains('public.revenuecat_webhook_events'));
    expect(sql, contains('PRIMARY KEY'));
    expect(sql, contains('public.apply_revenuecat_subscription_snapshot'));
    expect(sql, contains("p_environment IS DISTINCT FROM 'production'"));
    expect(sql, contains("'unboundchat_pro_monthly'"));
    expect(sql, contains("'unboundchat_pro_yearly'"));
    expect(
      sql,
      contains("p_entitlement_id IS DISTINCT FROM 'UnboundChat Pro'"),
    );
    expect(sql, contains('GET DIAGNOSTICS inserted_events = ROW_COUNT'));
    expect(sql, contains("RETURN 'duplicate'"));
    expect(sql, contains("write_outcome := 'stale'"));
    expect(
      sql,
      contains(
        'GRANT EXECUTE ON FUNCTION '
        'public.apply_revenuecat_subscription_snapshot',
      ),
    );
    expect(sql, contains('FROM PUBLIC, anon, authenticated'));
  });

  test('RevenueCat authority cutover revokes unverifiable paid grants', () {
    final sql = File(
      'supabase/migrations/20260719190000_revenuecat_authority_cutover.sql',
    ).readAsStringSync();

    expect(sql, contains('UPDATE public.user_subscriptions'));
    expect(sql, contains("billing_source = 'revenuecat'"));
    expect(sql, contains("revenuecat_environment = 'production'"));
    expect(sql, contains("revenuecat_entitlement_id = 'UnboundChat Pro'"));
    expect(sql, contains("plan_id = 'free'"));
    expect(sql, contains('CREATE OR REPLACE FUNCTION public.can_user_sync'));
    expect(sql, contains('has_verified_active_billing'));
    expect(sql, contains('has_verified_expired_billing AND'));
    expect(sql, contains("sub.plan_id = 'trial'"));
    expect(sql, contains('sub.trial_expires_at IS NULL'));
    expect(sql, contains('REVOKE ALL ON FUNCTION public.can_user_sync(UUID)'));
  });

  test('sync gate reads trial state from timestamps, not the plan label', () {
    final sql = File(
      'supabase/migrations/'
      '20260726120000_sync_gate_trust_trial_timestamps.sql',
    ).readAsStringSync();

    expect(sql, contains('CREATE OR REPLACE FUNCTION public.can_user_sync'));

    final trialBranch = sql.substring(
      sql.indexOf('IF sub.trial_started_at IS NOT NULL'),
      sql.indexOf('IF has_verified_expired_billing AND'),
    );

    // RevenueCat owns plan_id and can only ever store
    // 'free' | 'pro_monthly' | 'pro_yearly', so requiring plan_id = 'trial' to
    // enter this branch makes it unreachable for every managed account. A
    // concrete unexpired expiry must be sufficient on its own.
    expect(
      trialBranch,
      contains('sub.trial_expires_at > pg_catalog.now()'),
      reason: 'an unexpired trial must grant sync regardless of plan_id',
    );

    // The open-ended shape stays pinned to the grandfathered rows that already
    // had it. Admitting trial_expires_at IS NULL for any plan_id would turn a
    // legacy quirk into an unbounded entitlement.
    expect(
      trialBranch,
      contains("sub.trial_expires_at IS NULL AND sub.plan_id = 'trial'"),
      reason: 'a null trial expiry must stay restricted to legacy trial rows',
    );

    // status is still consulted, so a lapsed paid subscriber ('expired') falls
    // through to the grace branch instead of reviving a long-dead trial.
    expect(trialBranch, contains("sub.status IN ('none', 'active')"));

    // The gate must not be reachable by anon, and must stay callable by RLS.
    expect(
      sql,
      contains(
        'REVOKE ALL ON FUNCTION public.can_user_sync(UUID) '
        'FROM PUBLIC, anon',
      ),
    );
    expect(
      sql,
      contains(
        'GRANT EXECUTE ON FUNCTION public.can_user_sync(UUID) TO authenticated',
      ),
    );

    // SECURITY INVOKER + empty search_path are load-bearing for RLS
    // evaluation; a copy that silently drops them would widen the gate.
    expect(sql, contains('SECURITY INVOKER'));
    expect(sql, contains("SET search_path = ''"));
  });

  test('RevenueCat catalog alignment admits only live paid products', () {
    final sql = File(
      'supabase/migrations/'
      '20260719185000_revenuecat_product_catalog_alignment.sql',
    ).readAsStringSync();

    expect(sql, contains("'pro_subscription:monthly-plan'"));
    expect(sql, contains("'pro_subscription:yearly-plan'"));
    expect(sql, contains("'pro_yearly_web'"));
    expect(sql, contains('RevenueCat product/store mismatch'));
    expect(sql, contains('RevenueCat product/plan mismatch'));
    expect(sql, contains('Invalid expired RevenueCat snapshot'));
    expect(sql, isNot(contains("'unboundchat_pro_monthly'")));
    expect(sql, isNot(contains("'unboundchat_pro_yearly'")));
  });

  test('sync encryption identity migration blocks salt replacement', () {
    final sql = File(
      'supabase/migrations/20260719210000_sync_encryption_identity_guards.sql',
    ).readAsStringSync();

    expect(sql, contains('public.initialize_own_sync_encryption'));
    expect(sql, contains('p_verifier_ciphertext TEXT'));
    expect(sql, contains('p_verifier_nonce TEXT'));
    expect(sql, contains('ON CONFLICT (id) DO UPDATE SET'));
    expect(sql, contains('Existing encryption identity cannot be replaced'));
    final conflictStart = sql.indexOf('ON CONFLICT (id) DO UPDATE SET');
    final conflictUpdate = sql.substring(
      conflictStart,
      sql.indexOf('RETURNING', conflictStart),
    );
    expect(
      conflictUpdate,
      isNot(contains("OR profile.encryption_salt = 'DELETED'")),
      reason:
          'historical deleted rows cannot use the ordinary empty-profile path',
    );
    expect(sql, contains('Deleted encryption identity cannot be reactivated'));
    expect(
      sql,
      contains('profile.verifier_ciphertext = EXCLUDED.verifier_ciphertext'),
      reason: 'only an exact active identity retry may be idempotent',
    );
    expect(
      sql,
      contains(
        'encryption_salt, verifier_ciphertext, verifier_nonce, is_deleted',
      ),
      reason: 'identity and tombstone-state changes must all reach the guard',
    );
    expect(
      sql,
      contains("NULLIF(pg_catalog.btrim(OLD.verifier_ciphertext), '') IS NULL"),
      reason: 'a legacy profile may install its missing verifier only once',
    );
    expect(
      sql,
      contains('NEW.verifier_ciphertext := NULL'),
      reason:
          'released direct tombstones are upgraded into an atomic full wipe',
    );
    expect(sql, contains("SET search_path = ''"));
    expect(
      sql,
      contains('CREATE TRIGGER enforce_sync_profile_encryption_identity'),
    );
    expect(
      sql,
      contains(
        'CREATE TRIGGER enforce_sync_profile_encryption_identity_insert',
      ),
      reason: 'released direct UPSERT inserts must also reach the guard',
    );
    expect(
      sql,
      contains('transition_name TEXT := COALESCE('),
      reason: 'ordinary client updates must resolve to an empty transition',
    );
    expect(
      sql,
      contains('OLD.encryption_salt IS NULL'),
      reason: 'legacy clients may initialize an empty profile once',
    );
    expect(
      sql,
      isNot(contains('REVOKE UPDATE ON public.user_sync_profiles')),
      reason: 'released direct UPDATE clients remain compatible during rollout',
    );
    expect(sql, contains('public.sync_encryption_rollout_config'));
    expect(
      sql,
      contains(
        'legacy_profile_initialization_enabled BOOLEAN NOT NULL DEFAULT TRUE',
      ),
    );
    expect(
      sql,
      contains('REVOKE ALL ON TABLE public.sync_encryption_rollout_config'),
      reason: 'the rollout table must not retain default client privileges',
    );
    expect(
      sql,
      contains('FROM PUBLIC, anon, authenticated'),
      reason: 'only database administrators may change the rollout gate',
    );
    expect(
      sql,
      contains('Legacy encryption initialization is disabled'),
      reason: 'the guard must fail closed when the rollout row is unavailable',
    );
    expect(sql, contains('Bounded rollback'));
    expect(
      sql,
      contains(
        'GRANT EXECUTE ON FUNCTION public.initialize_own_sync_encryption',
      ),
    );
    expect(sql, contains('public.is_sync_profile_active'));
    expect(
      sql,
      contains("pg_catalog.btrim(profile.encryption_salt) <> ''"),
      reason: 'blank identities must not authorize encrypted writes',
    );
    expect(
      sql,
      contains('CREATE POLICY "Users can insert own agent memories"'),
      reason: 'late-added sync tables must share the active-identity boundary',
    );
    expect(sql, contains('FUNCTION public.wipe_own_sync_data(TEXT)'));
    expect(sql, contains('public.sync_encryption_reset_guards'));
    expect(
      sql,
      contains('Explicit encryption reset initialization required'),
      reason: 'released upserts cannot race wipe then explicit initialization',
    );
    expect(
      sql,
      contains("SET encryption_salt = 'DELETED'"),
      reason:
          'the explicit wipe must leave a durable profile tombstone for realtime',
    );
    expect(
      sql,
      contains('public.is_own_sync_encryption_reset_pending'),
      reason:
          'older delete-based wipes must remain distinguishable from first setup',
    );
    expect(sql, contains('reset_generation BIGINT'));
    expect(sql, contains('nonce_hash BYTEA'));
    expect(sql, contains('extensions.gen_random_bytes(32)'));
    expect(sql, contains("extensions.digest(reset_nonce_bytes, 'sha256')"));
    expect(sql, contains('public.sync_session_reset_generations'));
    expect(sql, contains('p_reset_nonce TEXT DEFAULT NULL'));
    expect(sql, contains('p_reset_generation BIGINT DEFAULT NULL'));
    expect(sql, contains('Reset capability does not match the pending wipe'));
    expect(
      sql,
      contains('public.is_current_sync_session_generation(check_user_id)'),
      reason: 'stale pre-wipe sessions must fail server-side write policies',
    );
    expect(
      RegExp(
        r'IF NOT public\.is_current_sync_session_generation\(',
      ).allMatches(sql).length,
      greaterThanOrEqualTo(2),
      reason:
          'both released direct tombstones and new reset RPC requests must '
          'reject stale pre-wipe sessions',
    );
    expect(
      sql,
      contains('IF NOT public.is_current_sync_session_generation(OLD.id) THEN'),
      reason: 'a stale released client must not tombstone a newer identity',
    );
    expect(
      sql,
      contains(
        'IF NOT public.is_current_sync_session_generation(current_user_id) THEN',
      ),
      reason: 'a stale session must not start a second explicit reset',
    );
    expect(
      sql,
      contains("AND NEW.encryption_salt IS NOT DISTINCT FROM 'DELETED'"),
      reason: 'released direct tombstones remain a bounded wipe-only protocol',
    );
    expect(
      RegExp(
        r"set_config\(\s*'unboundchat\.sync_encryption_transition',\s*''",
        multiLine: true,
      ).allMatches(sql).length,
      greaterThanOrEqualTo(2),
      reason: 'both identity RPCs must clear their transaction-local marker',
    );
    for (final table in const [
      'sync_attachments',
      'sync_tool_data',
      'sync_agent_memories',
      'sync_cost_events',
      'sync_messages',
      'sync_conversations',
      'sync_folders',
    ]) {
      expect(sql, contains('DELETE FROM public.$table'));
    }
    final wipeFunction = sql.indexOf(
      'CREATE OR REPLACE FUNCTION public.wipe_own_sync_data',
    );
    final lock = sql.indexOf('LOCK TABLE', wipeFunction);
    expect(lock, greaterThan(wipeFunction));
    expect(
      lock,
      lessThan(
        sql.indexOf('DELETE FROM public.sync_attachments', wipeFunction),
      ),
    );
    expect(sql, contains('IN SHARE ROW EXCLUSIVE MODE'));
    final profileLock = sql.indexOf('public.user_sync_profiles', lock);
    final resetGuardWrite = sql.indexOf(
      'INSERT INTO public.sync_encryption_reset_guards',
      lock,
    );
    final tombstoneWrite = sql.indexOf("SET encryption_salt = 'DELETED'", lock);
    expect(profileLock, greaterThan(lock));
    expect(
      profileLock,
      lessThan(sql.indexOf('IN SHARE ROW EXCLUSIVE MODE', lock)),
    );
    expect(
      profileLock,
      lessThan(resetGuardWrite),
      reason: 'profile writers must be blocked before the reset guard commits',
    );
    expect(
      resetGuardWrite,
      lessThan(tombstoneWrite),
      reason: 'the no-client-access guard must precede profile retirement',
    );
    expect(
      sql,
      contains(
        'GRANT EXECUTE ON FUNCTION public.wipe_own_sync_data(TEXT) '
        'TO authenticated',
      ),
    );
    expect(
      sql,
      contains('CREATE TABLE IF NOT EXISTS public.account_deletion_receipts'),
    );
    expect(sql, contains('capability_hash TEXT NOT NULL'));
    expect(sql, contains("status TEXT NOT NULL DEFAULT 'prepared'"));
    expect(
      sql,
      contains(
        'ALTER TABLE public.account_deletion_receipts ENABLE ROW LEVEL SECURITY',
      ),
    );
    expect(
      sql,
      contains(
        'REVOKE ALL ON TABLE public.account_deletion_receipts\n'
        '  FROM PUBLIC, anon, authenticated',
      ),
      reason:
          'deletion retry capabilities must remain service-role-only after '
          'the auth.users row is removed',
    );
  });

  test('sync revision migration enforces CAS and revision-safe cascades', () {
    final sql = File(
      'supabase/migrations/20260720080000_sync_revision_conflict_guards.sql',
    ).readAsStringSync();

    expect(sql, contains("ERRCODE = '40001'"));
    expect(sql, contains('NEW.base_revision IS DISTINCT FROM old_revision'));
    expect(sql, contains('NEW.base_revision IS NULL'));
    expect(
      sql,
      contains('legacy_null_base_revision_enabled'),
      reason: 'legacy NULL bases require an operable staged-cutover gate',
    );
    expect(
      sql,
      contains('OR NEW.base_revision < 1'),
      reason:
          'released rows with revision zero must remain writable while the '
          'legacy compatibility gate is open',
    );
    expect(sql, contains("MESSAGE = 'SYNC_BASE_REVISION_REQUIRED'"));
    expect(
      sql,
      contains(
        'REVOKE ALL ON TABLE public.sync_revision_rollout_config\n'
        '  FROM PUBLIC, anon, authenticated',
      ),
      reason: 'clients must not be able to reopen the compatibility gate',
    );
    expect(sql, contains('NEW.revision := old_revision + 1'));
    expect(sql, contains('NEW.base_revision := NULL'));
    final insertArm = RegExp(
      r"IF TG_OP = 'INSERT' THEN.*?RETURN NEW;",
      dotAll: true,
    ).firstMatch(sql)!.group(0)!;
    expect(
      insertArm,
      isNot(contains('NEW.base_revision := NULL')),
      reason:
          'BEFORE INSERT must preserve the proposed base for the '
          'ON CONFLICT UPDATE arm',
    );
    expect(
      insertArm,
      contains('NEW.revision := 1'),
      reason: 'every server-owned revision sequence must start at one',
    );
    expect(
      sql,
      contains(
        'CREATE OR REPLACE FUNCTION public.sync_enforce_create_base_revision()',
      ),
      reason:
          'an AFTER INSERT guard must reject update bases that would otherwise '
          'create missing rows',
    );
    expect(
      sql,
      contains(
        'AFTER INSERT ON public.%I FOR EACH ROW EXECUTE FUNCTION '
        'public.sync_enforce_create_base_revision()',
      ),
    );
    expect(insertArm, isNot(contains("NEW.base_revision <> -1")));
    expect(sql, contains('COALESCE(OLD.is_deleted, FALSE)'));
    expect(sql, contains('NOT COALESCE(NEW.is_deleted, FALSE)'));
    expect(
      sql,
      contains(
        'CREATE OR REPLACE FUNCTION public.sync_apply_mutable_row_invariants()',
      ),
    );
    expect(
      sql,
      contains(
        'RETURNS TRIGGER\n'
        'LANGUAGE plpgsql\n'
        'SECURITY DEFINER\n'
        "SET search_path = ''",
      ),
      reason:
          'legacy writes must read the private rollout flag through the '
          'trigger owner',
    );
    expect(sql, contains("MESSAGE = 'SYNC_PARENT_NOT_ACTIVE'"));
    expect(
      RegExp(r'FOR SHARE;').allMatches(sql).length,
      2,
      reason:
          'child admission must serialize with concurrent parent tombstones',
    );
    expect(
      sql,
      contains(
        'NEW.conversation_sync_id IS NOT DISTINCT FROM\n'
        '        OLD.conversation_sync_id',
      ),
      reason: 'unchanged child updates must not lock parents and deadlock',
    );
    expect(
      sql,
      contains('FUNCTION public.sync_enforce_active_message_parent()'),
    );
    for (final table in [
      'sync_folders',
      'sync_conversations',
      'sync_messages',
      'sync_tool_data',
      'sync_attachments',
      'sync_agent_memories',
    ]) {
      expect(sql, contains("'$table'"));
    }
    for (final cascade in [
      'cascade_conversation_delete',
      'cascade_message_delete',
      'cascade_conversation_delete_tool_data',
      'cascade_conversation_delete_agent_memories',
    ]) {
      expect(sql, contains('FUNCTION public.$cascade()'));
    }
    expect(
      RegExp(
        r'base_revision = GREATEST\(COALESCE\((?:child\.)?revision, 1\), 1\)',
      ).allMatches(sql).length,
      8,
      reason:
          'trusted cascades and orphan repairs normalize legacy zero '
          'revisions instead of tripping their own conflict guard',
    );
    for (final child in [
      'sync_messages',
      'sync_tool_data',
      'sync_agent_memories',
      'sync_attachments',
    ]) {
      expect(sql, contains('UPDATE public.$child AS child'));
    }
  });

  test('Argon2id sync rollout uses a frozen account ciphertext epoch', () {
    final sql = File(
      'supabase/migrations/20260721120000_argon2id_sync_write_rollout.sql',
    ).readAsStringSync();
    final revisionMigration = File(
      'supabase/migrations/20260720080000_sync_revision_conflict_guards.sql',
    );
    expect(
      File(
        'supabase/migrations/20260721120000_argon2id_sync_write_rollout.sql',
      ).path.compareTo(revisionMigration.path),
      greaterThan(0),
      reason: 'the rewrap-aware trigger must be the final function definition',
    );

    expect(
      sql,
      contains('argon2id_sync_writes_enabled BOOLEAN NOT NULL DEFAULT FALSE'),
    );
    expect(sql, contains('argon2id_sync_writes_enabled_at TIMESTAMPTZ'));
    expect(
      sql,
      contains("MESSAGE = 'ARGON2ID_SYNC_ROLLOUT_CANNOT_BE_DISABLED'"),
    );
    expect(sql, contains('sync_session_ciphertext_capabilities'));
    expect(sql, contains('sync_account_ciphertext_epochs'));
    expect(sql, contains('begin_argon2id_sync_ciphertext_migration()'));
    expect(sql, contains('complete_argon2id_sync_ciphertext_migration('));
    expect(sql, contains('bootstrap_sync_ciphertext_session()'));
    expect(sql, contains('rewrite_sync_ciphertext('));
    expect(sql, contains('is_sync_ciphertext_generation_authorized'));
    expect(sql, contains('clear_sync_ciphertext_epoch_on_profile_reset'));
    expect(sql, contains('is_sync_ciphertext_generation_bound_current'));
    expect(
      sql,
      contains('RETURN NOT FOUND OR bound_generation = profile_generation'),
      reason: 'unbound legacy sessions retain gate-off compatibility',
    );
    expect(
      sql,
      contains('RETURN FOUND AND bound_generation = profile_generation'),
      reason: 'privileged cutover RPCs require explicit bootstrap binding',
    );
    expect(sql, contains("migration_state IN ('stable', 'migrating')"));
    expect(sql, contains("INTERVAL '30 minutes'"));
    expect(sql, contains("INTERVAL '20 minutes'"));
    expect(sql, contains('lock_sync_ciphertext_activation'));
    expect(
      sql,
      contains(
        "RETURN pg_catalog.jsonb_build_object('status', 'migrate');\nEND;\n\$\$;",
      ),
      reason: 'the migration coordinator must be valid PL/pgSQL',
    );
    expect(sql, contains("auth.jwt() ->> 'session_id'"));
    expect(sql, contains('max_format_version >= required_version'));
    expect(
      sql,
      contains('RETURN NOT COALESCE(rollout_enabled, FALSE);'),
      reason: 'pre-epoch writes stay frozen while legacy reads remain enabled',
    );
    expect(sql, contains('profile_requires_v2'));
    expect(
      sql,
      contains("NEW.revision := OLD.revision;"),
      reason: 'ciphertext-only rewraps must preserve logical revisions',
    );
    expect(
      sql,
      contains('IF NOT public.is_sync_write_format_compatible(check_user_id)'),
      reason: 'existing can_user_sync write policies must reject old clients',
    );
    expect(
      sql,
      contains('public.is_sync_read_format_compatible((SELECT auth.uid()))'),
      reason: 'old sessions must not read a migrating or epoch-2 account',
    );
    expect(
      sql,
      contains("MESSAGE = 'SYNC_CIPHERTEXT_V2_REQUIRED'"),
      reason: 'row and profile triggers must reject legacy ciphertext writes',
    );
    expect(
      sql,
      contains('OR NEW.base_revision < 1'),
      reason:
          'the Argon2id trigger must preserve the staged zero-revision '
          'compatibility from the preceding migration',
    );
    expect(
      sql,
      contains("MESSAGE = 'LEGACY_SYNC_CIPHERTEXT_REMAINS'"),
      reason: 'epoch commit must inspect every database ciphertext row',
    );
    expect(sql, contains("MESSAGE = 'LEGACY_SYNC_BLOB_REMAINS'"));
    expect(sql, contains('p_profile_updated_at TIMESTAMPTZ'));
    expect(sql, contains('AND updated_at = p_profile_updated_at'));
    expect(sql, contains("MESSAGE = 'SYNC_CIPHERTEXT_MIGRATION_IN_PROGRESS'"));
    expect(
      sql,
      contains(
        'public.is_current_sync_session_generation((SELECT auth.uid()))',
      ),
      reason: 'expired-user cleanup must still reject stale reset generations',
    );
    expect(sql, contains("storage_path NOT LIKE current_user_id::TEXT"));
    expect(
      sql,
      contains(
        'REVOKE ALL ON TABLE public.sync_session_ciphertext_capabilities',
      ),
    );
    expect(
      RegExp(
        r"FROM pg_catalog\.pg_policies\s+WHERE schemaname = 'public' AND tablename = table_name",
      ).hasMatch(sql),
      isTrue,
      reason: 'all historical permissive sync policies must be removed',
    );
  });

  test('AAD v3 rollout is independent, leased, complete, and monotonic', () {
    final migration = File(
      'supabase/migrations/20260721200000_sync_ciphertext_aad_v3.sql',
    );
    final p140 = File(
      'supabase/migrations/20260721120000_argon2id_sync_write_rollout.sql',
    );
    final sql = migration.readAsStringSync();

    expect(migration.path.compareTo(p140.path), greaterThan(0));
    expect(
      sql,
      contains('aad_sync_writes_enabled BOOLEAN NOT NULL\n    DEFAULT FALSE'),
    );
    expect(sql, contains('aad_sync_writes_enabled_at TIMESTAMPTZ'));
    expect(sql, contains("MESSAGE = 'AAD_SYNC_ROLLOUT_CANNOT_BE_DISABLED'"));
    expect(sql, contains('max_format_version BETWEEN 1 AND 3'));
    expect(sql, contains('ciphertext_version BETWEEN 1 AND 3'));
    expect(sql, contains("ciphertext_version IN (1, 2)"));
    expect(sql, contains('bootstrap_sync_ciphertext_session_v3()'));
    expect(sql, contains('begin_aad_sync_ciphertext_migration()'));
    expect(sql, contains('activate_aad_sync_write_capability()'));
    expect(sql, contains('rewrite_sync_ciphertext_v3('));
    expect(sql, contains('complete_aad_sync_ciphertext_migration('));
    expect(sql, contains('is_sync_ciphertext_generation_bound_current'));
    expect(
      sql,
      contains("transition IS DISTINCT FROM 'initialize'"),
      reason: 'ordinary profile writes must not bypass quiescence when unset',
    );
    expect(sql, contains("INTERVAL '30 minutes'"));
    expect(sql, contains("INTERVAL '20 minutes'"));
    expect(
      sql,
      contains('epoch.migration_session_id = public.sync_current_session_id()'),
      reason: 'only the elected/reclaimed session may access a migrating epoch',
    );
    expect(
      sql,
      contains('epoch.ciphertext_version + 1'),
      reason: 'a v2-only session cannot enter or reclaim the v3 lease',
    );
    expect(sql, contains("p_ciphertext NOT LIKE 'v3:%'"));
    expect(sql, contains("'SYNC_CIPHERTEXT_V3_REQUIRED'"));
    expect(sql, contains("MESSAGE = 'LEGACY_SYNC_CIPHERTEXT_REMAINS'"));
    expect(sql, contains("MESSAGE = 'LEGACY_SYNC_BLOB_PATH_REMAINS'"));
    expect(
      sql,
      contains(
        "storage_path NOT LIKE current_user_id::TEXT || '/%/v3/file.bin'",
      ),
    );
    for (final table in [
      'sync_folders',
      'sync_conversations',
      'sync_messages',
      'sync_tool_data',
      'sync_agent_memories',
      'sync_attachments',
    ]) {
      expect(sql, contains("'$table'"));
    }
    for (final profileColumn in [
      'p_verifier_ciphertext',
      'p_encrypted_api_keys',
      'p_encrypted_model_settings',
      'p_encrypted_web_search_settings',
      'p_encrypted_title_gen_settings',
      'p_encrypted_system_prompts',
      'p_encrypted_chat_retention_settings',
    ]) {
      expect(sql, contains(profileColumn));
    }
    expect(sql, contains(r'AND revision = $6 RETURNING sync_id'));
    expect(sql, contains("NEW.revision := OLD.revision;"));
    expect(sql, contains('SET ciphertext_version = 3'));
    expect(sql, contains('AND ciphertext_version = 2'));
    expect(sql, contains('AND migration_session_id = current_session_id'));
    expect(sql, contains('REVOKE ALL ON FUNCTION'));
    expect(sql, contains("SET search_path = ''"));
    expect(
      sql,
      contains("MESSAGE = 'AAD_SYNC_ROLLOUT_REQUIRES_STRICT_REVISIONS'"),
    );
    expect(
      RegExp(
        r'base_revision = GREATEST\(COALESCE\(revision, 1\), 1\)',
      ).allMatches(sql).length,
      4,
      reason:
          'AAD-aware server cascades must remain safe for legacy rows whose '
          'stored revision is zero',
    );
    expect(
      sql,
      contains('NEW.aad_sync_writes_enabled_at := pg_catalog.now();'),
      reason: 'the server must start the quiescence clock on enable',
    );
    expect(
      sql,
      contains('max_format_version = EXCLUDED.max_format_version'),
      reason: 'a retained session must not preserve a newer binary attestation',
    );
    expect(
      sql,
      contains('public.begin_argon2id_sync_ciphertext_migration_for_format(3)'),
    );
    expect(
      sql,
      contains('RETURN epoch.ciphertext_version <= 2;'),
      reason: 'the legacy bootstrap must fail closed after epoch 3',
    );
    expect(
      sql,
      contains('WHERE user_id = current_user_id AND ciphertext_version = 1'),
      reason: 'the legacy bootstrap may reclaim only the v1-to-v2 lease',
    );
    const profileTriggerName =
        'CREATE TRIGGER enforce_sync_profile_ciphertext_format';
    final profileTriggerStart = sql.indexOf(profileTriggerName);
    expect(profileTriggerStart, greaterThanOrEqualTo(0));
    final profileTriggerEnd = sql.indexOf(
      'ON public.user_sync_profiles',
      profileTriggerStart,
    );
    expect(profileTriggerEnd, greaterThan(profileTriggerStart));
    final profileUpdateTrigger = sql.substring(
      profileTriggerStart,
      profileTriggerEnd,
    );
    for (final revisionColumn in [
      'api_keys_revision',
      'model_settings_revision',
      'web_search_settings_revision',
      'title_gen_settings_revision',
      'system_prompts_revision',
      'chat_retention_settings_revision',
    ]) {
      expect(sql, contains(revisionColumn));
      expect(
        profileUpdateTrigger,
        contains(revisionColumn),
        reason: 'revision-only updates must run the profile AAD/CAS guard',
      );
    }
    expect(
      sql,
      contains('old_revisions[pair_index] + 1'),
      reason: 'epoch-3 profile mutations require a monotonic per-value CAS',
    );
    expect(
      sql,
      contains('IF epoch_version >= 3 THEN'),
      reason: 'AAD rows must reject legacy unknown-base updates',
    );
  });
}
