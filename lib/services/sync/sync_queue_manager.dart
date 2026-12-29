// SPDX-License-Identifier: MIT
import 'dart:math';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../../core/database/cost_event_attribution.dart';
import '../../core/database/database.dart';
import '../../core/database/runtime_v2_sync_reset.dart';
import '../../core/database/tables.dart';
import '../../core/errors/exceptions.dart';
import '../../core/utils/log_ref.dart';
import '../../features/agent/domain/agent_memory.dart'
    show agentMemorySyncableTypes;
import '../logging/app_logger.dart';
import '../logging/failure_diagnosis.dart' show failureIsClosedDatabase;
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'queue/held_conversation_deletes.dart';
import 'queue/initial_sync_enqueuer.dart';
import 'queue/revision_conflict_codec.dart';
import 'queue/sync_queue_stats.dart';
import 'sync_log.dart';
import 'sync_retry_schedule.dart';

export 'queue/sync_queue_stats.dart';
export 'sync_retry_schedule.dart';

part 'sync_queue_maintenance.dart';

/// Manages the queue of pending sync operations
///
/// Operations are queued here when:
/// - A message/conversation is created/updated/deleted locally
/// - Network is unavailable at the time of change
///
/// The queue is processed by SyncService when network is available.
class SyncQueueManager {
  final AppDatabase _db;
  final SyncRetrySchedule _retrySchedule;
  DateTime _now() => _retrySchedule.now();
  bool _legacyQueueNormalized = false;

  static const _revisionConflictRetryPrefix = RevisionConflictCodec.prefix;
  static RevisionConflictRetryState? _parseRevisionConflictRetry(
    String? error,
  ) => RevisionConflictCodec.parse(error);

  /// Maximum retry attempts before giving up
  static const int maxRetries = SyncRetrySchedule.tierCount;

  /// Base delay for exponential backoff (in seconds)
  static const int baseDelaySeconds = 5;

  SyncQueueManager(
    this._db, {
    SyncRetryJitter? retryJitter,
    DateTime Function()? now,
  }) : _retrySchedule = SyncRetrySchedule(now: now, retryJitter: retryJitter);

  /// Stable process-lifetime delay for one retry tier.
  @visibleForTesting
  Duration retryDelayForAttempt(int retryCount) =>
      _retrySchedule.delayForAttempt(retryCount);

  /// Add or coalesce an operation for one local entity.
  ///
  /// A queue entry represents the entity's latest local state, not an
  /// immutable event. Coalescing is required because the push pipeline reads
  /// the current row when it drains the queue. Sending two entries for that
  /// same snapshot would submit the same revision twice and the second write
  /// would correctly lose optimistic concurrency.
  ///
  /// Returns the queue ID, or -1 when an existing entry was coalesced.
  /// [holdUnidentifiedDelete] makes an unidentified attempted conversation
  /// delete a held delete; see [prepareDeleteForEntity].
  /// [requireAuthority] throws if the caller's original write scope expired.
  /// The final check inside the transaction rolls back any in-flight mutation.
  Future<int> enqueue({
    required String entityType,
    required int entityId,
    String? syncId,
    required SyncOperation operation,
    bool skipIfExists = false,
    bool holdUnidentifiedDelete = false,
    void Function()? requireAuthority,
  }) async {
    try {
      return await _db.transaction(() async {
        requireAuthority?.call();
        if (await _rejectDisallowedCloudSyncEntity(
          entityType,
          entityId,
          requireAuthority,
        )) {
          requireAuthority?.call();
          return -1;
        }
        final existing =
            await (_db.select(_db.syncQueue)
                  ..where((t) => t.entityType.equals(entityType))
                  ..where((t) => t.entityId.equals(entityId))
                  ..orderBy([(t) => OrderingTerm.asc(t.id)]))
                .get();
        final currentBaseRevision = existing
            .map((item) => item.baseRevision)
            .whereType<int>()
            .firstOrNull;
        final hasUnknownBaseRevision = existing.any(
          (item) =>
              item.operation != SyncOperation.create &&
              item.baseRevision == null &&
              item.hasAttemptedWrite,
        );
        final derivedBaseRevision = existing.isEmpty
            ? await _deriveBaseRevision(entityType, entityId, operation)
            : null;

        if (existing.isEmpty) {
          requireAuthority?.call();
          final id = await _db
              .into(_db.syncQueue)
              .insert(
                SyncQueueCompanion.insert(
                  entityType: entityType,
                  entityId: entityId,
                  syncId: Value(syncId),
                  operation: operation,
                  baseRevision: Value(derivedBaseRevision),
                ),
              );
          requireAuthority?.call();
          AppLogger.instance.event(
            LogEvents.syncQueueItemTrace,
            fields: {
              'action': LogValue.name(operation),
              'entity': LogValue.token(entityType),
              'entityRef': LogValue.ref(LogRef.rowId(entityId)),
              'step': LogValue.token('enqueued'),
            },
          );
          return id;
        }

        final retained = existing.first;
        final resolvedSyncId =
            syncId ??
            existing.map((item) => item.syncId).whereType<String>().firstOrNull;
        final recoverDeleteIdentity =
            holdUnidentifiedDelete &&
            entityType == 'conversation' &&
            resolvedSyncId?.isNotEmpty != true &&
            operation == SyncOperation.delete &&
            existing.any((item) => item.hasAttemptedWrite);
        final hasPendingCreate = existing.any(
          (item) => item.operation == SyncOperation.create,
        );
        final hasAttemptedCreate = existing.any(
          (item) =>
              item.operation == SyncOperation.create && item.hasAttemptedWrite,
        );
        final hasPendingDelete = existing.any(
          (item) => item.operation == SyncOperation.delete,
        );
        final resolvedOperation = switch (operation) {
          SyncOperation.delete => SyncOperation.delete,
          SyncOperation.create => SyncOperation.create,
          SyncOperation.update when hasPendingCreate && !hasPendingDelete =>
            SyncOperation.create,
          SyncOperation.update when resolvedSyncId != null =>
            SyncOperation.update,
          SyncOperation.update when resolvedSyncId == null =>
            SyncOperation.create,
          SyncOperation.update => SyncOperation.update,
        };
        final resolvedBaseRevision =
            resolvedOperation == SyncOperation.create ||
                (resolvedOperation == SyncOperation.delete &&
                    hasAttemptedCreate) ||
                recoverDeleteIdentity
            ? null
            : hasUnknownBaseRevision
            ? null
            : currentBaseRevision ??
                  await _deriveBaseRevision(
                    entityType,
                    entityId,
                    resolvedOperation,
                  );

        requireAuthority?.call();
        await (_db.update(
          _db.syncQueue,
        )..where((t) => t.id.equals(retained.id))).write(
          SyncQueueCompanion(
            syncId: Value(recoverDeleteIdentity ? null : resolvedSyncId),
            operation: Value(resolvedOperation),
            baseRevision: Value(resolvedBaseRevision),
            hasAttemptedWrite: Value(
              recoverDeleteIdentity || retained.hasAttemptedWrite,
            ),
            retryCount: const Value(0),
            lastAttempt: const Value(null),
            errorMessage: const Value(null),
          ),
        );

        if (existing.length > 1) {
          final duplicateIds = existing.skip(1).map((item) => item.id).toList();
          requireAuthority?.call();
          await (_db.delete(
            _db.syncQueue,
          )..where((t) => t.id.isIn(duplicateIds))).go();
        }

        requireAuthority?.call();
        if (recoverDeleteIdentity) {
          AppLogger.instance.event(
            LogEvents.syncQueueItemDegraded,
            error: const SyncDeleteIdentityRecoveryRequired(),
          );
        }
        AppLogger.instance.event(
          LogEvents.syncQueueItemTrace,
          fields: {
            'action': LogValue.name(resolvedOperation),
            'entity': LogValue.token(entityType),
            'entityRef': LogValue.ref(LogRef.rowId(entityId)),
            'step': LogValue.token('coalesced'),
            'coalescedCount': LogValue.count(existing.length),
          },
        );
        return -1;
      });
    } on AsyncOperationCancelledException {
      rethrow;
    } catch (e) {
      final cause = SyncLog.unwrapCause(e);
      AppLogger.instance.event(
        LogEvents.syncQueueAccessFailed,
        fields: syncQueueAccessFailureFields(
          cause,
          action: SyncQueueAccess.enqueue,
        ),
        error: cause,
        localErrorDetail: true,
      );
      rethrow;
    }
  }

  /// Removes stale cloud-sync state for an existing row that is not allowed
  /// through the normal conversation/message sync path.
  ///
  /// Missing rows stay eligible for a placeholder queue entry. Several sync
  /// recovery paths intentionally enqueue a parent before its local snapshot
  /// exists. Existing rows, however, fail closed: a conversation must be
  /// explicitly local, and a message must have an explicitly local parent.
  Future<bool> _rejectDisallowedCloudSyncEntity(
    String entityType,
    int entityId,
    void Function()? requireAuthority,
  ) async {
    switch (entityType) {
      case 'conversation':
        final conversation = await (_db.select(
          _db.conversations,
        )..where((table) => table.id.equals(entityId))).getSingleOrNull();
        if (conversation == null ||
            conversation.kind == ConversationKind.local) {
          return false;
        }
        requireAuthority?.call();
        await (_db.update(_db.conversations)
              ..where((table) => table.id.equals(entityId)))
            .write(const ConversationsCompanion(pendingSync: Value(false)));
        break;
      case 'message':
        final message = await (_db.select(
          _db.messages,
        )..where((table) => table.id.equals(entityId))).getSingleOrNull();
        if (message == null) return false;
        final conversation =
            await (_db.select(_db.conversations)
                  ..where((table) => table.id.equals(message.conversationId)))
                .getSingleOrNull();
        if (conversation?.kind == ConversationKind.local) return false;
        requireAuthority?.call();
        await (_db.update(_db.messages)
              ..where((table) => table.id.equals(entityId)))
            .write(const MessagesCompanion(pendingSync: Value(false)));
        break;
      default:
        return false;
    }

    requireAuthority?.call();
    await (_db.delete(_db.syncQueue)
          ..where((table) => table.entityType.equals(entityType))
          ..where((table) => table.entityId.equals(entityId)))
        .go();
    return true;
  }

  Future<int?> _deriveBaseRevision(
    String entityType,
    int entityId,
    SyncOperation operation,
  ) async {
    if (entityType == 'conversation_preference') {
      final revision =
          (await (_db.select(
                _db.conversationPreferences,
              )..where((t) => t.id.equals(entityId))).getSingleOrNull())
              ?.serverRevision;
      return revision != null && revision > 0 ? revision : null;
    }
    if (operation == SyncOperation.create) return null;

    final localRevision = switch (entityType) {
      'folder' => (await (_db.select(
        _db.folders,
      )..where((t) => t.id.equals(entityId))).getSingleOrNull())?.localRevision,
      'conversation' => (await (_db.select(
        _db.conversations,
      )..where((t) => t.id.equals(entityId))).getSingleOrNull())?.localRevision,
      'message' => (await (_db.select(
        _db.messages,
      )..where((t) => t.id.equals(entityId))).getSingleOrNull())?.localRevision,
      'tool_data' => (await (_db.select(
        _db.toolData,
      )..where((t) => t.id.equals(entityId))).getSingleOrNull())?.localRevision,
      'agent_memory' => (await (_db.select(
        _db.agentMemories,
      )..where((t) => t.id.equals(entityId))).getSingleOrNull())?.localRevision,
      'agent_run' => (await (_db.select(
        _db.agentRuns,
      )..where((t) => t.id.equals(entityId))).getSingleOrNull())?.localRevision,
      _ => null,
    };
    if (localRevision == null) return null;
    return localRevision > 0 ? localRevision - 1 : 0;
  }

  /// Enqueue a message operation
  Future<int> enqueueMessage({
    required int messageId,
    String? syncId,
    required SyncOperation operation,
  }) {
    return enqueue(
      entityType: 'message',
      entityId: messageId,
      syncId: syncId,
      operation: operation,
    );
  }

  /// Enqueue a conversation operation
  Future<int> enqueueConversation({
    required int conversationId,
    String? syncId,
    required SyncOperation operation,
    bool holdUnidentifiedDelete = false,
  }) {
    return enqueue(
      entityType: 'conversation',
      entityId: conversationId,
      syncId: syncId,
      operation: operation,
      holdUnidentifiedDelete: holdUnidentifiedDelete,
    );
  }

  /// Enqueue a tool data operation
  Future<int> enqueueToolData({
    required int toolDataId,
    String? syncId,
    required SyncOperation operation,
  }) {
    return enqueue(
      entityType: 'tool_data',
      entityId: toolDataId,
      syncId: syncId,
      operation: operation,
    );
  }

  /// Enqueue an agent memory operation
  Future<int> enqueueAgentMemory({
    required int agentMemoryId,
    String? syncId,
    required SyncOperation operation,
  }) {
    return enqueue(
      entityType: 'agent_memory',
      entityId: agentMemoryId,
      syncId: syncId,
      operation: operation,
    );
  }

  /// Enqueue an agent run operation.
  Future<int> enqueueAgentRun({
    required int runId,
    required String syncId,
    required SyncOperation operation,
    bool skipIfExists = false,
  }) {
    return enqueue(
      entityType: 'agent_run',
      entityId: runId,
      syncId: syncId,
      operation: operation,
      skipIfExists: skipIfExists,
    );
  }

  /// Enqueue a cost event for sync (create only — cost events are
  /// append-only and never deleted)
  Future<int> enqueueCostEvent({required int costEventId, String? syncId}) {
    return enqueue(
      entityType: 'cost_event',
      entityId: costEventId,
      syncId: syncId,
      operation: SyncOperation.create,
    );
  }

  Future<void> _normalizeLegacyDuplicates() async {
    if (_legacyQueueNormalized) return;

    final all = await _db.select(_db.syncQueue).get();
    final byEntity = <(String, int), List<SyncQueueData>>{};
    for (final item in all) {
      byEntity
          .putIfAbsent((item.entityType, item.entityId), () => [])
          .add(item);
    }
    for (final duplicates in byEntity.values.where(
      (items) => items.length > 1,
    )) {
      duplicates.sort((a, b) => a.id.compareTo(b.id));
      final latest = duplicates.last;
      await enqueue(
        entityType: latest.entityType,
        entityId: latest.entityId,
        syncId: latest.syncId,
        operation: latest.operation,
      );
    }
    _legacyQueueNormalized = true;
  }

  /// Get pending operations (ordered by creation time)
  ///
  /// Only returns operations that:
  /// - Have not exceeded max retries
  /// - Are ready for retry (based on exponential backoff)
  Future<List<SyncQueueData>> getPendingOperations({int limit = 50}) async {
    try {
      await _normalizeLegacyDuplicates();
      final now = _now();

      // Apply retry eligibility before LIMIT so a backoff-heavy queue head
      // cannot starve later ready work.
      final queue = _db.syncQueue;
      Expression<bool> retryReady = queue.lastAttempt.isNull();
      for (var retry = 0; retry < maxRetries; retry++) {
        final cutoff = now.subtract(retryDelayForAttempt(retry));
        retryReady =
            retryReady |
            (queue.retryCount.equals(retry) &
                queue.lastAttempt.isSmallerThanValue(cutoff));
      }

      final query = _db.select(queue)
        ..where((t) => t.retryCount.isSmallerThanValue(maxRetries))
        // A held delete waits for pull: binding its remote id makes it
        // eligible for push, and a complete recovery pull retires it.
        ..where((t) => isHeldConversationDelete(t).not())
        ..where((_) => retryReady)
        ..orderBy([
          // Custom sort: folder=1, conversation=2, message=3, cost_event=4,
          // tool_data=5, agent_memory=6, agent_run=7 (after conversation and
          // message parents), attachment=8
          (t) => OrderingTerm.asc(
            t.entityType.caseMatch<int>(
              when: {
                const Constant('folder'): const Constant(1),
                const Constant('conversation'): const Constant(2),
                const Constant('message'): const Constant(3),
                const Constant('cost_event'): const Constant(4),
                const Constant('tool_data'): const Constant(5),
                const Constant('agent_memory'): const Constant(6),
                const Constant('agent_run'): const Constant(7),
                const Constant('attachment'): const Constant(8),
              },
              orElse: const Constant(9),
            ),
          ),
          (t) => OrderingTerm.asc(t.createdAt),
        ])
        ..limit(limit);

      final operations = await query.get();
      AppLogger.instance.event(
        LogEvents.syncQueueAccessTrace,
        fields: {
          'action': LogValue.token('pending_ready'),
          'count': LogValue.count(operations.length),
        },
      );

      return operations;
    } catch (e) {
      final cause = SyncLog.unwrapCause(e);
      AppLogger.instance.event(
        LogEvents.syncQueueAccessFailed,
        fields: syncQueueAccessFailureFields(
          cause,
          action: SyncQueueAccess.getPending,
        ),
        error: cause,
        localErrorDetail: true,
      );
      rethrow;
    }
  }

  /// Get all pending operations (for display purposes)
  Future<List<SyncQueueData>> getAllPending() async {
    try {
      await _normalizeLegacyDuplicates();
      final query = _db.select(_db.syncQueue)
        ..where((t) => t.retryCount.isSmallerThanValue(maxRetries))
        ..orderBy([(t) => OrderingTerm.asc(t.createdAt)]);

      // Keep asynchronous statement failures inside this method's logging
      // boundary before preserving them for the caller.
      return await query.get();
    } catch (e) {
      final cause = SyncLog.unwrapCause(e);
      AppLogger.instance.event(
        LogEvents.syncQueueAccessFailed,
        fields: syncQueueAccessFailureFields(
          cause,
          action: SyncQueueAccess.getAllPending,
        ),
        error: cause,
        localErrorDetail: true,
      );
      rethrow;
    }
  }

  /// Get failed operations (exceeded max retries)
  Future<List<SyncQueueData>> getFailedOperations() async {
    try {
      final query = _db.select(_db.syncQueue)
        ..where((t) => t.retryCount.isBiggerOrEqualValue(maxRetries))
        ..orderBy([(t) => OrderingTerm.desc(t.lastAttempt)]);

      return query.get();
    } catch (e) {
      final cause = SyncLog.unwrapCause(e);
      AppLogger.instance.event(
        LogEvents.syncQueueAccessFailed,
        fields: syncQueueAccessFailureFields(
          cause,
          action: SyncQueueAccess.getFailed,
        ),
        error: cause,
        localErrorDetail: true,
      );
      rethrow;
    }
  }

  /// Claims the exact queue snapshot returned by [getPendingOperations].
  ///
  /// Enqueue/coalescing resets [SyncQueueData.lastAttempt] to null. Completion
  /// and failure updates are conditional on the returned token, so a local edit
  /// that arrives while a network write is in flight keeps the queue row alive.
  Future<DateTime?> claimForProcessing(SyncQueueData snapshot) {
    return _db.transaction(() async {
      final current = await (_db.select(
        _db.syncQueue,
      )..where((t) => t.id.equals(snapshot.id))).getSingleOrNull();
      if (current == null ||
          current.entityType != snapshot.entityType ||
          current.entityId != snapshot.entityId ||
          current.syncId != snapshot.syncId ||
          current.operation != snapshot.operation ||
          current.retryCount != snapshot.retryCount ||
          current.baseRevision != snapshot.baseRevision ||
          current.hasAttemptedWrite != snapshot.hasAttemptedWrite ||
          current.lastAttempt != snapshot.lastAttempt) {
        return null;
      }

      final token = _now().toUtc();
      final claimed =
          await (_db.update(
            _db.syncQueue,
          )..where((t) => t.id.equals(snapshot.id))).write(
            SyncQueueCompanion(
              lastAttempt: Value(token),
              hasAttemptedWrite: const Value(true),
            ),
          );
      if (claimed != 1) return null;

      // Drift's DateTime mapping persists whole seconds and may read them in
      // local time. Return the exact stored value so completion/failure CAS
      // checks compare the claimed row against its durable token rather than
      // the higher-precision pre-write value.
      final persisted = await (_db.select(
        _db.syncQueue,
      )..where((t) => t.id.equals(snapshot.id))).getSingleOrNull();
      return persisted?.lastAttempt;
    });
  }

  /// Advances the base of a newer local mutation after an older snapshot was
  /// accepted by the server while its local acknowledgement was superseded.
  Future<bool> advanceBaseRevisionAfterAck({
    required int queueId,
    required int? expectedBaseRevision,
    required int acknowledgedRevision,
  }) {
    return _db.transaction(() async {
      final current = await (_db.select(
        _db.syncQueue,
      )..where((t) => t.id.equals(queueId))).getSingleOrNull();
      if (current == null ||
          current.operation == SyncOperation.create ||
          current.baseRevision != expectedBaseRevision) {
        return false;
      }

      final updated =
          await (_db.update(
            _db.syncQueue,
          )..where((t) => t.id.equals(queueId))).write(
            SyncQueueCompanion(
              baseRevision: Value(acknowledgedRevision),
              hasAttemptedWrite: const Value(false),
              retryCount: const Value(0),
              lastAttempt: const Value(null),
              errorMessage: const Value(null),
            ),
          );
      return updated == 1;
    });
  }

  /// Advances a coalesced entity mutation after a merge-safe side-channel
  /// write (currently `lastReadAt`) consumed its original server base.
  Future<bool> advanceEntityBaseRevisionAfterAck({
    required String entityType,
    required int entityId,
    required int? expectedBaseRevision,
    required int acknowledgedRevision,
  }) {
    return _db.transaction(() async {
      final current =
          await (_db.select(_db.syncQueue)
                ..where((t) => t.entityType.equals(entityType))
                ..where((t) => t.entityId.equals(entityId))
                ..orderBy([(t) => OrderingTerm.asc(t.id)]))
              .getSingleOrNull();
      if (current == null ||
          current.operation == SyncOperation.create ||
          current.baseRevision != expectedBaseRevision) {
        return false;
      }

      final conflictRetry = RevisionConflictCodec.parse(current.errorMessage);
      final canRetryConflict =
          conflictRetry != null && conflictRetry.attempt < maxRetries;

      final updated =
          await (_db.update(
            _db.syncQueue,
          )..where((t) => t.id.equals(current.id))).write(
            SyncQueueCompanion(
              baseRevision: Value(acknowledgedRevision),
              hasAttemptedWrite: const Value(false),
              retryCount: Value(conflictRetry?.attempt ?? 0),
              lastAttempt: conflictRetry == null || canRetryConflict
                  ? const Value(null)
                  : Value(current.lastAttempt),
              errorMessage: conflictRetry == null
                  ? const Value(null)
                  : Value(current.errorMessage),
            ),
          );
      return updated == 1;
    });
  }

  /// Re-derives bases only after local state moved beyond the revision that
  /// produced a server conflict.
  ///
  /// A conflict row is held outside the pending set until pull changes the
  /// local revision. This makes push-only followed by full-sync safe even
  /// though the full sync's push phase runs before its pull phase. The
  /// conflict marker records the local base observed at rejection time, so
  /// coalesced edits that predate the rejection cannot be mistaken for pull
  /// reconciliation and used to bypass the server's compare-and-set check.
  /// Legacy unacknowledged preference creates are repaired first: a rejected
  /// insert has no server revision that pull could advance to.
  Future<int> rederiveBaseRevisionsAfterConflict() {
    return _db.transaction(() async {
      final repaired = await _repairUnacknowledgedPreferenceConflicts();
      final conflicts =
          await (_db.select(_db.syncQueue)..where(
                (t) => t.errorMessage.like('${RevisionConflictCodec.prefix}%'),
              ))
              .get();
      var advanced = 0;
      for (final current in conflicts) {
        final retry = RevisionConflictCodec.parse(current.errorMessage);
        if (retry == null ||
            retry.attempt >= maxRetries ||
            current.operation == SyncOperation.create) {
          continue;
        }
        final derivedBaseRevision = await _deriveBaseRevision(
          current.entityType,
          current.entityId,
          current.operation,
        );
        if (derivedBaseRevision == null ||
            derivedBaseRevision <= retry.localBaseAtConflict ||
            (current.baseRevision != null &&
                derivedBaseRevision <= current.baseRevision!)) {
          continue;
        }

        final updated =
            await (_db.update(
              _db.syncQueue,
            )..where((t) => t.id.equals(current.id))).write(
              SyncQueueCompanion(
                baseRevision: Value(derivedBaseRevision),
                hasAttemptedWrite: const Value(false),
                retryCount: Value(retry.attempt),
                lastAttempt: const Value(null),
              ),
            );
        advanced += updated;
      }
      return advanced + repaired;
    });
  }

  /// Converts a remotely committed create whose acknowledgement was lost into
  /// an update rooted at the observed server revision.
  Future<bool> recoverAttemptedCreateAck({
    required String entityType,
    required int entityId,
    required SyncOperation operation,
    required int acknowledgedRevision,
  }) {
    return _db.transaction(() async {
      final current =
          await (_db.select(_db.syncQueue)
                ..where((t) => t.entityType.equals(entityType))
                ..where((t) => t.entityId.equals(entityId))
                ..orderBy([(t) => OrderingTerm.asc(t.id)]))
              .getSingleOrNull();
      if (current == null ||
          current.operation != SyncOperation.create ||
          !current.hasAttemptedWrite) {
        return false;
      }
      final updated =
          await (_db.update(
            _db.syncQueue,
          )..where((t) => t.id.equals(current.id))).write(
            SyncQueueCompanion(
              operation: Value(operation),
              baseRevision: Value(acknowledgedRevision),
              hasAttemptedWrite: const Value(false),
              retryCount: const Value(0),
              lastAttempt: const Value(null),
              errorMessage: const Value(null),
            ),
          );
      return updated == 1;
    });
  }

  /// Binds a legacy attempted write to the remote identity discovered by pull.
  ///
  /// Before create IDs were reserved atomically, a process could commit a
  /// remote create and stop before persisting its UUID locally. Pull may bind
  /// that row only after an exact logical-payload match (or when the queue
  /// already contains the same UUID). The queued mutation is then rooted at
  /// the observed server revision instead of replaying another create.
  Future<bool> bindAmbiguousCreateAck({
    required String entityType,
    required int entityId,
    required String syncId,
    required int acknowledgedRevision,
  }) {
    return _db.transaction(() async {
      final current =
          await (_db.select(_db.syncQueue)
                ..where((t) => t.entityType.equals(entityType))
                ..where((t) => t.entityId.equals(entityId))
                ..where((t) => t.hasAttemptedWrite.equals(true))
                ..orderBy([(t) => OrderingTerm.asc(t.id)]))
              .getSingleOrNull();
      if (current == null ||
          (current.syncId != null && current.syncId != syncId)) {
        return false;
      }

      final updated =
          await (_db.update(
            _db.syncQueue,
          )..where((t) => t.id.equals(current.id))).write(
            SyncQueueCompanion(
              syncId: Value(syncId),
              operation: Value(
                current.operation == SyncOperation.create
                    ? SyncOperation.update
                    : current.operation,
              ),
              baseRevision: Value(acknowledgedRevision),
              hasAttemptedWrite: const Value(false),
              retryCount: const Value(0),
              lastAttempt: const Value(null),
              errorMessage: const Value(null),
            ),
          );
      if (updated == 1 && isHeldDeleteRow(current)) {
        logHeldDeleteOutcome(HeldDeleteOutcome.bound, 1);
      }
      return updated == 1;
    });
  }

  /// Returns the queued mutable operation's authoritative server base.
  ///
  /// Local revisions count unsynced edits and can advance several times while
  /// this base remains fixed. Pull reconciliation must compare remote rows to
  /// this value rather than to the local mutation counter.
  Future<({int? baseRevision, bool isUnknown, bool isAttemptedCreate})?>
  getMutableRevisionState({
    required String entityType,
    required int entityId,
  }) async {
    final queued =
        await (_db.select(_db.syncQueue)
              ..where((t) => t.entityType.equals(entityType))
              ..where((t) => t.entityId.equals(entityId))
              ..orderBy([(t) => OrderingTerm.asc(t.id)]))
            .get();
    final candidate = queued
        .where(
          (item) =>
              item.operation != SyncOperation.create || item.hasAttemptedWrite,
        )
        .firstOrNull;
    if (candidate == null) return null;
    final isAttemptedCreate =
        candidate.operation == SyncOperation.create &&
        candidate.hasAttemptedWrite;
    return (
      baseRevision: candidate.baseRevision,
      isUnknown:
          !isAttemptedCreate &&
          candidate.baseRevision == null &&
          candidate.hasAttemptedWrite,
      isAttemptedCreate: isAttemptedCreate,
    );
  }

  /// True for a pre-v39 mutable queue row whose server base is unknowable.
  ///
  /// The pull pipeline must preserve its local snapshot and adopt the server
  /// row instead of inferring a base from a coalesced local revision.
  Future<bool> hasUnknownBaseRevision({
    required String entityType,
    required int entityId,
  }) async {
    final queued =
        await (_db.select(_db.syncQueue)
              ..where((t) => t.entityType.equals(entityType))
              ..where((t) => t.entityId.equals(entityId)))
            .get();
    return queued.any(
      (item) =>
          item.operation != SyncOperation.create &&
          item.baseRevision == null &&
          item.hasAttemptedWrite,
    );
  }

  /// Removes a queue row only when no newer local mutation replaced its claim.
  Future<bool> markCompleted(int queueId, {DateTime? claimToken}) async {
    try {
      final statement = _db.delete(_db.syncQueue)
        ..where((t) => t.id.equals(queueId));
      if (claimToken != null) {
        statement.where((t) => t.lastAttempt.equals(claimToken));
      }
      final deleted = await statement.go();
      if (deleted > 0) {
        AppLogger.instance.event(
          LogEvents.syncQueueItemTrace,
          fields: {
            'step': LogValue.token('completed'),
            'queueRef': LogValue.ref(LogRef.rowId(queueId)),
          },
        );
      }
      return deleted > 0;
    } catch (e) {
      final cause = SyncLog.unwrapCause(e);
      AppLogger.instance.event(
        LogEvents.syncQueueAccessFailed,
        fields: {
          ...syncQueueAccessFailureFields(
            cause,
            action: SyncQueueAccess.markCompleted,
          ),
          'queueRef': LogValue.ref(LogRef.rowId(queueId)),
        },
        error: cause,
        localErrorDetail: true,
      );
      return false;
    }
  }

  /// Marks the claimed snapshot failed without penalizing a newer mutation.
  Future<bool> markFailed(int queueId, String error, {DateTime? claimToken}) {
    return _markFailed(
      queueId,
      claimToken: claimToken,
      failureFor: (current) async {
        final nextRetryCount = current.retryCount + 1;
        return (
          error: error,
          storedRetryCount: nextRetryCount,
          attemptCount: nextRetryCount,
          isTerminal: nextRetryCount >= maxRetries,
        );
      },
    );
  }

  /// Holds a stale-base write until pull reconciliation can move its base.
  ///
  /// The existing retry counter is also the durable attempt budget. The row is
  /// temporarily stored at [maxRetries] so another push cannot race ahead of
  /// the required pull; reconciliation restores the recorded attempt count
  /// only while budget remains.
  Future<bool> markRevisionConflictFailed(int queueId, {DateTime? claimToken}) {
    return _markFailed(
      queueId,
      claimToken: claimToken,
      failureFor: (current) async {
        final previous = RevisionConflictCodec.parse(current.errorMessage);
        final priorAttempt = previous?.attempt ?? current.retryCount;
        final attempt = priorAttempt < maxRetries
            ? priorAttempt + 1
            : maxRetries;
        final localBaseAtConflict =
            await _deriveBaseRevision(
              current.entityType,
              current.entityId,
              current.operation,
            ) ??
            -1;
        return (
          error: RevisionConflictCodec.encode(
            attempt: attempt,
            localBaseAtConflict: localBaseAtConflict,
          ),
          storedRetryCount: maxRetries,
          attemptCount: attempt,
          isTerminal: attempt >= maxRetries,
        );
      },
    );
  }

  Future<bool> _markFailed(
    int queueId, {
    required Future<
      ({String error, int storedRetryCount, int attemptCount, bool isTerminal})
    >
    Function(SyncQueueData current)
    failureFor,
    DateTime? claimToken,
  }) {
    return _db.transaction(() async {
      try {
        final current = await (_db.select(
          _db.syncQueue,
        )..where((t) => t.id.equals(queueId))).getSingleOrNull();
        if (current == null ||
            (claimToken != null && current.lastAttempt != claimToken)) {
          return false;
        }

        final failure = await failureFor(current);
        final statement = _db.update(_db.syncQueue)
          ..where((t) => t.id.equals(queueId));
        if (claimToken != null) {
          statement.where((t) => t.lastAttempt.equals(claimToken));
        }
        final updated = await statement.write(
          SyncQueueCompanion(
            retryCount: Value(failure.storedRetryCount),
            lastAttempt: Value(_now()),
            errorMessage: Value(failure.error),
          ),
        );
        if (updated > 0) {
          AppLogger.instance.event(
            LogEvents.syncQueueItemDegraded,
            fields: {
              'step': LogValue.token('failed'),
              'queueRef': LogValue.ref(LogRef.rowId(queueId)),
            },
            error: SyncLog.unwrapCause(failure.error),
          );
          if (failure.isTerminal && current.retryCount < maxRetries) {
            AppLogger.instance.event(
              LogEvents.syncQueueDeadLetterDegraded,
              fields: {
                'entityType': LogValue.token(current.entityType),
                'retryCount': LogValue.count(failure.attemptCount),
              },
            );
          }
        }
        return updated > 0;
      } catch (e) {
        final cause = SyncLog.unwrapCause(e);
        AppLogger.instance.event(
          LogEvents.syncQueueAccessFailed,
          fields: {
            ...syncQueueAccessFailureFields(
              cause,
              action: SyncQueueAccess.markFailed,
            ),
            'queueRef': LogValue.ref(LogRef.rowId(queueId)),
          },
          error: cause,
          localErrorDetail: true,
        );
        return false;
      }
    });
  }

  /// Records a network failure without penalizing a newer local mutation.
  Future<bool> markNetworkFailed(
    int queueId,
    String error, {
    DateTime? claimToken,
  }) async {
    return _db.transaction(() async {
      try {
        final current = await (_db.select(
          _db.syncQueue,
        )..where((t) => t.id.equals(queueId))).getSingleOrNull();
        if (current == null) return false;
        final busy = error == 'server_busy';
        // Store the capped admission wait in the existing scheduling timestamp,
        // never in error text or the finite failure counter. Older releases use
        // the same timestamp predicate and therefore also retry this row.
        final delay = retryDelayForAttempt(maxRetries - 1);
        // A dead-lettered row (retryCount >= maxRetries) has no tier of its
        // own; cap it rather than throw from the schedule's index check.
        final tier = min(current.retryCount, maxRetries - 1);
        final nextAttempt = busy
            ? _now().add(delay - retryDelayForAttempt(tier))
            : _now();
        final statement = _db.update(_db.syncQueue)
          ..where((t) => t.id.equals(queueId));
        if (claimToken != null) {
          statement.where((t) => t.lastAttempt.equals(claimToken));
        }
        final updated = await statement.write(
          SyncQueueCompanion(
            // DON'T increment retryCount for network errors
            lastAttempt: Value(nextAttempt),
            errorMessage: busy
                ? const Value.absent()
                : Value('Network: $error'),
          ),
        );
        // The bounded remote operation owns busy-refusal reporting. Record
        // only scheduling facts here so exported logs explain the capped wait.
        if (updated > 0 && busy) {
          AppLogger.instance.event(
            LogEvents.syncQueueItemTrace,
            fields: {
              'step': LogValue.token('busy_backoff'),
              'queueRef': LogValue.ref(LogRef.rowId(queueId)),
              'retryTier': LogValue.count(maxRetries - 1),
              'delayMs': LogValue.elapsed(delay),
            },
            releaseVisible: true,
          );
        }
        if (updated > 0 && !busy) {
          AppLogger.instance.event(
            LogEvents.syncQueueItemDegraded,
            fields: {
              'step': LogValue.token('network_failed'),
              'queueRef': LogValue.ref(LogRef.rowId(queueId)),
            },
            error: SyncLog.unwrapCause(error),
          );
        }
        return updated > 0;
      } catch (e) {
        final cause = SyncLog.unwrapCause(e);
        AppLogger.instance.event(
          LogEvents.syncQueueAccessFailed,
          fields: {
            ...syncQueueAccessFailureFields(
              cause,
              action: SyncQueueAccess.markNetworkFailed,
            ),
            'queueRef': LogValue.ref(LogRef.rowId(queueId)),
          },
          error: cause,
          localErrorDetail: true,
        );
        return false;
      }
    });
  }

  /// Get count of items waiting (in backoff or ready)
  Future<int> getWaitingCount() async {
    try {
      final count =
          await (_db.selectOnly(_db.syncQueue)
                ..where(_db.syncQueue.retryCount.isSmallerThanValue(maxRetries))
                ..addColumns([_db.syncQueue.id.count()]))
              .map((row) => row.read(_db.syncQueue.id.count()) ?? 0)
              .getSingle();
      return count;
    } catch (e) {
      final cause = SyncLog.unwrapCause(e);
      AppLogger.instance.event(
        LogEvents.syncQueueAccessFailed,
        fields: syncQueueAccessFailureFields(
          cause,
          action: SyncQueueAccess.getWaitingCount,
        ),
        error: cause,
        localErrorDetail: true,
      );
      return 0;
    }
  }

  /// Persists a generated create UUID in both the entity and its claimed
  /// queue row before any network write can observe the reservation.
  Future<bool> reserveCreateSyncId({
    required int queueId,
    required String entityType,
    required int entityId,
    required int localRevision,
    required String syncId,
  }) {
    return _db.transaction(() async {
      final reserved = switch (entityType) {
        'folder' =>
          await (_db.update(_db.folders)
                ..where((t) => t.id.equals(entityId))
                ..where((t) => t.localRevision.equals(localRevision))
                ..where((t) => t.syncId.isNull()))
              .write(FoldersCompanion(syncId: Value(syncId))),
        'conversation' =>
          await (_db.update(_db.conversations)
                ..where((t) => t.id.equals(entityId))
                ..where((t) => t.localRevision.equals(localRevision))
                ..where((t) => t.syncId.isNull()))
              .write(ConversationsCompanion(syncId: Value(syncId))),
        'message' =>
          await (_db.update(_db.messages)
                ..where((t) => t.id.equals(entityId))
                ..where((t) => t.localRevision.equals(localRevision))
                ..where((t) => t.syncId.isNull()))
              .write(MessagesCompanion(syncId: Value(syncId))),
        'tool_data' =>
          await (_db.update(_db.toolData)
                ..where((t) => t.id.equals(entityId))
                ..where((t) => t.localRevision.equals(localRevision))
                ..where((t) => t.syncId.isNull()))
              .write(ToolDataCompanion(syncId: Value(syncId))),
        'agent_memory' =>
          await (_db.update(_db.agentMemories)
                ..where((t) => t.id.equals(entityId))
                ..where((t) => t.localRevision.equals(localRevision))
                ..where((t) => t.syncId.isNull()))
              .write(AgentMemoriesCompanion(syncId: Value(syncId))),
        'agent_run' =>
          await (_db.update(_db.agentRuns)
                ..where((t) => t.id.equals(entityId))
                ..where((t) => t.localRevision.equals(localRevision))
                ..where((t) => t.syncId.isNull()))
              .write(AgentRunsCompanion(syncId: Value(syncId))),
        _ => throw ArgumentError.value(entityType, 'entityType'),
      };
      if (reserved != 1) return false;
      if (entityType == 'conversation') {
        await (_db.update(_db.costEvents)..where(
              (event) => event.conversationSyncId.equals(
                localCostConversationReference(entityId),
              ),
            ))
            .write(CostEventsCompanion(conversationSyncId: Value(syncId)));
      }
      final queueUpdated =
          await (_db.update(_db.syncQueue)
                ..where((t) => t.id.equals(queueId))
                ..where((t) => t.entityType.equals(entityType))
                ..where((t) => t.entityId.equals(entityId)))
              .write(SyncQueueCompanion(syncId: Value(syncId)));
      if (queueUpdated != 1) {
        throw StateError(
          'Claimed sync queue row disappeared during UUID reserve',
        );
      }
      return true;
    });
  }

  /// Update sync ID after successful creation
  Future<void> updateSyncId(int queueId, String syncId) async {
    try {
      await (_db.update(_db.syncQueue)..where((t) => t.id.equals(queueId)))
          .write(SyncQueueCompanion(syncId: Value(syncId)));
    } catch (e) {
      final cause = SyncLog.unwrapCause(e);
      AppLogger.instance.event(
        LogEvents.syncQueueAccessFailed,
        fields: {
          ...syncQueueAccessFailureFields(
            cause,
            action: SyncQueueAccess.updateSyncId,
          ),
          'queueRef': LogValue.ref(LogRef.rowId(queueId)),
        },
        error: cause,
        localErrorDetail: true,
      );
      rethrow;
    }
  }

  /// Resolves whether a local delete can safely purge a never-written create.
  ///
  /// Callers must invoke this from the same database transaction that deletes
  /// or tombstones the entity. An attempted create with no durable UUID cannot
  /// be deleted safely because an older client may already have committed it.
  /// Only the conversation repository passes [holdUnidentifiedDelete]: it then
  /// keeps the tombstone as a held delete for pull to bind or retire.
  Future<({bool hardDelete, String? syncId})> prepareDeleteForEntity({
    required String entityType,
    required int entityId,
    required String? localSyncId,
    bool holdUnidentifiedDelete = false,
  }) async {
    final entries =
        await (_db.select(_db.syncQueue)
              ..where((t) => t.entityType.equals(entityType))
              ..where((t) => t.entityId.equals(entityId))
              ..orderBy([(t) => OrderingTerm.asc(t.id)]))
            .get();
    final creates = entries
        .where((item) => item.operation == SyncOperation.create)
        .toList(growable: false);
    if (creates.isNotEmpty &&
        creates.every((item) => !item.hasAttemptedWrite)) {
      await removeForEntity(entityType: entityType, entityId: entityId);
      return (hardDelete: true, syncId: null);
    }

    final effectiveSyncId = localSyncId?.isNotEmpty == true
        ? localSyncId
        : entries.map((item) => item.syncId).whereType<String>().firstOrNull;
    if (effectiveSyncId != null && effectiveSyncId.isNotEmpty) {
      return (hardDelete: false, syncId: effectiveSyncId);
    }
    if (entries.any((item) => item.hasAttemptedWrite)) {
      if (holdUnidentifiedDelete) return (hardDelete: false, syncId: null);
      throw StateError(
        'SYNC_CREATE_IDENTITY_RECOVERY_REQUIRED:$entityType:$entityId',
      );
    }

    await removeForEntity(entityType: entityType, entityId: entityId);
    return (hardDelete: true, syncId: null);
  }

  /// Remove all operations for a specific entity
  Future<void> removeForEntity({
    required String entityType,
    required int entityId,
  }) async {
    try {
      await (_db.delete(_db.syncQueue)
            ..where((t) => t.entityType.equals(entityType))
            ..where((t) => t.entityId.equals(entityId)))
          .go();
    } catch (e) {
      final cause = SyncLog.unwrapCause(e);
      AppLogger.instance.event(
        LogEvents.syncQueueAccessFailed,
        fields: {
          ...syncQueueAccessFailureFields(
            cause,
            action: SyncQueueAccess.removeEntity,
          ),
          'entity': LogValue.token(entityType),
          'entityRef': LogValue.ref(LogRef.rowId(entityId)),
        },
        error: cause,
        localErrorDetail: true,
      );
      rethrow;
    }
  }

  /// Releases old ordinary failures only for rows rebuilt by the pending audit.
  /// Other intents and revision-conflict holds survive until resolved.
  Future<int> cleanup({Duration? olderThan}) => _cleanup(olderThan: olderThan);

  /// Explicitly retries failures; conflicts require a strictly newer local base.
  Future<void> resetFailedOperations() => _resetFailedOperations();

  /// Recovers transient failures after cooldown without resetting conflict budgets.
  Future<int> autoRecoverStuckItems({
    Duration cooldown = const Duration(minutes: 10),
  }) => _autoRecoverStuckItems(cooldown: cooldown);

  /// Logs a failed display read. A closed database means its owner retired it
  /// (sign-out, partition close): an expected stop, traced, not a failure.
  void _logDisplayReadFailure(Object cause, SyncQueueAccess action) {
    final closed = failureIsClosedDatabase(cause);
    AppLogger.instance.event(
      closed ? LogEvents.syncQueueAccessTrace : LogEvents.syncQueueAccessFailed,
      fields: syncQueueAccessFailureFields(cause, action: action),
      error: closed ? null : cause,
      localErrorDetail: !closed,
    );
  }

  /// Get queue statistics
  Future<SyncQueueStats> getStats() async {
    try {
      final allOperations = await _db.select(_db.syncQueue).get();

      final pending = allOperations
          .where((o) => o.retryCount < maxRetries)
          .length;
      final failed = allOperations
          .where((o) => o.retryCount >= maxRetries)
          .length;

      // Count by entity type
      final byEntityType = <String, int>{};
      for (final op in allOperations) {
        byEntityType[op.entityType] = (byEntityType[op.entityType] ?? 0) + 1;
      }

      // Count by operation
      final byOperation = <String, int>{};
      for (final op in allOperations) {
        final opName = op.operation.name;
        byOperation[opName] = (byOperation[opName] ?? 0) + 1;
      }

      return SyncQueueStats(
        pendingCount: pending,
        failedCount: failed,
        totalCount: allOperations.length,
        countByEntityType: byEntityType,
        countByOperation: byOperation,
      );
    } catch (e) {
      _logDisplayReadFailure(SyncLog.unwrapCause(e), SyncQueueAccess.getStats);
      rethrow;
    }
  }

  /// Counts retained files requiring explicit byte replacement, independently
  /// of whether this device has authority to upload their eventual repair.
  Future<int> getRepairRequiredCount() async {
    final count = _db.workspaceFiles.id.count();
    final result =
        await (_db.selectOnly(_db.workspaceFiles)
              ..addColumns([count])
              ..where(
                _db.workspaceFiles.syncDisposition.equals('repairRequired') &
                    _db.workspaceFiles.isDeleted.equals(false),
              ))
            .getSingle();
    return result.read(count) ?? 0;
  }

  /// Counts all unresolved local obligations. Retry-exhausted queue rows and
  /// detached repair markers remain user work without automatic upload claims.
  Future<int> getPendingCount() async {
    try {
      final count = await (_db.selectOnly(
        _db.syncQueue,
      )..addColumns([_db.syncQueue.id.count()])).getSingle();

      final runtime = await _db
          .customSelect(
            'SELECT '
            '(SELECT COUNT(*) FROM projects WHERE pending_sync = 1) + '
            '(SELECT COUNT(*) FROM agent_skills WHERE pending_sync = 1) + '
            '(SELECT COUNT(*) FROM agent_skill_files WHERE pending_sync = 1) + '
            '(SELECT COUNT(*) FROM tasks WHERE pending_sync = 1) + '
            "(SELECT COUNT(*) FROM workspace_files WHERE pending_sync = 1 OR "
            "(sync_disposition = 'repairRequired' AND is_deleted = 0)) "
            'AS pending_count',
            readsFrom: {
              _db.projects,
              _db.agentSkills,
              _db.agentSkillFiles,
              _db.tasks,
              _db.workspaceFiles,
            },
          )
          .getSingle();
      return (count.read(_db.syncQueue.id.count()) ?? 0) +
          runtime.read<int>('pending_count');
    } catch (e) {
      _logDisplayReadFailure(
        SyncLog.unwrapCause(e),
        SyncQueueAccess.getPendingCount,
      );
      rethrow;
    }
  }

  /// Check if there are any pending operations
  Future<bool> hasPendingOperations() async {
    final count = await getPendingCount();
    return count > 0;
  }

  /// Whether an insert-only mutation may already exist remotely without an
  /// acknowledgement.
  ///
  /// This includes a delete coalesced over an attempted create: the tombstone
  /// must retain the unknown create base so a missing remote row can be
  /// inserted, but must pre-pull in case the original create committed.
  Future<bool> hasAttemptedCreate() async {
    final attempted =
        await (_db.select(_db.syncQueue)
              ..where(
                (t) =>
                    t.operation.equals(SyncOperation.create.name) |
                    (t.operation.equals(SyncOperation.delete.name) &
                        t.baseRevision.isNull()),
              )
              ..where((t) => t.hasAttemptedWrite.equals(true))
              ..limit(1))
            .getSingleOrNull();
    return attempted != null;
  }

  /// Entity types with an insert-only mutation that may already exist remotely
  /// without an acknowledgement.
  Future<Set<String>> entityTypesWithAttemptedCreates() async {
    final attempted =
        await (_db.select(_db.syncQueue)
              ..where(
                (t) =>
                    t.operation.equals(SyncOperation.create.name) |
                    (t.operation.equals(SyncOperation.delete.name) &
                        t.baseRevision.isNull()),
              )
              ..where((t) => t.hasAttemptedWrite.equals(true)))
            .get();
    return attempted.map((item) => item.entityType).toSet();
  }

  /// Clear the entire sync queue
  ///
  /// This should be called when the cloud account was wiped from another device,
  /// to prevent this device from re-uploading its data to the empty cloud.
  Future<void> clearQueue() async {
    try {
      final deleted = await _db.delete(_db.syncQueue).go();
      AppLogger.instance.event(
        LogEvents.syncQueueMaintenanceObserved,
        fields: {
          'action': LogValue.token('clear_queue'),
          'count': LogValue.count(deleted),
        },
      );
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.syncQueueMaintenanceFailed,
        fields: {'action': LogValue.token('clear_queue')},
        error: SyncLog.unwrapCause(e),
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      rethrow;
    }
  }

  /// Clear all syncIds from local data
  ///
  /// This should be called when "Device wins" is chosen during initial sync,
  /// to allow all local data to be re-uploaded as new items (since the remote
  /// was wiped). Without this, enqueueAllForInitialSync() finds 0 items because
  /// they already have syncIds pointing to now-deleted remote data.
  Future<void> clearAllSyncIds() async {
    try {
      await _db.transaction(() async {
        await _db.delete(_db.syncQueue).go();
        await _db.delete(_db.syncState).go();
        await _db.resetRuntimeV2SyncIdentities();
        AppLogger.instance.event(
          LogEvents.syncQueueMaintenanceObserved,
          fields: {'action': LogValue.token('clear_sync_ids_started')},
        );

        await _resetLegacyGenerationGraph();
      });
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.syncQueueMaintenanceFailed,
        fields: {'action': LogValue.token('clear_sync_ids')},
        error: SyncLog.unwrapCause(e),
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      rethrow;
    }
  }

  /// Clear all sync state timestamps to force full re-sync on next login.
  ///
  /// This should be called when signing out to ensure a fresh sync
  /// when the user signs back in. Without this, the SyncState table
  /// retains old lastSyncTime values, causing the next sync to only
  /// pull items updated after those stale timestamps.
  Future<void> clearSyncState() async {
    try {
      final deleted = await _db.delete(_db.syncState).go();
      AppLogger.instance.event(
        LogEvents.syncQueueMaintenanceObserved,
        fields: {
          'action': LogValue.token('clear_sync_state'),
          'count': LogValue.count(deleted),
        },
      );
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.syncQueueMaintenanceFailed,
        fields: {'action': LogValue.token('clear_sync_state')},
        error: SyncLog.unwrapCause(e),
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      rethrow;
    }
  }

  /// Enqueue all existing data for initial sync
  ///
  /// This should be called when sync is first enabled to push all existing
  /// folders, conversations, messages, tool data, and cost events to the
  /// server. Attachments are discovered and uploaded by AttachmentSyncService
  /// after messages have syncIds, so they are intentionally not queued here.
  ///
  /// Existing queue entries retain their mutation and retry evidence.
  /// Order: folders first (so conversations can reference them), then conversations, then messages.
  Future<int> enqueueAllForInitialSync() =>
      InitialSyncEnqueuer(_db).enqueueAllForInitialSync();
}
