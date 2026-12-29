// SPDX-License-Identifier: MIT
import '../../../core/utils/log_ref.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';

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
