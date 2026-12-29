// SPDX-License-Identifier: MIT
import 'dart:io' show SocketException;

import 'package:http/http.dart' show ClientException;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/errors/exceptions.dart';
import '../../logging/app_logger.dart';
import '../../logging/failure_diagnostics.dart';
import '../../logging/log_events.dart';
import '../../logging/log_event.dart' show LogOutcome;
import '../../logging/log_fields.dart';
import '../bounded_postgrest.dart';
import '../sync_auth_service.dart' show SyncCiphertextMigrationDisposition;
import '../sync_identity_guard.dart';
import '../sync_queue_manager.dart' show SyncRetrySchedule;
import '../sync_types.dart';

/// Server-owned ciphertext capability, session admission and migration leases.
final class CiphertextMigrationGate {
  CiphertextMigrationGate({
    required SupabaseClient supabase,
    required SyncIdentityGuard ownershipGuard,
    required bool Function() isOffline,
    required bool Function() hasReplacementOperation,
    required void Function() requireReplacementCurrent,
    required Future<T> Function<T>(
      Future<T> Function() operation, {
      required String operationName,
      Duration? within,
    })
    boundedAuthWrite,
    required SyncRetrySchedule bootstrapRetrySchedule,
    required Future<void> Function(Duration) waitForOwnerAdmissionRetry,
    required SyncTimeouts timeouts,
  }) : _supabase = supabase,
       _ownershipGuard = ownershipGuard,
       _isOffline = isOffline,
       _hasReplacementOperation = hasReplacementOperation,
       _requireReplacementCurrent = requireReplacementCurrent,
       _boundedAuthWrite = boundedAuthWrite,
       _bootstrapRetrySchedule = bootstrapRetrySchedule,
       _waitForOwnerAdmissionRetry = waitForOwnerAdmissionRetry,
       _timeouts = timeouts;

  final SupabaseClient _supabase;
  final SyncIdentityGuard _ownershipGuard;
  final bool Function() _isOffline;
  final bool Function() _hasReplacementOperation;
  final void Function() _requireReplacementCurrent;
  final Future<T> Function<T>(
    Future<T> Function() operation, {
    required String operationName,
    Duration? within,
  })
  _boundedAuthWrite;
  final SyncRetrySchedule _bootstrapRetrySchedule;
  final SyncRetrySchedule _ownerAdmissionRetrySchedule = SyncRetrySchedule(
    baseDelay: const Duration(milliseconds: 250),
    maxDelay: const Duration(seconds: 2),
  );
  final Future<void> Function(Duration) _waitForOwnerAdmissionRetry;
  final SyncTimeouts _timeouts;
  Future<bool>? _bootstrapInFlight;
  Session? _bootstrapSession;
  DateTime? _bootstrapRetryAt;
  int _bootstrapRefusals = 0;

  User? get currentUser => _supabase.auth.currentUser;

  /// Foreground capability ceiling, also used for decryption lockout writes.
  static const fastCapabilityCeiling = Duration(seconds: 5);
  static const _coordinationCeiling = Duration(seconds: 10);
  static const _migrationCommitCeiling = Duration(minutes: 1);

  Duration _policyBudget(Duration policy, Duration ceiling) {
    return policy.compareTo(ceiling) <= 0 ? policy : ceiling;
  }

  /// Registers this session's format capability and reads the server-owned
  /// Argon2id sync-write rollout gate.
  ///
  /// A false result keeps local encryption on the legacy format. Once the
  /// server rollout is enabled, server policies still fail closed for legacy
  /// writes even when this capability request times out.
  Future<bool> isArgon2idSyncWriteEnabled() async {
    if (currentUser == null) return false;
    _ownershipGuard.requireOwnedAuthenticatedPartition();
    try {
      final result = await _boundedAuthWrite(
        () => _supabase.rpc('activate_argon2id_sync_write_capability_v3'),
        operationName: 'activate_argon2id_write_capability',
        // This is a gate probe on the foreground sync path; retain its
        // deliberately tighter five-second ceiling.
        within: _policyBudget(_timeouts.write, fastCapabilityCeiling),
      );
      if (result is bool) return result;
      AppLogger.instance.event(
        LogEvents.syncCiphertextMigrationDegraded,
        fields: {
          'migration': LogValue.token('argon2id'),
          'stage': LogValue.token('invalid_gate_response'),
        },
      );
    } on BoundedRemoteTimeout {
      rethrow;
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.syncCiphertextMigrationDegraded,
        fields: {
          'migration': LogValue.token('argon2id'),
          'stage': LogValue.token('write_gate'),
        },
        error: error,
      );
    }
    return false;
  }

  /// A false answer from the server. It names no cause (stale session or
  /// migration contention), so it never becomes an upgrade or plan gate.
  static const bootstrapRefused = FailureDiagnostic(
    reason: 'bootstrap_refused',
    errorCode: AppErrorCode.syncCloudBootstrapRefused,
  );

  /// A reader inside the shared retry window after a refusal. No server call
  /// was made, so this is a wait, not another failure.
  static const bootstrapRetryBackoff = FailureDiagnostic(
    reason: 'bootstrap_retry_backoff',
    errorCode: AppErrorCode.syncCloudBootstrapRefused,
    outcome: LogOutcome.blocked,
  );

  /// Registers this authenticated session's ciphertext capability before any
  /// profile/table read. It also acquires an expired migration lease so a
  /// capable replacement device can recover an interrupted cutover.
  Future<bool> bootstrapCiphertextSession() async =>
      await bootstrapRefusal() == null;

  /// Same admission as [bootstrapCiphertextSession]; null when admitted,
  /// otherwise [bootstrapRefused] or [bootstrapRetryBackoff].
  Future<FailureDiagnostic?> bootstrapRefusal() async {
    if (currentUser == null) return bootstrapRefused;
    if (_isOffline()) {
      throw const SyncReasonException(SyncStatusReason.networkErrorWillRetry);
    }
    final session = _supabase.auth.currentSession;
    final active = _bootstrapInFlight;
    if (active != null && identical(session, _bootstrapSession)) {
      return await active ? null : bootstrapRefused;
    }
    if (!identical(session, _bootstrapSession)) {
      _bootstrapRefusals = 0;
      _bootstrapRetryAt = null;
    }
    final retryAt = _bootstrapRetryAt;
    if (retryAt != null && _bootstrapRetrySchedule.now().isBefore(retryAt)) {
      // All cloud readers, including realtime admission, share this window.
      // A false answer is ambiguous: never turn it into an upgrade/plan gate.
      AppLogger.instance.event(
        LogEvents.syncAuthSessionBlocked,
        fields: {
          'reason': LogValue.token('bootstrap_retry_backoff'),
          'errorCode': LogValue.token(AppErrorCode.syncCloudBootstrapRefused),
        },
      );
      return bootstrapRetryBackoff;
    }
    _bootstrapSession = session;
    final probe = _bootstrapCiphertextSession();
    _bootstrapInFlight = probe;
    try {
      final accepted = await probe;
      if (identical(_bootstrapInFlight, probe) &&
          identical(session, _supabase.auth.currentSession)) {
        if (accepted) {
          _bootstrapRefusals = 0;
          _bootstrapRetryAt = null;
        } else {
          _bootstrapRefusals = (_bootstrapRefusals + 1).clamp(
            1,
            SyncRetrySchedule.tierCount,
          );
          _bootstrapRetryAt = _bootstrapRetrySchedule.now().add(
            _bootstrapRetrySchedule.delayForAttempt(_bootstrapRefusals - 1),
          );
        }
      }
      return accepted ? null : bootstrapRefused;
    } finally {
      if (identical(_bootstrapInFlight, probe)) _bootstrapInFlight = null;
    }
  }

  Future<bool> _bootstrapCiphertextSession() async {
    // Every protected sync read waits for this coordinator, so preserve the
    // prior ten-second ceiling when the injected policy is looser.
    final budget = _policyBudget(_timeouts.write, _coordinationCeiling);
    try {
      return await _boundedAuthWrite(
        () => !_hasReplacementOperation()
            ? _supabase.rpc<bool>('bootstrap_sync_ciphertext_session_v3')
            : _bootstrapAdmittingBusyOwner(budget),
        operationName: 'bootstrap_ciphertext_session',
        within: budget,
      );
    } on SocketException {
      // The bounded operation already logs the transport failure.
      throw const SyncReasonException(SyncStatusReason.networkErrorWillRetry);
    } on ClientException {
      throw const SyncReasonException(SyncStatusReason.networkErrorWillRetry);
    }
  }

  /// Owner admission never waits server-side. A 55P03 means another
  /// transaction of this account (another device's sync or reader) holds it
  /// and nothing was applied, so sign-in retries briefly with jitter inside
  /// the same ceiling instead of refusing the profile. Background readers keep
  /// their scheduler back-off and are not retried here.
  Future<bool> _bootstrapAdmittingBusyOwner(Duration budget) async {
    final clock = Stopwatch()..start();
    for (var attempt = 0; ; attempt++) {
      try {
        return await _supabase.rpc<bool>(
          'bootstrap_sync_ciphertext_session_v3',
        );
      } on PostgrestException catch (error) {
        if (error.code != '55P03' ||
            attempt + 1 >= SyncRetrySchedule.tierCount) {
          rethrow;
        }
        final delay = _ownerAdmissionRetrySchedule.delayForAttempt(attempt);
        // Keep the last attempt's answer inside the bounded ceiling.
        if (clock.elapsed + delay * 2 > budget) rethrow;
        AppLogger.instance.event(
          LogEvents.syncAuthenticationDegraded,
          fields: {
            'stage': LogValue.token('bootstrap_owner_admission'),
            'reason': LogValue.token('remote_database_busy'),
            'errorCode': LogValue.errorCode(AppErrorCode.remoteDatabaseBusy),
            'providerCode': LogValue.token('55P03'),
            'attempt': LogValue.count(attempt + 1),
            'delayMs': LogValue.elapsed(delay),
            'elapsedMs': LogValue.elapsed(clock.elapsed),
          },
        );
        await _waitForOwnerAdmissionRetry(delay);
        _requireReplacementCurrent();
      }
    }
  }

  /// Acquires or resumes this session's account-scoped ciphertext migration.
  Future<SyncCiphertextMigrationDisposition>
  beginArgon2idSyncCiphertextMigration() async {
    if (currentUser == null) {
      return SyncCiphertextMigrationDisposition.denied;
    }
    _ownershipGuard.requireOwnedAuthenticatedPartition();
    try {
      final result = await _boundedAuthWrite(
        () => _supabase.rpc('begin_argon2id_sync_ciphertext_migration_v3'),
        operationName: 'begin_argon2id_ciphertext_migration',
        // Lease coordination precedes the migration UI; retain its existing
        // ten-second responsiveness ceiling.
        within: _policyBudget(_timeouts.write, _coordinationCeiling),
      );
      final status = result is Map ? result['status'] as String? : null;
      return switch (status) {
        'disabled' => SyncCiphertextMigrationDisposition.disabled,
        'quiescing' => SyncCiphertextMigrationDisposition.quiescing,
        'ready' => SyncCiphertextMigrationDisposition.ready,
        'migrate' => SyncCiphertextMigrationDisposition.migrate,
        'wait' => SyncCiphertextMigrationDisposition.wait,
        _ => SyncCiphertextMigrationDisposition.denied,
      };
    } on BoundedRemoteTimeout {
      rethrow;
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.syncCiphertextMigrationDegraded,
        fields: {
          'migration': LogValue.token('argon2id'),
          'stage': LogValue.token('coordinator'),
        },
        error: error,
      );
      return SyncCiphertextMigrationDisposition.denied;
    }
  }

  /// Acquires or resumes the independent account-scoped AAD/v3 migration.
  Future<SyncCiphertextMigrationDisposition>
  beginAadSyncCiphertextMigration() async {
    if (currentUser == null) {
      return SyncCiphertextMigrationDisposition.denied;
    }
    _ownershipGuard.requireOwnedAuthenticatedPartition();
    try {
      final result = await _boundedAuthWrite(
        () => _supabase.rpc('begin_aad_sync_ciphertext_migration'),
        operationName: 'begin_aad_ciphertext_migration',
        // Keep the same bounded coordinator wait as the Argon2id transition.
        within: _policyBudget(_timeouts.write, _coordinationCeiling),
      );
      final status = result is Map ? result['status'] as String? : null;
      return switch (status) {
        'disabled' => SyncCiphertextMigrationDisposition.disabled,
        'quiescing' => SyncCiphertextMigrationDisposition.quiescing,
        'ready' => SyncCiphertextMigrationDisposition.ready,
        'migrate' => SyncCiphertextMigrationDisposition.migrate,
        'wait' => SyncCiphertextMigrationDisposition.wait,
        _ => SyncCiphertextMigrationDisposition.denied,
      };
    } on BoundedRemoteTimeout {
      rethrow;
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.syncCiphertextMigrationDegraded,
        fields: {
          'migration': LogValue.token('aad'),
          'stage': LogValue.token('coordinator'),
        },
        error: error,
      );
      return SyncCiphertextMigrationDisposition.denied;
    }
  }

  /// Atomically replaces profile ciphertext and advances the server epoch.
  Future<void> completeArgon2idSyncCiphertextMigration({
    required String verifierCiphertext,
    required String verifierNonce,
    required Map<String, dynamic> profileCiphertexts,
    required String profileUpdatedAt,
    required int legacyBlobCount,
  }) async {
    if (currentUser == null) throw StateError('Not authenticated');
    _ownershipGuard.requireOwnedAuthenticatedPartition();
    final result = await _boundedAuthWrite(
      () => _supabase.rpc(
        'complete_argon2id_sync_ciphertext_migration',
        params: {
          'p_verifier_ciphertext': verifierCiphertext,
          'p_verifier_nonce': verifierNonce,
          'p_profile_updated_at': profileUpdatedAt,
          'p_encrypted_api_keys': profileCiphertexts['encrypted_api_keys'],
          'p_api_keys_nonce': profileCiphertexts['api_keys_nonce'],
          'p_encrypted_model_settings':
              profileCiphertexts['encrypted_model_settings'],
          'p_model_settings_nonce': profileCiphertexts['model_settings_nonce'],
          'p_encrypted_web_search_settings':
              profileCiphertexts['encrypted_web_search_settings'],
          'p_web_search_settings_nonce':
              profileCiphertexts['web_search_settings_nonce'],
          'p_encrypted_title_gen_settings':
              profileCiphertexts['encrypted_title_gen_settings'],
          'p_title_gen_settings_nonce':
              profileCiphertexts['title_gen_settings_nonce'],
          'p_encrypted_system_prompts':
              profileCiphertexts['encrypted_system_prompts'],
          'p_system_prompts_nonce': profileCiphertexts['system_prompts_nonce'],
          'p_encrypted_chat_retention_settings':
              profileCiphertexts['encrypted_chat_retention_settings'],
          'p_chat_retention_settings_nonce':
              profileCiphertexts['chat_retention_settings_nonce'],
          'p_legacy_blob_count': legacyBlobCount,
        },
      ),
      operationName: 'complete_argon2id_ciphertext_migration',
      // This atomic rewrite is intentionally longer than an ordinary write,
      // but must retain its former one-minute upper bound.
      within: _policyBudget(_timeouts.cycle, _migrationCommitCeiling),
    );
    if (result != true) {
      throw StateError('Ciphertext migration commit was not acknowledged');
    }
  }

  /// Atomically replaces every profile ciphertext and commits epoch 3.
  Future<void> completeAadSyncCiphertextMigration({
    required String verifierCiphertext,
    required String verifierNonce,
    required Map<String, dynamic> profileCiphertexts,
    required String profileUpdatedAt,
    required int legacyBlobCount,
  }) async {
    if (currentUser == null) throw StateError('Not authenticated');
    _ownershipGuard.requireOwnedAuthenticatedPartition();
    final result = await _boundedAuthWrite(
      () => _supabase.rpc(
        'complete_aad_sync_ciphertext_migration',
        params: {
          'p_verifier_ciphertext': verifierCiphertext,
          'p_verifier_nonce': verifierNonce,
          'p_profile_updated_at': profileUpdatedAt,
          'p_encrypted_api_keys': profileCiphertexts['encrypted_api_keys'],
          'p_api_keys_nonce': profileCiphertexts['api_keys_nonce'],
          'p_encrypted_model_settings':
              profileCiphertexts['encrypted_model_settings'],
          'p_model_settings_nonce': profileCiphertexts['model_settings_nonce'],
          'p_encrypted_web_search_settings':
              profileCiphertexts['encrypted_web_search_settings'],
          'p_web_search_settings_nonce':
              profileCiphertexts['web_search_settings_nonce'],
          'p_encrypted_title_gen_settings':
              profileCiphertexts['encrypted_title_gen_settings'],
          'p_title_gen_settings_nonce':
              profileCiphertexts['title_gen_settings_nonce'],
          'p_encrypted_system_prompts':
              profileCiphertexts['encrypted_system_prompts'],
          'p_system_prompts_nonce': profileCiphertexts['system_prompts_nonce'],
          'p_encrypted_chat_retention_settings':
              profileCiphertexts['encrypted_chat_retention_settings'],
          'p_chat_retention_settings_nonce':
              profileCiphertexts['chat_retention_settings_nonce'],
          'p_legacy_blob_count': legacyBlobCount,
        },
      ),
      operationName: 'complete_aad_ciphertext_migration',
      // Match the Argon2id atomic commit's one-minute maximum.
      within: _policyBudget(_timeouts.cycle, _migrationCommitCeiling),
    );
    if (result != true) {
      throw StateError('AAD ciphertext migration commit was not acknowledged');
    }
  }
}
