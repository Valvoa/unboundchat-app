// SPDX-License-Identifier: MIT
import '../../../core/database/database.dart';
import '../../../core/database/tables.dart' show SyncOperation;
import '../../../core/utils/log_ref.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../sync_log.dart';
import '../sync_queue_manager.dart';

/// Selects the next ready batch while leaving unresolved create attempts queued.
Future<List<SyncQueueData>> selectPushBatch(
  SyncQueueManager queue,
  void Function() requireOwner,
  Set<String> heldEntityTypes,
  String? runId,
) async {
  // Widen the ready window past held creates before limiting this batch.
  // They remain untouched until pull can reconcile their unknown writes.
  var window = 50;
  var candidates = await queue.getPendingOperations(limit: window);
  while (heldEntityTypes.isNotEmpty &&
      candidates.length == window &&
      candidates
              .where((op) => !_isHeldAmbiguousCreate(op, heldEntityTypes))
              .length <
          50) {
    requireOwner();
    window *= 2;
    candidates = await queue.getPendingOperations(limit: window);
  }
  final operations = <SyncQueueData>[];
  for (final op in candidates) {
    if (_isHeldAmbiguousCreate(op, heldEntityTypes)) {
      AppLogger.instance.event(
        LogEvents.syncPushItemBlocked,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token(op.entityType),
          'rowRef': LogValue.ref(LogRef.rowId(op.entityId)),
          'reason': LogValue.token('ack_undetermined'),
        },
      );
      continue;
    }
    operations.add(op);
    if (operations.length == 50) break;
  }
  requireOwner();
  return operations;
}

/// Whether [op] is an ambiguous create whose entity type the pull could not
/// fully reconcile this cycle.
///
/// An attempted create may already exist on the server without a local
/// acknowledgement; the pull is what discovers that and binds it. If the
/// pull left rows of this entity type unapplied, one of them may be the
/// acknowledgement, and pushing now risks creating a duplicate. Holding the
/// op leaves it queued for the next cycle — the rest of the queue still
/// drains, which is the point.
bool _isHeldAmbiguousCreate(SyncQueueData op, Set<String> heldEntityTypes) {
  if (!heldEntityTypes.contains(op.entityType)) return false;
  if (!op.hasAttemptedWrite) return false;
  return op.operation == SyncOperation.create ||
      (op.operation == SyncOperation.delete && op.baseRevision == null);
}
