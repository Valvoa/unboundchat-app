// SPDX-License-Identifier: MIT
part of 'push_pipeline.dart';

/// Outgoing change pipeline: SyncQueue → encrypted batch → upsert → ack.
///
/// Drains the local push queue in batches of 50, encrypting each pending
/// operation via `SyncEncryptionService` and upserting the resulting envelope
/// (`encrypted_data`, `nonce`, `revision`, `is_deleted`, `updated_at`) onto
/// the matching `sync_*` Supabase table. After each successful op the queue
/// entry is marked completed.
///
/// ### Error semantics
///
/// - **Duplicate-key (PostgreSQL 23505)**: the row was already pushed from
///   another device. We mark the local row synced (no re-write) — the next
///   pull will reconcile the syncId. See [_recoverSyncIdFromServer].
/// - **Network errors** (`SocketException`, host-lookup failures, etc.):
///   marked via `markNetworkFailed` — these don't count toward the retry
///   limit. 3 consecutive network errors abort the batch and surface an
///   offline status.
/// - **Server write denial (RLS/42501)**: the entire batch aborts. Only errors
///   naming `can_user_sync` are subscription failures; other policy denials
///   surface as `SERVER_WRITE_DENIED`. On Apple pure-BYOK builds even that
///   one is reported as `SERVER_WRITE_DENIED` — see
///   `resolveWriteDenialBlockReason`.
/// - **Parent not synced** (message before conversation): the missing
///   parent is enqueued and the message is skipped for this round.
///
/// ### Cascade deletes on push
///
/// A conversation delete cascades server-side via three updates: mark all
/// messages deleted, mark their attachments deleted, mark their tool_data
/// deleted. A message delete cascades to its attachments.
///
/// ### Post-push purge
///
/// After a successful delete-op push, [drain] hard-deletes the corresponding
/// local row + descendant data (purge methods below) — this is what removes
/// the soft-deleted local rows after their tombstone reaches the server.
///
/// See `docs/sync_protocol.md` for the end-to-end push/pull mental model.
class _ServerSyncAck {
  const _ServerSyncAck({
    required this.revision,
    required this.updatedAt,
    required this.isDeleted,
  });

  final int revision;
  final DateTime updatedAt;
  final bool isDeleted;
}

/// Validates server acknowledgements against the queued revision and deletion.
extension PushPipelineAcknowledgement on PushPipeline {
  Future<_ServerSyncAck> _readServerSyncAck(
    String table,
    String syncId, {
    required SyncQueueData op,
    required int expectedRevision,
    required bool expectedDeleted,
  }) async {
    final userId = _requireOwner();

    try {
      final row = await boundedRemote(
        _supabase
            .from(table)
            .select('revision,updated_at,is_deleted')
            .eq('user_id', userId)
            .eq('sync_id', syncId)
            .maybeSingle(),
        event: LogEvents.syncPushTimedOut,
        within: _timeouts.read,
        fields: {
          'entityType': LogValue.token(op.entityType),
          'operation': LogValue.name(op.operation),
          'budget': LogValue.elapsed(_timeouts.read),
        },
      );

      if (row == null) {
        throw StateError('SYNC_ACK_MISSING: $table row was not returned');
      }
      final revision = row['revision'] as int?;
      final isDeleted = row['is_deleted'] as bool?;
      if (revision == null || isDeleted == null) {
        throw StateError(
          'SYNC_ACK_MISSING: $table write state was not returned',
        );
      }
      if (revision != expectedRevision || isDeleted != expectedDeleted) {
        throw StateError(
          'SYNC_ACK_SUPERSEDED: $table expected revision=$expectedRevision '
          'isDeleted=$expectedDeleted but read revision=$revision '
          'isDeleted=$isDeleted',
        );
      }
      final updatedAtRaw = row['updated_at'] as String?;
      if (updatedAtRaw == null) {
        throw const _MissingServerUpdatedAt();
      }
      final updatedAt = DateTime.tryParse(updatedAtRaw)?.toUtc();
      if (updatedAt == null) {
        throw StateError('SYNC_ACK_MISSING: $table updated_at was invalid');
      }
      return _ServerSyncAck(
        revision: revision,
        updatedAt: updatedAt,
        isDeleted: isDeleted,
      );
    } on BoundedRemoteTimeout {
      rethrow;
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.syncServerAckDegraded,
        fields: {
          'entityType': LogValue.token(op.entityType),
          'table': LogValue.token(table),
          'entityRef': LogValue.ref(LogRef.uuid(syncId)),
        },
        error: e,
        localErrorDetail: true,
      );
      rethrow;
    }
  }

  DateTime _ackedSyncedAt(_ServerSyncAck ack) => ack.updatedAt;

  /// `-1` means "insert only" for strict clients. The server accepts `NULL`
  /// only from pre-P136 clients during the backward-compatibility window.
  int _wireBaseRevision(SyncQueueData op) => op.baseRevision ?? -1;
  int _expectedAckRevision(SyncQueueData op) {
    final baseRevision = op.baseRevision;
    if (baseRevision != null) return baseRevision + 1;
    return 1;
  }
}
