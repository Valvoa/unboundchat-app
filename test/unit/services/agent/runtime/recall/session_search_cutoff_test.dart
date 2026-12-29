// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart'
    show ConversationKind, MessageRole;
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/services/agent/runtime/recall/session_search_service.dart';

import '../../../../../helpers/test_data_builders.dart';
import '../../../../../helpers/test_database.dart';

void main() {
  test(
    'session search materializes only bounded distinct winning cohorts',
    () async {
      final counter = _RecallReads();
      final db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(counter),
      );
      addTearDown(db.close);
      for (var conversation = 0; conversation < 35; conversation++) {
        final row = await insertTestConversation(db);
        for (var message = 0; message < 12; message++) {
          await insertTestMessage(
            db,
            conversationId: row.id,
            content: 'orchid message $message',
          );
        }
      }
      counter.reset();
      final found = await MessageRepositoryImpl(
        db,
      ).searchConversations('orchid', limit: 1000);
      expect(found, hasLength(10));
      expect(found.map((hit) => hit.conversation.id).toSet(), hasLength(10));
      expect(counter.selects, 3);
      expect(counter.rows, 30);
    },
  );

  test(
    'session search eligibility precedes limit for private deleted and role cohorts',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      for (final type in ['private', 'deleted', 'nonlocal', 'tool']) {
        final row = await insertTestConversation(db);
        await (db.update(
          db.conversations,
        )..where((c) => c.id.equals(row.id))).write(
          ConversationsCompanion(
            agentSettings: type == 'private'
                ? const Value('{"privateChat":true}')
                : const Value.absent(),
            isDeleted: Value(type == 'deleted'),
            kind: type == 'nonlocal'
                ? const Value(ConversationKind.hermesRelay)
                : const Value.absent(),
          ),
        );
        for (var message = 0; message < 80; message++) {
          await insertTestMessage(
            db,
            conversationId: row.id,
            role: type == 'tool' ? MessageRole.tool : MessageRole.assistant,
            content: 'orchid orchid',
          );
        }
      }
      final eligible = await insertTestConversation(db);
      await insertTestMessage(
        db,
        conversationId: eligible.id,
        role: MessageRole.assistant,
        content: 'orchid ${'filler ' * 50}',
      );
      final found = await MessageRepositoryImpl(db).searchConversations(
        'orchid',
        limit: 1,
        roles: {MessageRole.assistant, MessageRole.tool},
      );
      expect(found.single.conversation.id, eligible.id);
      expect(found.single.message.role, MessageRole.assistant);
    },
  );

  test(
    'session search applies temporal bounds and deterministic oldest ties before limit',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final start = DateTime.utc(2026, 1, 1);
      final ids = <int>[];
      for (var day = 0; day < 4; day++) {
        for (var tie = 0; tie < 2; tie++) {
          final row = await insertTestConversation(db);
          ids.add(row.id);
          await (db.update(
            db.conversations,
          )..where((c) => c.id.equals(row.id))).write(
            ConversationsCompanion(
              createdAt: Value(start.add(Duration(days: day))),
            ),
          );
          await insertTestMessage(
            db,
            conversationId: row.id,
            content: 'orchid',
          );
        }
      }
      final found = await MessageRepositoryImpl(db).searchConversations(
        'orchid',
        limit: 1,
        after: start.add(const Duration(days: 1)),
        before: start.add(const Duration(days: 3)),
        sort: 'oldest',
      );
      expect(found.single.conversation.id, ids[2]);
      final latest = await MessageRepositoryImpl(db).searchConversations(
        'orchid',
        limit: 1,
        after: start.add(const Duration(days: 1)),
        before: start.add(const Duration(days: 3)),
        sort: 'newest',
      );
      expect(latest.single.conversation.id, ids[5]);
    },
  );

  for (final excluded in [false, true]) {
    test(
      'session search cutoff filters ${excluded ? 'excluded' : 'current'} chat before ranking',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final blocked = await insertTestConversation(
          db,
          title: 'Blocked',
          syncId: 'blocked',
        );
        for (var i = 0; i < 300; i++) {
          await insertTestMessage(
            db,
            conversationId: blocked.id,
            content: 'orchid orchid',
          );
        }
        final eligible = await insertTestConversation(
          db,
          title: 'Eligible',
          syncId: 'eligible',
        );
        await insertTestMessage(
          db,
          conversationId: eligible.id,
          content: 'orchid ${'filler ' * 50}',
        );
        final service = DriftSessionSearchService(
          db,
          MessageRepositoryImpl(db),
        );
        final found = await service.run(
          SessionSearchArgs(
            query: 'orchid',
            excludeSessionIds: excluded ? ['blocked'] : [],
          ),
          currentConversationId: excluded ? -1 : blocked.id,
        );
        expect((found['results'] as List).map((hit) => hit['session_id']), [
          'eligible',
        ]);
      },
    );
  }

  test(
    'session search newest order selects outside relevance cutoff',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      for (var i = 0; i < 300; i++) {
        final row = await insertTestConversation(db, title: 'Older $i');
        await (db.update(
          db.conversations,
        )..where((c) => c.id.equals(row.id))).write(
          ConversationsCompanion(
            createdAt: Value(
              DateTime.utc(2026, 1, 1).add(Duration(minutes: i)),
            ),
          ),
        );
        await insertTestMessage(
          db,
          conversationId: row.id,
          content: 'orchid orchid',
        );
      }
      final newest = await insertTestConversation(
        db,
        title: 'Newest',
        syncId: 'newest',
      );
      await (db.update(
        db.conversations,
      )..where((c) => c.id.equals(newest.id))).write(
        ConversationsCompanion(createdAt: Value(DateTime.utc(2026, 10, 1))),
      );
      await insertTestMessage(
        db,
        conversationId: newest.id,
        content: 'orchid ${'filler ' * 50}',
      );
      final service = DriftSessionSearchService(db, MessageRepositoryImpl(db));
      final found = await service.run(
        const SessionSearchArgs(query: 'orchid', sort: 'newest', limit: 1),
        currentConversationId: -1,
      );
      expect((found['results'] as List).single['session_id'], 'newest');
    },
  );
}

final class _RecallReads extends QueryInterceptor {
  int selects = 0;
  int rows = 0;

  void reset() {
    selects = 0;
    rows = 0;
  }

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final result = await executor.runSelect(statement, args);
    selects++;
    rows += result.length;
    return result;
  }
}
