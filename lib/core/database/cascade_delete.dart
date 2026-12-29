// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../features/agent/domain/agent_memory.dart'
    show agentMemorySyncableTypes;
import 'database.dart';
import 'runtime_v2_sync_reset.dart';
import 'tables.dart';

export 'conversation_child_cleanup.dart';

/// FK-safe hard-delete operations for conversations and messages.
///
/// Citations, search images, attachments, and agent runs reference messages,
/// while messages, tool data, and agent runs reference conversations. Those
/// foreign keys have no `ON DELETE` action, so children must be removed or
/// detached before their parent row. Adding cascade actions would require
/// rebuilding multiple live user tables and belongs in a separate migration.
extension CascadeDelete on AppDatabase {
  /// Deletes all conversation-owned data and detaches retained agent runs.
  ///
  /// Whole-table deletes also clear legacy orphan rows that cannot be found by
  /// walking the current conversations. The typed operations keep Drift query
  /// watchers notified, while the order respects the non-cascading foreign
  /// keys.
  Future<void> deleteAllConversationDataCascade() async {
    invalidatePrivateTraces();
    await transaction(() async {
      await _deleteBulkSessionTrees(preserveHermes: false);
      await delete(agentTraceRecords).go();
      await delete(citations).go();
      await delete(searchImages).go();
      await delete(attachments).go();
      await update(
        agentRuns,
      ).write(const AgentRunsCompanion(assistantMessageId: Value(null)));
      await delete(messages).go();
      await delete(toolData).go();
      await update(
        agentRuns,
      ).write(const AgentRunsCompanion(conversationId: Value(null)));
      await delete(conversations).go();
    });
  }

  /// Removes cloud-owned chat rows while retaining local-only conversations.
  ///
  /// The retained-ID subquery stays inside SQLite, so reset cost does not grow
  /// into an unbounded list of bind variables as Hermes history grows. Chat AI
  /// artifacts are still cleared: Hermes supports plain relay messages here,
  /// not attachments, tools, or agent runs.
  Future<void> deleteCloudConversationDataPreservingHermes() async {
    invalidatePrivateTraces();
    await transaction(() async {
      await _deleteBulkSessionTrees(preserveHermes: true);
      await delete(agentTraceRecords).go();
      await delete(citations).go();
      await delete(searchImages).go();
      await delete(attachments).go();
      await update(agentRuns).write(
        const AgentRunsCompanion(
          assistantMessageId: Value(null),
          conversationId: Value(null),
        ),
      );
      await delete(toolData).go();

      final retainedConversationIds = selectOnly(conversations)
        ..addColumns([conversations.id])
        ..where(conversations.kind.equalsValue(ConversationKind.local).not());
      await (delete(messages)..where(
            (table) =>
                table.conversationId.isNotInQuery(retainedConversationIds),
          ))
          .go();
      await (delete(
        conversations,
      )..where((table) => table.kind.equalsValue(ConversationKind.local))).go();
    });
  }

  Future<void> _deleteBulkSessionTrees({required bool preserveHermes}) async {
    final selected = selectOnly(conversations)..addColumns([conversations.id]);
    if (preserveHermes) {
      selected.where(conversations.kind.equalsValue(ConversationKind.local));
    }
    await (update(
      agentScheduleJobs,
    )..where((row) => row.conversationId.isInQuery(selected))).write(
      const AgentScheduleJobsCompanion(
        conversationId: Value(null),
        paused: Value(true),
        pausedReason: Value('conversation_deleted'),
      ),
    );
    // A child can have only a parent-session link. Capture the whole tree
    // before CASCADE / SET NULL erase the links that prove chat ownership.
    await customStatement(
      'WITH RECURSIVE session_tree(id) AS ('
      'SELECT s.id FROM agent_sessions s JOIN conversations c ON c.id = s.conversation_id '
      "${preserveHermes ? "WHERE c.kind = 'local' " : ''}"
      'UNION SELECT child.id FROM agent_sessions child '
      'JOIN session_tree parent ON child.parent_session_id = parent.id) '
      'DELETE FROM agent_sessions WHERE id IN (SELECT id FROM session_tree)',
    );
  }

  /// Counts the queued mutations that a cloud-wins generation reconciliation
  /// will discard.
  ///
  /// The generation gate keeps push work blocked while this snapshot is read,
  /// so the counts remain stable until [discardPreResetSyncableState] begins.
  Future<SyncReconciliationQueueCounts>
  readSyncReconciliationQueueCounts() async {
    final rows = await select(syncQueue).get();
    final byEntityType = <String, int>{};
    for (final row in rows) {
      byEntityType.update(
        row.entityType,
        (count) => count + 1,
        ifAbsent: () => 1,
      );
    }
    return SyncReconciliationQueueCounts(
      total: rows.length,
      byEntityType: Map.unmodifiable(byEntityType),
    );
  }

  /// Transactionally removes every local record that participates in remote
  /// workspace sync, plus the stale queue and pull cursors.
  ///
  /// Local-only project vaults, skill recipes, and the device-only profile and
  /// continuation memories are deliberately retained. Whole-table child
  /// deletes also remove legacy orphans that a parent walk would miss.
  Future<void> discardPreResetSyncableState() async {
    await transaction(() async {
      await discardRuntimeV2SyncableState();
      await delete(syncQueue).go();
      await delete(syncState).go();

      await (delete(agentMemories)..where(
            (table) => table.type.isInValues(
              agentMemorySyncableTypes.toList(growable: false),
            ),
          ))
          .go();

      await delete(agentArtifactRevisions).go();
      await delete(agentRunSources).go();
      await delete(agentWorkspaceFiles).go();
      await delete(agentRunSteps).go();
      await update(
        projectFileRevisions,
      ).write(const ProjectFileRevisionsCompanion(agentRunId: Value(null)));
      await delete(agentRuns).go();

      await deleteCloudConversationDataPreservingHermes();
      await (update(conversations)..where(
            (table) =>
                table.kind.equalsValue(ConversationKind.hermesRelay) &
                table.folderId.isNotNull(),
          ))
          .write(const ConversationsCompanion(folderId: Value(null)));
      await delete(folders).go();
      await discardRuntimeV2ProjectsAfterConversations();
      // Billing facts remain even when their cloud chat graph is replaced.
      // Reset has no authority to refund or erase an incurred request.
      final customPersonas = selectOnly(systemPrompts)
        ..addColumns([systemPrompts.id])
        ..where(systemPrompts.isBuiltIn.equals(false));
      await (update(conversations)
            ..where((row) => row.systemPromptId.isInQuery(customPersonas)))
          .write(const ConversationsCompanion(systemPromptId: Value(null)));
      await (delete(
        systemPrompts,
      )..where((row) => row.isBuiltIn.equals(false))).go();
    });
  }
}

final class SyncReconciliationQueueCounts {
  const SyncReconciliationQueueCounts({
    required this.total,
    required this.byEntityType,
  });

  final int total;
  final Map<String, int> byEntityType;

  int countFor(String entityType) => byEntityType[entityType] ?? 0;

  int get otherCount {
    const knownTypes = {
      'folder',
      'conversation',
      'message',
      'tool_data',
      'agent_memory',
      'agent_run',
      'cost_event',
    };
    return byEntityType.entries
        .where((entry) => !knownTypes.contains(entry.key))
        .fold(0, (total, entry) => total + entry.value);
  }
}
