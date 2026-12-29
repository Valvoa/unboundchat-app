// SPDX-License-Identifier: MIT
import 'dart:io';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import '../../helpers/silent_error_log_capture.dart';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/settings/data/stats_repository.dart';

import '../../helpers/test_data_builders.dart';
import '../../helpers/test_database.dart';

class _ResetPaths extends PathProviderPlatform {
  _ResetPaths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

void main() {
  late AppDatabase db;
  late StatsRepository repo;

  setUp(() {
    db = createTestDatabase();
    repo = StatsRepository(db);
  });

  tearDown(() async {
    await db.close();
  });

  group('StatsRepository.getTotalConversations', () {
    test('returns 0 for an empty database', () async {
      expect(await repo.getTotalConversations(), 0);
    });

    test('counts all conversations including deleted history', () async {
      await insertTestConversation(db, title: 'A');
      await insertTestConversation(db, title: 'B');
      await insertTestConversation(db, title: 'C', isDeleted: true);

      expect(await repo.getTotalConversations(), 3);
    });
  });

  group('StatsRepository.getTotalMessages', () {
    test('returns 0 for an empty database', () async {
      expect(await repo.getTotalMessages(), 0);
    });

    test('counts messages across multiple conversations', () async {
      final c1 = await insertTestConversation(db, title: 'One');
      final c2 = await insertTestConversation(db, title: 'Two');

      await insertTestMessage(db, conversationId: c1.id, content: 'a');
      await insertTestMessage(db, conversationId: c1.id, content: 'b');
      await insertTestMessage(db, conversationId: c2.id, content: 'c');

      expect(await repo.getTotalMessages(), 3);
    });
  });

  group('StatsRepository.getMessagesByRole', () {
    test('returns 0 for every role on an empty DB', () async {
      final byRole = await repo.getMessagesByRole();
      for (final role in MessageRole.values) {
        expect(byRole[role], 0, reason: 'role $role should be 0');
      }
    });

    test('buckets messages by role', () async {
      final c = await insertTestConversation(db);
      await insertTestMessage(db, conversationId: c.id, role: MessageRole.user);
      await insertTestMessage(
        db,
        conversationId: c.id,
        role: MessageRole.assistant,
      );
      await insertTestMessage(
        db,
        conversationId: c.id,
        role: MessageRole.assistant,
      );
      await insertTestMessage(
        db,
        conversationId: c.id,
        role: MessageRole.system,
      );

      final byRole = await repo.getMessagesByRole();
      expect(byRole[MessageRole.user], 1);
      expect(byRole[MessageRole.assistant], 2);
      expect(byRole[MessageRole.system], 1);
    });
  });

  group('StatsRepository.getMessagesByModel', () {
    test('only counts assistant-role messages', () async {
      final c = await insertTestConversation(db);
      await insertTestMessage(
        db,
        conversationId: c.id,
        role: MessageRole.user,
        modelId: 'openai/gpt-4o',
      );
      await insertTestMessage(
        db,
        conversationId: c.id,
        role: MessageRole.assistant,
        modelId: 'openai/gpt-4o',
      );
      await insertTestMessage(
        db,
        conversationId: c.id,
        role: MessageRole.assistant,
        modelId: 'openai/gpt-4o',
      );

      final byModel = await repo.getMessagesByModel();
      expect(
        byModel['openai/gpt-4o'],
        2,
        reason: 'user-role message must not be counted',
      );
    });

    test('labels missing modelId as Unknown', () async {
      final c = await insertTestConversation(db);
      await insertTestMessage(
        db,
        conversationId: c.id,
        role: MessageRole.assistant,
      );

      final byModel = await repo.getMessagesByModel();
      expect(byModel['Unknown'], 1);
    });

    test('result is sorted by count descending', () async {
      final c = await insertTestConversation(db);
      // 1× model-a, 3× model-b, 2× model-c
      for (var i = 0; i < 1; i++) {
        await insertTestMessage(
          db,
          conversationId: c.id,
          role: MessageRole.assistant,
          modelId: 'a',
        );
      }
      for (var i = 0; i < 3; i++) {
        await insertTestMessage(
          db,
          conversationId: c.id,
          role: MessageRole.assistant,
          modelId: 'b',
        );
      }
      for (var i = 0; i < 2; i++) {
        await insertTestMessage(
          db,
          conversationId: c.id,
          role: MessageRole.assistant,
          modelId: 'c',
        );
      }

      final byModel = await repo.getMessagesByModel();
      expect(byModel.keys.toList(), ['b', 'c', 'a']);
    });
  });

  group('StatsRepository.getConversationsByDate', () {
    test('groups soft-deleted history by local calendar date', () async {
      final now = DateTime.now();
      final recent = now.subtract(const Duration(days: 2));
      for (final createdAt in [recent, recent, now]) {
        await db
            .into(db.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: 'History',
                createdAt: Value(createdAt),
                isDeleted: const Value(true),
              ),
            );
      }
      await db
          .into(db.conversations)
          .insert(
            ConversationsCompanion.insert(
              title: 'Outside window',
              createdAt: Value(now.subtract(const Duration(days: 8))),
            ),
          );

      final byDate = await repo.getConversationsByDate();

      expect(byDate[DateTime(recent.year, recent.month, recent.day)], 2);
      expect(byDate[DateTime(now.year, now.month, now.day)], 1);
      expect(byDate.values.reduce((a, b) => a + b), 3);
    });

    test('returns 7 days of zero counts on empty DB', () async {
      final byDate = await repo.getConversationsByDate();
      expect(byDate, hasLength(7));
      expect(byDate.values.every((v) => v == 0), isTrue);
    });

    test('keys are sorted ascending', () async {
      final byDate = await repo.getConversationsByDate();
      final keys = byDate.keys.toList();
      for (int i = 1; i < keys.length; i++) {
        expect(keys[i].isAfter(keys[i - 1]) || keys[i] == keys[i - 1], isTrue);
      }
    });
  });

  group('StatsRepository.getTotalTokens', () {
    test('sums tokenCount across messages, treating null as 0', () async {
      final c = await insertTestConversation(db);
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: c.id,
              content: 'a',
              role: MessageRole.assistant,
              status: MessageStatus.sent,
              tokenCount: const Value(100),
            ),
          );
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: c.id,
              content: 'b',
              role: MessageRole.assistant,
              status: MessageStatus.sent,
              tokenCount: const Value(250),
            ),
          );
      // No tokenCount → null → counted as 0.
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: c.id,
              content: 'c',
              role: MessageRole.assistant,
              status: MessageStatus.sent,
            ),
          );

      expect(await repo.getTotalTokens(), 350);
    });

    test('returns 0 when no messages exist', () async {
      expect(await repo.getTotalTokens(), 0);
    });
  });

  group('StatsRepository.getTokensByProvider', () {
    test('groups by the segment before the first slash', () async {
      final c = await insertTestConversation(db);
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: c.id,
              content: 'a',
              role: MessageRole.assistant,
              status: MessageStatus.sent,
              modelId: const Value('openai/gpt-4o'),
              promptTokens: const Value(100),
              completionTokens: const Value(50),
              tokenCount: const Value(150),
            ),
          );
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: c.id,
              content: 'b',
              role: MessageRole.assistant,
              status: MessageStatus.sent,
              modelId: const Value('anthropic/claude-3.5'),
              promptTokens: const Value(80),
              completionTokens: const Value(40),
              tokenCount: const Value(120),
            ),
          );

      final byProvider = await repo.getTokensByProvider();
      expect(byProvider['openai']!.totalTokens, 150);
      expect(byProvider['openai']!.messageCount, 1);
      expect(byProvider['anthropic']!.totalTokens, 120);
    });

    test('classifies bare gpt-* / o1 / o3 model ids as openai', () async {
      final c = await insertTestConversation(db);
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: c.id,
              content: 'a',
              role: MessageRole.assistant,
              status: MessageStatus.sent,
              modelId: const Value('gpt-4o'),
              tokenCount: const Value(100),
            ),
          );
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: c.id,
              content: 'b',
              role: MessageRole.assistant,
              status: MessageStatus.sent,
              modelId: const Value('o1-preview'),
              tokenCount: const Value(50),
            ),
          );

      final byProvider = await repo.getTokensByProvider();
      expect(byProvider['openai']!.totalTokens, 150);
      expect(byProvider['openai']!.messageCount, 2);
    });

    test('falls back to "other" for unrecognized bare model ids', () async {
      final c = await insertTestConversation(db);
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: c.id,
              content: 'a',
              role: MessageRole.assistant,
              status: MessageStatus.sent,
              modelId: const Value('mystery-model'),
              tokenCount: const Value(10),
            ),
          );

      final byProvider = await repo.getTokensByProvider();
      expect(byProvider['other']!.totalTokens, 10);
    });

    test('only counts assistant-role messages', () async {
      final c = await insertTestConversation(db);
      // user-role message — must be excluded.
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: c.id,
              content: 'a',
              role: MessageRole.user,
              status: MessageStatus.sent,
              modelId: const Value('openai/gpt-4o'),
              tokenCount: const Value(999),
            ),
          );

      final byProvider = await repo.getTokensByProvider();
      expect(byProvider['openai'], isNull);
    });
  });

  group('StatsRepository.getBookmarkedCount', () {
    test('returns 0 when no conversations are bookmarked', () async {
      await insertTestConversation(db);
      await insertTestConversation(db);
      expect(await repo.getBookmarkedCount(), 0);
    });

    test('counts only conversations with isBookmarked=true', () async {
      await insertTestConversation(db, isBookmarked: true);
      await insertTestConversation(db, isBookmarked: false);
      await insertTestConversation(db, isBookmarked: true);

      expect(await repo.getBookmarkedCount(), 2);
    });
  });

  group('StatsRepository.getAllStats', () {
    test('50,000 large messages return only aggregate projections', () async {
      await db.close();
      final reads = _StatsReadBudget();
      db = AppDatabase.forTesting(NativeDatabase.memory().interceptWith(reads));
      repo = StatsRepository(db);
      final conversation = await insertTestConversation(db, isDeleted: true);
      // Generate the payload in SQLite so fixture setup does not hydrate it.
      await db.customStatement(
        '''
        WITH RECURSIVE history(n) AS (
          SELECT 1 UNION ALL SELECT n + 1 FROM history WHERE n < 50000
        )
        INSERT INTO messages (
          conversation_id, content, role, status, is_deleted, model_id,
          token_count, prompt_tokens, completion_tokens
        )
        SELECT ?, printf('%4096s', 'x'),
          CASE WHEN n % 2 = 0 THEN 'user' ELSE 'assistant' END,
          'sent', 1,
          CASE n % 10
            WHEN 1 THEN 'gpt-4o' WHEN 3 THEN 'o3-mini'
            WHEN 5 THEN 'anthropic/claude' WHEN 7 THEN NULL
            ELSE 'OpenAI/custom' END,
          CASE WHEN n % 2 = 0 THEN 3
            WHEN n % 10 = 1 THEN NULL WHEN n % 10 = 3 THEN 0
            ELSE 20 END,
          10, 5
        FROM history
      ''',
        [conversation.id],
      );
      reads.enabled = true;

      final stats = await repo.getAllStats();

      expect(stats.totalConversations, 1);
      expect(stats.totalMessages, 50000);
      expect(stats.userMessages, 25000);
      expect(stats.assistantMessages, 25000);
      expect(stats.messagesByRole[MessageRole.system], 0);
      expect(stats.messagesByRole[MessageRole.tool], 0);
      expect(stats.messagesByModel['Unknown'], 5000);
      expect(stats.messagesByModel.values, everyElement(5000));
      expect(stats.totalTokens, 375000);
      final providers = stats.tokensByProvider;
      expect(providers['openai']!.messageCount, 10000);
      expect(providers['openai']!.promptTokens, 100000);
      expect(providers['openai']!.completionTokens, 50000);
      expect(providers['openai']!.totalTokens, 75000);
      expect(providers['anthropic']!.totalTokens, 100000);
      expect(providers['other']!.totalTokens, 100000);
      expect(providers['OpenAI']!.totalTokens, 100000);
      expect(reads.returnedRows, lessThan(100));
    });

    test('aggregates everything in one shot', () async {
      final c = await insertTestConversation(db, isBookmarked: true);
      await insertTestMessage(db, conversationId: c.id, role: MessageRole.user);
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: c.id,
              content: 'reply',
              role: MessageRole.assistant,
              status: MessageStatus.sent,
              modelId: const Value('openai/gpt-4o'),
              tokenCount: const Value(42),
            ),
          );

      final stats = await repo.getAllStats();

      expect(stats.totalConversations, 1);
      expect(stats.totalMessages, 2);
      expect(stats.userMessages, 1);
      expect(stats.assistantMessages, 1);
      expect(stats.totalTokens, 42);
      expect(stats.bookmarkedCount, 1);
      expect(stats.messagesByModel['openai/gpt-4o'], 1);
      expect(stats.tokensByProvider['openai']!.totalTokens, 42);
    });
  });

  group('StatsRepository.clearAllData', () {
    test(
      'ambiguous attempted create rolls reset back and reports failure',
      () async {
        final chat = await insertTestConversation(db);
        await insertTestMessage(db, conversationId: chat.id);
        await db
            .into(db.syncQueue)
            .insert(
              SyncQueueCompanion.insert(
                entityType: 'conversation',
                entityId: chat.id,
                operation: SyncOperation.create,
                hasAttemptedWrite: const Value(true),
              ),
            );
        final logs = SilentErrorLogCapture()..install();
        addTearDown(logs.clear);
        await expectLater(repo.clearAllData(), throwsA(isA<StateError>()));
        expect(await repo.getTotalConversations(), 1);
        expect(await repo.getTotalMessages(), 1);
        expect(
          (await db.select(db.syncQueue).get()).single.operation,
          SyncOperation.create,
        );
        expect(
          logs.lines.join('\n'),
          contains('event=settings.usage_data_reset.failed'),
        );
        expect(
          logs.lines.join('\n'),
          contains('errorCode=usage_data_reset_failed'),
        );
      },
    );

    test('reset preserves permanent costs and unrelated personas', () async {
      await insertTestConversation(db, syncId: 'reset-cost-chat');
      await db
          .into(db.costEvents)
          .insert(
            CostEventsCompanion.insert(
              apiKeyHash: 'hash',
              modelId: 'model',
              cost: 2,
              conversationSyncId: const Value('reset-cost-chat'),
            ),
          );
      final persona = await db
          .into(db.systemPrompts)
          .insert(
            SystemPromptsCompanion.insert(
              name: 'retained',
              content: 'retained',
            ),
          );
      await repo.clearAllData();
      expect((await db.select(db.costEvents).get()).single.cost, 2);
      expect(
        await (db.select(
          db.systemPrompts,
        )..where((row) => row.id.equals(persona))).getSingleOrNull(),
        isNotNull,
      );
      expect(await repo.getTotalConversations(), 0);
    });

    test('deletes attachments, messages, and conversations '
        'in dependency-safe order', () async {
      final c = await insertTestConversation(db);
      await insertTestMessage(db, conversationId: c.id);

      await repo.clearAllData();

      expect(await repo.getTotalConversations(), 0);
      expect(await repo.getTotalMessages(), 0);
    });

    test('deletes owned attachment files after clearing local data', () async {
      final conversation = await insertTestConversation(db);
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
      );
      final app = await Directory('build').createTemp('stats-reset-');
      final previousPaths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _ResetPaths(app.absolute.path);
      AppDirectories.clearCache();
      addTearDown(() {
        PathProviderPlatform.instance = previousPaths;
        AppDirectories.clearCache();
      });
      final tempDir = await Directory(
        '${app.absolute.path}/attachments',
      ).create();
      addTearDown(() => app.delete(recursive: true));
      addTearDown(() => tempDir.delete(recursive: true));
      final attachmentFile = File('${tempDir.path}/attachment.bin');
      final thumbnailFile = File('${tempDir.path}/attachment.thumb');
      await attachmentFile.writeAsBytes([1, 2, 3]);
      await thumbnailFile.writeAsBytes([4]);
      await db
          .into(db.attachments)
          .insert(
            AttachmentsCompanion.insert(
              messageId: message.id,
              filePath: attachmentFile.path,
              fileName: 'attachment.bin',
              type: AttachmentType.document,
              fileSize: 3,
              thumbnailPath: Value(thumbnailFile.path),
            ),
          );

      await repo.clearAllData();

      expect(await attachmentFile.exists(), isFalse);
      expect(await thumbnailFile.exists(), isFalse);
      expect(await db.select(db.attachments).get(), isEmpty);
    });
  });
}

/// Bounds SQLite-to-Dart transfer independently of machine speed and GC timing.
class _StatsReadBudget extends QueryInterceptor {
  bool enabled = false;
  int returnedRows = 0;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await super.runSelect(executor, statement, args);
    if (enabled) {
      returnedRows += rows.length;
      expect(
        rows.length,
        lessThan(100),
        reason: 'Statistics must aggregate history before returning rows',
      );
      for (final row in rows) {
        expect(
          row.keys,
          isNot(contains('content')),
          reason: 'Statistics must never transfer message content',
        );
      }
    }
    return rows;
  }
}
