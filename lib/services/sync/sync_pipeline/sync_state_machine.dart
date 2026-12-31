// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../analytics/sentry_service.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../attachment_sync_operation.dart';
import '../sync_service.dart'
    show
        SyncReasonException,
        SyncResult,
        SyncState,
        SyncStatus,
        SyncStatusReason,
        deviceSyncStopped;

/// Owns the cross-cutting sync state guards and the broadcast status stream.
///
/// One instance per `SyncService`. Every pipeline (push, pull, realtime) holds
/// a reference and routes status updates and lock acquisition through this
/// class — the `_isSyncing` re-entry guard, the `_isWiping` blocker, the
/// current `SyncStatus`, and the broadcast `statusStream` all live here.
///
/// ### Lock semantics
///
/// [acquireLock] sets the in-progress flag. Callers MUST check [isSyncing]
/// (and typically [isWiping]) first, then call [acquireLock] before any
/// `await`, then guarantee a matching [releaseLock] in a `finally` block.
/// This mirrors the original inline pattern in `sync()` / `pushOnly()`.
///
/// ### Status stream
///
/// `statusStream` is a broadcast stream. [setStatus] writes the latest
/// `SyncStatus`, updates the in-memory snapshot, and tags Sentry with the
/// state name (for breadcrumbs in error reports). Multiple listeners are
/// safe; the chat screen, settings, and the scheduler all subscribe.
///
/// ### Wipe propagation
///
/// [setWiping] only flips the internal flag. The orchestrator's public
/// `setWiping(bool)` chains: state machine → `AttachmentSyncService.setWiping`.
/// The state machine intentionally does not know about attachment sync —
/// that's a separate concern wired by the orchestrator.
///
/// See `docs/sync_protocol.md` for the end-to-end push/pull mental model.
class SyncStateMachine {
  final _reportedFailureRefs = <String>{};
  final SentryService _sentry;
  final StreamController<SyncStatus> _statusController =
      StreamController<SyncStatus>.broadcast();
  final StreamController<bool> _activityController =
      StreamController<bool>.broadcast();

  SyncStatus _currentStatus = SyncStatus(state: SyncState.idle);
  bool _isSyncing = false;
  bool _isWiping = false;
  Completer<void>? _idleCompleter;

  SyncStateMachine(this._sentry);

  /// Broadcast stream of status changes. Multiple listeners are supported.
  Stream<SyncStatus> get statusStream => _statusController.stream;

  /// Broadcast stream of authoritative sync-lock activity changes.
  Stream<bool> get activityStream => _activityController.stream;

  /// In-memory snapshot of the latest status.
  SyncStatus get currentStatus => _currentStatus;

  /// Sync re-entry guard. `true` between [acquireLock] and [releaseLock].
  bool get isSyncing => _isSyncing;

  /// Wipe guard. While `true`, sync/push operations must short-circuit.
  bool get isWiping => _isWiping;

  /// Take the sync lock. Caller is responsible for checking [isSyncing] and
  /// [isWiping] first; this call assumes both are `false`. Must be paired
  /// with [releaseLock] in a `finally` block.
  void acquireLock() {
    if (_isSyncing) return;
    _isSyncing = true;
    _idleCompleter = Completer<void>();
    _activityController.add(true);
  }

  /// Release the sync lock. Safe to call even if [acquireLock] failed.
  void releaseLock() {
    if (!_isSyncing) return;
    _isSyncing = false;
    _idleCompleter?.complete();
    _idleCompleter = null;
    _activityController.add(false);
  }

  Future<void> waitUntilIdle() {
    return _idleCompleter?.future ?? Future<void>.value();
  }

  /// Set the wipe flag. The orchestrator chains attachment-service
  /// propagation on top of this; this method only flips the internal flag.
  void setWiping(bool wiping) {
    _isWiping = wiping;
  }

  void clearCancelledCycleProgress() {
    final previous = _currentStatus;
    // The switch, or the failure to read it, ended the cycle and stays shown.
    if (previous.state case SyncState.disabled || SyncState.error) return;
    setStatus(
      SyncStatus(
        state: SyncState.idle,
        lastSyncTime: previous.lastSyncTime,
        pendingChanges: previous.pendingChanges,
        remainingWork: previous.remainingWork,
        repairRequiredCount: previous.repairRequiredCount,
      ),
    );
  }

  /// Publish a new status: update snapshot, broadcast on the stream, and
  /// tag Sentry with the state name. Replaces the old `_updateStatus`.
  void setStatus(SyncStatus status) {
    if ((status.state == SyncState.error ||
            status.state == SyncState.offline) &&
        _reportedFailureRefs.add(status.diagnosticFailureRef)) {
      final reason = status.reason ?? SyncStatusReason.fullSyncFailed;
      AppLogger.instance.event(
        status.state == SyncState.offline
            ? LogEvents.syncStatusObserved
            : LogEvents.syncStatusDegraded,
        fields: {
          'sourceFailureRef': LogValue.token(status.diagnosticFailureRef),
          'reason': LogValue.name(reason),
          'errorCode': LogValue.errorCode(reason.code),
          'state': LogValue.name(status.state),
        },
        error: SyncReasonException(reason),
      );
    }
    _currentStatus = status;
    _statusController.add(status);
    _sentry.setTag('sync_state', status.state.name);
  }

  /// Close the broadcast stream. Called from `SyncService.dispose()`.
  void dispose() {
    _statusController.close();
    _activityController.close();
  }
}

extension SyncCycleStop on SyncStateMachine {
  /// Ends a cycle that was told to stop instead of failing, or returns null.
  SyncResult? stoppedCycle(Object error, String runId) {
    if (identical(error, deviceSyncStopped)) return SyncResult(success: false);
    if (!identical(error, AttachmentSyncOperation.cancelled)) return null;
    AttachmentSyncOperation.reportCancellation(runId);
    clearCancelledCycleProgress();
    return SyncResult.failure('Attachment phase retired');
  }

  void setConsentUnreadable() {
    if (currentStatus.state == SyncState.error &&
        currentStatus.reason == SyncStatusReason.fullSyncFailed) {
      return;
    }
    setStatus(
      SyncStatus(
        state: SyncState.error,
        reason: SyncStatusReason.fullSyncFailed,
      ),
    );
  }
}
