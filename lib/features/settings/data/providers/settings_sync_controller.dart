// SPDX-License-Identifier: MIT
import '../../../../services/anon_auth/anon_credential_service.dart';
import 'settings_service_providers.dart' as settings;
import '../../presentation/providers/api_key_provider.dart';
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';
import '../../../../core/async/bounded.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/supabase_providers.dart';
import '../../../../core/database/cascade_delete.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/failure_diagnosis.dart'
    show failureIsTimedOut;
import '../../../../services/logging/failure_diagnostics.dart';
import '../../../../core/database/database.dart';
import '../../../../core/local_data/departed_account_erasure.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../services/sync/sync_generation_reconciliation.dart';
import '../../../tasks/data/tasks_providers.dart';
import 'package:drift/drift.dart';
import '../../../../core/database/database_provider.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/storage/secure_storage_provider.dart';
import '../../../../services/storage/secure_storage_service.dart'
    show serializePendingAnonymousSetupMutation;
import '../../../../services/sync/sync_unlock_state.dart'
    show syncUnlockEnablementProvider;
import '../../../../services/sync/api_key_sync_service.dart';
import '../../../../services/sync/attachment_sync_service.dart';
import '../../../../services/sync/sync_auth_service.dart';
import '../../../../core/errors/sync_auth_context_changed.dart';
import 'settings_sync_models.dart';
import '../../../../services/sync/sync_encryption_service.dart';
import '../../../../services/sync/sync_providers.dart' hide SettingsSyncResult;
import '../../../../services/sync/sync_identity_guard.dart';
import '../../../../services/sync/sync_service.dart';
import '../../../../services/sync/sync_scheduler.dart'
    show readDeviceSyncConsent;
import '../../../models/data/repositories/model_repository.dart';

export '../../../../services/sync/api_key_sync_service.dart'
    show
        ApiKeySyncConflict,
        ApiKeyConflictChoice,
        ApiKeyPushResult,
        apiKeySyncConflictProvider;
export '../../../../services/sync/sync_unlock_state.dart'
    show
        SyncUnlockReason,
        SyncUnlockEnablement,
        syncUnlockEnablementProvider,
        syncUnlockStateProvider,
        syncCloudAccountStateProvider;
export '../../../../services/sync/sync_auth_service.dart'
    show SyncAuthState, SyncCloudAccountState, SyncAccountOperationAuthority;
export '../../../../core/errors/sync_auth_context_changed.dart';
export 'settings_sync_models.dart';
export '../../../../services/sync/sync_conflict_handler.dart'
    show SyncConflictChangedException, SyncConflictRevisionGuard;
export '../../../../services/sync/sync_service.dart'
    show SyncState, SyncStatus, SyncStatusReason;

part 'settings_anonymous_setup.dart';

final settingsSyncControllerProvider = Provider<SettingsSyncController>((ref) {
  return SettingsSyncController(ref);
});

/// Reusable configured-passphrase unlock orchestration.
final syncUnlockControllerProvider = Provider(
  (ref) => _unlockFor(ref, ref.watch(settingsSyncControllerProvider)),
);

SyncUnlockController _unlockFor(Ref ref, SettingsSyncController settings) =>
    SyncUnlockController(
      settings,
      startBackgroundSync: () => _startUnlockBackgroundSync(ref, settings),
    );

void _startUnlockBackgroundSync(Ref ref, SettingsSyncController settings) {
  if (ref.read(globalSyncLockProvider)) return;
  final lock = ref.read(globalSyncLockProvider.notifier);
  lock.state = true;

  Future<void> run() async {
    try {
      await settings.sync();
      ref.invalidate(pendingSyncCountProvider);
      ref.invalidate(syncQueueStatsProvider);
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.settingsBackgroundSyncFailed,
        error: error,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    } finally {
      lock.state = false;
    }
  }

  unawaited(run());
}

enum SyncUnlockAttemptStatus {
  verified,
  unlocked,
  wrongPassphrase,
  lockedOut,
  encryptionNotConfigured,
  generationReconciliationRequired,
}

final class SyncUnlockAttemptResult {
  const SyncUnlockAttemptResult({
    required this.status,
    this.remainingAttempts,
    this.salt,
    this.generationReauthentication,
  });

  final SyncUnlockAttemptStatus status;
  final int? remainingAttempts;
  final Uint8List? salt;
  final SettingsGenerationReauthentication? generationReauthentication;

  bool get isVerified =>
      status == SyncUnlockAttemptStatus.verified ||
      status == SyncUnlockAttemptStatus.generationReconciliationRequired;
}

/// Derives, verifies, and activates sync without depending on a settings UI.
final class SyncUnlockController {
  SyncUnlockController(
    this._settings, {
    required void Function() startBackgroundSync,
  }) : _startBackgroundSync = startBackgroundSync;

  final SettingsSyncController _settings;
  final void Function() _startBackgroundSync;

  /// Verifies one passphrase attempt and accounts for a rejection.
  ///
  /// Generation-sensitive reads capture the full replacement identity so
  /// adoption can recheck it after the user chooses which copy wins.
  Future<SyncUnlockAttemptResult> verifyPassphrase(
    String passphrase, {
    bool isGenerationReauthentication = false,
  }) async {
    if (await _settings.isLockedOut()) {
      return const SyncUnlockAttemptResult(
        status: SyncUnlockAttemptStatus.lockedOut,
        remainingAttempts: 0,
      );
    }

    final generationReauthentication = isGenerationReauthentication
        ? await _settings.readGenerationReauthenticationIdentity()
        : null;
    final salt =
        generationReauthentication?.salt ?? await _settings.getStoredSalt();
    if (salt == null) {
      return const SyncUnlockAttemptResult(
        status: SyncUnlockAttemptStatus.encryptionNotConfigured,
      );
    }

    // The candidate stays in memory until the verifier accepts it, so a wrong
    // passphrase followed by a kill leaves no unverified key to restore.
    await _settings.stageEncryptionCandidate(passphrase, salt);
    if (!await _settings.verifyPassphrase()) {
      await _settings.clearEncryptionKey();
      final attempts = await _settings.incrementFailedDecryptionAttempts();
      final remaining = _settings.maxDecryptionAttempts - attempts;
      return SyncUnlockAttemptResult(
        status: remaining <= 0
            ? SyncUnlockAttemptStatus.lockedOut
            : SyncUnlockAttemptStatus.wrongPassphrase,
        remainingAttempts: remaining.clamp(0, _settings.maxDecryptionAttempts),
      );
    }
    await _settings.persistVerifiedEncryptionKeys();

    return SyncUnlockAttemptResult(
      status: generationReauthentication == null
          ? SyncUnlockAttemptStatus.verified
          : SyncUnlockAttemptStatus.generationReconciliationRequired,
      salt: salt,
      generationReauthentication: generationReauthentication,
    );
  }

  /// Publishes a verified key as ready and starts normal sync services.
  Future<void> completeVerifiedUnlock({
    bool startBackgroundSync = true,
    bool resetFailedAttempts = true,
    bool consentAlreadyGranted = false,
    SyncAccountOperationAuthority? authority,
  }) async {
    authority?.requireCurrent();
    if (resetFailedAttempts) await _settings.resetFailedDecryptionAttempts();
    authority?.requireCurrent();
    if (!consentAlreadyGranted) await _settings.setSyncEnabled(true);
    authority?.requireCurrent();
    _settings.markReady();
    await _settings.pullApiKeysAndInvalidate();
    authority?.requireCurrent();
    await _settings.subscribeToRealtimeUpdates();
    authority?.requireCurrent();
    if (startBackgroundSync) _startBackgroundSync();
  }

  /// Return a verified rotated generation for reconciliation without adopting it.
  Future<SyncUnlockAttemptResult> unlockAndStartSync(String passphrase) async {
    final accountState = await _settings.getCloudAccountState();
    if (accountState != SyncCloudAccountState.current &&
        accountState != SyncCloudAccountState.reauthenticationRequired) {
      return const SyncUnlockAttemptResult(
        status: SyncUnlockAttemptStatus.encryptionNotConfigured,
      );
    }
    final result = await verifyPassphrase(
      passphrase,
      isGenerationReauthentication:
          accountState == SyncCloudAccountState.reauthenticationRequired,
    );
    if (result.status != SyncUnlockAttemptStatus.verified) return result;
    await completeVerifiedUnlock();
    return SyncUnlockAttemptResult(
      status: SyncUnlockAttemptStatus.unlocked,
      salt: result.salt,
    );
  }
}

enum PendingEncryptionIdentityServerState {
  restartable,
  different,
  unavailable,
}

enum MalformedPendingIdentityRecoveryResult {
  restarted,
  serverIdentityDifferent,
  serverUnavailable,
  stateChanged,
}

/// A recovery outcome with the liveness of the binding it ran under.
///
/// [isCurrent] can only be true for a restarted recovery, and only while the
/// account and local partition that were recovered are still the active ones.
typedef MalformedPendingIdentityRecovery = ({
  MalformedPendingIdentityRecoveryResult result,
  bool Function() isCurrent,
});

typedef PendingEncryptionIdentityServerStateReader =
    Future<PendingEncryptionIdentityServerState> Function(String userId);

final pendingEncryptionIdentityServerStateReaderProvider =
    Provider<PendingEncryptionIdentityServerStateReader>((ref) {
      return (userId) async {
        try {
          final supabase = backendClient();
          final profile = await supabase
              .from('user_sync_profiles')
              .select(
                'encryption_salt, is_deleted, '
                'verifier_ciphertext, verifier_nonce',
              )
              .eq('id', userId)
              .maybeSingle();
          if (profile != null) {
            final hasIdentity =
                profile['encryption_salt'] != null ||
                profile['verifier_ciphertext'] != null ||
                profile['verifier_nonce'] != null;
            final isDeleted = profile['is_deleted'] == true;
            return !hasIdentity && !isDeleted
                ? PendingEncryptionIdentityServerState.restartable
                : PendingEncryptionIdentityServerState.different;
          }

          final resetPending = await supabase.rpc<bool>(
            'is_own_sync_encryption_reset_pending',
          );
          return resetPending
              ? PendingEncryptionIdentityServerState.different
              : PendingEncryptionIdentityServerState.restartable;
        } catch (error) {
          AppLogger.instance.event(
            LogEvents.settingsPendingIdentityServerCheckDegraded,
            error: error,
          );
          return PendingEncryptionIdentityServerState.unavailable;
        }
      };
    });

/// Whether the app offers a cloud wipe or passphrase reset; `false` while one
/// can strand sync partway through. Entry points then show paused copy, and
/// [SettingsSyncController.wipeAllRemoteData] refuses before anything runs.
/// Lift it only when the v2 wipe client ships and both lrjeu migrations are
/// verified applied in production.
final syncIdentityResetOfferedProvider = Provider<bool>((ref) => false);

/// The server's `public.can_user_sync` answer, the gate initialize applies:
/// `true`, `false`, or `null` for any other response; throws on failure.
final identityResetSyncEntitlementReaderProvider =
    Provider<Future<bool?> Function(String userId)>((ref) {
      return (userId) async {
        final answer = await ref
            .read(supabaseClientProvider)
            .rpc<dynamic>('can_user_sync', params: {'check_user_id': userId});
        return answer is bool ? answer : null;
      };
    });

/// Owns the captured engine across awaits and route disposal. Abandoning the
/// choice leaves ordinary sync fenced until a later reconciliation succeeds.
final class SettingsSyncReconciliation {
  SettingsSyncReconciliation(this._service, this._complete);
  final SyncService _service;
  final void Function() _complete;

  void complete() {
    _complete();
    _service.completeInitialSyncReconciliation();
  }
}

class SettingsSyncController {
  SettingsSyncController(this._ref);
  static const pendingIdentityMissingErrorCode =
      'PENDING_ENCRYPTION_IDENTITY_MISSING';
  static const pendingIdentityPassphraseMismatchErrorCode =
      'PENDING_ENCRYPTION_PASSPHRASE_MISMATCH';
  static const syncRequiresSubscriptionErrorCode =
      SyncAuthService.syncRequiresSubscriptionErrorCode;
  static const syncServerWriteDeniedErrorCode =
      SyncAuthService.syncServerWriteDeniedErrorCode;

  final Ref _ref;
  static int _anonymousSetupAttempt = 0;
  ({Future<bool> result, SyncAccountOperationAuthority authority})? _setup;

  /// A manual sync can join setup only for the session that started it.
  Future<bool>? get activeAnonymousSetup => switch (_setup) {
    final active? when active.authority.isCurrent() => active.result,
    _ => null,
  };

  Future<SettingsSyncReconciliation> beginInitialSyncReconciliation() async {
    final guard = _ref.read(syncIdentityGuardProvider);
    guard.requireOwnedAuthenticatedPartition();
    final gate = _ref.read(syncReconciliationPendingProvider.notifier);
    final service = _ref.read(syncServiceProvider);
    gate.setPending(true);
    await service.beginInitialSyncReconciliation();
    return SettingsSyncReconciliation(service, () {
      guard.requireOwnedAuthenticatedPartition();
      gate.setPending(false);
    });
  }

  int get maxDecryptionAttempts => SyncAuthService.maxDecryptionAttempts;

  Future<SettingsSyncAuthResult> signInWithGoogle() async {
    return SettingsSyncAuthResult.fromService(
      await _ref.read(syncAuthProvider).signInWithGoogle(),
    );
  }

  Future<SettingsSyncAuthResult> signInWithApple() async {
    return SettingsSyncAuthResult.fromService(
      await _ref.read(syncAuthProvider).signInWithApple(),
    );
  }

  Future<SettingsSyncAuthResult> deleteAccount() async {
    return SettingsSyncAuthResult.fromService(
      await _ref.read(syncAuthProvider).deleteAccount(),
    );
  }

  Future<void> signOut() => _ref.read(syncAuthProvider).signOut();

  SyncAccountOperationAuthority captureAccountOperationAuthority() =>
      _ref.read(syncAuthProvider).captureAccountOperationAuthority();

  Future<void> signOutAllDevices({SyncAccountOperationAuthority? authority}) =>
      _ref.read(syncAuthProvider).signOutAllDevices(authority: authority);

  Future<bool> tryRestoreEncryptionKeyAndPullApiKeys() async {
    final encryption = _ref.read(syncEncryptionProvider.notifier);
    if (encryption.isInitialized) return false;

    final restoreOutcome = await encryption.tryRestoreKey();
    AppLogger.instance.event(
      LogEvents.settingsEncryptionKeyRestoreObserved,
      fields: {'restored': LogValue.flag(restoreOutcome.hasUsableKey)},
    );
    if (!restoreOutcome.hasUsableKey) return false;

    return pullApiKeysAndInvalidate();
  }

  Future<bool> isSyncEnabled() => _ref.read(syncAuthProvider).isSyncEnabled();

  Future<Uint8List?> getStoredSalt() =>
      _ref.read(syncAuthProvider).getStoredSalt();

  Future<SettingsGenerationReauthentication>
  readGenerationReauthenticationIdentity() async {
    final identity = await _ref
        .read(syncAuthProvider)
        .readGenerationReauthenticationIdentity();
    return SettingsGenerationReauthentication(
      salt: identity.salt,
      fromGeneration: identity.fromGeneration,
      toGeneration: identity.toGeneration,
    );
  }

  Future<bool> hasPendingEncryptionIdentity() async {
    return await _ref.read(syncAuthProvider).getPendingEncryptionIdentity() !=
        null;
  }

  Future<void> stagePendingAnonymousEncryptionSetup({
    required String email,
    required String password,
    required Uint8List salt,
    required bool syncChosen,
  }) async {
    final normalizedEmail = email.trim().toLowerCase();
    if (!_AnonymousSetup.valid(normalizedEmail, password, salt)) {
      throw ArgumentError('Invalid anonymous encryption setup credentials');
    }
    final storage = _ref.read(secureStorageProvider);
    final revision = const Uuid().v4();
    final authority = _ref
        .read(syncAuthProvider)
        .captureAnonymousSetupAuthority();
    try {
      await serializePendingAnonymousSetupMutation(() {
        authority.requireCurrent();
        return withSyncStorageWriteVeto(
          storage,
          authority.requireCurrent,
          () => storage.writePendingAnonymousAccountSetup(
            jsonEncode({
              'version': 1,
              'revision': revision,
              'syncChosen': syncChosen,
              'email': normalizedEmail,
              'password': password,
              'salt': base64Encode(salt),
            }),
          ),
        );
      });
    } finally {
      await authority.close();
    }
  }

  Future<void> clearPendingAnonymousEncryptionSetup() {
    final storage = _ref.read(secureStorageProvider);
    return serializePendingAnonymousSetupMutation(
      storage.deletePendingAnonymousAccountSetup,
    );
  }

  /// Resume a staged setup only after the Guest workspace choice settles.
  Future<bool> resumePendingAnonymousEncryptionSetup() async {
    final active = activeAnonymousSetup;
    if (active != null) return active;
    final auth = _ref.read(syncAuthProvider);
    if (!auth.isAuthenticated) return false;
    if (_ref.read(localDataSyncConfirmationProvider).isRequired) return false;
    final authority = auth.captureAccountOperationAuthority();
    final resume = _runAnonymousSetup(auth, authority);
    _setup = (result: resume, authority: authority);
    try {
      return await resume;
    } finally {
      if (identical(_setup?.result, resume)) _setup = null;
      await authority.close();
    }
  }

  Future<bool> _runAnonymousSetup(
    SyncAuthService auth,
    SyncAccountOperationAuthority authority,
  ) async {
    final watch = Stopwatch()..start();
    final operationId = 'anonymous_setup_${++_anonymousSetupAttempt}';
    AppLogger.instance.event(
      LogEvents.settingsPendingAnonymousSetupStarted,
      fields: {'operationId': LogValue.token(operationId)},
    );
    try {
      final operation = await auth.captureEncryptionIdentityOperation();
      final bool resumed;
      try {
        authority.requireCurrent();
        resumed = await _resumePendingAnonymousEncryptionSetup(
          auth,
          operation,
          authority,
        );
      } finally {
        await operation.close();
      }
      AppLogger.instance.event(
        LogEvents.settingsPendingAnonymousSetupOk,
        fields: {
          'operationId': LogValue.token(operationId),
          'state': LogValue.token(resumed ? 'resumed' : 'not_applicable'),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      return resumed;
    } catch (error, stackTrace) {
      final diagnosis = FailureDiagnostic.cloudAccount(error);
      final failure = FailureDiagnostic(
        reason: 'anonymous_setup_resume',
        errorCode:
            diagnosis.errorCode == AppErrorCode.syncCloudReadOutcomeUnknown
            ? diagnosis.errorCode
            : error is LoggableError
            ? error.errorCode
            : AppErrorCode.pendingIdentityActionResumeFailed,
        cause: error,
        outcome: diagnosis.outcome,
      );
      AppLogger.instance.event(
        diagnosis.errorCode == AppErrorCode.syncCloudReadOutcomeUnknown
            ? LogEvents.settingsPendingAnonymousSetupTimedOut
            : LogEvents.settingsPendingAnonymousSetupFailed,
        fields: {
          ...failure.fields,
          if (error is SyncEncryptionIdentityDenied) ...error.fields,
          if (error is! SyncEncryptionIdentityDenied)
            'denialReason': LogValue.token('unknown'),
          'operationId': LogValue.token(operationId),
          'state': LogValue.token('resume_failed'),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      Error.throwWithStackTrace(failure, stackTrace);
    }
  }

  Future<bool> _resumePendingAnonymousEncryptionSetup(
    SyncAuthService auth,
    SyncEncryptionIdentityOperation operation,
    SyncAccountOperationAuthority authority,
  ) async {
    final storage = _ref.read(secureStorageProvider);
    final raw = await storage.readPendingAnonymousAccountSetup();
    operation.requireCurrent();
    if (raw == null) return false;
    Future<void> retireAnonymousJournal() =>
        serializePendingAnonymousSetupMutation(() async {
          operation.requireCurrent();
          if (await storage.readPendingAnonymousAccountSetup() != raw) {
            throw const SyncAuthContextChanged();
          }
          operation.requireCurrent();
          await withSyncStorageDeleteVeto(
            storage,
            operation.requireCurrent,
            storage.deletePendingAnonymousAccountSetup,
          );
        });

    late final _AnonymousSetup setup;
    try {
      setup = _AnonymousSetup.parse(raw);
    } catch (error, stackTrace) {
      await retireAnonymousJournal();
      // Resume reports malformed journals once without exporting their content.
      Error.throwWithStackTrace(error, stackTrace);
    }

    operation.requireCurrent();
    if (!setup.matches(auth)) return false;
    // Background transfers admit an unset flag. Close them before the key
    // becomes usable, including for setups staged before the choice existed.
    if (!setup.syncChosen && await auth.readSyncEnabledRaw() == null) {
      authority.requireCurrent();
      operation.requireCurrent();
      await setSyncEnabled(false);
    }
    operation.requireCurrent();
    final password = setup.password;
    final salt = setup.salt;
    final existingSalt = await auth.getStoredSalt();
    operation.requireCurrent();
    if (existingSalt != null && !listEquals(existingSalt, salt)) {
      await retireAnonymousJournal();
      throw StateError(
        'Pending anonymous setup does not match the account identity',
      );
    }

    final pending = await auth.getPendingEncryptionIdentity(
      operation: operation,
    );
    operation.requireCurrent();
    final String? error;
    if (pending != null) {
      error = await _resumePendingEncryptionIdentity(
        auth,
        operation,
        password,
        peerSalt: existingSalt,
      );
    } else if (existingSalt != null) {
      final encryption = _ref.read(syncEncryptionProvider.notifier);
      // After a crash, verify the key even when the committed salt matches.
      await operation.guardKeyMaterial(
        () => encryption.initializeWithPassphrase(
          password,
          salt,
          checkWrite: operation.checkKeyWrite,
        ),
      );
      operation.requireCurrent();
      final verified = await verifyPassphrase();
      operation.requireCurrent();
      if (!verified) {
        await operation.guardKeyMaterial(
          () => encryption.clearKey(checkWrite: operation.checkKeyWrite),
        );
        throw StateError('Pending anonymous setup verification failed');
      }
      await refreshEncryptionWriteGate(operation: operation);
      error = null;
    } else {
      error = await _initializeAndStoreEncryptionIdentity(
        operation,
        password,
        salt: salt,
        preserveDenial: true,
      );
    }
    if (error != null) throw StateError(error);
    operation.requireCurrent();
    _ref.invalidate(hasPendingSyncEncryptionIdentityProvider);
    _ref.invalidate(hasSyncSaltProvider);
    _ref.invalidate(isSyncEncryptionReadyProvider);
    final consent = await auth.readSyncEnabledRaw();
    operation.requireCurrent();
    if (consent == 'true' || (consent == null && setup.syncChosen)) {
      await _unlockFor(_ref, this).completeVerifiedUnlock(
        authority: authority,
        resetFailedAttempts: false,
        consentAlreadyGranted: consent == 'true',
      );
    }
    // A restart before the device preference is durable must still find this setup.
    await retireAnonymousJournal();
    operation.requireCurrent();
    return true;
  }

  Future<MalformedPendingIdentityRecovery>
  discardMalformedPendingEncryptionIdentity() async {
    bool Function()? restartedBinding;
    final result = await _discardMalformedPendingEncryptionIdentity(
      (isCurrent) => restartedBinding = isCurrent,
    );
    final restarted =
        result == MalformedPendingIdentityRecoveryResult.restarted;
    return (
      result: result,
      isCurrent: (restarted ? restartedBinding : null) ?? () => false,
    );
  }

  Future<MalformedPendingIdentityRecoveryResult>
  _discardMalformedPendingEncryptionIdentity(
    void Function(bool Function() isCurrent) onRestarted,
  ) async {
    const stateChanged = MalformedPendingIdentityRecoveryResult.stateChanged;
    bool? discardCompleted;
    bool Function()? bound;
    SyncAccountOperationAuthority? authority;
    try {
      String owner() => _ref
          .read(syncIdentityGuardProvider)
          .requireOwnedAuthenticatedPartition();
      final account = owner();
      final auth = _ref.read(syncAuthProvider);
      final session = authority = auth.captureAccountOperationAuthority();
      final binding = captureSettingsSyncPartition(_ref, account);
      bound = binding.isCurrent;
      bool current() =>
          binding.isCurrent() && owner() == account && session.isCurrent();
      final discard = await captureMalformedIdentity(auth)(
        binding.storage,
        _ref.read(syncEncryptionProvider.notifier),
        isCurrent: current,
        onMutation: () => discardCompleted = false,
      );
      if (discard == null || !current()) return stateChanged;
      final serverState = await _ref.read(
        pendingEncryptionIdentityServerStateReaderProvider,
      )(account);
      if (serverState != PendingEncryptionIdentityServerState.restartable) {
        return serverState == PendingEncryptionIdentityServerState.different
            ? MalformedPendingIdentityRecoveryResult.serverIdentityDifferent
            : MalformedPendingIdentityRecoveryResult.serverUnavailable;
      }
      if (!await discard()) return stateChanged;
      if (!current()) throw const SyncStorageDeleteRefused();
      discardCompleted = true;
      AppLogger.instance.event(
        LogEvents.settingsPendingIdentityRecoveryOk,
        fields: {'state': LogValue.token('discarded_restartable')},
      );
      // The account authority closes below. The prompt that follows rechecks
      // the partition and its owner instead of holding it across user input.
      onRestarted(() {
        try {
          return binding.isCurrent() && owner() == account;
        } catch (error, stackTrace) {
          AppLogger.instance.event(
            LogEvents.settingsPendingIdentityRecoveryFailed,
            fields: failureReasonFields(
              error,
              fallbackCode: AppErrorCode.secureStorageFailureUnclassified,
            ),
            error: error.runtimeType,
            stackTrace: stackTrace,
          );
          return false;
        }
      });
      return MalformedPendingIdentityRecoveryResult.restarted;
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.settingsPendingIdentityRecoveryFailed,
        fields: failureReasonFields(
          error,
          fallbackCode: AppErrorCode.secureStorageFailureUnclassified,
        ),
        error: error.runtimeType,
        stackTrace: stackTrace,
      );
      return discardCompleted == null &&
              (error is SyncOwnershipException ||
                  error is LocalDataWorkAdmissionException ||
                  error is SyncStorageDeleteRefused)
          ? stateChanged
          : MalformedPendingIdentityRecoveryResult.serverUnavailable;
    } finally {
      refreshSettingsDiscardState(_ref, discardCompleted, bound);
      await authority?.close();
    }
  }

  Future<String?> resumePendingEncryptionIdentity(
    String passphrase, {
    bool preserveDenial = false,
  }) async {
    final auth = _ref.read(syncAuthProvider);
    if (!auth.isAuthenticated) return pendingIdentityMissingErrorCode;
    final operation = await auth.captureEncryptionIdentityOperation();
    try {
      return await _resumePendingEncryptionIdentity(
        auth,
        operation,
        passphrase,
      );
    } on SyncEncryptionIdentityDenied catch (denial) {
      if (preserveDenial) rethrow;
      return _identityDenialFeedback(denial);
    } finally {
      await operation.close();
      if (_ref.mounted) {
        _ref.invalidate(hasPendingSyncEncryptionIdentityProvider);
      }
    }
  }

  Future<String?> _resumePendingEncryptionIdentity(
    SyncAuthService auth,
    SyncEncryptionIdentityOperation operation,
    String passphrase, {
    Uint8List? peerSalt,
  }) async {
    final pending = await auth.getPendingEncryptionIdentity(
      operation: operation,
    );
    operation.requireCurrent();
    if (pending == null) return pendingIdentityMissingErrorCode;

    final encryption = _ref.read(syncEncryptionProvider.notifier);
    await operation.guardKeyMaterial(
      () => encryption.initializeWithPassphrase(
        passphrase,
        pending.salt,
        checkWrite: operation.checkKeyWrite,
      ),
    );
    operation.requireCurrent();
    final context = _verifierContext(operation.owner);
    final valid = await encryption.tryDecryptVerifier(
      EncryptedSyncData(
        encryptedContent: pending.verifierCiphertext,
        nonce: pending.verifierNonce,
      ),
      context: context,
    );
    operation.requireCurrent();
    if (!valid) {
      await operation.guardKeyMaterial(
        () => encryption.clearKey(checkWrite: operation.checkKeyWrite),
      );
      return pendingIdentityPassphraseMismatchErrorCode;
    }
    if (listEquals(peerSalt, pending.salt)) {
      operation.allowWordPeer(encryption, context);
    }
    return auth.retryPendingEncryptionIdentity(operation: operation);
  }

  /// Publishes the candidate key in memory without writing secure storage.
  Future<void> stageEncryptionCandidate(String passphrase, Uint8List salt) {
    return _ref
        .read(syncEncryptionProvider.notifier)
        .stageCandidateWithPassphrase(passphrase, salt);
  }

  /// Writes the staged key to secure storage after the verifier accepted it.
  Future<void> persistVerifiedEncryptionKeys() =>
      _ref.read(syncEncryptionProvider.notifier).persistVerifiedKeys();

  Future<void> clearEncryptionKey() =>
      _ref.read(syncEncryptionProvider.notifier).clearKey();

  Future<String?> initializeAndStoreEncryptionIdentity(
    String passphrase, {
    Uint8List? salt,
    bool preserveDenial = false,
  }) async {
    final operation = await _ref
        .read(syncAuthProvider)
        .captureEncryptionIdentityOperation();
    try {
      return await _initializeAndStoreEncryptionIdentity(
        operation,
        passphrase,
        salt: salt,
        preserveDenial: preserveDenial,
      );
    } finally {
      await operation.close();
    }
  }

  Future<String?> _initializeAndStoreEncryptionIdentity(
    SyncEncryptionIdentityOperation operation,
    String passphrase, {
    required Uint8List? salt,
    required bool preserveDenial,
  }) async {
    operation.requireCurrent();
    final auth = _ref.read(syncAuthProvider);
    if (operation.hasPendingJournal) {
      try {
        return await _resumePendingEncryptionIdentity(
          auth,
          operation,
          passphrase,
        );
      } on SyncEncryptionIdentityDenied catch (denial) {
        if (preserveDenial) rethrow;
        return _identityDenialFeedback(denial);
      }
    }
    final encryption = _ref.read(syncEncryptionProvider.notifier);
    final identitySalt = await operation.guardKeyMaterial<Uint8List>(() async {
      if (salt == null) {
        return encryption.initializeNewPassphrase(
          passphrase,
          checkWrite: operation.checkKeyWrite,
        );
      }
      await encryption.initializeWithPassphrase(
        passphrase,
        salt,
        checkWrite: operation.checkKeyWrite,
      );
      return salt;
    });
    operation.requireCurrent();
    await refreshEncryptionWriteGate(operation: operation);
    return _storeCurrentEncryptionIdentity(
      operation,
      identitySalt,
      preserveDenial: preserveDenial,
    );
  }

  Future<String?> storeCurrentEncryptionIdentity(
    Uint8List salt, {
    bool preserveDenial = false,
    SyncAccountOperationAuthority? resetAuthority,
  }) async {
    resetAuthority?.requireCurrent();
    final operation = await _ref
        .read(syncAuthProvider)
        .captureEncryptionIdentityOperation();
    try {
      resetAuthority?.requireCurrent();
      if (resetAuthority != null) {
        await refreshEncryptionWriteGate(operation: operation);
      }
      return await _storeCurrentEncryptionIdentity(
        operation,
        salt,
        preserveDenial: preserveDenial,
      );
    } finally {
      await operation.close();
    }
  }

  SyncCiphertextContext _verifierContext(String owner) => SyncCiphertextContext(
    ownerUserId: owner,
    recordType: 'user_sync_profiles.verifier_ciphertext',
    recordId: owner,
    revision: 0,
  );

  Future<String?> _storeCurrentEncryptionIdentity(
    SyncEncryptionIdentityOperation operation,
    Uint8List salt, {
    required bool preserveDenial,
  }) async {
    operation.requireCurrent();
    final verifier = await _ref
        .read(syncEncryptionProvider.notifier)
        .encryptVerifier(context: _verifierContext(operation.owner));
    operation.requireCurrent();
    return storeEncryptionIdentity(
      salt: salt,
      verifierCiphertext: verifier.encryptedContent,
      verifierNonce: verifier.nonce,
      preserveDenial: preserveDenial,
      operation: operation,
    );
  }

  String _identityDenialFeedback(SyncEncryptionIdentityDenied denial) {
    AppLogger.instance.event(
      LogEvents.syncEncryptionIdentityBlocked,
      fields: {
        ...denial.fields,
        'errorCode': LogValue.errorCode(denial.errorCode),
        'errorRuntimeType': LogValue.errorType(denial),
      },
    );
    return denial.feedbackCode;
  }

  Future<void> refreshEncryptionWriteGate({
    SyncEncryptionIdentityOperation? operation,
  }) async {
    operation?.requireCurrent();
    final enabled = await _ref
        .read(syncAuthProvider)
        .isArgon2idSyncWriteEnabled();
    operation?.requireCurrent();
    _ref
        .read(syncEncryptionProvider.notifier)
        .setArgon2idWritesEnabled(enabled);
  }

  Future<String?> storeEncryptionIdentity({
    required Uint8List salt,
    required String verifierCiphertext,
    required String verifierNonce,
    bool preserveDenial = false,
    SyncEncryptionIdentityOperation? operation,
  }) async {
    try {
      return await _ref
          .read(syncAuthProvider)
          .storeEncryptionIdentity(
            operation: operation,
            salt: salt,
            verifierCiphertext: verifierCiphertext,
            verifierNonce: verifierNonce,
          );
    } on SyncEncryptionIdentityDenied catch (denial) {
      if (preserveDenial) rethrow;
      return _identityDenialFeedback(denial);
    } finally {
      if (_ref.mounted) {
        _ref.invalidate(hasPendingSyncEncryptionIdentityProvider);
      }
    }
  }

  Future<void> setSyncEnabled(bool enabled) async {
    await _ref.read(syncAuthProvider).setSyncEnabled(enabled);
    _ref.invalidate(syncEnabledProvider);
    _ref.invalidate(syncUnlockEnablementProvider);
  }

  void markReady() => _ref.read(syncAuthProvider).markReady();

  String? get lastAuthError => _ref.read(syncAuthProvider).lastError;

  Future<bool> isLockedOut() => _ref.read(syncAuthProvider).isLockedOut();

  Future<int> getFailedDecryptionAttempts() =>
      _ref.read(syncAuthProvider).getFailedDecryptionAttempts();

  Future<int> incrementFailedDecryptionAttempts() =>
      _ref.read(syncAuthProvider).incrementFailedDecryptionAttempts();

  Future<void> resetFailedDecryptionAttempts() =>
      _ref.read(syncAuthProvider).resetFailedDecryptionAttempts();

  Future<SettingsCloudDataStats> getCloudDataStats() async {
    return SettingsCloudDataStats.fromService(
      await _ref.read(syncAuthProvider).getCloudDataStats(),
    );
  }

  Future<bool> isCloudAccountValid() =>
      _ref.read(syncAuthProvider).isCloudAccountValid();

  Future<SyncCloudAccountState> getCloudAccountState() =>
      _ref.read(syncAuthProvider).getCloudAccountState();

  Future<void> handleCloudAccountWiped() =>
      _ref.read(syncAuthProvider).handleCloudAccountWiped();

  Future<SettingsWipeRemoteResult> wipeAllRemoteData({
    bool forIdentityReset = false,
    SyncAccountOperationAuthority? resetAuthority,
  }) async {
    if (!_ref.read(syncIdentityResetOfferedProvider)) {
      const paused = SettingsWipeRefusal.identityResetPaused;
      AppLogger.instance.event(
        LogEvents.syncRemoteWipeBlocked,
        fields: {'reason': LogValue.token(paused.diagnosticToken)},
      );
      return const SettingsWipeRemoteResult.refused(paused);
    }
    final syncService = _ref.read(syncServiceProvider);
    final auth = _ref.read(syncAuthProvider);
    resetAuthority?.requireCurrent();
    final expectedOwner = auth.userId;
    // Initialize afterwards needs entitlement, or a free account is stranded.
    final refusal = forIdentityReset ? await _identityResetRefusal(auth) : null;
    if (refusal != null) return refusal;
    try {
      resetAuthority?.requireCurrent();
      if (!forIdentityReset) await auth.prepareForAuthDeparture();
      await syncService.beginLocalAccountReset();
      resetAuthority?.requireCurrent();
      final result = await auth.wipeAllRemoteData(
        forIdentityReset: forIdentityReset,
        expectedUserId: expectedOwner,
      );
      resetAuthority?.requireCurrent();
      if (!result.success || !forIdentityReset) {
        syncService.cancelLocalAccountReset();
      }
      return SettingsWipeRemoteResult.fromService(result);
    } catch (_) {
      syncService.cancelLocalAccountReset();
      rethrow;
    }
  }

  /// A refusal unless the still-current session's server answer is `true`.
  Future<SettingsWipeRemoteResult?> _identityResetRefusal(
    SyncAuthService auth,
  ) async {
    final userId = auth.currentUser?.id;
    if (userId == null) return null; // The wiper owns the signed-out refusal.
    const checkFailed = SettingsWipeRefusal.entitlementCheckFailed;
    final stopwatch = Stopwatch()..start();
    (SettingsWipeRefusal, String)? refusal;
    Object? failure;
    try {
      final read = _ref.read(identityResetSyncEntitlementReaderProvider);
      final canSync = await bounded(
        Future.sync(() => read(userId)),
        within: InteractionBudgets.network,
        onTimeout: LogEvents.syncRemoteWipeBlocked,
        reportError: (error, _) => failure = error, // Reported below.
      );
      refusal = auth.currentUser?.id != userId
          ? (checkFailed, AppErrorCode.syncIdentityMismatch)
          : switch (canSync) {
              true => null,
              false => (
                SettingsWipeRefusal.notEntitled,
                AppErrorCode.syncCloudPermissionDenied,
              ),
              null => (checkFailed, AppErrorCode.syncCloudResponseInvalid),
            };
      // log-hygiene: ignore the blocked event below records this failure.
    } catch (error) {
      refusal = failureIsTimedOut(error)
          ? (checkFailed, AppErrorCode.syncCloudReadOutcomeUnknown)
          : (checkFailed, AppErrorCode.syncCloudReadFailed);
    }
    if (refusal == null) return null;
    AppLogger.instance.event(
      LogEvents.syncRemoteWipeBlocked,
      fields: {
        'reason': LogValue.token(refusal.$1.diagnosticToken),
        'errorCode': LogValue.errorCode(refusal.$2),
        if (failure case final error?)
          'errorRuntimeType': LogValue.errorType(error),
        'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
      },
    );
    return SettingsWipeRemoteResult.refused(refusal.$1, errorCode: refusal.$2);
  }

  Future<bool> loadAttachmentSyncSetting() async {
    final enabled = await _ref
        .read(syncAuthProvider)
        .getAttachmentSyncEnabled();
    _ref.read(attachmentSyncEnabledProvider.notifier).state = enabled;
    _ref.read(syncServiceProvider).setAttachmentSyncEnabled(enabled);
    AppLogger.instance.event(
      LogEvents.settingsAttachmentSyncSettingObserved,
      fields: {'enabled': LogValue.flag(enabled)},
    );
    return enabled;
  }

  Future<SettingsAttachmentDeleteResult> deleteAllRemoteAttachments() async {
    final service = _ref.read(attachmentSyncServiceProvider);
    final result = await service.deleteAllRemoteAttachments();
    return SettingsAttachmentDeleteResult(
      releaseUploads: result.success ? service.releaseUploads : null,
      success: result.success,
      error: result.error,
      deletedCount: result.deletedCount,
    );
  }

  Future<void> setAttachmentSyncEnabled(bool enabled) async {
    final auth = _ref.read(syncAuthProvider);
    final sync = _ref.read(syncServiceProvider);
    final authority = auth.captureAccountOperationAuthority();
    try {
      authority.requireCurrent();
      await auth.setAttachmentSyncEnabled(enabled);
      authority.requireCurrent();
      _ref.read(attachmentSyncEnabledProvider.notifier).state = enabled;
      sync.setAttachmentSyncEnabled(enabled);
    } finally {
      await authority.close();
    }
  }

  /// Typed bridge for callers that need the API-key conflict outcome.
  Future<ApiKeyPushResult> reconcileApiKeys() =>
      _ref.read(apiKeySyncServiceProvider).pushApiKeysWithResult();

  Future<void> pushApiKeys() async {
    await reconcileApiKeys();
  }

  Future<void> pushApiKeysIfReady() async {
    if (!_ref.read(isSyncReadyProvider)) {
      AppLogger.instance.event(
        LogEvents.settingsApiKeySyncTrace,
        fields: {'state': LogValue.token('not_ready')},
      );
      return;
    }
    await pushApiKeys();
  }

  Future<bool> pullApiKeysAndInvalidate() async {
    final pulled = await _ref.read(apiKeySyncServiceProvider).pullApiKeys();
    if (pulled) {
      invalidateApiKeyConsumers();
    }
    return pulled;
  }

  /// Resolve only the key set that the caller reviewed.
  Future<ApiKeyPushResult> resolveApiKeyConflict(
    ApiKeySyncConflict reviewed,
    ApiKeyConflictChoice choice,
  ) => _ref.read(apiKeySyncServiceProvider).resolveConflict(reviewed, choice);

  void invalidateApiKeyConsumers() {
    _ref.invalidate(modelsNotifierProvider);
    _ref.invalidate(configuredApiKeysProvider);
    _ref.invalidate(hasApiKeyProvider);
    _ref.invalidate(asyncOpenRouterServiceProvider);
    _ref.invalidate(asyncOpenAIServiceProvider);
    _ref.invalidate(asyncGeminiServiceProvider);
    _ref.invalidate(hasAnyApiKeyProvider);
    _ref.invalidate(configuredProvidersProvider);
    // The rebuilt catalog starts empty and loads nothing by itself. Reload it
    // after the services above so it reads the synced keys.
    runDetachedAction(
      event: LogEvents.modelCatalogRefreshFailed,
      action: () => _ref.read(modelsNotifierProvider.notifier).fetchModels(),
      fields: {'operation': LogValue.token('keys_synced')},
    );
  }

  Future<bool> verifyPassphrase() =>
      _ref.read(syncServiceProvider).verifyPassphrase();

  /// Persist and activate a replacement identity before allowing sync work.
  Future<void> completeLocalAccountReset({bool activateSync = true}) async {
    final auth = _ref.read(syncAuthProvider);
    final syncService = _ref.read(syncServiceProvider);
    if (!activateSync) {
      syncService.completeLocalAccountReset();
      return;
    }

    // Explicit setup also reaches this method without a preceding remote wipe.
    // Hold ordinary work until subscription and the existing enable write finish.
    await syncService.beginLocalAccountReset();
    final storage = _ref.read(secureStorageProvider);
    AppLogger.instance.event(
      LogEvents.syncCycleStarted,
      fields: {'trigger': LogValue.token('reset_activation')},
    );
    final consent = await readDeviceSyncConsent(
      () => storage.read('sync_enabled'),
      'reset_activation',
      // Each user retry needs its own diagnostic, unlike background admission.
      diagnosticScope: Object(),
      retryOnce: true,
    );
    if (!consent.readable) {
      // The consent reader owns the content-free failure diagnostic. Refuse
      // before activation can overwrite a value we would be unable to restore.
      auth.markEncryptionNotReady();
      await syncService.rollbackLocalAccountResetActivation();
      throw StateError('Unable to read device consent before account reset');
    }
    Future<void> Function()? rollbackConsent;
    try {
      // Subscribe under the reset fence before publishing the existing consent
      // write. No ordinary transfer can use the replacement identity yet.
      final subscribed = await syncService.subscribeToRealtimeUpdates();
      if (!subscribed) {
        throw StateError('Failed to restore realtime sync after account reset');
      }

      await auth.setSyncEnabled(
        true,
        ownRollback: (rollback) {
          rollbackConsent = rollback;
        },
      );
      auth.markReady();
      syncService.completeLocalAccountReset();
      AppLogger.instance.event(
        LogEvents.syncCycleOk,
        fields: {'trigger': LogValue.token('reset_activation')},
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.syncCycleFailed,
        fields: {
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.syncSchedulerStateInvalid,
          ),
          'trigger': LogValue.token('reset_activation'),
        },
      );
      try {
        await rollbackConsent?.call();
      } catch (rollbackError, rollbackStackTrace) {
        AppLogger.instance.event(
          LogEvents.settingsSyncActivationRollbackFailed,
          error: rollbackError,
          stackTrace: rollbackStackTrace,
          localErrorDetail: true,
        );
      }
      auth.markEncryptionNotReady();
      await syncService.rollbackLocalAccountResetActivation();
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  void cancelLocalAccountReset() {
    _ref.read(syncServiceProvider).cancelLocalAccountReset();
  }

  Future<bool> subscribeToRealtimeUpdates() =>
      _ref.read(syncServiceProvider).subscribeToRealtimeUpdates();

  /// Restart both remote identity checks after an explicit recovery action.
  void refreshIdentityProbes() {
    refreshSyncIdentityProbes(_ref);
  }

  /// [userRequested] is true only for an explicit tap on Sync Now.
  Future<SettingsSyncResult> sync({bool userRequested = false}) async {
    refreshIdentityProbes();
    return SettingsSyncResult.fromService(
      await _ref.read(syncServiceProvider).sync(userRequested: userRequested),
    );
  }

  Future<SettingsSyncResult> retryFailedOperations() async {
    await _ref.read(syncQueueManagerProvider).resetFailedOperations();
    return sync();
  }

  Future<SettingsSyncResult> forceResync() async {
    return SettingsSyncResult.fromService(
      await _ref.read(syncServiceProvider).forceResync(),
    );
  }

  Future<void> clearSyncState() {
    return _ref.read(syncQueueManagerProvider).clearSyncState();
  }

  Future<void> clearAllSyncIds() {
    return _ref.read(syncQueueManagerProvider).clearAllSyncIds();
  }

  Future<void> clearQueue() {
    return _ref.read(syncQueueManagerProvider).clearQueue();
  }

  Future<void> applyGenerationCloudWins(
    SettingsGenerationReauthentication reauthentication,
  ) async {
    final db = _ref.read(databaseProvider);
    final counts = await db.readSyncReconciliationQueueCounts();
    AppLogger.instance.event(
      LogEvents.syncGenerationCloudWinsObserved,
      fields: {
        'fromGeneration': LogValue.number(
          reauthentication.fromGeneration ?? -1,
        ),
        'toGeneration': LogValue.number(reauthentication.toGeneration),
        'queueCount': LogValue.count(counts.total),
        'folderCount': LogValue.count(counts.countFor('folder')),
        'conversationCount': LogValue.count(counts.countFor('conversation')),
        'messageCount': LogValue.count(counts.countFor('message')),
        'toolDataCount': LogValue.count(counts.countFor('tool_data')),
        'agentMemoryCount': LogValue.count(counts.countFor('agent_memory')),
        'agentRunCount': LogValue.count(counts.countFor('agent_run')),
        'costEventCount': LogValue.count(counts.countFor('cost_event')),
        'otherCount': LogValue.count(counts.otherCount),
      },
    );
    final identity = _ref.read(localDataIdentityProvider);
    final authority = _ref
        .read(syncAuthProvider)
        .captureGenerationMaintenanceAuthority();
    _ref.onDispose(() {
      unawaited(
        authority.close().catchError((Object error) {
          AppLogger.instance.event(
            LogEvents.storageLocalDataObserverCleanupDegraded,
            error: error,
          );
        }),
      );
    });
    bool isCurrent() =>
        _ref.mounted &&
        _ref.read(localDataIdentityProvider) == identity &&
        authority.isCurrent();
    final result = await _ref
        .read(localDataPartitionControllerProvider.notifier)
        .runQuiescentMaintenance(
          expectedIdentity: identity,
          isCurrent: isCurrent,
          mutate: () async {
            final currentDb = _ref.read(databaseProvider);
            final pending = await currentDb
                .select(currentDb.syncGenerationReconciliations)
                .getSingleOrNull();
            if (pending != null) {
              throw StateError('Sync generation recovery is already pending');
            }
            await _ref
                .read(syncAuthProvider)
                .validateGenerationReconciliationIdentity(
                  SyncGenerationReauthenticationIdentity(
                    salt: reauthentication.salt,
                    fromGeneration: reauthentication.fromGeneration,
                    toGeneration: reauthentication.toGeneration,
                  ),
                );
            if (!isCurrent()) throw const LocalDataWorkAdmissionException();
            // Cancel device-local handles before deleting the tasks that own them.
            // A refusal leaves the graph intact and the partition closed for retry.
            final reminders = _ref.read(taskReminderServiceProvider);
            for (final task
                in await (currentDb.select(currentDb.tasks)..where(
                      (row) =>
                          row.syncId.isNotNull() | row.pendingSync.equals(true),
                    ))
                    .get()) {
              if (task.reminderNotificationId case final id?) {
                await reminders.cancel(id);
              }
              if (!isCurrent()) throw const LocalDataWorkAdmissionException();
            }
            await preserveRuntimeV2LocalFilesForReset(
              currentDb,
              discard: () async {
                await currentDb
                    .into(currentDb.syncGenerationReconciliations)
                    .insert(
                      SyncGenerationReconciliationsCompanion.insert(
                        id: const Value(1),
                        fromGeneration: Value(reauthentication.fromGeneration),
                        toGeneration: reauthentication.toGeneration,
                        saltBase64: base64Encode(reauthentication.salt),
                        phase: 'discarded',
                      ),
                    );
                await currentDb.discardPreResetSyncableState();
              },
            );
          },
          finalize: () => completePendingSyncGenerationReconciliation(
            db: _ref.read(databaseProvider),
            auth: _ref.read(syncAuthProvider),
          ),
        );
    if (!result.success) {
      throw StateError('Sync generation reconciliation remains blocked');
    }
    await authority.close();
  }

  Future<void> enqueueAllForInitialSync() {
    return _ref.read(syncQueueManagerProvider).enqueueAllForInitialSync();
  }

  Future<List<SettingsSyncConflict>> getAllConflicts() async {
    final conflicts = await _ref
        .read(syncConflictHandlerProvider)
        .getAllConflicts();
    return conflicts.map(SettingsSyncConflict.fromService).toList();
  }

  Future<void> resolveConflict(
    SettingsSyncConflict conflict,
    SettingsConflictResolution resolution,
  ) async {
    final handler = _ref.read(syncConflictHandlerProvider);
    final serviceResolution = resolution.toService();
    if (conflict.entityType == 'conversation') {
      await handler.resolveConversationConflict(conflict.id, serviceResolution);
    } else {
      await handler.resolveMessageConflict(conflict.id, serviceResolution);
    }
    _ref.invalidate(conflictCountProvider);
  }

  Future<SettingsConflictResolutionBatchResult> resolveAllConflicts(
    SettingsConflictResolution resolution,
  ) async {
    final result = await _ref
        .read(syncConflictHandlerProvider)
        .resolveAllConflicts(resolution.toService());
    if (result.resolved > 0) {
      _ref.invalidate(conflictCountProvider);
    }
    return SettingsConflictResolutionBatchResult.fromService(result);
  }
}
