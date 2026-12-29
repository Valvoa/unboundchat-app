// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart'
    show ConversationsCompanion;
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/services/agent/runtime/recall/session_search_service.dart';

import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_database.dart';

void main() {
  test('v2 search finds matches across conversations', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final first = await insertTestConversation(
      db,
      title: 'Trip planning',
      syncId: 'trip',
    );
    final second = await insertTestConversation(
      db,
      title: 'Budget notes',
      syncId: 'budget',
    );
    await insertTestMessage(
      db,
      conversationId: first.id,
      content: 'vacation budget in trip planning',
    );
    await insertTestMessage(
      db,
      conversationId: second.id,
      content: 'another vacation budget elsewhere',
    );

    final result =
        await DriftSessionSearchService(db, MessageRepositoryImpl(db)).run(
          const SessionSearchArgs(query: 'vacation budget', limit: 10),
          currentConversationId: -1,
        );
    final found = (result['results'] as List).cast<Map<String, Object?>>();
    expect(found.map((entry) => entry['session_id']).toSet(), {
      'trip',
      'budget',
    });
    expect(found.every((entry) => entry['snippet'] is String), isTrue);
  });

  test('v2 search excludes tool and system rows', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversation = await insertTestConversation(
      db,
      title: 'Trip planning',
    );
    await insertTestMessage(
      db,
      conversationId: conversation.id,
      content: 'vacation budget system note',
      role: MessageRole.system,
    );
    await insertTestMessage(
      db,
      conversationId: conversation.id,
      content: 'vacation budget tool output',
      role: MessageRole.tool,
    );
    await insertTestMessage(
      db,
      conversationId: conversation.id,
      content: 'vacation budget user turn',
      role: MessageRole.user,
    );

    final result =
        await DriftSessionSearchService(db, MessageRepositoryImpl(db)).run(
          const SessionSearchArgs(query: 'vacation budget'),
          currentConversationId: -1,
        );
    final found = (result['results'] as List).cast<Map<String, Object?>>();
    expect(found, hasLength(1));
    expect(found.single['matched_role'], 'user');
    expect(found.single['snippet'], contains('user turn'));
    expect(found.single['snippet'], isNot(contains('tool output')));
    expect(found.single['snippet'], isNot(contains('system note')));
  });

  test('v2 search ranks a denser older match ahead of a newer one', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final older = await insertTestConversation(db, syncId: 'older');
    await insertTestMessage(
      db,
      conversationId: older.id,
      content: 'vacation budget budget budget vacation budget',
    );
    final newer = await insertTestConversation(db, syncId: 'newer');
    await insertTestMessage(
      db,
      conversationId: newer.id,
      content: 'Quick vacation budget note.',
    );

    final result =
        await DriftSessionSearchService(db, MessageRepositoryImpl(db)).run(
          const SessionSearchArgs(query: 'vacation budget', limit: 10),
          currentConversationId: -1,
        );
    final found = (result['results'] as List).cast<Map<String, Object?>>();
    expect(found, hasLength(2));
    expect(found.first['session_id'], 'older');
    expect(found.first['snippet'], contains('budget budget budget'));
  });

  test('v2 search sorts matching sessions newest first when asked', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    for (final id in ['older', 'newer']) {
      final conversation = await insertTestConversation(db, syncId: id);
      await (db.update(
        db.conversations,
      )..where((row) => row.id.equals(conversation.id))).write(
        ConversationsCompanion(
          createdAt: Value(DateTime.utc(2026, id == 'older' ? 1 : 6, 1)),
        ),
      );
      await insertTestMessage(
        db,
        conversationId: conversation.id,
        content: 'vacation budget note',
      );
    }

    final result =
        await DriftSessionSearchService(db, MessageRepositoryImpl(db)).run(
          const SessionSearchArgs(query: 'vacation budget', sort: 'newest'),
          currentConversationId: -1,
        );
    final found = (result['results'] as List).cast<Map<String, Object?>>();
    expect(found.map((entry) => entry['session_id']), ['newer', 'older']);
  });

  test('v2 search clamps a requested limit to ten sessions', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    for (var index = 0; index < 12; index++) {
      final conversation = await insertTestConversation(
        db,
        syncId: 'match-$index',
      );
      await insertTestMessage(
        db,
        conversationId: conversation.id,
        content: 'vacation budget item $index',
      );
    }

    final result =
        await DriftSessionSearchService(db, MessageRepositoryImpl(db)).run(
          const SessionSearchArgs(query: 'vacation budget', limit: 100),
          currentConversationId: -1,
        );
    expect(result['count'], 10);
    expect((result['results'] as List), hasLength(10));
  });
}
