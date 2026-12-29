// SPDX-License-Identifier: MIT
part of 'sync_queue_manager.dart';

/// Queries defining the pending-sync audit and its cleanup coverage.
/// Types absent here have no audit recovery path and retain their queue intent.
abstract final class SyncPendingAudit {
  static const _pendingQueries = <String, String>{
    'conversation':
        'SELECT c.id, c.sync_id FROM conversations c '
        'WHERE c.pending_sync = 1 AND c.is_deleted = 0',
    'message':
        'SELECT m.id, m.sync_id FROM messages m '
        'WHERE m.pending_sync = 1 AND m.is_deleted = 0',
    'cost_event':
        'SELECT ce.id, ce.sync_id FROM cost_events ce '
        'WHERE ce.pending_sync = 1',
    'agent_run':
        'SELECT ar.id, ar.sync_id, ar.is_deleted, ar.local_revision '
        'FROM agent_runs ar WHERE ar.pending_sync = 1',
  };

  static final orphanQueries = Map<String, String>.unmodifiable({
    for (final entry in _pendingQueries.entries)
      entry.key:
          'SELECT candidate.* FROM (${entry.value}) candidate '
          'WHERE NOT EXISTS (SELECT 1 FROM sync_queue sq '
          "WHERE sq.entity_type = '${entry.key}' "
          'AND sq.entity_id = candidate.id)',
  });

  // Use the audit's row predicate inside the DELETE itself so missing,
  // non-pending and excluded tombstone rows cannot lose their queued intent.
  static Expression<bool> _canRequeue($SyncQueueTable queue) => _pendingQueries
      .entries
      .map(
        (entry) =>
            queue.entityType.equals(entry.key) &
            CustomExpression<bool>(
              'EXISTS (SELECT 1 FROM (${entry.value}) candidate '
              'WHERE candidate.id = sync_queue.entity_id)',
            ),
      )
      .reduce((left, right) => left | right);
}

extension _SyncQueueMaintenance on SyncQueueManager {
  /// Repairs the invalid create base persisted by v68 clients. Requiring the
  /// old queue base and conflict snapshot makes this a one-time correction:
  /// conflicts from a corrected create keep the ordinary reconciliation hold.
  Future<int> _repairUnacknowledgedPreferenceConflicts() async {
    final held =
        await (_db.select(_db.syncQueue)
              ..where((t) => t.entityType.equals('conversation_preference'))
              ..where((t) => t.baseRevision.equals(0))
              ..where(
                (t) => t.retryCount.isBiggerOrEqualValue(
                  SyncQueueManager.maxRetries,
                ),
              )
              ..where(
                (t) => t.errorMessage.like(
                  '${SyncQueueManager._revisionConflictRetryPrefix}%',
                ),
              ))
            .get();
    var repaired = 0;
    for (final current in held) {
      final retry = SyncQueueManager._parseRevisionConflictRetry(
        current.errorMessage,
      );
      if (retry == null || retry.localBaseAtConflict != 0) continue;
      final preference = await (_db.select(
        _db.conversationPreferences,
      )..where((t) => t.id.equals(current.entityId))).getSingleOrNull();
      if (preference == null ||
          !preference.pendingSync ||
          preference.serverRevision != 0 ||
          preference.syncId != current.syncId) {
        continue;
      }
      repaired +=
          await (_db.update(
            _db.syncQueue,
          )..where((t) => t.id.equals(current.id))).write(
            const SyncQueueCompanion(
              baseRevision: Value(null),
              hasAttemptedWrite: Value(false),
              retryCount: Value(0),
              lastAttempt: Value(null),
              errorMessage: Value(null),
            ),
          );
    }
    if (repaired > 0) {
      AppLogger.instance.event(
        LogEvents.syncQueueMaintenanceObserved,
        fields: {
          'action': LogValue.token('repair_unacknowledged_preferences'),
          'count': LogValue.count(repaired),
        },
      );
    }
    return repaired;
  }

  /// Runs in the reset transaction: cloud revisions belong to the retired
  /// generation, including null-identity rows that were still queued locally.
  /// Native execution references and incurred billing facts stay unchanged.
  Future<void> _resetLegacyGenerationGraph() async {
    // Ordinary conversations receive new cloud IDs; their cached favorites
    // backfill with those IDs on push. Hermes keeps its shared remote route.
    await _db.customStatement(
      "DELETE FROM conversation_preferences WHERE identity LIKE '[\"conversation\",%'",
    );
    await _db
        .update(_db.conversationPreferences)
        .write(
          const ConversationPreferencesCompanion(
            serverRevision: Value(0),
            pendingSync: Value(true),
          ),
        );
    await _db.customStatement(
      'UPDATE folders SET sync_id=NULL, synced_at=NULL, local_revision=1, '
      'pending_sync=NOT is_deleted',
    );
    await _db.customStatement(
      "UPDATE conversations SET sync_id=NULL, synced_at=NULL, local_revision=1, "
      "pending_sync=NOT is_deleted WHERE kind='local'",
    );
    await _db.customStatement(
      'UPDATE messages SET sync_id=NULL, synced_at=NULL, local_revision=1, '
      'pending_sync=NOT is_deleted WHERE conversation_id IN '
      "(SELECT id FROM conversations WHERE kind='local')",
    );
    await _db.customStatement(
      'UPDATE tool_data SET sync_id=NULL, local_revision=1, '
      'pending_sync=NOT is_deleted WHERE conversation_id IN '
      "(SELECT id FROM conversations WHERE kind='local')",
    );
    final localChats = _db.selectOnly(_db.conversations)
      ..addColumns([_db.conversations.id])
      ..where(_db.conversations.kind.equalsValue(ConversationKind.local));
    await (_db.update(_db.agentMemories)..where(
          (row) =>
              row.type.isInValues(agentMemorySyncableTypes.toList()) &
              (row.conversationId.isNull() |
                  row.conversationId.isInQuery(localChats)),
        ))
        .write(
          const AgentMemoriesCompanion(
            syncId: Value(null),
            localRevision: Value(1),
            pendingSync: Value(true),
          ),
        );
    await (_db.update(_db.agentMemories)..where(
          (row) =>
              row.type.isInValues(agentMemorySyncableTypes.toList()) &
              row.isDeleted.equals(true) &
              (row.conversationId.isNull() |
                  row.conversationId.isInQuery(localChats)),
        ))
        .write(const AgentMemoriesCompanion(pendingSync: Value(false)));
    await (_db.update(
      _db.systemPrompts,
    )..where((row) => row.isBuiltIn.equals(false))).write(
      const SystemPromptsCompanion(
        syncId: Value(null),
        localRevision: Value(1),
        pendingSync: Value(true),
      ),
    );
    await _db.customStatement(
      'UPDATE system_prompts SET pending_sync=0 WHERE is_deleted=1 AND is_built_in=0',
    );
    final terminalRuns =
        await (_db.select(_db.agentRuns)..where(
              (row) =>
                  row.status.isInValues([
                    AgentRunStatus.completed,
                    AgentRunStatus.failed,
                    AgentRunStatus.cancelled,
                  ]) &
                  (row.conversationId.isNull() |
                      row.conversationId.isInQuery(localChats)),
            ))
            .get();
    for (final run in terminalRuns) {
      await (_db.update(
        _db.agentRuns,
      )..where((row) => row.id.equals(run.id))).write(
        AgentRunsCompanion(
          syncId: Value(run.isDeleted ? null : const Uuid().v4()),
          localRevision: const Value(1),
          pendingSync: Value(!run.isDeleted),
        ),
      );
    }
    final localMessages = _db.selectOnly(_db.messages)
      ..addColumns([_db.messages.id])
      ..where(_db.messages.conversationId.isInQuery(localChats));
    await (_db.update(_db.attachments)
          ..where((row) => row.messageId.isInQuery(localMessages)))
        .write(const AttachmentsCompanion(syncId: Value(null)));
    // These are incurred costs, not reservations that reset can refund. Only
    // their transport identity changes; generation IDs and causal billing
    // references continue to describe the request that actually incurred them.
    await _db
        .update(_db.costEvents)
        .write(
          const CostEventsCompanion(
            syncId: Value(null),
            pendingSync: Value(true),
          ),
        );
    AppLogger.instance.event(
      LogEvents.syncQueueMaintenanceObserved,
      fields: {'action': LogValue.token('reset_legacy_generation_graph')},
    );
  }

  Future<int> _cleanup({Duration? olderThan}) async {
    try {
      final cutoff = DateTime.now().subtract(
        olderThan ?? const Duration(days: 30),
      );
      // Conflicts must keep their budget and rejected base even when the audit
      // could rebuild their payload. Only proven reconciliation releases them.
      final deleted =
          await (_db.delete(_db.syncQueue)
                ..where(SyncPendingAudit._canRequeue)
                ..where(
                  (t) => t.retryCount.isBiggerOrEqualValue(
                    SyncQueueManager.maxRetries,
                  ),
                )
                ..where((t) => t.lastAttempt.isSmallerThanValue(cutoff))
                ..where(
                  (t) =>
                      t.errorMessage.isNull() |
                      t.errorMessage
                          .like(
                            '${SyncQueueManager._revisionConflictRetryPrefix}%',
                          )
                          .not(),
                ))
              .go();

      if (deleted > 0) {
        AppLogger.instance.event(
          LogEvents.syncQueueMaintenanceObserved,
          fields: {
            'action': LogValue.token('cleanup'),
            'count': LogValue.count(deleted),
          },
        );
      }
      return deleted;
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.syncQueueMaintenanceFailed,
        fields: {'action': LogValue.token('cleanup')},
        error: SyncLog.unwrapCause(e),
        localErrorDetail: true,
      );
      return 0;
    }
  }

  /// Explicitly retries failures; valid conflicts need a newer local base.
  Future<void> _resetFailedOperations() async {
    try {
      await _db.transaction(() async {
        await _repairUnacknowledgedPreferenceConflicts();
        final failed =
            await (_db.select(_db.syncQueue)..where(
                  (t) => t.retryCount.isBiggerOrEqualValue(
                    SyncQueueManager.maxRetries,
                  ),
                ))
                .get();
        for (final current in failed) {
          final retry = SyncQueueManager._parseRevisionConflictRetry(
            current.errorMessage,
          );
          var baseRevision = const Value<int?>.absent();
          if (current.errorMessage?.startsWith(
                SyncQueueManager._revisionConflictRetryPrefix,
              ) ??
              false) {
            if (retry == null || current.operation == SyncOperation.create) {
              continue;
            }
            final derived = await _deriveBaseRevision(
              current.entityType,
              current.entityId,
              current.operation,
            );
            if (derived == null ||
                derived <= retry.localBaseAtConflict ||
                (current.baseRevision != null &&
                    derived <= current.baseRevision!)) {
              continue;
            }
            baseRevision = Value(derived);
          }
          await (_db.update(
            _db.syncQueue,
          )..where((t) => t.id.equals(current.id))).write(
            SyncQueueCompanion(
              baseRevision: baseRevision,
              hasAttemptedWrite: retry == null
                  ? const Value.absent()
                  : const Value(false),
              retryCount: const Value(0),
              lastAttempt: const Value(null),
              errorMessage: const Value(null),
            ),
          );
        }
      });

      AppLogger.instance.event(
        LogEvents.syncQueueMaintenanceObserved,
        fields: {'action': LogValue.token('reset_failed')},
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.syncQueueMaintenanceFailed,
        fields: {'action': LogValue.token('reset_failed')},
        error: SyncLog.unwrapCause(e),
        localErrorDetail: true,
      );
      rethrow;
    }
  }

  /// Automatically recover stuck items that exceeded max retries
  ///
  /// Items that failed due to transient conditions (e.g., missing
  /// server table during migration rollout) get permanently stuck. Revision
  /// conflicts are excluded: their retry budget is terminal unless pull
  /// reconciliation explicitly advances their base.
  /// This method resets their retry count after a cooldown period,
  /// giving them another chance now that the condition may be resolved.
  ///
  /// Returns the number of items recovered.
  Future<int> _autoRecoverStuckItems({
    Duration cooldown = const Duration(minutes: 10),
  }) async {
    try {
      final cutoff = DateTime.now().subtract(cooldown);

      // Recheck eligibility in the write itself. A newer conflict or attempt
      // must not be cleared after an earlier recovery snapshot was selected.
      final recovered =
          await (_db.update(_db.syncQueue)
                ..where(
                  (t) => t.retryCount.isBiggerOrEqualValue(
                    SyncQueueManager.maxRetries,
                  ),
                )
                ..where((t) => t.lastAttempt.isSmallerThanValue(cutoff))
                ..where(
                  (t) =>
                      t.errorMessage.isNull() |
                      t.errorMessage
                          .like(
                            '${SyncQueueManager._revisionConflictRetryPrefix}%',
                          )
                          .not(),
                ))
              .write(
                const SyncQueueCompanion(
                  retryCount: Value(0),
                  errorMessage: Value(null),
                ),
              );
      if (recovered == 0) return 0;

      AppLogger.instance.event(
        LogEvents.syncQueueMaintenanceObserved,
        fields: {
          'action': LogValue.token('auto_recover'),
          'count': LogValue.count(recovered),
          'cooldownMs': LogValue.elapsed(cooldown),
        },
      );

      return recovered;
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.syncQueueMaintenanceFailed,
        fields: {'action': LogValue.token('auto_recover')},
        error: SyncLog.unwrapCause(e),
        localErrorDetail: true,
      );
      return 0;
    }
  }
}
