// SPDX-License-Identifier: MIT
part of 'runtime_v2_sync_service.dart';

const _maxBatchRows = 20;

/// The server repository sets no size limit for one write. This keeps a batch
/// small enough for a slow uplink within the client's own write timeout.
const _maxBatchBytes = 128 * 1024;

/// What a row's columns take besides its encrypted data.
const _rowOverheadBytes = 400;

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
    Future<bool> Function()? beforeBatch,
  ) async {
    var pushed = 0;
    var failed = 0;
    var held = 0;
    var localOnly = 0;
    String? writeBlock;
    var afterId = 0;
    int? throughId;
    pages:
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
          if (identical(error, deviceSyncStopped)) rethrow;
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
      for (var next = 0; next < pending.length;) {
        if (beforeBatch != null && !await beforeBatch()) break pages;
        final batch = _nextBatch(type, pending, next);
        next += batch.length;
        try {
          final sent = await _pushNewRows(type, [
            for (final row in batch)
              if (!heldParents.contains(row.parentSyncId)) row,
          ], rethrowRefresh: onDefer != null);
          if (sent == null) {
            failed += batch.length;
            heldParents.addAll(batch.map((row) => row.syncId).nonNulls);
            continue;
          }
          pushed += sent.length;
          for (final row in batch) {
            if (!sent.contains(row.id)) await pushRow(row);
          }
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

  /// The rows from [start] that share requests: skills and their files, whose
  /// queue is long after a first sync. Any other row goes alone, as does one
  /// whose last group did not get through.
  List<_RuntimeV2Pending> _nextBatch(
    String type,
    List<_RuntimeV2Pending> pending,
    int start,
  ) {
    final batch = <_RuntimeV2Pending>[];
    bool alone(_RuntimeV2Pending row) =>
        !type.startsWith('agent_skill') || _sendAlone.contains(row.syncId);
    var bytes = 0;
    for (final row in pending.skip(start).take(_maxBatchRows)) {
      bytes +=
          SyncEncryptionService.encryptedLength(row.payload) +
          _rowOverheadBytes;
      if (batch.isNotEmpty && (alone(row) || bytes > _maxBatchBytes)) break;
      batch.add(row);
      if (alone(row)) break;
    }
    return batch;
  }

  /// Creates those of [rows] the server does not hold yet in one write.
  ///
  /// Returns the local IDs whose own ciphertext was read back. The write is
  /// all or nothing and skips a row that appeared meanwhile, so every other
  /// row is left to [_pushRow]. Null means the write got no answer: nothing is
  /// acknowledged or repeated, and the next cycle finds out by reading.
  Future<Set<int>?> _pushNewRows(
    String type,
    List<_RuntimeV2Pending> rows, {
    required bool rethrowRefresh,
  }) async {
    final sent = <int>{};
    final fresh = {
      for (final row in rows)
        if (!row.deleted && await _storedSyncId(type, row.id) == row.syncId)
          ?row.syncId: row,
    };
    if (fresh.length < 2) return sent;
    final owner = _owner();
    final table = _runtimeV2Table(type);
    Future<List<Map<String, dynamic>>> stored() => _remoteRead(
      _supabase
          .from(table)
          .select('sync_id,nonce,revision')
          .eq('user_id', owner)
          .inFilter('sync_id', fresh.keys.toList()),
      type,
    );
    var writing = false;
    _sendAlone.addAll(fresh.keys);
    try {
      for (final row in await stored()) {
        fresh.remove(row['sync_id']);
        _sendAlone.remove(row['sync_id']);
      }
      if (fresh.isEmpty) return sent;
      final writes = {
        for (final MapEntry(key: syncId, value: row) in fresh.entries)
          syncId: await _wireRow(row, owner, syncId, null),
      };
      _owner();
      writing = true;
      await _remoteWrite(
        _supabase
            .from(table)
            .upsert(
              writes.values.toList(),
              onConflict: 'user_id,sync_id',
              ignoreDuplicates: true,
            ),
        type,
      );
      writing = false;
      _sendAlone.removeAll(writes.keys);
      for (final ack in await stored()) {
        final id = ack['sync_id'] as String;
        if (ack['nonce'] != writes[id]?['nonce'] || ack['revision'] != 1) {
          continue;
        }
        await _ackRow(fresh[id]!, id, 1);
        sent.add(fresh[id]!.id);
      }
    } on SyncOwnershipException {
      rethrow;
    } on BoundedRemoteTimeout {
      rethrow;
    } catch (error) {
      if (rethrowRefresh && syncPushRefreshFailure(error) != null) rethrow;
      // Only the database or an HTTP refusal says that nothing was written.
      final unknown =
          writing &&
          (error is! PostgrestException ||
              RegExp(r'^5\d\d$').hasMatch(error.code ?? '500'));
      reportRuntimeV2BatchNotSent(type, fresh.length, error, unknown: unknown);
      if (unknown) return null;
    }
    return sent;
  }
}
