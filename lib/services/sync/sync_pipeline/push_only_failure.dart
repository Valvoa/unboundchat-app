// SPDX-License-Identifier: MIT
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/errors/exceptions.dart';
import '../../logging/app_logger.dart';
import '../../logging/failure_diagnostics.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../sync_log.dart';
import '../sync_queue_manager.dart';
import '../sync_types.dart';
import 'sync_state_machine.dart';

/// Reports and projects an ordinary quick-push failure.
SyncResult reportPushOnlyFailure(
  SyncStateMachine state,
  String runId,
  Object e,
  StackTrace stackTrace,
) {
  final detail = syncDiagnosticDetail(
    SyncLog.unwrapCause(e),
    fallback: SyncLog.errorSummary(e),
  );
  AppLogger.instance.event(
    LogEvents.syncPushFailed,
    fields: {
      'runRef': LogValue.ref(SyncLog.runRef(runId)),
      'mode': LogValue.token('push_only'),
    },
    error: SyncLog.unwrapCause(e),
    stackTrace: stackTrace,
  );

  state.setStatus(
    SyncStatus(
      state: SyncState.error,
      reason: SyncStatusReason.pushFailed,
      errorMessage: detail,
    ),
  );

  return SyncResult.failureForReason(
    SyncStatusReason.pushFailed,
    detail: detail,
  );
}

/// Finalizes a deferred quick push using only local queue state.
Future<SyncResult> finalizeDeferredPushOnlyFailure({
  required SyncStateMachine state,
  required SyncQueueManager queue,
  required String runId,
  required AuthException refresh,
  required Object cause,
  required Stopwatch stopwatch,
  required DateTime? lastSyncTime,
  required int pushedCount,
}) async {
  final int pending;
  final int repairRequired;
  try {
    pending = await queue.getPendingCount();
    repairRequired = await queue.getRepairRequiredCount();
  } catch (error, stackTrace) {
    const code = AppErrorCode.syncQueueDatabaseFailed;
    const reason = SyncStatusReason.pushFailed;
    stopwatch.stop();
    AppLogger.instance.event(
      LogEvents.syncPushFailed,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'mode': LogValue.token('push_only'),
        'errorCode': LogValue.errorCode(code),
        'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
      },
      error: SyncLog.unwrapCause(error),
      stackTrace: stackTrace,
    );
    state.setStatus(
      SyncStatus(state: SyncState.error, reason: reason, errorMessage: code),
    );
    return SyncResult.failureForReason(reason, detail: code);
  }
  final remaining = SyncRemainingWork(localChanges: pending);
  const reason = SyncStatusReason.pendingRetry;
  final diagnostic = FailureDiagnostic.authentication(refresh);
  stopwatch.stop();
  AppLogger.instance.event(
    LogEvents.syncPushDegraded,
    fields: {
      'runRef': LogValue.ref(SyncLog.runRef(runId)),
      'mode': LogValue.token('push_only'),
      'reason': LogValue.token(reason.code),
      'errorCode': LogValue.errorCode(reason.code),
      'failureCategory': LogValue.token(diagnostic.reason),
      'httpStatus': LogValue.count(diagnostic.statusCode!),
      'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
      'remainingCount': LogValue.count(pending),
      'pushedCount': LogValue.count(pushedCount),
    },
  );
  state.setStatus(
    SyncStatus(
      state: SyncState.idle,
      reason: reason,
      pendingChanges: pending,
      repairRequiredCount: repairRequired,
      remainingWork: remaining,
      lastSyncTime: lastSyncTime,
    ),
  );
  return SyncResult(
    success: false,
    reason: reason,
    error: reason.code,
    cause: cause,
    remainingPendingCount: pending,
    repairRequiredCount: repairRequired,
    remainingWork: remaining,
    pushedCount: pushedCount,
  );
}
