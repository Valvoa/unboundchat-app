// SPDX-License-Identifier: MIT
part of 'runtime_v2_sync_service.dart';

extension _RuntimeV2SyncPushQueue on RuntimeV2SyncService {
  /// Pushes bounded pages through the account's single server write owner.
  ///
  /// One failing row must not hold every later row of its type forever, so a
  /// row failure is logged and the row stays pending for the next cycle. Rows
  /// whose parent failed in this cycle before ever reaching the server
  /// ([heldParents]) wait with it: another device's pull rejects a child whose
  /// parent it cannot find.
  /// Ownership changes and timeouts still stop the push, as before.
  Future<RuntimeV2SyncOutcome> _pushType(
    String type,
    Set<String> heldParents,
    void Function(int)? onDefer,
  ) async {
    var pushed = 0;
    var failed = 0;
    var held = 0;
    var localOnly = 0;
    String? writeBlock;
    var afterId = 0;
    int? throughId;
    while (true) {
      _owner();
      var rawCount = 0;
      final pending = await _localRows(
        type,
        afterId: afterId,
        throughId: throughId,
        onPage: (count, lastId, horizon) {
          rawCount = count;
          afterId = lastId;
          throughId ??= horizon;
        },
      );
      _owner();
      if (rawCount == 0) break;
      // Missing parents are an actual obligation, even when no child payload
      // can be constructed yet. Advance by raw IDs so they cannot stall pages.
      held += rawCount - pending.length;
      Future<void> pushRow(_RuntimeV2Pending row) async {
        _owner();
        final parent = row.parentSyncId ?? row.projectSyncId;
        if (parent != null && heldParents.contains(parent)) {
          held++;
          return;
        }
        try {
          if (await _pushRow(row)) pushed++;
        } on SyncOwnershipException {
          rethrow;
        } on BoundedRemoteTimeout {
          rethrow;
          // log-hygiene: ignore reportRuntimeV2MissingBytes reports this row.
        } on _RuntimeV2MissingCurrentBytes {
          await _markRepairRequired(row);
          reportRuntimeV2MissingBytes(type, row.id);
          // log-hygiene: ignore reportRuntimeV2LocalOnly reports this row.
        } on _RuntimeV2Unuploadable catch (error) {
          localOnly++;
          reportRuntimeV2LocalOnly(type, row.id, error.errorCode);
        } catch (error) {
          if (onDefer != null && syncPushRefreshFailure(error) != null) rethrow;
          failed++;
          writeBlock ??= serverWriteBlockReason(
            error,
            source: 'runtime_v2_push',
          );
          reportRuntimeV2RowFailure(
            type,
            row.id,
            error,
            _runtimeV2ErrorCode(error),
          );
          if (type == 'project' || type == 'agent_skill') {
            final syncId = await _storedSyncId(type, row.id);
            if (syncId != null && !await _remoteHas(type, syncId)) {
              heldParents.add(syncId);
            }
          }
        }
      }

      // Server admission is account-scoped, including unrelated rows. Parallel
      // mutations from this owner reject one another with 55P03; keep each row
      // through its acknowledgement before admitting the next. A deadline also
      // stops admission while the outstanding write's outcome is unknown.
      for (final row in pending) {
        try {
          await pushRow(row);
        } catch (error, stackTrace) {
          if (onDefer == null) rethrow;
          final refresh = syncPushRefreshFailure(error);
          if (refresh == null) rethrow;
          onDefer(pushed);
          // The sync coordinator reports the terminal outcome.
          Error.throwWithStackTrace(
            SyncReasonException(SyncStatusReason.pendingRetry, cause: refresh),
            stackTrace,
          );
        }
      }
      if (rawCount < 100 || afterId >= throughId!) break;
    }
    reportRuntimeV2BatchDegraded(type, failed, held);
    return RuntimeV2SyncOutcome(
      changedCount: pushed,
      remoteCleanupPendingCount: type == 'workspace_file'
          ? _remoteCleanupPendingCount
          : 0,
      deferredCount: held,
      failedCount: failed,
      localOnlyCount: localOnly,
      writeBlockReason: writeBlock,
    );
  }
}
