// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import 'database.dart';
import 'local_file_cleanup.dart';

const int _cascadeDeleteChunkSize = 500;

/// Dependency-neutral cleanup for conversation and message rows.
///
/// Transport repositories may use this primitive without depending on the
/// cloud-sync or Agent domains that own wider workspace reset behavior.
extension ConversationChildCleanup on AppDatabase {
  /// Deletes messages and every row that would otherwise block their deletion.
  ///
  /// Only an explicit user delete sets [tombstoneAgentMessages]: it records
  /// the relay identities of each deleted agent message, in the same
  /// transaction, so a replay cannot bring it back. Resend, sync purge and
  /// chat delete keep the default. Returns the number of tombstones written.
  Future<int> deleteMessagesCascade({
    required List<int> messageIds,
    bool tombstoneAgentMessages = false,
  }) async {
    final chunks = _chunkMessageIds(messageIds);
    if (chunks.isEmpty) return 0;

    return transaction(() async {
      var tombstones = 0;
      if (tombstoneAgentMessages) {
        for (final ids in chunks) {
          tombstones += await _writeAgentMessageTombstones(this, ids);
        }
      }
      await _deleteMessageChunks(this, chunks);
      return tombstones;
    });
  }

  /// Deletes one message and every row that would otherwise block its deletion.
  Future<int> deleteMessageCascade(
    int messageId, {
    bool tombstoneAgentMessages = false,
  }) {
    return deleteMessagesCascade(
      messageIds: [messageId],
      tombstoneAgentMessages: tombstoneAgentMessages,
    );
  }

  /// The tombstone a user delete left for this agent message, if any.
  ///
  /// An echo may carry its client id as the relay id, so both columns are
  /// matched against it, as the media receipt lookup does for bindings.
  Future<HermesMessageTombstone?> findHermesMessageTombstone({
    required int channelBindingId,
    required String relayMessageId,
    String? clientMessageId,
  }) {
    final ids = {relayMessageId, ?clientMessageId};
    return (select(hermesMessageTombstones)
          ..where(
            (row) =>
                row.channelBindingId.equals(channelBindingId) &
                (row.relayMessageId.equals(relayMessageId) |
                    row.clientMessageId.isIn(ids)),
          )
          ..orderBy([(row) => OrderingTerm.asc(row.id)])
          ..limit(1))
        .getSingleOrNull();
  }

  /// Deletes or detaches every direct child of a conversation.
  ///
  /// The conversation itself is deliberately retained so callers can preserve
  /// their existing tombstone, queue, logging, and conditional-delete behavior.
  Future<void> deleteConversationChildrenCascade(int conversationId) async {
    final traces = await customSelect(
      'WITH RECURSIVE trace_tree(run_id) AS ('
      'SELECT run_id FROM agent_trace_records WHERE conversation_id = ? '
      'UNION SELECT child.run_id FROM agent_trace_records child '
      'JOIN trace_tree parent ON child.parent_run_id = parent.run_id) '
      'SELECT run_id FROM trace_tree',
      variables: [Variable(conversationId.toString())],
    ).get();
    invalidatePrivateTraces(
      conversationId.toString(),
      traces.map((row) => row.read<String>('run_id')).toSet(),
    );
    await transaction(() async {
      await customStatement(
        'WITH RECURSIVE trace_tree(run_id) AS ('
        'SELECT run_id FROM agent_trace_records WHERE conversation_id = ? '
        'UNION SELECT child.run_id FROM agent_trace_records child '
        'JOIN trace_tree parent ON child.parent_run_id = parent.run_id) '
        'DELETE FROM agent_trace_records '
        'WHERE run_id IN (SELECT run_id FROM trace_tree)',
        [conversationId.toString()],
      );
      await (delete(
        agentLearningJobs,
      )..where((table) => table.conversationId.equals(conversationId))).go();
      // Child sessions may only point to their parent, without a chat ID.
      await customStatement(
        '''
        WITH RECURSIVE session_tree(id) AS (
          SELECT id FROM agent_sessions WHERE conversation_id = ?
          UNION
          SELECT child.id FROM agent_sessions child
          JOIN session_tree parent ON child.parent_session_id = parent.id
        )
        DELETE FROM agent_sessions WHERE id IN (SELECT id FROM session_tree)
      ''',
        [conversationId],
      );
      await deleteConversationWorkspaceFiles(conversationId);
      await (update(tasks)..where(
            (table) => table.sourceConversationId.equals(conversationId),
          ))
          .write(const TasksCompanion(sourceConversationId: Value(null)));
      await (update(
        agentScheduleJobs,
      )..where((table) => table.conversationId.equals(conversationId))).write(
        const AgentScheduleJobsCompanion(
          conversationId: Value(null),
          paused: Value(true),
          pausedReason: Value('conversation_deleted'),
        ),
      );
      final messageIds =
          await (select(messages)
                ..where((table) => table.conversationId.equals(conversationId)))
              .map((message) => message.id)
              .get();
      await _deleteMessageChunks(this, _chunkMessageIds(messageIds));
      await (delete(
        toolData,
      )..where((table) => table.conversationId.equals(conversationId))).go();
      await (update(agentRuns)
            ..where((table) => table.conversationId.equals(conversationId)))
          .write(const AgentRunsCompanion(conversationId: Value(null)));
    });
  }

  /// Capture native UUID ownership before FK cascades discard revision paths.
  /// Home/project aliases survive; the consumer rechecks them after commit.
  Future<void> deleteConversationWorkspaceFiles(int conversationId) =>
      transaction(() async {
        final rows = await customSelect(
          'SELECT file_uuid AS candidate FROM workspace_files '
          "WHERE scope = 'chat' AND conversation_id = ? "
          'UNION SELECT storage_path FROM workspace_files '
          "WHERE scope = 'chat' AND conversation_id = ? "
          'UNION SELECT r.storage_path FROM workspace_file_revisions r '
          'JOIN workspace_files f ON f.id = r.file_id '
          "WHERE f.scope = 'chat' AND f.conversation_id = ?",
          variables: List.generate(3, (_) => Variable(conversationId)),
        ).get();
        final uuids = <String>{};
        for (final row in rows) {
          final candidate = row.read<String>('candidate');
          // Only canonical relative native locators grant directory cleanup.
          final match = RegExp(
            r'^([0-9a-fA-F-]{36})(?:[/\\].+)?$',
          ).firstMatch(candidate);
          if (match != null) uuids.add(match.group(1)!);
        }
        for (final uuid in uuids) {
          await into(runtimeV2FileCleanupIntents).insert(
            RuntimeV2FileCleanupIntentsCompanion.insert(fileUuid: uuid),
            mode: InsertMode.insertOrIgnore,
          );
        }
        await (delete(workspaceFiles)..where(
              (t) =>
                  t.scope.equals('chat') &
                  t.conversationId.equals(conversationId),
            ))
            .go();
      });
}

List<List<int>> _chunkMessageIds(Iterable<int> messageIds) {
  final uniqueIds = messageIds.toSet();
  if (uniqueIds.isEmpty) return const [];

  final chunks = <List<int>>[];
  var chunk = <int>[];
  for (final id in uniqueIds) {
    chunk.add(id);
    if (chunk.length == _cascadeDeleteChunkSize) {
      chunks.add(chunk);
      chunk = <int>[];
    }
  }
  if (chunk.isNotEmpty) chunks.add(chunk);
  return chunks;
}

/// Copies only relay identities; `deleted_at` takes the column default.
Future<int> _writeAgentMessageTombstones(AppDatabase db, List<int> ids) =>
    db.customUpdate(
      'INSERT OR IGNORE INTO hermes_message_tombstones '
      '(channel_binding_id, relay_message_id, client_message_id) '
      'SELECT channel_binding_id, relay_message_id, client_message_id '
      'FROM hermes_message_bindings '
      'WHERE local_message_id IN (${List.filled(ids.length, '?').join(', ')}) '
      'AND (relay_message_id IS NOT NULL OR client_message_id IS NOT NULL)',
      variables: [for (final id in ids) Variable.withInt(id)],
      updates: {db.hermesMessageTombstones},
      updateKind: UpdateKind.insert,
    );

Future<void> _deleteMessageChunks(
  AppDatabase db,
  Iterable<List<int>> chunks,
) async {
  for (final ids in chunks) {
    await (db.delete(
      db.citations,
    )..where((table) => table.messageId.isIn(ids))).go();
    await (db.delete(
      db.searchImages,
    )..where((table) => table.messageId.isIn(ids))).go();
    await db.retireMessageAttachments(ids);
    await (db.update(db.agentRuns)
          ..where((table) => table.assistantMessageId.isIn(ids)))
        .write(const AgentRunsCompanion(assistantMessageId: Value(null)));
    await (db.delete(db.messages)..where((table) => table.id.isIn(ids))).go();
  }
}
