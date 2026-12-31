// SPDX-License-Identifier: MIT
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'attachment_download_failure.dart';
import 'attachment_sync_operation.dart';
import 'attachment_sync_service.dart'
    show AttachmentCycleResult, AttachmentSyncFailure, isAttachmentCycleTimeout;
import 'remote_blob_store.dart';
import 'runtime_v2_sync_service.dart';
import 'sync_auth_service.dart';
import 'sync_health_monitor.dart';
import 'sync_identity_guard.dart';
import 'sync_log.dart';
import 'sync_pipeline/attachment_sync_orchestrator.dart';
import 'sync_pipeline/post_sync_hooks.dart';
import 'sync_pipeline/pull_pipeline.dart';
import 'sync_pipeline/realtime_subscription.dart';
import 'sync_pipeline/sync_state_machine.dart';
import 'sync_queue_manager.dart';
import 'sync_types.dart';

/// Runs realtime-triggered pull cycles and coordinates their subscription.
class RealtimeSyncTrigger {
  RealtimeSyncTrigger({
    required SyncIdentityGuard ownershipGuard,
    required RealtimeSubscription realtime,
    required SyncStateMachine state,
    required SyncAuthService auth,
    required RuntimeV2SyncService? runtimeV2Sync,
    required PullPipeline pull,
    required AttachmentSyncOrchestrator attachments,
    required PostSyncHooks postSync,
    required SyncQueueManager queueManager,
    required SyncHealthMonitor healthMonitor,
    required bool Function() reconciliationPending,
    required bool Function() localAccountResetPending,
    required Future<bool> Function(String trigger) explicitlyDisabled,
  }) : _ownershipGuard = ownershipGuard,
       _realtime = realtime,
       _state = state,
       _auth = auth,
       _runtimeV2Sync = runtimeV2Sync,
       _pull = pull,
       _attachments = attachments,
       _postSync = postSync,
       _queueManager = queueManager,
       _healthMonitor = healthMonitor,
       _reconciliationPending = reconciliationPending,
       _localAccountResetPending = localAccountResetPending,
       _explicitlyDisabled = explicitlyDisabled;

  final SyncIdentityGuard _ownershipGuard;
  final RealtimeSubscription _realtime;
  final SyncStateMachine _state;
  final SyncAuthService _auth;
  final RuntimeV2SyncService? _runtimeV2Sync;
  final PullPipeline _pull;
  final AttachmentSyncOrchestrator _attachments;
  final PostSyncHooks _postSync;
  final SyncQueueManager _queueManager;
  final SyncHealthMonitor _healthMonitor;
  final bool Function() _reconciliationPending;
  final bool Function() _localAccountResetPending;
  bool get _isWiping => _state.isWiping || _localAccountResetPending();
  final Future<bool> Function(String trigger) _explicitlyDisabled;

  /// Subscribe to realtime cross-device sync notifications.
  Future<bool> subscribeToRealtimeUpdates() async {
    _ownershipGuard.requireOwnedAuthenticatedPartition();
    if (_reconciliationPending()) {
      AppLogger.instance.event(
        LogEvents.syncRealtimeSubscribeBlocked,
        fields: {'reason': LogValue.token('initial_reconciliation')},
      );
      return false;
    }
    if (!_localAccountResetPending()) return _realtime.subscribe();
    // Ordinary work and attachments stay fenced while activation connects.
    _state.setWiping(false);
    try {
      return await _realtime.subscribe();
    } finally {
      if (_localAccountResetPending()) _state.setWiping(true);
    }
  }

  /// Unsubscribe from realtime updates (call on logout).
  Future<void> unsubscribeFromRealtime() => _realtime.unsubscribe();

  /// Reset realtime reconnection state (call when network is restored).
  void resetRealtimeRetries() => _realtime.resetRetries();

  /// The running sync may have read before this notice's rows landed, so one
  /// more pull follows it, however many notices came meanwhile.
  Future<void> _pullOnceIdle() async {
    if (_realtime.pullOwed) return;
    _realtime.pullOwed = true;
    await _state.waitUntilIdle();
    final owed = _realtime.pullOwed && _ownershipGuard.permitsSync;
    _realtime.pullOwed = false;
    if (owed) await triggerPull();
  }

  /// Run a pull cycle in response to a realtime version-increase notification.
  /// Includes attachment sync and post-sync callback to match the full
  /// sync behaviour.
  Future<void> triggerPull() async {
    if (await _explicitlyDisabled('realtime_pull')) return;
    _ownershipGuard.requireOwnedAuthenticatedPartition();
    final runId = SyncLog.newRunId();
    if (_reconciliationPending() || _isWiping || _state.isSyncing) {
      AppLogger.instance.event(
        LogEvents.syncPullTrace,
        fields: {
          'trigger': LogValue.token('realtime'),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'reason': LogValue.token(
            _reconciliationPending()
                ? 'initial_reconciliation'
                : _isWiping
                ? 'database_operation'
                : 'already_in_progress',
          ),
        },
      );
      if (!_reconciliationPending() && !_isWiping) await _pullOnceIdle();
      return;
    }

    final stopwatch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.syncPullStarted,
      fields: {
        'trigger': LogValue.token('realtime'),
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
      },
    );
    _state.setStatus(
      _state.currentStatus.copyWith(
        state: SyncState.syncing,
        reason: SyncStatusReason.syncing,
      ),
    );

    try {
      _state.acquireLock();
      if (!await _auth.bootstrapCiphertextSession()) {
        throw const SyncReasonException(
          SyncStatusReason.accountValidityCheckFailed,
        );
      }
      final runtime = _runtimeV2Sync;
      final horizon = await runtime?.capturePullHorizon();
      var runtimeResult = runtime == null
          ? const RuntimeV2SyncOutcome()
          : await runtime.pullPhase(RuntimeV2SyncPhase.parents, horizon!);
      final result = await _pull.apply(runId: runId, committedHorizon: horizon);
      if (!result.success) {
        throw StateError(result.error ?? 'Realtime pull failed');
      }
      if (result.isDegraded) {
        // `SyncResult.partial` is deliberately success:true so the remaining
        // phases still run, but the realtime path would otherwise finish as
        // "Realtime pull complete" and leave the unapplied rows invisible
        // until a scheduled cycle happened to notice them.
        AppLogger.instance.event(
          LogEvents.syncPullDegraded,
          fields: {
            'trigger': LogValue.token('realtime'),
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
            'quarantinedCount': LogValue.count(result.quarantined.length),
          },
        );
        _healthMonitor.recordFailure(
          reason:
              '${result.quarantined.length} unapplied '
              '${result.quarantined.length == 1 ? 'row' : 'rows'} '
              '(realtime); first: ${result.quarantined.first}',
        );
      }

      // Also sync attachments if enabled and battery allows.
      // Skip on low battery to preserve power during realtime updates.
      // Sync may have gone off while the rows came in; transfers also upload.
      final attachmentCycle = await _explicitlyDisabled('realtime_pull')
          ? const AttachmentCycleResult.skipped()
          : await _attachments.runForRealtime(runId: runId);
      attachmentCycle.requireSuccessful();
      if (runtime != null) {
        runtimeResult = runtimeResult.combine(
          await runtime.pullPhase(RuntimeV2SyncPhase.dependents, horizon!),
        );
      }

      if (await _explicitlyDisabled('realtime_pull')) return;
      await _postSync.runCallbackForRealtime();
      final cleanupPending =
          await runtime?.refreshRemoteCleanupPendingCount() ?? 0;

      final remainingWork = SyncRemainingWork(
        localChanges: await _queueManager.getPendingCount(),
        serverCleanup: cleanupPending,
        reminderRetries: runtimeResult.deviceReminderRetryCount,
        deferredDependencies: runtimeResult.deferredCount,
      );
      final repairRequiredCount = await _queueManager.getRepairRequiredCount();
      final damaged = result.isDegraded || runtimeResult.failedCount > 0;
      if (await _explicitlyDisabled('realtime_pull')) return;
      _state.setStatus(
        _state.currentStatus.copyWith(
          remainingWork: remainingWork,
          repairRequiredCount: repairRequiredCount,
          state: damaged || repairRequiredCount > 0
              ? SyncState.error
              : remainingWork.pending > 0
              ? SyncState.offline
              : SyncState.idle,
          reason: damaged
              ? SyncStatusReason.quarantinedItems
              : repairRequiredCount > 0
              ? SyncStatusReason.localRepairRequired
              : remainingWork.pending > 0
              ? runtimeResult.deferredCount > 0
                    ? SyncStatusReason.pendingDependencies
                    : SyncStatusReason.pendingRetry
              : SyncStatusReason.complete,
          unavailableDeviceReminders: runtimeResult.unavailableDeviceReminders,
          pendingChanges: remainingWork.pending,
          lastSyncTime: DateTime.now(),
          message: null,
        ),
      );

      AppLogger.instance.event(
        LogEvents.syncPullOk,
        fields: {
          'trigger': LogValue.token('realtime'),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'pulledCount': LogValue.count(result.pulledCount),
          'serverCleanup': LogValue.count(remainingWork.serverCleanup),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
          'remainingCount': LogValue.count(remainingWork.pending),
        },
      );
    } catch (e) {
      if (identical(e, AttachmentSyncOperation.cancelled)) {
        AttachmentSyncOperation.reportCancellation(runId);
        _state.clearCancelledCycleProgress();
        return;
      }
      final cause = SyncLog.unwrapCause(e);
      final detail = syncDiagnosticDetail(
        cause,
        fallback: SyncLog.errorSummary(e),
      );
      final timedOut = isAttachmentCycleTimeout(cause);
      final offline = !timedOut && _isOfflineDownload(cause);
      final reason = offline
          ? SyncStatusReason.networkErrorWillRetry
          : cause is SyncReasonException
          ? cause.reason
          : SyncStatusReason.realtimePullFailed;
      AppLogger.instance.event(
        timedOut
            ? LogEvents.syncPullTimedOut
            : offline
            ? LogEvents.syncPullDegraded
            : LogEvents.syncPullFailed,
        fields: {
          'trigger': LogValue.token('realtime'),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
          'reason': LogValue.name(reason),
        },
        error: _attachmentDiagnosticError(cause),
      );
      _healthMonitor.recordFailure(reason: detail);
      _state.setStatus(
        _state.currentStatus.copyWith(
          state: offline ? SyncState.offline : SyncState.error,
          reason: reason,
          message: null,
          errorMessage: detail,
        ),
      );
    } finally {
      _state.releaseLock();
    }
  }
}

bool _isOfflineDownload(Object error) {
  if (error case RemoteBlobStoreException(
    action: RemoteBlobAction.get || RemoteBlobAction.signDownload,
  )) {
    return _isNonTimeoutOfflineBlob(error);
  }
  final cause = error is AttachmentSyncFailure
      ? SyncLog.unwrapCause(error.cause)
      : error;
  return switch (cause) {
    AttachmentDownloadFailure(
      timedOut: false,
      cause: final RemoteBlobStoreException blob,
    ) =>
      _isNonTimeoutOfflineBlob(blob),
    _ => false,
  };
}

bool _isNonTimeoutOfflineBlob(RemoteBlobStoreException blob) =>
    !blob.timedOut && blob.knownOffline;

Object _attachmentDiagnosticError(Object error) {
  if (error is AttachmentSyncFailure) {
    final cause = AttachmentDownloadFailure.forDiagnostics(error.cause);
    return identical(cause, error.cause)
        ? error
        : AttachmentSyncFailure(error.message, cause: cause);
  }
  return AttachmentDownloadFailure.forDiagnostics(error);
}
