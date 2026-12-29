// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../core/database/database.dart';
import '../sync_identity_guard.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../bounded_postgrest.dart';
import '../sync_log.dart';
import '../sync_remote_pager.dart';
import '../sync_service.dart' show SyncResult, SyncQuarantinedRow;
import 'cursor_manager.dart';
import 'pull_pipeline_context.dart';

final class _BootstrapLocalState {
  const _BootstrapLocalState({
    required this.id,
    required this.revision,
    required this.isDeleted,
    required this.pendingSync,
  });

  final int id;
  final int revision;
  final bool isDeleted;
  final bool pendingSync;
}

typedef TargetedEntityPull = Future<SyncResult> Function(Set<String> syncIds);

/// Reconciles legacy cursor metadata before committing a sequence horizon.
final class LegacyBootstrapReconciler {
  LegacyBootstrapReconciler(this._context);

  final PullContext _context;
  AppDatabase get _db => _context.db;
  CursorManager get _cursors => _context.cursors;

  /// Metadata-only projection for the legacy->v2 bootstrap inventory.
  ///
  /// sync_cost_events is append-only and has no `is_deleted` column, so it must
  /// not be selected there (the query would fail with an undefined column).
  /// Cost-event reconciliation only needs to know whether the local event is
  /// missing, so its projection omits `is_deleted`.
  static String _bootstrapMetadataColumns(String entityType) {
    return entityType == 'cost_event'
        ? 'sync_id, revision, updated_at, change_seq'
        : 'sync_id, revision, is_deleted, updated_at, change_seq';
  }

  Future<_BootstrapLocalState?> _bootstrapLocalState(
    String entityType,
    String syncId,
  ) async {
    switch (entityType) {
      case 'folder':
        final row = await (_db.select(
          _db.folders,
        )..where((table) => table.syncId.equals(syncId))).getSingleOrNull();
        return row == null
            ? null
            : _BootstrapLocalState(
                id: row.id,
                revision: row.localRevision,
                isDeleted: row.isDeleted,
                pendingSync: row.pendingSync,
              );
      case 'conversation':
        final row = await (_db.select(
          _db.conversations,
        )..where((table) => table.syncId.equals(syncId))).getSingleOrNull();
        return row == null
            ? null
            : _BootstrapLocalState(
                id: row.id,
                revision: row.localRevision,
                isDeleted: row.isDeleted,
                pendingSync: row.pendingSync,
              );
      case 'message':
        final row = await (_db.select(
          _db.messages,
        )..where((table) => table.syncId.equals(syncId))).getSingleOrNull();
        return row == null
            ? null
            : _BootstrapLocalState(
                id: row.id,
                revision: row.localRevision,
                isDeleted: row.isDeleted,
                pendingSync: row.pendingSync,
              );
      case 'tool_data':
        final row = await (_db.select(
          _db.toolData,
        )..where((table) => table.syncId.equals(syncId))).getSingleOrNull();
        return row == null
            ? null
            : _BootstrapLocalState(
                id: row.id,
                revision: row.localRevision,
                isDeleted: row.isDeleted,
                pendingSync: row.pendingSync,
              );
      case 'agent_memory':
        final row = await (_db.select(
          _db.agentMemories,
        )..where((table) => table.syncId.equals(syncId))).getSingleOrNull();
        return row == null
            ? null
            : _BootstrapLocalState(
                id: row.id,
                revision: row.localRevision,
                isDeleted: row.isDeleted,
                pendingSync: row.pendingSync,
              );
      case 'agent_run':
        final row = await (_db.select(
          _db.agentRuns,
        )..where((table) => table.syncId.equals(syncId))).getSingleOrNull();
        return row == null
            ? null
            : _BootstrapLocalState(
                id: row.id,
                revision: row.localRevision,
                isDeleted: row.isDeleted,
                pendingSync: row.pendingSync,
              );
      default:
        throw ArgumentError.value(
          entityType,
          'entityType',
          'does not have mutable bootstrap state',
        );
    }
  }

  Future<bool> _hasAmbiguousPendingMutation(
    String entityType,
    String syncId,
    _BootstrapLocalState? local,
  ) async {
    if (local?.pendingSync ?? false) return true;
    final queued =
        await (_db.select(_db.syncQueue)
              ..where(
                (table) =>
                    table.entityType.equals(entityType) &
                    (table.syncId.equals(syncId) |
                        (local == null
                            ? const Constant(false)
                            : table.entityId.equals(local.id))),
              )
              ..limit(1))
            .getSingleOrNull();
    return queued != null;
  }

  Future<bool> _hasUnboundAttemptedCreate(String entityType) async {
    final queued =
        await (_db.select(_db.syncQueue)
              ..where((table) => table.entityType.equals(entityType))
              ..where((table) => table.hasAttemptedWrite.equals(true))
              ..where((table) => table.syncId.isNull())
              ..limit(1))
            .getSingleOrNull();
    return queued != null;
  }

  Future<bool> _bootstrapMetadataNeedsFetch(
    String entityType,
    Map<String, dynamic> remote,
  ) async {
    final syncId = remote['sync_id'] as String;
    if (entityType == 'cost_event') {
      final local = await (_db.select(
        _db.costEvents,
      )..where((table) => table.syncId.equals(syncId))).getSingleOrNull();
      return local == null;
    }

    final local = await _bootstrapLocalState(entityType, syncId);
    final remoteDeleted = remote['is_deleted'] as bool? ?? false;
    if (local == null) {
      if (entityType == 'agent_memory' && remoteDeleted) {
        // Agent memories have a second global identity inside the encrypted
        // payload, so absence by sync ID does not prove a tombstone converged.
        return true;
      }
      // A missing tombstone is already converged: there is no local row left
      // to delete unless a queue row still makes the local mutation state
      // ambiguous. An attempted create without a bound sync ID is also
      // ambiguous because the existing payload comparison may adopt this
      // tombstone as its remote acknowledgement. Active remote rows must be
      // fetched and created.
      return !remoteDeleted ||
          await _hasAmbiguousPendingMutation(entityType, syncId, null) ||
          await _hasUnboundAttemptedCreate(entityType);
    }

    if (entityType == 'agent_run' && !remoteDeleted) {
      final run = await (_db.select(
        _db.agentRuns,
      )..where((row) => row.syncId.equals(syncId))).getSingleOrNull();
      if (run != null && run.parentRunId == null) return true;
    }

    final remoteRevision = remote['revision'] as int? ?? 1;
    return local.revision != remoteRevision ||
        local.isDeleted != remoteDeleted ||
        await _hasAmbiguousPendingMutation(entityType, syncId, local);
  }

  Future<SyncResult> reconcile({
    required String entityType,
    required String table,
    required BigInt horizon,
    required TargetedEntityPull pullBySyncIds,
    String? runId,
  }) async {
    var pulled = 0;
    var conflicts = 0;
    DateTime? maxServerUpdatedAt;
    final quarantined = <SyncQuarantinedRow>[];

    try {
      AppLogger.instance.event(
        LogEvents.syncMetadataReconcileTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token(entityType),
          'phase': LogValue.token('started'),
          'horizon': LogValue.token(horizon.toString()),
        },
      );
      await for (final metadataPage in SyncRemotePager.pages(
        buildQuery: () => _context.supabase
            .from(table)
            .select(_bootstrapMetadataColumns(entityType))
            .eq('user_id', _context.requireOwner()),
        keyset: SyncRemoteKeyset.sequence(upperBound: horizon),
        boundPage: _context.boundPullPage(
          entityType,
          'reconcile_metadata_page',
        ),
      )) {
        final syncIdsToFetch = <String>{};
        for (final remote in metadataPage) {
          _context.requireOwner();
          maxServerUpdatedAt = _context.maxTimestamp(
            maxServerUpdatedAt,
            _context.remoteUpdatedAt(remote),
          );
          if (await _bootstrapMetadataNeedsFetch(entityType, remote)) {
            syncIdsToFetch.add(remote['sync_id'] as String);
          }
        }

        if (syncIdsToFetch.isEmpty) continue;
        final result = await pullBySyncIds(syncIdsToFetch);
        if (!result.success) return result;
        pulled += result.pulledCount;
        conflicts += result.conflictCount;
        quarantined.addAll(result.quarantined);
      }

      if (quarantined.isNotEmpty) {
        // The bootstrap cursor write below is all-or-nothing: it replaces the
        // legacy cursor with the horizon, which would carry it past rows this
        // pass could not apply. Leave the legacy cursor in place so the next
        // cycle reconciles again from where it still is.
        AppLogger.instance.event(
          LogEvents.syncMetadataReconcileDegraded,
          fields: {
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
            'entityType': LogValue.token(entityType),
            'reason': LogValue.token('unapplied_rows'),
            'count': LogValue.count(quarantined.length),
          },
        );
        return SyncResult.partial(
          quarantined: quarantined,
          pulledCount: pulled,
          conflictCount: conflicts,
        );
      }

      // This is the sole bootstrap cursor write. Every metadata page and
      // targeted full-row apply must succeed before the legacy/absent cursor
      // is atomically replaced with the captured committed horizon.
      _context.requireOwner();
      await _cursors.setChangeSeqCursor(
        entityType,
        horizon,
        maxUpdatedAt: maxServerUpdatedAt,
      );
      AppLogger.instance.event(
        LogEvents.syncMetadataReconcileTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token(entityType),
          'phase': LogValue.token('complete'),
          'horizon': LogValue.token(horizon.toString()),
        },
      );
      return SyncResult.success(pulledCount: pulled, conflictCount: conflicts);
      // log-hygiene: ignore boundedRemote emitted the one line for this outcome
    } on BoundedRemoteTimeout catch (e) {
      // boundedRemote emitted sync.pull.timed_out with the entity type.
      return SyncResult.failure(SyncLog.errorSummary(e), cause: e);
    } catch (e) {
      if (e is SyncOwnershipException) rethrow;
      AppLogger.instance.event(
        LogEvents.syncMetadataReconcileDegraded,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token(entityType),
          'reason': LogValue.token('failed'),
        },
        error: e,
        localErrorDetail: true,
      );
      return SyncResult.failure(SyncLog.errorSummary(e), cause: e);
    }
  }
}
