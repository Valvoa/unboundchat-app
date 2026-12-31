// SPDX-License-Identifier: MIT
import '../../../core/utils/log_ref.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../ciphertext_migration_coordinator.dart';
import '../sync_log.dart';
import '../sync_types.dart';
import 'sync_progress_reporter.dart';

/// Records a pending row whose current bytes could not be uploaded.
void reportRuntimeV2MissingBytes(String type, int rowId) {
  AppLogger.instance.event(
    LogEvents.syncPushItemBlocked,
    fields: {
      'entityType': LogValue.token(type),
      'rowRef': LogValue.ref(LogRef.rowId(rowId)),
      'reason': LogValue.token('local_bytes_missing'),
      'errorCode': LogValue.errorCode('workspace_current_bytes_missing'),
    },
  );
}

/// Records a row that was switched to local-only.
void reportRuntimeV2LocalOnly(String type, int rowId, String errorCode) {
  // Logged once: the row is no longer pending, so no later cycle retries.
  AppLogger.instance.event(
    LogEvents.syncPushItemBlocked,
    fields: {
      'entityType': LogValue.token(type),
      'rowRef': LogValue.ref(LogRef.rowId(rowId)),
      'reason': LogValue.token('runtime_v2_local_only'),
      'errorCode': LogValue.errorCode(errorCode),
    },
  );
}

/// Records an ordinary failed upload that leaves its row pending.
void reportRuntimeV2RowFailure(
  String type,
  int rowId,
  Object error,
  String? code,
) {
  AppLogger.instance.event(
    LogEvents.syncPushItemDegraded,
    fields: {
      'entityType': LogValue.token(type),
      'rowRef': LogValue.ref(LogRef.rowId(rowId)),
      'reason': LogValue.token('runtime_v2_push_failed'),
      if (code != null) 'errorCode': LogValue.errorCode(code),
    },
    error: error,
  );
}

/// Records a shared write that failed. After a refusal its rows go up one by
/// one next; with an [unknown] outcome they wait for the next cycle.
void reportRuntimeV2BatchNotSent(
  String type,
  int count,
  Object error, {
  required bool unknown,
}) {
  AppLogger.instance.event(
    LogEvents.syncPushBatchDegraded,
    fields: {
      'entityType': LogValue.token(type),
      'reason': LogValue.token(
        unknown ? 'runtime_v2_batch_unknown' : 'runtime_v2_batch_refused',
      ),
      'count': LogValue.count(count),
    },
    error: error,
  );
}

/// Records the pending rows remaining after a batch is drained.
void reportRuntimeV2BatchDegraded(String type, int failed, int held) {
  if (failed > 0 || held > 0) {
    AppLogger.instance.event(
      LogEvents.syncPushBatchDegraded,
      fields: {
        'entityType': LogValue.token(type),
        'reason': LogValue.token('runtime_v2_rows_pending'),
        'failedCount': LogValue.count(failed),
        'heldCount': LogValue.count(held),
      },
    );
  }
}

/// Ends a full sync while an encryption upgrade pauses all of its work.
SyncResult? pausedSync(CiphertextMigrationCoordinator upgrade, String runId) {
  if (upgrade.allWorkQuiescing) {
    AppLogger.instance.event(
      LogEvents.syncCycleBlocked,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'errorCode': LogValue.errorCode(
          SyncStatusReason.aadUpgradePreparing.code,
        ),
        'reason': LogValue.name(SyncStatusReason.aadUpgradePreparing),
      },
    );
    return SyncResult.failureForReason(SyncStatusReason.aadUpgradePreparing);
  }
  return null;
}

/// Records that an encryption upgrade leaves this full sync pull-only.
void logFullSyncWritesQuiescing(String runId) {
  AppLogger.instance.event(
    LogEvents.syncCycleStarted,
    fields: {
      'runRef': LogValue.ref(SyncLog.runRef(runId)),
      'mode': LogValue.token('pull_only'),
      'reason': LogValue.token('ciphertext_quiescing'),
    },
  );
}

/// Records why a full sync's push of chats stopped before its pull.
void reportFullSyncPushStopped(String runId, String? error) {
  final stale = error == 'REVISION_CONFLICT';
  AppLogger.instance.event(
    stale ? LogEvents.syncPushObserved : LogEvents.syncPushBlocked,
    fields: {
      'runRef': LogValue.ref(SyncLog.runRef(runId)),
      if (stale) ...{
        'state': LogValue.token('stale_revision'),
        'action': LogValue.token('cursor_reset'),
      } else ...{
        'reason': LogValue.token(
          error == SyncBlockReason.subscriptionRequired
              ? 'subscription_required'
              : 'server_write_denied',
        ),
        'continuation': LogValue.token('pull'),
      },
    },
  );
}

/// Records leftover flags that a full sync cleared from sent cost events.
void logStaleCostFlagsCleared(String runId, int clearedCount) {
  AppLogger.instance.event(
    LogEvents.syncCycleAuditObserved,
    fields: {
      'runRef': LogValue.ref(SyncLog.runRef(runId)),
      'stage': LogValue.token('stale_flags_cleared'),
      'entityType': LogValue.token('cost_event'),
      'itemCount': LogValue.count(clearedCount),
    },
  );
}

/// Records which cursors a full sync starts from.
void logCursorSnapshot(String runId, SyncProgressReporter progress) {
  AppLogger.instance.event(
    LogEvents.syncCycleAuditObserved,
    fields: {
      'runRef': LogValue.ref(SyncLog.runRef(runId)),
      'stage': LogValue.token('cursor_snapshot'),
      'hasFolderCursor': LogValue.flag(progress.lastFolderSync != null),
      'hasConversationCursor': LogValue.flag(progress.lastConvSync != null),
      'hasMessageCursor': LogValue.flag(progress.lastMsgSync != null),
      'hasToolDataCursor': LogValue.flag(progress.lastToolDataSync != null),
      'hasCostEventCursor': LogValue.flag(progress.lastCostEventSync != null),
    },
  );
}
