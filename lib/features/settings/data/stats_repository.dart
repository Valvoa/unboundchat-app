// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../core/database/database.dart';
import '../../../core/database/tables.dart';
import '../../../core/database/cascade_delete.dart';
import '../../../core/database/local_file_cleanup.dart';
import '../../../core/errors/exceptions.dart';
import '../../../services/sync/sync_queue_manager.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';

/// Repository for fetching usage statistics
class StatsRepository {
  final AppDatabase _db;

  StatsRepository(
    this._db, {
    Future<void> Function(Future<void> Function(AppDatabase))? maintenance,
  }) : _maintenance = maintenance;

  final Future<void> Function(Future<void> Function(AppDatabase))? _maintenance;
  static int _resetSequence = 0;

  /// Get total number of conversations, excluding pending deletion intents.
  Future<int> getTotalConversations() async {
    final count = _db.conversations.id.count();
    final row =
        await (_db.selectOnly(_db.conversations)
              ..addColumns([count])
              ..where(
                (_db.conversations.isDeleted.equals(true) &
                        _db.conversations.pendingSync.equals(true))
                    .not(),
              ))
            .getSingle();
    return row.read(count) ?? 0;
  }

  /// Get total number of messages
  Future<int> getTotalMessages() async {
    final count = _db.messages.id.count();
    final row = await (_db.selectOnly(
      _db.messages,
    )..addColumns([count])).getSingle();
    return row.read(count) ?? 0;
  }

  /// Get message count by role, including roles with no history.
  Future<Map<MessageRole, int>> getMessagesByRole() async {
    final count = _db.messages.id.count();
    final rows =
        await (_db.selectOnly(_db.messages)
              ..addColumns([_db.messages.role, count])
              ..groupBy([_db.messages.role]))
            .get();
    return {
      for (final role in MessageRole.values) role: 0,
      for (final row in rows)
        row.readWithConverter(_db.messages.role)!: row.read(count)!,
    };
  }

  /// Get assistant message count by model, sorted by count descending.
  Future<Map<String, int>> getMessagesByModel() async {
    final model = ifNull(_db.messages.modelId, const Constant('Unknown'));
    final count = _db.messages.id.count();
    final rows =
        await (_db.selectOnly(_db.messages)
              ..addColumns([model, count])
              ..where(_db.messages.role.equalsValue(MessageRole.assistant))
              ..groupBy([model])
              ..orderBy([OrderingTerm.desc(count)]))
            .get();
    return {for (final row in rows) row.read(model)!: row.read(count)!};
  }

  /// Get conversation count by local date (last 7 days).
  Future<Map<DateTime, int>> getConversationsByDate() async {
    final now = DateTime.now();
    final sevenDaysAgo = now.subtract(const Duration(days: 7));
    // Match DateTime's local calendar boundaries, including DST transitions.
    const day = CustomExpression<String>(
      "date(created_at, 'unixepoch', 'localtime')",
    );
    final count = _db.conversations.id.count();
    final rows =
        await (_db.selectOnly(_db.conversations)
              ..addColumns([day, count])
              ..where(
                _db.conversations.createdAt.isBiggerOrEqualValue(sevenDaysAgo) &
                    (_db.conversations.isDeleted.equals(true) &
                            _db.conversations.pendingSync.equals(true))
                        .not(),
              )
              ..groupBy([day]))
            .get();
    final result = {
      for (var i = 0; i < 7; i++) DateTime(now.year, now.month, now.day - i): 0,
      for (final row in rows) DateTime.parse(row.read(day)!): row.read(count)!,
    };
    return Map.fromEntries(
      result.entries.toList()..sort((a, b) => a.key.compareTo(b.key)),
    );
  }

  /// Get total legacy token count (null counts contribute zero).
  Future<int> getTotalTokens() async {
    final total = _db.messages.tokenCount.sum();
    final row = await (_db.selectOnly(
      _db.messages,
    )..addColumns([total])).getSingle();
    return row.read(total) ?? 0;
  }

  /// Get assistant token usage by provider, without transferring message bodies.
  Future<Map<String, ProviderTokenStats>> getTokensByProvider() async {
    // substr equality preserves the existing case-sensitive bare-model rules.
    final rows = await _db
        .customSelect(
          """
      WITH usage AS (
        SELECT CASE
          WHEN instr(model_id, '/') > 0
            THEN substr(model_id, 1, instr(model_id, '/') - 1)
          WHEN substr(model_id, 1, 4) = 'gpt-'
            OR substr(model_id, 1, 2) IN ('o1', 'o3') THEN 'openai'
          ELSE 'other'
        END AS provider,
        COALESCE(prompt_tokens, 0) AS prompt,
        COALESCE(completion_tokens, 0) AS completion,
        COALESCE(token_count,
          COALESCE(prompt_tokens, 0) + COALESCE(completion_tokens, 0)) AS total
        FROM messages WHERE role = ?
      )
      SELECT provider, COUNT(*) AS message_count, SUM(prompt) AS prompt_tokens,
        SUM(completion) AS completion_tokens, SUM(total) AS total_tokens
      FROM usage GROUP BY provider ORDER BY total_tokens DESC
      """,
          variables: [Variable(MessageRole.assistant.name)],
          readsFrom: {_db.messages},
        )
        .get();
    return {
      for (final row in rows)
        row.read<String>('provider'): ProviderTokenStats(
          promptTokens: row.read<int>('prompt_tokens'),
          completionTokens: row.read<int>('completion_tokens'),
          totalTokens: row.read<int>('total_tokens'),
          messageCount: row.read<int>('message_count'),
        ),
    };
  }

  /// Get bookmarked conversations count.
  Future<int> getBookmarkedCount() async {
    final count = _db.conversations.id.count();
    final row =
        await (_db.selectOnly(_db.conversations)
              ..addColumns([count])
              ..where(
                _db.conversations.isBookmarked.equals(true) &
                    (_db.conversations.isDeleted.equals(true) &
                            _db.conversations.pendingSync.equals(true))
                        .not(),
              ))
            .getSingle();
    return row.read(count) ?? 0;
  }

  /// Get all stats in one call.
  Future<UsageStats> getAllStats() async {
    return UsageStats(
      totalConversations: await getTotalConversations(),
      totalMessages: await getTotalMessages(),
      messagesByRole: await getMessagesByRole(),
      messagesByModel: await getMessagesByModel(),
      conversationsByDate: await getConversationsByDate(),
      totalTokens: await getTotalTokens(),
      tokensByProvider: await getTokensByProvider(),
      bookmarkedCount: await getBookmarkedCount(),
    );
  }

  /// Permanently retires chats while retaining remote deletion authority.
  Future<void> clearAllData() async {
    final operation = ++_resetSequence;
    final timer = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.settingsUsageDataResetStarted,
      fields: {'operationId': LogValue.count(operation)},
    );
    try {
      final maintenance = _maintenance;
      if (maintenance == null) {
        await _clearAllDataOwned(_db);
      } else {
        await maintenance(_clearAllDataOwned);
      }
      AppLogger.instance.event(
        LogEvents.settingsUsageDataResetOk,
        fields: {
          'operationId': LogValue.count(operation),
          'duration': LogValue.elapsed(timer.elapsed),
        },
      );
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.settingsUsageDataResetFailed,
        fields: {
          'operationId': LogValue.count(operation),
          'duration': LogValue.elapsed(timer.elapsed),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.usageDataResetFailed),
        },
        error: error,
      );
      rethrow;
    }
  }

  Future<void> _clearAllDataOwned(AppDatabase db) async {
    final queue = SyncQueueManager(db);
    await db.transaction(() async {
      final conversations = await db.select(db.conversations).get();
      for (final conversation in conversations) {
        final plan = conversation.kind == ConversationKind.local
            ? await queue.prepareDeleteForEntity(
                entityType: 'conversation',
                entityId: conversation.id,
                localSyncId: conversation.syncId,
              )
            : (hardDelete: true, syncId: null);
        await db.deleteConversationChildrenCascade(conversation.id);
        if (plan.hardDelete) {
          await (db.delete(
            db.conversations,
          )..where((row) => row.id.equals(conversation.id))).go();
        } else {
          // The cloud delete cascades to messages/tool data/attachments. Keep
          // only its identity and revision; the deleted chat's title is private.
          await (db.update(
            db.conversations,
          )..where((row) => row.id.equals(conversation.id))).write(
            ConversationsCompanion(
              title: const Value(''),
              emoji: const Value(null),
              agentSettings: const Value(null),
              syncId: Value(plan.syncId),
              isDeleted: const Value(true),
              pendingSync: const Value(true),
              isBookmarked: const Value(false),
              localRevision: Value(conversation.localRevision + 1),
            ),
          );
          await queue.enqueueConversation(
            conversationId: conversation.id,
            syncId: plan.syncId,
            operation: SyncOperation.delete,
          );
        }
      }
      // Upgraded databases can contain orphan rows. Retire their bytes before
      // clearing the remaining tables, without touching costs or preferences.
      final attachments = await db.select(db.attachments).get();
      await db.retireMessageAttachments(
        attachments.map((row) => row.messageId).toList(),
      );
      await db.delete(db.citations).go();
      await db.delete(db.searchImages).go();
      await db
          .update(db.agentRuns)
          .write(
            const AgentRunsCompanion(
              assistantMessageId: Value(null),
              conversationId: Value(null),
            ),
          );
      await db.delete(db.messages).go();
      await db.delete(db.toolData).go();
      // Stale child uploads must never recreate a discarded payload. The
      // parent delete owns their remote cascade, even for ambiguous creates.
      await (db.delete(
        db.syncQueue,
      )..where((row) => row.entityType.isIn(['message', 'tool_data']))).go();
    });
    await reclaimLocalFileCleanupIntents(db);
  }
}

/// Token statistics for a specific provider
class ProviderTokenStats {
  final int promptTokens;
  final int completionTokens;
  final int totalTokens;
  final int messageCount;

  const ProviderTokenStats({
    this.promptTokens = 0,
    this.completionTokens = 0,
    this.totalTokens = 0,
    this.messageCount = 0,
  });
}

/// Container for all usage statistics
class UsageStats {
  final int totalConversations;
  final int totalMessages;
  final Map<MessageRole, int> messagesByRole;
  final Map<String, int> messagesByModel;
  final Map<DateTime, int> conversationsByDate;
  final int totalTokens;
  final Map<String, ProviderTokenStats> tokensByProvider;
  final int bookmarkedCount;

  const UsageStats({
    required this.totalConversations,
    required this.totalMessages,
    required this.messagesByRole,
    required this.messagesByModel,
    required this.conversationsByDate,
    required this.totalTokens,
    required this.tokensByProvider,
    required this.bookmarkedCount,
  });

  int get userMessages => messagesByRole[MessageRole.user] ?? 0;
  int get assistantMessages => messagesByRole[MessageRole.assistant] ?? 0;
}
