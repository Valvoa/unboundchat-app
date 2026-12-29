// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../core/database/database.dart';
import '../../../core/database/runtime_v2_sync_reset.dart';
import '../../../core/database/tables.dart';
import '../../../core/utils/log_ref.dart';
import '../../../features/agent/domain/agent_memory.dart'
    show agentMemorySyncableTypes;
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../sync_log.dart';
import 'revision_conflict_codec.dart';

/// Populates initial queue metadata while preserving existing mutation evidence.
class InitialSyncEnqueuer {
  InitialSyncEnqueuer(this._db);

  final AppDatabase _db;

  /// Populate metadata in bounded transactions. Existing queue rows already
  /// describe the latest mutation: startup must not reset claims or conflict
  /// holds as if another local edit had occurred.
  Future<({int added, int skipped})> _populateInitialQueue<T extends Table, D>(
    TableInfo<T, D> table, {
    required String entityType,
    required LogRef runRef,
    required GeneratedColumn<int> id,
    required GeneratedColumn<String> syncId,
    required Expression<bool> eligible,
    List<Expression> extraColumns = const [],
    SyncOperation Function(TypedResult row)? operationFor,
    int? Function(TypedResult row)? baseRevisionFor,
  }) async {
    const pageSize = 256;
    var afterId = 0;
    var added = 0;
    var skipped = 0;
    while (true) {
      final page = await _db.transaction(() async {
        final rows =
            await (_db.selectOnly(table)
                  ..addColumns([id, syncId, ...extraColumns])
                  ..where(eligible & id.isBiggerThanValue(afterId))
                  ..orderBy([OrderingTerm.asc(id)])
                  ..limit(pageSize))
                .get();
        if (rows.isEmpty) return <int>[];
        final ids = rows.map((row) => row.read(id)!).toList();
        final queued =
            await (_db.selectOnly(_db.syncQueue)
                  ..addColumns([_db.syncQueue.entityId])
                  ..where(
                    _db.syncQueue.entityType.equals(entityType) &
                        _db.syncQueue.entityId.isIn(ids),
                  ))
                .get();
        final existing = queued
            .map((row) => row.read(_db.syncQueue.entityId)!)
            .toSet();
        await _db.batch((batch) {
          batch.insertAll(_db.syncQueue, [
            for (final row in rows)
              if (!existing.contains(row.read(id)))
                SyncQueueCompanion.insert(
                  entityType: entityType,
                  entityId: row.read(id)!,
                  syncId: Value(row.read(syncId)),
                  operation: operationFor?.call(row) ?? SyncOperation.create,
                  baseRevision: Value(baseRevisionFor?.call(row)),
                ),
          ]);
        });
        // The server accepts a first write only as a create without a base. A
        // claimed edit was not sent: the push stores the sync id beforehand.
        if (operationFor == null) {
          await (_db.update(_db.syncQueue)..where(
                (t) =>
                    t.entityType.equals(entityType) &
                    t.entityId.isIn(ids) &
                    t.operation.equalsValue(SyncOperation.update) &
                    (t.errorMessage.isNull() |
                        t.errorMessage
                            .like('${RevisionConflictCodec.prefix}%')
                            .not()),
              ))
              .write(
                const SyncQueueCompanion(
                  operation: Value(SyncOperation.create),
                  baseRevision: Value(null),
                  hasAttemptedWrite: Value(false),
                  retryCount: Value(0),
                  lastAttempt: Value(null),
                  errorMessage: Value(null),
                ),
              );
        }
        // The push reads the row, not the queue: an entry for a row that does
        // not wait would be dropped. An import clears both flags. A blank sync
        // id is no id: the push reserves one only where it is NULL.
        await _db.customUpdate(
          'UPDATE ${table.actualTableName} SET pending_sync = 1, '
          "sync_id = NULLIF(sync_id, '') "
          "WHERE (pending_sync = 0 OR sync_id = '') "
          'AND id IN (${List.filled(ids.length, '?').join(', ')})',
          variables: [for (final rowId in ids) Variable.withInt(rowId)],
          updates: {table},
          updateKind: UpdateKind.update,
        );
        added += ids.length - existing.length;
        skipped += existing.length;
        return ids;
      });
      if (page.isEmpty) break;
      afterId = page.last;
      AppLogger.instance.event(
        LogEvents.syncQueuePopulationProgress,
        fields: {
          'entity': LogValue.token(entityType),
          'runRef': LogValue.ref(runRef),
          'count': LogValue.count(page.length),
        },
      );
    }
    return (added: added, skipped: skipped);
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
  Future<int> enqueueAllForInitialSync() => enqueueUnsent(repairing: false);

  /// Local ids inline: an account can hold more than SQLite binds at once.
  static Expression<bool> _not(GeneratedColumn<int> id, Set<int> ids) =>
      CustomExpression('"${id.tableName}"."id" NOT IN (${ids.join(',')})');

  /// A memory whose chat or project stays local would wait forever for its
  /// parent, and one of a deleted project stays on this device.
  Expression<bool> _reachable(
    $AgentMemoriesTable memories,
    JoinedSelectStatement localConversationIds,
    Set<int> exceptProjects,
  ) {
    final projects = _db.projects;
    final gone = _db.selectOnly(projects)
      ..addColumns([projects.id])
      ..where(
        projects.id.isIn(exceptProjects) | projects.isDeleted.equals(true),
      );
    return (memories.conversationId.isNull() |
            memories.conversationId.isInQuery(localConversationIds)) &
        (memories.projectId.isNull() | memories.projectId.isNotInQuery(gone));
  }

  /// The same pass for rows an older build never sent, leaving out copies of
  /// rows the cloud already knows and answers that are still being written.
  Future<int> enqueueUnsent({
    bool repairing = true,
    Set<int> exceptFolders = const {},
    Set<int> exceptProjects = const {},
    Set<int> exceptConversations = const {},
  }) async {
    int count = 0;
    int skipped = 0;
    final stopwatch = Stopwatch()..start();
    final runRef = SyncLog.runRef(SyncLog.newRunId());

    try {
      AppLogger.instance.event(
        LogEvents.syncQueuePopulationStarted,
        fields: {'runRef': LogValue.ref(runRef)},
      );
      if (!repairing) {
        count += await _db.transaction(_db.enqueueRuntimeV2InitialSync);
      }
      final preferences = _db.conversationPreferences;
      final preferenceResult = await _populateInitialQueue(
        preferences,
        entityType: 'conversation_preference',
        runRef: runRef,
        id: preferences.id,
        syncId: preferences.syncId,
        eligible: preferences.pendingSync.equals(true),
        extraColumns: [preferences.serverRevision],
        operationFor: (_) => SyncOperation.update,
        baseRevisionFor: (row) {
          final revision = row.read(preferences.serverRevision)!;
          return revision > 0 ? revision : null;
        },
      );
      count += preferenceResult.added;
      skipped += preferenceResult.skipped;

      final folders = _db.folders;
      final conversations = _db.conversations;
      final messages = _db.messages;
      final localConversationIds = _db.selectOnly(conversations)
        ..addColumns([conversations.id])
        ..where(
          conversations.kind.equalsValue(ConversationKind.local) &
              conversations.isDeleted.equals(false) &
              _not(conversations.id, exceptConversations),
        );
      // Parents are fully populated before children, without loading bodies or
      // issuing one ownership lookup and one transaction per message.
      final folderResult = await _populateInitialQueue(
        folders,
        entityType: 'folder',
        runRef: runRef,
        id: folders.id,
        syncId: folders.syncId,
        eligible:
            (folders.syncId.isNull() | folders.syncId.equals('')) &
            folders.isDeleted.equals(false) &
            _not(folders.id, exceptFolders),
      );
      count += folderResult.added;
      skipped += folderResult.skipped;
      final conversationResult = await _populateInitialQueue(
        conversations,
        entityType: 'conversation',
        runRef: runRef,
        id: conversations.id,
        syncId: conversations.syncId,
        eligible:
            (conversations.syncId.isNull() | conversations.syncId.equals('')) &
            conversations.isDeleted.equals(false) &
            conversations.kind.equalsValue(ConversationKind.local) &
            _not(conversations.id, exceptConversations),
      );
      count += conversationResult.added;
      skipped += conversationResult.skipped;
      final messageResult = await _populateInitialQueue(
        messages,
        entityType: 'message',
        runRef: runRef,
        id: messages.id,
        syncId: messages.syncId,
        eligible:
            (messages.syncId.isNull() | messages.syncId.equals('')) &
            messages.isDeleted.equals(false) &
            messages.conversationId.isInQuery(localConversationIds) &
            (repairing
                ? messages.status.equalsValue(MessageStatus.streaming).not()
                : const Constant(true)),
      );
      count += messageResult.added;
      skipped += messageResult.skipped;

      final toolData = _db.toolData;
      final toolResult = await _populateInitialQueue(
        toolData,
        entityType: 'tool_data',
        runRef: runRef,
        id: toolData.id,
        syncId: toolData.syncId,
        eligible:
            (toolData.syncId.isNull() | toolData.syncId.equals('')) &
            toolData.isDeleted.equals(false) &
            (repairing
                ? toolData.conversationId.isInQuery(localConversationIds)
                : const Constant(true)),
      );
      count += toolResult.added;
      skipped += toolResult.skipped;
      final memories = _db.agentMemories;
      final memoryResult = await _populateInitialQueue(
        memories,
        entityType: 'agent_memory',
        runRef: runRef,
        id: memories.id,
        syncId: memories.syncId,
        eligible:
            (memories.syncId.isNull() | memories.syncId.equals('')) &
            memories.isDeleted.equals(false) &
            memories.type.isInValues(agentMemorySyncableTypes.toList()) &
            (repairing
                ? _reachable(memories, localConversationIds, exceptProjects)
                : const Constant(true)),
      );
      count += memoryResult.added;
      skipped += memoryResult.skipped;
      final runs = _db.agentRuns;
      final runResult = await _populateInitialQueue(
        runs,
        entityType: 'agent_run',
        runRef: runRef,
        id: runs.id,
        syncId: runs.syncId,
        eligible:
            runs.syncId.isNotNull() &
            runs.pendingSync.equals(true) &
            runs.status.isInValues([
              AgentRunStatus.completed,
              AgentRunStatus.failed,
              AgentRunStatus.cancelled,
            ]),
        extraColumns: [runs.isDeleted, runs.localRevision],
        operationFor: (row) => row.read(runs.isDeleted)!
            ? SyncOperation.delete
            : row.read(runs.localRevision)! <= 1
            ? SyncOperation.create
            : SyncOperation.update,
        baseRevisionFor: (row) {
          if (!row.read(runs.isDeleted)! &&
              row.read(runs.localRevision)! <= 1) {
            return null;
          }
          final revision = row.read(runs.localRevision)!;
          return revision > 0 ? revision - 1 : 0;
        },
      );
      count += runResult.added;
      skipped += runResult.skipped;
      final costs = _db.costEvents;
      final costResult = await _populateInitialQueue(
        costs,
        entityType: 'cost_event',
        runRef: runRef,
        id: costs.id,
        syncId: costs.syncId,
        eligible:
            (costs.syncId.isNull() | costs.syncId.equals('')) &
            costs.pendingSync.equals(true),
      );
      count += costResult.added;
      skipped += costResult.skipped;

      AppLogger.instance.event(
        LogEvents.syncQueuePopulationOk,
        fields: {
          'count': LogValue.count(count),
          'skipped': LogValue.count(skipped),
          'runRef': LogValue.ref(runRef),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        },
      );
      return repairing ? count + skipped : count;
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.syncQueuePopulationFailed,
        fields: {
          'runRef': LogValue.ref(runRef),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        },
        error: SyncLog.unwrapCause(e),
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      rethrow;
    }
  }
}
