// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart';
import 'package:meta/meta.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/config/supabase_providers.dart';
import '../../core/database/database.dart';
import '../../core/errors/exceptions.dart';
import '../../core/utils/log_ref.dart';
import '../analytics/sentry_service.dart';
import '../battery/battery_service.dart';
import '../logging/app_logger.dart';
import '../logging/log_event.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../logging/failure_diagnostics.dart';
import '../subscription/subscription_providers.dart' show EntitlementDecision;
import 'attachment_sync_service.dart';
import 'bounded_postgrest.dart';
import 'ciphertext_migration_coordinator.dart';
import 'realtime_sync_trigger.dart';
import 'sync_health_monitor.dart';
import '../storage/secure_storage_service.dart';
import 'sync_scheduler.dart' show isDeviceSyncExplicitlyDisabled;
import 'sync_identity_guard.dart';
import 'queue/unsent_import_repair.dart';
import 'sync_auth_service.dart';
import 'sync_conflict_breaker.dart';
import 'sync_encryption_service.dart';
import 'sync_pipeline/attachment_sync_orchestrator.dart';
import 'sync_pipeline/cursor_manager.dart';
import 'sync_pipeline/post_sync_hooks.dart';
import 'sync_pipeline/pull_pipeline.dart';
import 'sync_pipeline/push_only_failure.dart';
import 'sync_pipeline/push_pipeline.dart';
import 'sync_pipeline/read_status_sync.dart';
import 'runtime_v2_sync_service.dart';
import 'sync_pipeline/realtime_subscription.dart';
import 'sync_pipeline/sync_progress_reporter.dart';
import 'sync_pipeline/sync_push_diagnostics.dart';
import 'sync_pipeline/sync_state_machine.dart';
import 'sync_push_refresh_failure.dart';
import 'sync_log.dart';
import 'queue/held_conversation_deletes.dart';
import 'sync_queue_manager.dart';

export 'sync_conflict_breaker.dart';
export 'sync_types.dart';
import 'sync_types.dart';

part 'sync_service_cloud_operations.dart';

class _SyncCycleObservation {
  int revisionConflictCount = 0;
}

/// Main sync orchestration service
///
/// Handles:
/// - Push: Local changes в†’ Remote (encrypted)
/// - Pull: Remote changes в†’ Local (decrypted)
/// - Conflict resolution: Merge strategy (keep both)
/// - Attachment sync (optional, per-device)
class SyncService {
  final AppDatabase _db;
  final SecureStorageService _consentStorage;
  final SyncEncryptionService _encryption;
  final SyncAuthService _auth;
  final SyncQueueManager _queueManager;
  final AttachmentSyncService? _attachmentSyncService;
  final SupabaseClient _supabase;
  final BatteryService _batteryService;
  final SyncHealthMonitor _healthMonitor;
  final SyncTimeouts _timeouts;
  final SyncConflictCircuitBreaker _conflictBreaker;
  final EntitlementDecision Function() _syncWriteAccess;
  final RuntimeV2SyncService? _runtimeV2Sync;
  late final SyncIdentityGuard _ownershipGuard;
  final CursorManager _cursors;
  final SyncStateMachine _state;
  late final PushPipeline _push;
  late final PullPipeline _pull;
  late final RealtimeSubscription _realtime;
  late final RealtimeSyncTrigger _realtimeTrigger;
  late final AttachmentSyncOrchestrator _attachments;
  late final PostSyncHooks _postSync;
  late final CiphertextMigrationCoordinator _ciphertextMigration;
  bool _initialReconciliationPending = false;
  bool _localAccountResetPending = false;
  final bool Function()? _reconciliationPending;
  bool get _isReconciliationPending =>
      _initialReconciliationPending ||
      (_reconciliationPending?.call() ?? false);

  // Status getters delegate to the state machine
  Stream<SyncStatus> get statusStream => _state.statusStream;
  SyncStatus get currentStatus => _state.currentStatus;
  bool get isSyncing => _state.isSyncing;
  Stream<bool> get syncActivityStream => _state.activityStream;

  /// Set wiping state - blocks all sync operations when true
  /// Also propagates to AttachmentSyncService to stop attachment uploads
  void setWiping(bool wiping) {
    _state.setWiping(wiping);
    if (wiping) unawaited(stopAttachmentTransfers());
    _attachmentSyncService?.setWiping(wiping);
    AppLogger.instance.event(
      LogEvents.syncEngineActivityObserved,
      fields: {
        'state': LogValue.token('wiping'),
        'enabled': LogValue.flag(wiping),
      },
    );
  }

  /// Check if wiping is in progress
  bool get isWiping => _state.isWiping || _localAccountResetPending;

  Future<void> _quiesceDatabaseBackedWork() async {
    setWiping(true);
    final attachmentStop = stopAttachmentTransfers();
    await _realtime.unsubscribe();
    await Future.wait([
      ?attachmentStop,
      _state.waitUntilIdle(),
      _realtime.waitUntilIdle(),
    ]);
  }

  /// Prevent new database-backed work and wait for active work to finish.
  Future<void> beginDatabaseRestore() => _quiesceDatabaseBackedWork();

  /// Prevent new work, unsubscribe realtime, and await every database-backed
  /// sync task before an account partition is closed.
  Future<void> beginLocalDataPartitionSwitch() => _quiesceDatabaseBackedWork();

  /// Release the database-restore guard after the active database is safe.
  void endDatabaseRestore() => setWiping(false);

  /// Fence all ordinary work before verification can publish a usable key.
  Future<void> beginInitialSyncReconciliation() async {
    _initialReconciliationPending = true;
    try {
      await _quiesceDatabaseBackedWork();
    } finally {
      // The ordinary-work fence owns admission after existing work drains.
      // Do not hold the independent database-reset guard across a dialog.
      setWiping(false);
    }
  }

  void completeInitialSyncReconciliation() {
    _initialReconciliationPending = false;
    setWiping(false);
  }

  /// Start a device-initiated cloud reset after all local sync work is idle.
  Future<void> beginLocalAccountReset() async {
    _localAccountResetPending = true;
    await _quiesceDatabaseBackedWork();
  }

  /// Finish replacement identity setup and resume normal remote-wipe handling.
  void completeLocalAccountReset() {
    _localAccountResetPending = false;
    setWiping(false);
  }

  /// Abandon a failed or cancelled reset without suppressing future remote wipes.
  void cancelLocalAccountReset() {
    _localAccountResetPending = false;
    setWiping(false);
  }

  /// Revoke replacement authority before releasing a failed activation fence.
  /// A failed key deletion leaves the fence closed and is reported by clearKey.
  Future<void> rollbackLocalAccountResetActivation() async {
    await _encryption.clearKey();
    await unsubscribeFromRealtime();
    cancelLocalAccountReset();
  }

  /// Set the post-sync callback (e.g., settings sync). Called after main
  /// sync completes successfully, both for full sync and realtime pulls.
  void setOnSyncComplete(Future<void> Function()? callback) =>
      _postSync.setOnSyncComplete(callback);

  /// Enable/disable attachment sync (per-device setting).
  void setAttachmentSyncEnabled(bool enabled) =>
      _attachments.setEnabled(enabled);

  /// Get attachment sync enabled state.
  bool get attachmentSyncEnabled => _attachments.enabled;

  /// Fence the current attachment phases without waiting when idle.
  Future<void>? stopAttachmentTransfers() => _attachments.stop();

  /// Verify the passphrase. Verifier-first: if the user's profile already
  /// has a stored passphrase verifier, decrypt it вЂ” that's the canonical
  /// answer and works on accounts with no data, all-deleted data, or rows
  /// that pre-date the `is_deleted` column.
  ///
  /// Fallback path (for accounts that pre-date the verifier): try to
  /// decrypt one cloud item. On success, opportunistically write a
  /// verifier so subsequent sign-ins go through the verifier-first path.
  /// On no-data-and-no-verifier this returns FALSE вЂ” there's nothing to
  /// authenticate against, and silently returning true (the previous
  /// behavior) was the bug that let any passphrase pass.
  ///
  /// Throws on network error so the caller can distinguish "wrong
  /// passphrase" from "couldn't reach the server".
  Future<bool> verifyPassphrase() async {
    final userId = _ownershipGuard.requireOwnedAuthenticatedPartition();
    if (!_encryption.isInitialized) {
      throw StateError('Encryption not initialized');
    }

    _encryption.setArgon2idWritesEnabled(
      await _auth.isArgon2idSyncWriteEnabled(),
    );
    // 1) Verifier-first.
    final verifier = await _auth.getVerifier();
    if (verifier != null) {
      final encryptedVerifier = EncryptedSyncData(
        encryptedContent: verifier.ciphertext,
        nonce: verifier.nonce,
      );
      final ok = await _encryption.tryDecryptVerifier(
        encryptedVerifier,
        context: _ciphertextMigration.profileContext(
          userId,
          'verifier_ciphertext',
        ),
      );
      AppLogger.instance.event(
        ok
            ? LogEvents.syncPassphraseAuthenticationOk
            : LogEvents.syncPassphraseAuthenticationBlocked,
        fields: {'method': LogValue.token('verifier')},
      );
      if (ok) {
        // Consent controls migration, not the validity of the verified key.
        if (!await _refreshArgon2idWriteGate()) return true;
      }
      return ok;
    }

    // 2) Legacy fallback: decrypt one cloud item.
    try {
      final result = await _supabase
          .from('sync_conversations')
          .select()
          .eq('user_id', userId)
          .eq('is_deleted', false)
          .limit(1);

      final items = result as List;
      if (items.isEmpty) {
        // No verifier AND no data to authenticate against. We cannot
        // confirm the passphrase, so we must NOT silently accept it вЂ”
        // that bypass was the original bug. Sign-up flows are responsible
        // for writing a verifier, so reaching this branch on a normal
        // sign-in means something is off (e.g. the migration hasn't been
        // applied server-side yet). Refuse to proceed.
        AppLogger.instance.event(
          LogEvents.syncPassphraseAuthenticationBlocked,
          fields: {'reason': LogValue.token('no_verification_evidence')},
        );
        return false;
      }

      final item = items.first;
      final encrypted = EncryptedSyncData(
        encryptedContent: item['encrypted_data'] as String,
        nonce: item['nonce'] as String,
      );

      final revision = item['revision'] as int? ?? 1;
      await _encryption.decryptConversation(
        encrypted,
        context: SyncCiphertextContext(
          ownerUserId: userId,
          recordType: 'sync_conversations',
          recordId: item['sync_id'] as String,
          revision: revision,
        ),
      );
      AppLogger.instance.event(
        LogEvents.syncPassphraseAuthenticationOk,
        fields: {'method': LogValue.token('legacy_item')},
      );

      // A valid legacy key remains verified even when consent blocks migration.
      if (!await _refreshArgon2idWriteGate()) return true;

      return true;
    } on SyncEncryptionException catch (e) {
      AppLogger.instance.event(
        LogEvents.syncPassphraseAuthenticationBlocked,
        fields: {'method': LogValue.token('legacy_item')},
        error: e,
      );
      return false;
    }
  }

  SyncService({
    required AppDatabase db,
    SecureStorageService? consentStorage,
    required SyncEncryptionService encryption,
    required SyncAuthService auth,
    required SyncQueueManager queueManager,
    required BatteryService batteryService,
    required SyncHealthMonitor healthMonitor,
    required SentryService sentry,
    SyncIdentityGuard? ownershipGuard,
    bool Function()? reconciliationPending,
    EntitlementDecision Function()? syncWriteAccess,
    AttachmentSyncService? attachmentSyncService,
    bool Function()? attachmentOwnerCanTransfer,
    void Function() Function(Future<void> Function())? registerAttachmentStop,
    SupabaseClient? supabase,
    SyncTimeouts timeouts = const SyncTimeouts(),
    SyncConflictCircuitBreaker? conflictBreaker,
    RuntimeV2SyncService? runtimeV2Sync,
  }) : _db = db,
       _consentStorage =
           consentStorage ??
           SecureStorageService(localDataIdentity: db.localDataIdentity),
       _encryption = encryption,
       _auth = auth,
       _queueManager = queueManager,
       _attachmentSyncService = attachmentSyncService,
       _supabase = supabase ?? backendClient(),
       _batteryService = batteryService,
       _healthMonitor = healthMonitor,
       _timeouts = timeouts,
       _conflictBreaker = conflictBreaker ?? SyncConflictCircuitBreaker(),
       _syncWriteAccess =
           syncWriteAccess ?? (() => EntitlementDecision.granted),
       _reconciliationPending = reconciliationPending,
       _runtimeV2Sync = runtimeV2Sync,
       _cursors = CursorManager(db),
       _state = SyncStateMachine(sentry) {
    _runtimeV2Sync?.requireSyncOn = _requireSyncOn;
    _ownershipGuard =
        ownershipGuard ??
        SyncIdentityGuard.fromCurrentSession(
          currentSupabaseUserId: () => _supabase.auth.currentUser?.id,
        );
    _ciphertextMigration = CiphertextMigrationCoordinator(
      encryption: _encryption,
      auth: _auth,
      supabase: _supabase,
      ownershipGuard: _ownershipGuard,
      timeouts: _timeouts,
      attachmentSyncService: _attachmentSyncService,
      runAttachmentMaintenance: (work) => _attachments.runMaintenance(work),
      runtimeV2Sync: _runtimeV2Sync,
    );
    _push = PushPipeline(
      db: _db,
      encryption: _encryption,
      auth: _auth,
      queueManager: _queueManager,
      supabase: _supabase,
      state: _state,
      ownershipGuard: _ownershipGuard,
      timeouts: timeouts,
      folderSyncIdForConversation: runtimeV2Sync?.folderSyncIdForConversation,
      requireSyncOn: _requireSyncOn,
    );
    _pull = PullPipeline(
      db: _db,
      encryption: _encryption,
      auth: _auth,
      queueManager: _queueManager,
      supabase: _supabase,
      cursors: _cursors,
      state: _state,
      ownershipGuard: _ownershipGuard,
      timeouts: timeouts,
      preferProjects: runtimeV2Sync != null,
    );
    _realtime = RealtimeSubscription(
      supabase: _supabase,
      auth: _auth,
      encryption: _encryption,
      queueManager: _queueManager,
      healthMonitor: _healthMonitor,
      state: _state,
      onVersionIncrease: () => _realtimeTrigger.triggerPull(),
      explicitlyDisabled: _explicitlyDisabled,
      ownershipGuard: _ownershipGuard,
    );
    _attachments = AttachmentSyncOrchestrator(
      db: _db,
      supabase: _supabase,
      auth: _auth,
      encryption: _encryption,
      batteryService: _batteryService,
      realtime: _realtime,
      pull: _pull,
      attachmentSyncService: _attachmentSyncService,
      ownerCanTransfer: () =>
          !isWiping && (attachmentOwnerCanTransfer?.call() ?? true),
      registerStop: registerAttachmentStop,
      syncIsOff: () async =>
          await _explicitlyDisabled('batch') || !_attachments.enabled,
      ownershipGuard: _ownershipGuard,
      timeouts: timeouts,
    );
    _postSync = PostSyncHooks(
      db: _db,
      supabase: _supabase,
      state: _state,
      queueManager: _queueManager,
      auth: _auth,
      healthMonitor: _healthMonitor,
      requireSyncOn: _requireSyncOn,
      timeouts: timeouts,
    );
    _realtimeTrigger = RealtimeSyncTrigger(
      ownershipGuard: _ownershipGuard,
      realtime: _realtime,
      state: _state,
      auth: _auth,
      runtimeV2Sync: _runtimeV2Sync,
      pull: _pull,
      attachments: _attachments,
      postSync: _postSync,
      queueManager: _queueManager,
      healthMonitor: _healthMonitor,
      reconciliationPending: () => _isReconciliationPending,
      localAccountResetPending: () => _localAccountResetPending,
      explicitlyDisabled: _explicitlyDisabled,
    );
  }

  ReadStatusSync _readStatus([Future<bool> Function()? off]) => ReadStatusSync(
    db: _db,
    encryption: _encryption,
    auth: _auth,
    supabase: _supabase,
    realtime: _realtime,
    queueManager: _queueManager,
    state: _state,
    isReady: () => isReady,
    syncIsOff: off ?? () => _explicitlyDisabled('read_status'),
    ownershipGuard: _ownershipGuard,
    timeouts: _timeouts,
    folderSyncIdForConversation: _runtimeV2Sync?.folderSyncIdForConversation,
  );

  /// Publish failed admission; the consent reader owns its failure receipt.
  void reportDeviceConsentReadFailure() => _state.setConsentUnreadable();

  @useResult
  Future<bool> _explicitlyDisabled(String trigger) async {
    // Explicit reset activation connects under its ordinary-transfer fence;
    // the controller publishes consent only after this subscription succeeds.
    if (_localAccountResetPending && trigger == 'realtime_subscribe') {
      return false;
    }
    var unreadable = false;
    if (!await isDeviceSyncExplicitlyDisabled(
      () => _consentStorage.read('sync_enabled'),
      trigger,
      diagnosticScope: _consentStorage,
      onUnreadable: () => unreadable = true,
    )) {
      return false;
    }
    if (unreadable) {
      reportDeviceConsentReadFailure();
    } else {
      _state.setStatus(SyncStatus(state: SyncState.disabled));
    }
    await _realtime.unsubscribe();
    return true;
  }

  Future<void> _requireSyncOn() async {
    if (await _explicitlyDisabled('batch')) throw deviceSyncStopped;
  }

  @useResult
  Future<bool> _refreshArgon2idWriteGate() async {
    if (await _explicitlyDisabled('ciphertext_migration')) return false;
    // The coordinator's bool selects the cipher format, not admission. Legacy
    // writes remain allowed when its rollout is disabled.
    await _ciphertextMigration.refreshArgon2idWriteGate();
    return true;
  }

  /// Subscribe to realtime cross-device sync notifications.
  Future<bool> subscribeToRealtimeUpdates() =>
      _realtimeTrigger.subscribeToRealtimeUpdates();

  /// Unsubscribe from realtime updates (call on logout).
  Future<void> unsubscribeFromRealtime() =>
      _realtimeTrigger.unsubscribeFromRealtime();

  /// Reset realtime reconnection state (call when network is restored).
  void resetRealtimeRetries() => _realtimeTrigger.resetRealtimeRetries();

  /// Check if sync is enabled and ready
  bool get isReady =>
      _ownershipGuard.permitsSync &&
      !_isReconciliationPending &&
      !_localAccountResetPending &&
      _auth.isAuthenticated &&
      _encryption.isInitialized;

  Future<({SyncResult result, SyncAccountOperationAuthority? wipeAuthority})?>
  _validateCloudAccountBeforeUpload(String operation, {String? runId}) async {
    SyncAccountOperationAuthority? authority;
    var handedOff = false;
    try {
      final read = await _auth.readCloudAccountState();
      authority = read.authority;
      switch (read.state) {
        case SyncCloudAccountState.current:
          return null;
        case SyncCloudAccountState.reauthenticationRequired:
          return (
            result: SyncResult.failureForReason(
              SyncStatusReason.reauthenticationRequired,
            ),
            wipeAuthority: null,
          );
        case SyncCloudAccountState.setupRequired:
        case SyncCloudAccountState.ownedResetPending:
        case SyncCloudAccountState.unauthenticated:
          return (
            result: SyncResult.failure('SYNC_ENCRYPTION_NOT_READY'),
            wipeAuthority: null,
          );
        case SyncCloudAccountState.accountWiped:
          break;
      }

      // The wipe was read under one session. Every step below destroys local
      // sync state, so each one runs only while that session is still current.
      void requireReadSession() {
        if (authority?.isCurrent() ?? false) return;
        throw const SyncReasonException(
          SyncStatusReason.accountValidityCheckFailed,
          cause: _staleCloudReadSession,
        );
      }

      requireReadSession();
      AppLogger.instance.event(
        LogEvents.syncCloudAccountBlocked,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'operation': LogValue.token(operation),
          'reason': LogValue.token('account_wiped'),
        },
      );

      await _auth.prepareForAuthDeparture();
      requireReadSession();
      await _queueManager.clearQueue();
      requireReadSession();
      await _queueManager.clearAllSyncIds();
      requireReadSession();
      // The caller currently owns the sync lock. Block re-entry now, then let
      // the caller release that lock before the auth service invokes the
      // partition controller; otherwise quiescence would wait on itself.
      setWiping(true);
      handedOff = true;

      return (
        result: SyncResult.failureForReason(SyncStatusReason.accountWiped),
        wipeAuthority: authority,
      );
    } catch (e, stackTrace) {
      final diagnostic = FailureDiagnostic.cloudAccount(e);
      AppLogger.instance.event(
        diagnostic.cloudAccountEvent,
        fields: {
          ...diagnostic.fields,
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'operation': LogValue.token(operation),
        },
        error: diagnostic,
        stackTrace: stackTrace,
      );
      final detail = syncDiagnosticDetail(
        SyncLog.unwrapCause(e),
        fallback: SyncLog.errorSummary(e),
      );
      return (
        result: SyncResult.failureForReason(
          e is SyncReasonException
              ? e.reason
              : SyncStatusReason.accountValidityCheckFailed,
          detail: detail,
        ),
        wipeAuthority: null,
      );
    } finally {
      if (!handedOff) await authority?.close();
    }
  }

  /// Perform full sync (push + pull).
  ///
  /// [userRequested] is true only for an explicit user tap on Sync Now; it
  /// lets this one cycle move attachments despite the battery gate.
  Future<SyncResult> sync({bool userRequested = false}) async {
    // The existing preflight reports fenced work without tearing down the
    // explicit activation subscription before its consent write completes.
    if (!_localAccountResetPending && await _explicitlyDisabled('manual')) {
      return SyncResult(success: false);
    }
    final runId = SyncLog.newRunId();
    final observation = _SyncCycleObservation();
    final result = await _runSync(
      runId,
      observation,
      userRequested: userRequested,
    );
    _conflictBreaker.recordCycle(
      success: result.success,
      conflictCount: observation.revisionConflictCount,
      runId: runId,
    );
    // A read marker whose own merge failed waits for a cycle that reached the
    // server; an offline device never gets here, so it never retries in a
    // loop.
    if (!result.success) return result;
    var stopped = false;
    Future<bool> syncIsOff() async =>
        stopped = await _explicitlyDisabled('read_status') || stopped;
    if (!await syncIsOff()) await _readStatus(syncIsOff).retryPending();
    // One failed read counts too, even when the next one succeeds.
    return await syncIsOff() ? SyncResult(success: false) : result;
  }

  Future<SyncResult> _runSync(
    String runId,
    _SyncCycleObservation observation, {
    required bool userRequested,
  }) async {
    final preflightFailure = _fullSyncPreflight(runId);
    if (preflightFailure != null) return preflightFailure;

    // A cloud-account failure has to release the lock BEFORE its identity
    // transition runs, which is why the locked region is a labeled block: every
    // other path returns from inside it, so the only way to fall out is the
    // `break` below, and the single `finally` stays the sole owner of the lock.
    ({SyncResult result, SyncAccountOperationAuthority? wipeAuthority})?
    accountFailureAfterRelease;
    Timer? cycleWatchdog;
    lockScope:
    {
      // Claim the lock before any await to prevent concurrent sync()
      // calls from entering (Dart yields at await, allowing re-entry)
      _state.acquireLock();
      try {
        final bootstrapWatch = Stopwatch()..start();
        try {
          if (!await _auth.bootstrapCiphertextSession()) {
            const error = SyncReasonException(
              SyncStatusReason.accountValidityCheckFailed,
            );
            AppLogger.instance.event(
              LogEvents.syncCycleBlocked,
              fields: {
                ...failureReasonFields(
                  error,
                  fallbackCode: AppErrorCode.syncCapabilityBootstrapFailed,
                ),
                'runRef': LogValue.ref(SyncLog.runRef(runId)),
                'phase': LogValue.token('ciphertext_bootstrap'),
                'elapsedMs': LogValue.elapsed(bootstrapWatch.elapsed),
              },
              error: error,
            );
            return SyncResult.failureForReason(
              SyncStatusReason.accountValidityCheckFailed,
            );
          }
        } catch (error, stackTrace) {
          // This early return bypasses PostSyncHooks.finalizeError, so this
          // boundary owns the cycle's terminal receipt. Preserve typed codes
          // while using the shared cloud classification for outcome severity.
          final diagnostic = FailureDiagnostic.cloudAccount(error);
          AppLogger.instance.event(
            switch (diagnostic.outcome) {
              LogOutcome.timedOut => LogEvents.syncCycleTimedOut,
              LogOutcome.degraded => LogEvents.syncCycleDegraded,
              LogOutcome.blocked => LogEvents.syncCycleBlocked,
              _ => LogEvents.syncCycleFailed,
            },
            fields: {
              ...syncCycleFailureFields(
                error,
                stateCode: AppErrorCode.syncBootstrapStateInvalid,
                fallbackCode: AppErrorCode.syncCapabilityBootstrapFailed,
              ),
              'runRef': LogValue.ref(SyncLog.runRef(runId)),
              'phase': LogValue.token('ciphertext_bootstrap'),
              'elapsedMs': LogValue.elapsed(bootstrapWatch.elapsed),
            },
            error: error,
            stackTrace: stackTrace,
          );
          return SyncResult.failureForReason(
            error is SyncReasonException
                ? error.reason
                : error is BoundedRemoteTimeout
                ? SyncStatusReason.accountValidityCheckFailed
                : SyncStatusReason.syncCapabilityBootstrapFailed,
            detail: syncDiagnosticDetail(
              SyncLog.unwrapCause(error),
              fallback: SyncLog.errorSummary(error),
            ),
          );
        }

        final writeAccess = _syncWriteAccess();
        var writesAllowed = writeAccess == EntitlementDecision.granted;
        String? writeBlockReason = switch (writeAccess) {
          EntitlementDecision.granted => null,
          EntitlementDecision.denied => resolveWriteDenialBlockReason(
            SyncBlockReason.subscriptionRequired,
            source: 'entitlement_full_sync',
          ),
          EntitlementDecision.unknown => SyncBlockReason.entitlementUnverified,
        };

        // CRITICAL: Check if cloud account is still valid before uploading.
        // This detects when another device wiped the cloud data.
        if (writesAllowed) {
          final accountFailure = await _validateCloudAccountBeforeUpload(
            'full sync',
            runId: runId,
          );
          if (accountFailure != null) {
            accountFailureAfterRelease = accountFailure;
            break lockScope;
          }
        } else {
          AppLogger.instance.event(
            LogEvents.syncCycleStarted,
            fields: {
              'runRef': LogValue.ref(SyncLog.runRef(runId)),
              'mode': LogValue.token('pull_only'),
              'reason': LogValue.name(writeAccess),
            },
          );
        }

        // Observational only: bounded futures do not cancel their underlying
        // work, so a hard cycle deadline could release the lock while the
        // abandoned cycle still mutates the queue. An over-budget cycle is
        // unknown, not failed; this timer only makes that true state visible.
        cycleWatchdog = Timer(_timeouts.cycle, () {
          AppLogger.instance.event(
            LogEvents.syncCycleTimedOut,
            fields: {
              'runRef': LogValue.ref(SyncLog.runRef(runId)),
              'budget': LogValue.elapsed(_timeouts.cycle),
            },
          );
        });

        return await _runFullSyncPhases(
          runId,
          observation,
          writesAllowed,
          writeBlockReason,
          userRequested: userRequested,
        );
      } finally {
        cycleWatchdog?.cancel();
        _state.releaseLock();
      }
    }

    final accountFailure = accountFailureAfterRelease;
    final wipeAuthority = accountFailure.wipeAuthority;
    if (wipeAuthority != null) {
      final transitionFailure = await _completeCloudAccountWipeTransition(
        this,
        wipeAuthority,
      );
      if (transitionFailure != null) return transitionFailure;
    }
    return accountFailure.result;
  }

  SyncResult? _fullSyncPreflight(String runId) {
    AppLogger.instance.event(
      LogEvents.syncCycleStarted,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'isReady': LogValue.flag(isReady),
        'isSyncing': LogValue.flag(_state.isSyncing),
        'isWiping': LogValue.flag(isWiping),
      },
    );

    final ownershipFailure = _ownershipFailureResult();
    if (ownershipFailure != null) return ownershipFailure;

    if (isWiping) {
      AppLogger.instance.event(
        LogEvents.syncCycleBlocked,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'reason': LogValue.token('wipe_in_progress'),
        },
      );
      return SyncResult.failure('Cloud data wipe in progress');
    }

    if (_state.isSyncing) {
      AppLogger.instance.event(
        LogEvents.syncCycleBlocked,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'reason': LogValue.token('already_in_progress'),
        },
      );
      return SyncResult.failure(SyncBlockReason.alreadyInProgress);
    }

    if (!isReady) {
      AppLogger.instance.event(
        LogEvents.syncCycleBlocked,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'reason': LogValue.token('not_ready'),
          'authenticated': LogValue.flag(_auth.isAuthenticated),
          'encryptionReady': LogValue.flag(_encryption.isInitialized),
        },
      );
      return SyncResult.failure('Sync not configured');
    }

    return null;
  }

  Future<SyncResult> _runFullSyncPhases(
    String runId,
    _SyncCycleObservation observation,
    bool writesAllowed,
    String? writeBlockReason, {
    required bool userRequested,
  }) async {
    int totalPushed = 0;
    var deviceReminderRetryCount = 0;
    var unavailableDeviceReminders = 0;
    int totalPulled = 0;
    int totalConflicts = 0;
    final quarantinedRows = <SyncQuarantinedRow>[];
    // The attempted-create recovery pull and the main pull phase both run in
    // one cycle and re-examine the same rows, so one unapplicable row would
    // otherwise be counted twice — inflating the health reason and the count
    // shown to the user.
    final seenQuarantineKeys = <String>{};
    final deferredDependencyKeys = <String>{};
    var cloudKnown = true;
    void noteQuarantined(Iterable<SyncQuarantinedRow> rows) {
      for (final row in rows) {
        if (row.entityType case 'conversation' || 'folder') cloudKnown = false;
        final key = '${row.entityType}/${row.syncRef}';
        if (row.step == 'deferred_parent') {
          deferredDependencyKeys.add(key);
          continue;
        }
        if (seenQuarantineKeys.add(key)) {
          quarantinedRows.add(row);
        }
      }
    }

    final progress = SyncProgressReporter(
      state: _state,
      queueManager: _queueManager,
      cursors: _cursors,
      pull: _pull,
      attachmentSyncService: _attachmentSyncService,
    );
    final totalStopwatch = Stopwatch()..start();

    var stateFailureCode = AppErrorCode.syncEncryptionStateInvalid;
    try {
      AppLogger.instance.event(
        LogEvents.syncCycleStarted,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'mode': LogValue.token('full'),
        },
      );

      if (!await _refreshArgon2idWriteGate()) {
        return SyncResult(success: false);
      }
      final phaseFailure = pausedSync(_ciphertextMigration, runId);
      if (phaseFailure != null) return phaseFailure;
      if (writesAllowed && _ciphertextMigration.writesQuiescing) {
        writesAllowed = false;
        writeBlockReason = SyncBlockReason.writesPaused;
        logFullSyncWritesQuiescing(runId);
      }

      stateFailureCode = AppErrorCode.syncPreparationStateInvalid;
      await _prepareFullSync(runId, progress);

      stateFailureCode = AppErrorCode.syncPullStateInvalid;
      final runtime = _runtimeV2Sync;
      final pullHorizon = await runtime?.capturePullHorizon();
      if (runtime != null) {
        final result = await runtime.pullPhase(
          RuntimeV2SyncPhase.parents,
          pullHorizon!,
        );
        totalPulled += result.changedCount;
        unavailableDeviceReminders += result.unavailableDeviceReminders;
        deviceReminderRetryCount += result.deviceReminderRetryCount;
        noteQuarantined(result.quarantined);
      }
      stateFailureCode = AppErrorCode.syncPreparationStateInvalid;
      final attemptedCreateEntityTypes = writesAllowed
          ? await _queueManager.entityTypesWithAttemptedCreates()
          : const <String>{};
      if (attemptedCreateEntityTypes.isNotEmpty) {
        stateFailureCode = AppErrorCode.syncPullStateInvalid;
        progress.setPhase(SyncStatusReason.recoveringPreviousUploads);
        // Only holds this pull could have bound may retire after it.
        final held = HeldConversationDeletes(_db);
        final heldDeletes = attemptedCreateEntityTypes.contains('conversation')
            ? await held.queueIds()
            : const <int>{};
        final recoveryPull = await _pull.apply(
          resetEntityTypes: attemptedCreateEntityTypes,
          onItemCompleted: progress.advance,
          runId: runId,
          committedHorizon: pullHorizon,
        );
        if (!recoveryPull.success) {
          if (recoveryPull.error == SyncBlockReason.changeHorizonUnavailable) {
            throw const SyncHorizonUnavailableException();
          }
          throw recoveryPull.cause ??
              const SyncReasonException(SyncStatusReason.fullSyncFailed);
        }
        totalPulled += recoveryPull.pulledCount;
        totalConflicts += recoveryPull.conflictCount;
        noteQuarantined(recoveryPull.quarantined);
        // This pull read every conversation from zero with write authority.
        // A quarantined conversation or folder row may be a held delete's
        // copy, the same rule push uses to hold ambiguous creates.
        final copyMayBeUnread = recoveryPull.quarantined.any(
          (row) =>
              row.entityType == 'conversation' || row.entityType == 'folder',
        );
        if (heldDeletes.isNotEmpty && !copyMayBeUnread) {
          await held.retire(
            heldDeletes,
            requireOwner: _ownershipGuard.requireOwnedAuthenticatedPartition,
          );
        }
      }

      stateFailureCode = AppErrorCode.syncPushStateInvalid;
      Future<void> push() async =>
          (
            :totalPushed,
            :writesAllowed,
            :writeBlockReason,
          ) = await _pushFullSync(
            runId,
            observation,
            progress,
            runtime,
            quarantinedRows,
            writesAllowed,
            writeBlockReason,
            totalPushed,
          );
      await push();

      stateFailureCode = AppErrorCode.syncPullStateInvalid;
      // Pull remote changes
      progress.setPhase(SyncStatusReason.downloadingChanges);

      final pullSw = Stopwatch()..start();
      AppLogger.instance.event(
        LogEvents.syncPullStarted,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'folderCount': LogValue.count(progress.remoteCounts['folder'] ?? 0),
          'conversationCount': LogValue.count(
            progress.remoteCounts['conversation'] ?? 0,
          ),
          'messageCount': LogValue.count(progress.remoteCounts['message'] ?? 0),
        },
      );
      final pullResult = await _pull.apply(
        onItemCompleted: progress.advance,
        runId: runId,
        committedHorizon: pullHorizon,
      );
      if (!pullResult.success) {
        // Structured block reasons must reach the caller intact. Wrapping them
        // in a StateError stringifies to "Bad state: <REASON>", which no
        // longer matches SyncBlockReason.isRetryable, so a transient block
        // would be finalized as a terminal failure.
        if (SyncBlockReason.isRetryable(pullResult.error)) {
          totalStopwatch.stop();
          return await _postSync.finalize(
            SyncRunSummary(
              totalPushed: totalPushed,
              totalPulled: totalPulled,
              totalConflicts: totalConflicts,
              remoteCleanupPendingCount:
                  await runtime?.refreshRemoteCleanupPendingCount() ?? 0,
              writeBlockReason: pullResult.error,
              pushDurationMs: progress.pushDurationMs,
              pullDurationMs: progress.pullDurationMs,
              attachmentDurationMs: progress.attachmentDurationMs,
              totalDurationMs: totalStopwatch.elapsedMilliseconds,
              writesAllowed: writesAllowed,
              runId: runId,
              quarantined: quarantinedRows,
              deferredDependencyCount: deferredDependencyKeys.length,
            ),
          );
        }
        throw pullResult.cause ??
            const SyncReasonException(SyncStatusReason.fullSyncFailed);
      }
      totalPulled += pullResult.pulledCount;
      totalConflicts += pullResult.conflictCount;
      noteQuarantined(pullResult.quarantined);
      pullSw.stop();
      progress.pullDurationMs = pullSw.elapsedMilliseconds;

      // Cleanup any orphaned local data (safety mechanism for cascade delete bugs)
      await _pull.cleanupOrphans();
      if (writesAllowed &&
          cloudKnown &&
          await UnsentImportRepair(
            _db,
            _queueManager,
            _encryption,
            _supabase,
            _ownershipGuard,
            _timeouts,
          ).run(runId, noteQuarantined)) {
        stateFailureCode = AppErrorCode.syncPushStateInvalid;
        await push();
      }

      stateFailureCode = AppErrorCode.syncAttachmentStateInvalid;
      // Sync attachments (battery-gated unless user-requested, with orphan
      // retry + scheduled cleanup).
      final attachmentCycle = await _attachments.runForFullSync(
        pulledItems: totalPulled,
        progress: progress,
        allowWrites: writesAllowed,
        userRequested: userRequested,
        runId: runId,
      );
      attachmentCycle.requireSuccessful();
      noteQuarantined(_attachments.downloadQuarantine);
      AppLogger.instance.event(
        LogEvents.syncPullOk,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'itemCount': LogValue.count(totalPulled),
          'elapsed': LogValue.elapsed(pullSw.elapsed),
          'conflictCount': LogValue.count(totalConflicts),
        },
      );

      if (runtime != null) {
        stateFailureCode = AppErrorCode.syncPullStateInvalid;
        final result = await runtime.pullPhase(
          RuntimeV2SyncPhase.dependents,
          pullHorizon!,
        );
        totalPulled += result.changedCount;
        unavailableDeviceReminders += result.unavailableDeviceReminders;
        deviceReminderRetryCount += result.deviceReminderRetryCount;
        noteQuarantined(result.quarantined);
        if (writesAllowed) {
          stateFailureCode = AppErrorCode.syncPushStateInvalid;
          final pushed = await runtime.pushPhase(
            RuntimeV2SyncPhase.dependents,
            beforeBatch: () => _maySend(this),
          );
          totalPushed += pushed.changedCount;
          if (pushed.writeBlockReason != null) {
            writeBlockReason = pushed.writeBlockReason;
            writesAllowed = false;
          } else if (pushed.changedCount > 0) {
            await _requireSyncOn();
            await _realtime.incrementVersion();
          }
        }
      }

      // Note: lastSyncTime is now updated per-entity-type in _pullConversations and _pullMessages
      // using server timestamps to avoid clock skew issues

      totalStopwatch.stop();
      stateFailureCode = AppErrorCode.syncFinalizeStateInvalid;
      return await _postSync.finalize(
        SyncRunSummary(
          totalPushed: totalPushed,
          totalPulled: totalPulled,
          totalConflicts: totalConflicts,
          remoteCleanupPendingCount:
              await runtime?.refreshRemoteCleanupPendingCount() ?? 0,
          writeBlockReason: writeBlockReason,
          unavailableDeviceReminders: unavailableDeviceReminders,
          deviceReminderRetryCount: deviceReminderRetryCount,
          pushDurationMs: progress.pushDurationMs,
          pullDurationMs: progress.pullDurationMs,
          attachmentDurationMs: progress.attachmentDurationMs,
          totalDurationMs: totalStopwatch.elapsedMilliseconds,
          writesAllowed: writesAllowed,
          runId: runId,
          quarantined: quarantinedRows,
          deferredDependencyCount: deferredDependencyKeys.length,
          attachmentCycle: attachmentCycle,
          releasedAttachmentHolds: _attachments.releasedDownloadHolds,
        ),
      );
    } catch (e, stackTrace) {
      totalStopwatch.stop();
      if (_state.stoppedCycle(e, runId) case final stopped?) return stopped;
      return _postSync.finalizeError(
        e,
        stackTrace,
        runId: runId,
        attachmentDurationMs: progress.attachmentDurationMs,
        stateFailureCode: stateFailureCode,
      );
    }
  }

  /// Push-only sync for background/lifecycle scenarios
  ///
  /// This is optimized for speed when the app is going to background:
  /// - Checks cloud account validity before draining uploads
  /// - Skips pull phase (we're pushing local changes, not downloading)
  /// - Skips attachment sync (too slow for background window)
  ///
  /// Use this when you have limited time (e.g., iOS 30-second background limit).
  Future<SyncResult> pushOnly() async {
    if (!_localAccountResetPending && await _explicitlyDisabled('push_only')) {
      return SyncResult(success: false);
    }
    final runId = SyncLog.newRunId();
    final preflightFailure = _pushOnlyPreflight(runId);
    if (preflightFailure != null) return preflightFailure;
    return _runPushOnlyPhases(runId);
  }

  Future<SyncResult> _runPushOnlyPhases(String runId) async {
    _state.acquireLock();
    int completedItems = 0;
    var pushedCount = 0;
    final pushStopwatch = Stopwatch()..start();
    final lastSyncTime = _state.currentStatus.lastSyncTime;
    void countDeferredPhase(int count) {
      pushedCount += count;
    }

    try {
      // Count under the lock so database restore/reset cannot race this read.
      final pendingCount = await _queueManager.getPendingCount();
      if (pendingCount == 0 && _runtimeV2Sync == null) {
        AppLogger.instance.event(
          LogEvents.syncPushOk,
          fields: {
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
            'mode': LogValue.token('push_only'),
            'pushedCount': LogValue.count(0),
          },
        );
        return SyncResult.success(pushedCount: 0);
      }

      final accountFailure = await _validateCloudAccountBeforeUpload(
        'pushOnly',
        runId: runId,
      );
      if (accountFailure != null) {
        _state.setStatus(
          SyncStatus(
            state: SyncState.error,
            reason: accountFailure.result.reason,
            errorMessage: accountFailure.result.error,
          ),
        );
        _state.releaseLock();
        final wipeAuthority = accountFailure.wipeAuthority;
        if (wipeAuthority != null) {
          final transitionFailure = await _completeCloudAccountWipeTransition(
            this,
            wipeAuthority,
          );
          if (transitionFailure != null) return transitionFailure;
        }
        return accountFailure.result;
      }

      if (!await _refreshArgon2idWriteGate()) {
        return SyncResult(success: false);
      }
      if (_ciphertextMigration.allWorkQuiescing) {
        _state.setStatus(
          SyncStatus(
            state: SyncState.idle,
            reason: SyncStatusReason.aadUpgradePreparing,
            pendingChanges: pendingCount,
          ),
        );
        return SyncResult.failureForReason(
          SyncStatusReason.aadUpgradePreparing,
        );
      }
      if (_ciphertextMigration.writesQuiescing) {
        _state.setStatus(
          SyncStatus(
            state: SyncState.idle,
            reason: SyncStatusReason.encryptionUpgradePreparing,
            pendingChanges: pendingCount,
          ),
        );
        return SyncResult.failureForReason(
          SyncStatusReason.encryptionUpgradePreparing,
        );
      }

      if (await _queueManager.hasAttemptedCreate()) {
        _state.setStatus(
          SyncStatus(
            state: SyncState.idle,
            reason: SyncStatusReason.recoveringUncertainUpload,
            pendingChanges: pendingCount,
          ),
        );
        AppLogger.instance.event(
          LogEvents.syncPushBlocked,
          fields: {
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
            'mode': LogValue.token('push_only'),
            'reason': LogValue.token('pull_reconciliation_required'),
          },
        );
        return SyncResult.failure('FULL_SYNC_REQUIRED');
      }

      AppLogger.instance.event(
        LogEvents.syncPushBatchStarted,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'mode': LogValue.token('push_only'),
          'pendingCount': LogValue.count(pendingCount),
        },
      );

      _state.setStatus(
        SyncStatus(
          state: SyncState.syncing,
          progress: 0,
          reason: SyncStatusReason.uploadingChanges,
          totalItems: pendingCount,
          completedItems: 0,
        ),
      );

      final runtime = _runtimeV2Sync;
      var runtimeResult = runtime == null
          ? const RuntimeV2SyncOutcome()
          : await runtime.reconcileDeviceTaskReminders();
      var pushResult = SyncResult.success();
      Future<void> pushChats() async {
        final projects = await runtime?.pushPhase(
          RuntimeV2SyncPhase.projects,
          onDeferred: countDeferredPhase,
          beforeBatch: () => _maySend(this),
        );
        if (projects != null) runtimeResult = runtimeResult.combine(projects);
        // This drain adds to what the earlier ones sent.
        runtimeResult = runtimeResult.combine(
          RuntimeV2SyncOutcome(changedCount: pushResult.pushedCount),
        );
        pushResult = runtimeResult.writeBlockReason != null
            ? SyncResult.failure(runtimeResult.writeBlockReason!)
            : await _push.drain(
                runId: runId,
                deferRefreshFailure: true,
                onItemCompleted: () {
                  completedItems++;
                  _state.setStatus(
                    _state.currentStatus.copyWith(
                      completedItems: completedItems,
                      progress: completedItems / pendingCount,
                    ),
                  );
                },
              );
        pushedCount = runtimeResult.changedCount + pushResult.pushedCount;
      }

      var allowed = true;
      var announced = 0;
      Future<void> announce() async {
        if (!pushResult.success || pushedCount <= announced) return;
        await _requireSyncOn();
        await _realtime.incrementVersion();
        announced = pushedCount;
      }

      await pushChats();
      if (pushResult.success && runtime != null) {
        final skills = await runtime.pushPhase(
          RuntimeV2SyncPhase.skills,
          onDeferred: countDeferredPhase,
          beforeBatch: () async =>
              (allowed = await _maySend(this, pushChats, announce)) &&
              pushResult.success,
        );
        runtimeResult = runtimeResult.combine(skills);
        pushedCount += skills.changedCount;
        if (allowed && pushResult.success && skills.writeBlockReason == null) {
          allowed = await _maySend(this, pushChats);
        }
      }
      if (deferredPushRefreshFailure(pushResult.cause) != null) {
        throw pushResult.cause!;
      }

      if (allowed &&
          pushResult.success &&
          runtimeResult.writeBlockReason == null &&
          runtime != null) {
        final dependents = await runtime.pushPhase(
          RuntimeV2SyncPhase.dependents,
          onDeferred: countDeferredPhase,
          beforeBatch: () async => allowed = await _maySend(this),
        );
        runtimeResult = runtimeResult.combine(dependents);
      }

      return await _finalizePushOnly(
        runId,
        runtime,
        runtimeResult,
        pushResult,
        announce: allowed,
      );
      // log-hygiene: ignore Both quick-push failure finalizers report the terminal event.
    } catch (e, stackTrace) {
      if (_state.stoppedCycle(e, runId) case final stopped?) return stopped;
      final refresh = deferredPushRefreshFailure(e);
      if (refresh == null) {
        return reportPushOnlyFailure(_state, runId, e, stackTrace);
      }
      return await finalizeDeferredPushOnlyFailure(
        state: _state,
        queue: _queueManager,
        runId: runId,
        refresh: refresh,
        cause: e,
        stopwatch: pushStopwatch,
        lastSyncTime: lastSyncTime,
        pushedCount: pushedCount,
      );
    } finally {
      _state.releaseLock();
    }
  }

  Future<void> _prepareFullSync(
    String runId,
    SyncProgressReporter progress,
  ) async {
    // Clear stale pendingSync flags on already-synced cost events
    // These are leftovers from before the enqueue-on-write fix
    final clearedCount = await _db.customUpdate(
      'UPDATE cost_events SET pending_sync = 0 '
      'WHERE pending_sync = 1 AND sync_id IS NOT NULL '
      "AND sync_id != ''",
      updateKind: UpdateKind.update,
    );
    if (clearedCount > 0) {
      logStaleCostFlagsCleared(runId, clearedCount);
    }

    await progress.initialize(
      attachmentSyncEnabled: false,
      countAttachments: () => _attachments.countPendingForProgress(runId),
    );

    final diagQueueOps = await _queueManager.getPendingOperations(limit: 100);
    AppLogger.instance.event(
      LogEvents.syncCycleAuditObserved,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'stage': LogValue.token('queue_snapshot'),
        'queueCount': LogValue.count(diagQueueOps.length),
      },
    );

    // Orphan scan: pendingSync=true WITHOUT queue entries
    final diagOrphanConvs = await _db
        .customSelect(
          'SELECT c.id, c.sync_id, c.local_revision FROM conversations c '
          'WHERE c.pending_sync = 1 AND c.is_deleted = 0 '
          'AND NOT EXISTS (SELECT 1 FROM sync_queue sq '
          'WHERE sq.entity_type = \'conversation\' AND sq.entity_id = c.id)',
        )
        .get();
    final diagOrphanMsgs = await _db
        .customSelect(
          'SELECT m.id, m.sync_id, m.local_revision, m.conversation_id '
          'FROM messages m '
          'WHERE m.pending_sync = 1 AND m.is_deleted = 0 '
          'AND NOT EXISTS (SELECT 1 FROM sync_queue sq '
          'WHERE sq.entity_type = \'message\' AND sq.entity_id = m.id)',
        )
        .get();
    final diagOrphanCosts = await _db
        .customSelect(
          'SELECT ce.id, ce.sync_id FROM cost_events ce '
          'WHERE ce.pending_sync = 1 '
          'AND NOT EXISTS (SELECT 1 FROM sync_queue sq '
          'WHERE sq.entity_type = \'cost_event\' AND sq.entity_id = ce.id)',
        )
        .get();

    AppLogger.instance.event(
      LogEvents.syncCycleAuditObserved,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'stage': LogValue.token('orphan_snapshot'),
        'conversationCount': LogValue.count(diagOrphanConvs.length),
        'messageCount': LogValue.count(diagOrphanMsgs.length),
        'costEventCount': LogValue.count(diagOrphanCosts.length),
      },
    );
    if (diagOrphanConvs.isNotEmpty) {
      for (final r in diagOrphanConvs) {
        AppLogger.instance.event(
          LogEvents.syncCycleAuditTrace,
          fields: {
            'entityType': LogValue.token('conversation'),
            'localRef': LogValue.ref(LogRef.rowId(r.read<int>('id'))),
            'syncRef': LogValue.ref(
              LogRef.uuid(r.readNullable<String>('sync_id')),
            ),
            'revision': LogValue.number(r.read<int>('local_revision')),
          },
        );
      }
    }
    if (diagOrphanMsgs.isNotEmpty) {
      for (final r in diagOrphanMsgs.take(20)) {
        AppLogger.instance.event(
          LogEvents.syncCycleAuditTrace,
          fields: {
            'entityType': LogValue.token('message'),
            'localRef': LogValue.ref(LogRef.rowId(r.read<int>('id'))),
            'syncRef': LogValue.ref(
              LogRef.uuid(r.readNullable<String>('sync_id')),
            ),
            'parentRef': LogValue.ref(
              LogRef.rowId(r.read<int>('conversation_id')),
            ),
            'revision': LogValue.number(r.read<int>('local_revision')),
          },
        );
      }
      if (diagOrphanMsgs.length > 20) {
        AppLogger.instance.event(
          LogEvents.syncCycleAuditTrace,
          fields: {
            'entityType': LogValue.token('message'),
            'omittedCount': LogValue.count(diagOrphanMsgs.length - 20),
          },
        );
      }
    }
    logCursorSnapshot(runId, progress);
  }

  Future<({int totalPushed, bool writesAllowed, String? writeBlockReason})>
  _pushFullSync(
    String runId,
    _SyncCycleObservation observation,
    SyncProgressReporter progress,
    RuntimeV2SyncService? runtime,
    List<SyncQuarantinedRow> quarantinedRows,
    bool writesAllowed,
    String? writeBlockReason,
    int totalPushed,
  ) async {
    var unannounced = 0;
    // Notify other devices via realtime sync_version bump
    Future<void> announce() async {
      if (!writesAllowed || unannounced == 0) return;
      await _requireSyncOn();
      await _realtime.incrementVersion();
      unannounced = 0;
    }

    if (writesAllowed) {
      progress.setPhase(SyncStatusReason.uploadingChanges);

      final pushSw = Stopwatch()..start();
      AppLogger.instance.event(
        LogEvents.syncPushBatchStarted,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'itemCount': LogValue.count(progress.pendingBefore),
        },
      );
      void count(int pushed, String? blockReason) {
        totalPushed += pushed;
        unannounced += pushed;
        if (blockReason == null) return;
        // The server refused this account's writes: send nothing more in this
        // cycle, but still pull, so the person can retrieve data.
        writeBlockReason = blockReason;
        writesAllowed = false;
      }

      Future<void> pushChats() async {
        final held = {for (final row in quarantinedRows) row.entityType};
        final projects = await runtime?.pushPhase(
          RuntimeV2SyncPhase.projects,
          beforeBatch: () => _maySend(this),
        );
        final chats = projects?.writeBlockReason == null
            ? await _push.drain(
                onItemCompleted: progress.advance,
                onItemQueued: progress.noteItemQueued,
                runId: runId,
                heldEntityTypes: held,
              )
            : SyncResult.failure(projects!.writeBlockReason!);
        observation.revisionConflictCount += chats.conflictCount;
        if (!chats.success) {
          if (chats.error == 'REVISION_CONFLICT') {
            await _cursors.clearFor(chats.conflictedEntityTypes);
          } else if (chats.writeDenial == null) {
            throw chats.cause ??
                const SyncReasonException(SyncStatusReason.pushFailed);
          }
          reportFullSyncPushStopped(runId, chats.error);
        }
        count(projects?.changedCount ?? 0, null);
        count(chats.pushedCount, chats.writeDenial);
      }

      await pushChats();
      if (runtime != null && writesAllowed) {
        final skills = await runtime.pushPhase(
          RuntimeV2SyncPhase.skills,
          beforeBatch: () async => writesAllowed =
              await _maySend(this, pushChats, announce) && writesAllowed,
        );
        count(skills.changedCount, skills.writeBlockReason);
        if (writesAllowed) {
          writesAllowed = await _maySend(this, pushChats) && writesAllowed;
        }
      }
      // Account for pushed items that will reappear in pull phase
      // (server returns them with updated_at > lastSyncTime; pull dedup
      // skips insertion but still calls onItemCompleted for progress)
      progress.notePushedItemsWillEcho(totalPushed);

      pushSw.stop();
      progress.pushDurationMs = pushSw.elapsedMilliseconds;
      AppLogger.instance.event(
        LogEvents.syncPushBatchOk,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'itemCount': LogValue.count(totalPushed),
          'elapsed': LogValue.elapsed(pushSw.elapsed),
        },
      );
    } else {
      progress.setPhase(SyncStatusReason.downloadingChanges);
    }

    await announce();

    return (
      totalPushed: totalPushed,
      writesAllowed: writesAllowed,
      writeBlockReason: writeBlockReason,
    );
  }

  SyncResult? _pushOnlyPreflight(String runId) {
    AppLogger.instance.event(
      LogEvents.syncPushObserved,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'mode': LogValue.token('push_only'),
        'state': LogValue.token('invoked'),
        'isReady': LogValue.flag(isReady),
        'isSyncing': LogValue.flag(_state.isSyncing),
        'isWiping': LogValue.flag(isWiping),
      },
    );

    final ownershipFailure = _ownershipFailureResult();
    if (ownershipFailure != null) return ownershipFailure;

    if (isWiping) {
      AppLogger.instance.event(
        LogEvents.syncPushBlocked,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'mode': LogValue.token('push_only'),
          'reason': LogValue.token('wipe_in_progress'),
        },
      );
      return SyncResult.failure('Cloud data wipe in progress');
    }

    if (_state.isSyncing) {
      AppLogger.instance.event(
        LogEvents.syncPushBlocked,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'mode': LogValue.token('push_only'),
          'reason': LogValue.token('already_in_progress'),
        },
      );
      return SyncResult.failure(SyncBlockReason.alreadyInProgress);
    }

    if (!isReady) {
      AppLogger.instance.event(
        LogEvents.syncPushBlocked,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'mode': LogValue.token('push_only'),
          'reason': LogValue.token('not_ready'),
          'authenticated': LogValue.flag(_auth.isAuthenticated),
          'encryptionReady': LogValue.flag(_encryption.isInitialized),
        },
      );
      return SyncResult.failure('Sync not configured');
    }

    final writeAccess = _syncWriteAccess();
    if (writeAccess != EntitlementDecision.granted) {
      final reason = writeAccess == EntitlementDecision.denied
          ? resolveWriteDenialBlockReason(
              SyncBlockReason.subscriptionRequired,
              source: 'entitlement_push_only',
            )
          : SyncBlockReason.entitlementUnverified;
      AppLogger.instance.event(
        LogEvents.syncPushBlocked,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'mode': LogValue.token('push_only'),
          'reason': LogValue.name(writeAccess),
        },
      );
      if (writeAccess == EntitlementDecision.denied) {
        final statusReason = writeDenialStatusReason(reason);
        _healthMonitor.recordFailure(reason: reason);
        _state.setStatus(
          SyncStatus(
            state: SyncState.error,
            reason: statusReason,
            errorMessage: statusReason.code,
          ),
        );
        return SyncResult.failureForReason(statusReason);
      }
      return SyncResult.failure(reason);
    }

    return null;
  }

  Future<SyncResult> _finalizePushOnly(
    String runId,
    RuntimeV2SyncService? runtime,
    RuntimeV2SyncOutcome runtimeResult,
    SyncResult pushResult, {
    required bool announce,
  }) async {
    final runtimePushed = runtimeResult.changedCount;
    final repairRequiredCount = await _queueManager.getRepairRequiredCount();
    Future<SyncRemainingWork> readRemainingWork() async => SyncRemainingWork(
      localChanges: await _queueManager.getPendingCount(),
      serverCleanup: await runtime?.refreshRemoteCleanupPendingCount() ?? 0,
      reminderRetries: runtimeResult.deviceReminderRetryCount,
    );
    final writeBlock = runtimeResult.writeBlockReason ?? pushResult.error;
    if (writeBlock == SyncBlockReason.subscriptionRequired ||
        writeBlock == SyncBlockReason.serverWriteDenied) {
      final reason = writeDenialStatusReason(writeBlock);
      final remainingWork = await readRemainingWork();
      await _requireSyncOn();
      final remainingCount = remainingWork.pending;
      _healthMonitor.recordFailure(reason: reason.code);
      _state.setStatus(
        SyncStatus(
          remainingWork: remainingWork,
          unavailableDeviceReminders: runtimeResult.unavailableDeviceReminders,
          repairRequiredCount: repairRequiredCount,
          state: SyncState.error,
          reason: reason,
          errorMessage: reason.code,
          pendingChanges: remainingCount,
        ),
      );
      return SyncResult.failureForReason(
        reason,
        remainingWork: remainingWork,
        unavailableDeviceReminders: runtimeResult.unavailableDeviceReminders,
        repairRequiredCount: repairRequiredCount,
        pushedCount: pushResult.pushedCount + runtimePushed,
        conflictedEntityTypes: pushResult.conflictedEntityTypes,
      );
    }

    // Notify other devices via realtime sync_version bump
    if (announce && pushResult.pushedCount + runtimePushed > 0) {
      await _requireSyncOn();
      await _realtime.incrementVersion();
    }

    final remainingWork = await readRemainingWork();
    await _requireSyncOn();
    final remainingCount = remainingWork.pending;

    final pendingReason = !pushResult.success
        ? pushResult.reason ?? SyncStatusReason.pendingRetry
        : repairRequiredCount > 0
        ? SyncStatusReason.localRepairRequired
        : SyncStatusReason.pendingRetry;
    if (remainingCount > 0 || repairRequiredCount > 0) {
      _state.setStatus(
        SyncStatus(
          remainingWork: remainingWork,
          unavailableDeviceReminders: runtimeResult.unavailableDeviceReminders,
          repairRequiredCount: repairRequiredCount,
          state: repairRequiredCount > 0
              ? SyncState.error
              : pendingReason == SyncStatusReason.networkErrorWillRetry
              ? SyncState.offline
              : SyncState.idle,
          reason: pendingReason,
          pendingChanges: remainingCount,
          lastSyncTime: DateTime.now(),
        ),
      );
    } else {
      _state.setStatus(
        SyncStatus(
          remainingWork: remainingWork,
          unavailableDeviceReminders: runtimeResult.unavailableDeviceReminders,
          repairRequiredCount: repairRequiredCount,
          state: SyncState.idle,
          progress: 1.0,
          reason: SyncStatusReason.complete,
          pendingChanges: 0,
          lastSyncTime: DateTime.now(),
        ),
      );
    }

    AppLogger.instance.event(
      remainingCount > 0 ? LogEvents.syncPushDegraded : LogEvents.syncPushOk,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'mode': LogValue.token('push_only'),
        'pushedCount': LogValue.count(pushResult.pushedCount + runtimePushed),
        'remainingCount': LogValue.count(remainingCount),
        'localChanges': LogValue.count(remainingWork.localChanges),
        'serverCleanup': LogValue.count(remainingWork.serverCleanup),
        'reminderRetries': LogValue.count(remainingWork.reminderRetries),
        'deferredDependencies': LogValue.count(
          remainingWork.deferredDependencies,
        ),
      },
    );

    if (remainingCount > 0 || repairRequiredCount > 0) {
      return SyncResult(
        remainingWork: remainingWork,
        success: false,
        pushedCount: pushResult.pushedCount + runtimePushed,
        pulledCount: pushResult.pulledCount,
        conflictCount: pushResult.conflictCount,
        unavailableDeviceReminders: runtimeResult.unavailableDeviceReminders,
        repairRequiredCount: repairRequiredCount,
        remainingPendingCount: remainingCount,
        reason: pendingReason,
        error: pushResult.success
            ? pendingReason.code
            : pushResult.error ?? pendingReason.code,
        conflictedEntityTypes: pushResult.conflictedEntityTypes,
      );
    }
    return SyncResult(
      remainingWork: remainingWork,
      unavailableDeviceReminders: runtimeResult.unavailableDeviceReminders,
      repairRequiredCount: repairRequiredCount,
      success: pushResult.success,
      pushedCount: pushResult.pushedCount + runtimePushed,
      pulledCount: pushResult.pulledCount,
      conflictCount: pushResult.conflictCount,
      remainingPendingCount: pushResult.remainingPendingCount,
      reason: pushResult.reason,
      error: pushResult.error,
      conflictedEntityTypes: pushResult.conflictedEntityTypes,
      quarantined: pushResult.quarantined,
    );
  }

  /// Force full resync (re-pull everything)
  Future<SyncResult> forceResync() async {
    final ownershipFailure = _ownershipFailureResult();
    if (ownershipFailure != null) return ownershipFailure;
    if (isWiping || _state.isSyncing) {
      return SyncResult.failure(
        'Sync unavailable while another operation runs',
      );
    }

    _state.acquireLock();
    try {
      await _cursors.clearAll();
    } catch (error) {
      return SyncResult.failureForReason(
        SyncStatusReason.forceResyncFailed,
        detail: syncDiagnosticDetail(
          SyncLog.unwrapCause(error),
          fallback: SyncLog.errorSummary(error),
        ),
      );
    } finally {
      _state.releaseLock();
    }
    return sync();
  }

  /// Persists and pushes a monotonic read marker under the sync lock.
  Future<void> syncLastReadAt(int conversationId, {DateTime? readAt}) async {
    // A blocked merge must still persist the local marker and its retry intent.
    // The helper's not-ready path does both without touching the server.
    await _readStatus().push(conversationId, readAt: readAt);
  }

  /// Quiesce a retired provider before closing its state streams.
  Future<void> retirePartitionOwner() async {
    try {
      await beginLocalDataPartitionSwitch();
      dispose();
      AppLogger.instance.event(
        LogEvents.syncEngineActivityObserved,
        fields: {'state': LogValue.token('owner_retired')},
      );
    } catch (error, stackTrace) {
      // A failed join leaves the old owner blocked; never close streams beneath
      // admitted work. The partition controller owns retrying failed quiescence.
      AppLogger.instance.event(
        LogEvents.syncEngineActivityDegraded,
        fields: {
          ...asyncFailureFields(
            error,
            source: 'sync_providers',
            operation: 'owner_retirement',
            category: 'sync',
          ),
          'step': LogValue.token('owner_retirement'),
        },
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Dispose resources
  void dispose() {
    _state.dispose();
  }

  SyncResult? _ownershipFailureResult() {
    try {
      _ownershipGuard.requireOwnedAuthenticatedPartition();
      return null;
    } on SyncOwnershipException catch (error) {
      AppLogger.instance.event(
        LogEvents.syncCycleBlocked,
        fields: {
          'reason': LogValue.name(error.failure),
          'stage': LogValue.token('ownership_guard'),
        },
        error: error,
      );
      return SyncResult.failure(
        'LOCAL_DATA_OWNERSHIP_REJECTED:${error.failure.name}',
      );
    }
  }
}
