// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/services/agent/runtime/recall/session_search_service.dart';

import '../../../../../helpers/test_data_builders.dart';
import '../../../../../helpers/test_database.dart';

void main() {
  late AppDatabase db;
  late DriftSessionSearchService service;
  late Conversation first;
  late Conversation second;

  setUp(() async {
    db = createTestDatabase();
    service = DriftSessionSearchService(db, MessageRepositoryImpl(db));
    first = await insertTestConversation(
      db,
      title: 'First',
      syncId: 'chat-first',
    );
    second = await insertTestConversation(db, title: 'Second');
    await insertTestMessage(
      db,
      conversationId: first.id,
      content: 'orchid orchid orchid',
      syncId: 'one',
    );
    await insertTestMessage(
      db,
      conversationId: first.id,
      content: 'another orchid',
      role: MessageRole.assistant,
    );
    await insertTestMessage(
      db,
      conversationId: second.id,
      content: 'orchid',
      syncId: 'two',
    );
  });
  tearDown(() => db.close());

  test('tool argument decode tolerates malformed optional values', () {
    final args = SessionSearchArgs.fromJson({
      'query': 7,
      'limit': '5',
      'after': 3,
      'around_message_id': 42,
    });
    expect(args.query, isNull);
    expect(args.limit, 5);
    expect(args.after, isNull);
    expect(args.aroundMessageId, '42');
  });

  test(
    'discover ranks distinct chats and excludes current, private, relay and deleted',
    () async {
      final private = await insertTestConversation(db, title: 'Private');
      await (db.update(
        db.conversations,
      )..where((t) => t.id.equals(private.id))).write(
        const ConversationsCompanion(
          agentSettings: Value('{"privateChat":true}'),
        ),
      );
      await insertTestMessage(
        db,
        conversationId: private.id,
        content: 'orchid',
      );
      final relay = await insertTestConversation(db, title: 'Relay');
      await (db.update(
        db.conversations,
      )..where((t) => t.id.equals(relay.id))).write(
        const ConversationsCompanion(kind: Value(ConversationKind.hermesRelay)),
      );
      await insertTestMessage(db, conversationId: relay.id, content: 'orchid');
      final deleted = await insertTestConversation(
        db,
        title: 'Deleted',
        isDeleted: true,
      );
      await insertTestMessage(
        db,
        conversationId: deleted.id,
        content: 'orchid',
      );

      final found = await service.run(
        const SessionSearchArgs(query: 'orchid'),
        currentConversationId: second.id,
      );
      final results = found['results'] as List;
      expect(results, hasLength(1));
      expect(results.single['session_id'], 'chat-first');
      expect(results.single['link'], '@session:chat-first');
      expect((results.single['messages'] as List), isNotEmpty);
    },
  );

  test(
    'read and scroll stay within bounded user and assistant messages',
    () async {
      final anchor = await insertTestMessage(
        db,
        conversationId: first.id,
        content: 'x' * 5000,
      );
      await insertTestMessage(
        db,
        conversationId: first.id,
        content: 'tool secret',
        role: MessageRole.tool,
      );
      final read = await service.run(
        const SessionSearchArgs(sessionId: 'chat-first'),
        currentConversationId: second.id,
      );
      expect(read['mode'], 'read');
      expect((read['messages'] as List).length, 3);
      expect(
        ((read['messages'] as List).last['content'] as String).length,
        lessThanOrEqualTo(4001),
      );
      final scroll = await service.run(
        SessionSearchArgs(
          sessionId: 'chat-first',
          aroundMessageId: 'm${anchor.id}',
          window: 1,
        ),
        currentConversationId: second.id,
      );
      expect(scroll['mode'], 'scroll');
      expect((scroll['messages'] as List).last['anchor'], true);
    },
  );

  test('browse is bounded and hides private chats', () async {
    final probe = await insertTestConversation(
      db,
      title: 'Browse private probe',
      syncId: 'chat-private-probe',
    );
    await insertTestMessage(
      db,
      conversationId: probe.id,
      content: 'private-probe-preview',
    );

    final public = await service.run(
      const SessionSearchArgs(),
      currentConversationId: first.id,
    );
    expect(public['mode'], 'browse');
    expect(
      (public['results'] as List).map((r) => r['session_id']),
      unorderedEquals(['local:${second.id}', 'chat-private-probe']),
    );

    const privateSettings = '{"privateChat":true}';
    final updated =
        await (db.update(
          db.conversations,
        )..where((t) => t.id.equals(probe.id))).write(
          const ConversationsCompanion(agentSettings: Value(privateSettings)),
        );
    expect(updated, 1);
    final stored = await (db.select(
      db.conversations,
    )..where((t) => t.id.equals(probe.id))).getSingle();
    expect(stored.agentSettings, privateSettings);

    final browse = await service.run(
      const SessionSearchArgs(),
      currentConversationId: first.id,
    );
    expect(browse['mode'], 'browse');
    expect((browse['results'] as List), hasLength(1));
    expect(
      (browse['results'] as List).single['session_id'],
      'local:${second.id}',
    );
    final shown = (browse['results'] as List)
        .expand((r) => (r as Map).values)
        .map((v) => '$v')
        .toList();
    for (final probeValue in [
      'chat-private-probe',
      'Browse private probe',
      'private-probe-preview',
    ]) {
      expect(shown, everyElement(isNot(contains(probeValue))));
    }
  });

  test('read keeps the real tail of a long conversation', () async {
    for (var i = 0; i < 210; i++) {
      await insertTestMessage(db, conversationId: first.id, content: 'turn $i');
    }
    final read = await service.run(
      const SessionSearchArgs(sessionId: 'chat-first'),
      currentConversationId: second.id,
    );
    expect(read['message_count'], 212);
    expect(read['truncated'], true);
    expect((read['messages'] as List).last['content'], 'turn 209');
  });

  test('discover applies role, date, exclude and detail controls', () async {
    await (db.update(
      db.conversations,
    )..where((c) => c.id.equals(first.id))).write(
      ConversationsCompanion(createdAt: Value(DateTime.utc(2026, 1, 1))),
    );
    await (db.update(
      db.conversations,
    )..where((c) => c.id.equals(second.id))).write(
      ConversationsCompanion(createdAt: Value(DateTime.utc(2026, 2, 1))),
    );
    final bounded = await service.run(
      const SessionSearchArgs(
        query: 'orchid',
        after: '2026-01-15',
        roleFilter: 'user',
      ),
      currentConversationId: -1,
    );
    expect(
      (bounded['results'] as List).single['session_id'],
      'local:${second.id}',
    );
    final excluded = await service.run(
      const SessionSearchArgs(
        query: 'orchid',
        excludeSessionIds: ['chat-first'],
      ),
      currentConversationId: -1,
    );
    expect(
      (excluded['results'] as List).single['session_id'],
      'local:${second.id}',
    );
    final full = await service.run(
      const SessionSearchArgs(query: 'orchid', detail: 'full', limit: 2),
      currentConversationId: -1,
    );
    expect((full['results'] as List), hasLength(2));
    expect((full['results'] as List).every((r) => r['detail'] == 'full'), true);
  });

  test('a private chat cannot be read by its known ID', () async {
    await (db.update(
      db.conversations,
    )..where((c) => c.id.equals(first.id))).write(
      const ConversationsCompanion(
        agentSettings: Value('{"privateChat":true}'),
      ),
    );
    final result = await service.run(
      const SessionSearchArgs(sessionId: 'chat-first'),
      currentConversationId: second.id,
    );
    expect(result['success'], false);
    expect(result['messages'], isNull);
  });
}
