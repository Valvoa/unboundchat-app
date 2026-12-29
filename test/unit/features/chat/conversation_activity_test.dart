// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_activity_reader_provider.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/domain/conversation_activity.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversations_filter.dart';

import '../../../helpers/test_data_builders.dart';

/// 1.5.157 phone check 4.2: renaming a chat moved it to the top of the list
/// with the rename's time. Lists now follow the last message instead.
void main() {
  final t0 = DateTime(2026, 10, 1, 9);
  DateTime at(int minutes) => t0.add(Duration(minutes: minutes));

  late _StatementLog statements;
  late AppDatabase db;
  late ConversationRepositoryImpl repository;
  late ConversationActivityReader reader;

  setUp(() {
    statements = _StatementLog();
    db = AppDatabase.forTesting(
      NativeDatabase.memory().interceptWith(statements),
    );
    repository = ConversationRepositoryImpl(db);
    final container = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(db)],
    );
    addTearDown(container.dispose);
    reader = container.read(conversationActivityReaderProvider);
  });

  tearDown(() => db.close());

  Future<int> chat(
    String title, {
    required DateTime createdAt,
    DateTime? updatedAt,
    ConversationKind kind = ConversationKind.local,
    bool isBookmarked = false,
    int? projectId,
  }) => db
      .into(db.conversations)
      .insert(
        ConversationsCompanion.insert(
          title: title,
          kind: Value(kind),
          createdAt: Value(createdAt),
          updatedAt: Value(updatedAt ?? createdAt),
          isBookmarked: Value(isBookmarked),
          projectId: Value(projectId),
        ),
      );

  Future<int> message(
    int conversationId,
    DateTime createdAt, {
    MessageRole role = MessageRole.assistant,
    bool isDeleted = false,
  }) => db
      .into(db.messages)
      .insert(
        MessagesCompanion.insert(
          conversationId: conversationId,
          content: role.name,
          role: role,
          status: MessageStatus.sent,
          createdAt: Value(createdAt),
          isDeleted: Value(isDeleted),
        ),
      );

  Future<List<String>> titles(Stream<List<Conversation>> list) async => [
    for (final conversation in await list.first) conversation.title,
  ];

  group('chat lists follow the last message', () {
    test('renaming, a model switch or a move keeps a chat in place', () async {
      final zadar = await chat('Zadar', createdAt: at(0));
      await message(zadar, at(5), role: MessageRole.user);
      await message(zadar, at(6));
      final adriatic = await chat('Adriatic', createdAt: at(10));
      await message(adriatic, at(30));
      expect(await titles(repository.watchAllConversations()), [
        'Adriatic',
        'Zadar',
      ]);

      final project = await insertTestProject(db);
      await repository.updateTitle(zadar, 'Zadar Weather Check');
      await repository.updateLastModel(zadar, 'deepseek', 'openRouter');
      await repository.updateProject(zadar, project.id);
      expect(await titles(repository.watchAllConversations()), [
        'Adriatic',
        'Zadar Weather Check',
      ]);

      // A new message is what moves it.
      await message(zadar, at(40), role: MessageRole.user);
      expect(await titles(repository.watchAllConversations()), [
        'Zadar Weather Check',
        'Adriatic',
      ]);
    });

    test('a chat without live messages sorts by its creation', () async {
      final answered = await chat('Answered', createdAt: at(0));
      await message(answered, at(20));
      final empty = await chat('Empty', createdAt: at(10), updatedAt: at(90));
      final cleared = await chat('Cleared', createdAt: at(30));
      await message(cleared, at(80), isDeleted: true);
      expect(
        await titles(repository.watchAllConversations()),
        ['Cleared', 'Answered', 'Empty'],
        reason: 'empty chat $empty',
      );
    });

    test('Hermes channels interleave by their updatedAt', () async {
      final older = await chat('Local older', createdAt: at(0));
      await message(older, at(10));
      await chat(
        'Hermes',
        createdAt: at(0),
        updatedAt: at(20),
        kind: ConversationKind.hermesRelay,
      );
      final newer = await chat('Local newer', createdAt: at(0));
      await message(newer, at(30));
      expect(await titles(repository.watchAllConversations()), [
        'Local newer',
        'Hermes',
        'Local older',
      ]);
    });

    test('bookmarks keep their own place in each list', () async {
      final project = await insertTestProject(db);
      final pinned = await chat(
        'Pinned',
        createdAt: at(0),
        isBookmarked: true,
        projectId: project.id,
      );
      await message(pinned, at(1));
      final recent = await chat(
        'Recent',
        createdAt: at(0),
        projectId: project.id,
      );
      await message(recent, at(50));
      final favorite = await chat(
        'Favorite',
        createdAt: at(0),
        isBookmarked: true,
      );
      await message(favorite, at(20));

      // All chats never lifts bookmarks; Favorites is their own filter.
      expect(await titles(repository.watchAllConversations()), [
        'Recent',
        'Favorite',
        'Pinned',
      ]);
      expect(await titles(repository.watchBookmarkedConversations()), [
        'Favorite',
        'Pinned',
      ]);
      // A project's chat tab keeps its bookmarks pinned on top.
      expect(await titles(repository.watchConversationsByProject(project.id)), [
        'Pinned',
        'Recent',
      ]);
      expect(await titles(repository.watchConversationsWithoutFolder()), [
        'Favorite',
        'Pinned',
        'Recent',
      ]);
    });

    test('the home project filter orders like the project Chats tab', () async {
      // Phone check 1.5.158, 1.6. The tab reads its own query; the home list
      // and the desktop sidebar filter the all-chats list in memory.
      final project = await insertTestProject(db);
      final other = await insertTestProject(db, name: 'Other');
      Future<void> projectChat(
        String title,
        int lastMessage, {
        bool isBookmarked = false,
        int? projectId,
      }) async {
        final id = await chat(
          title,
          createdAt: at(0),
          isBookmarked: isBookmarked,
          projectId: projectId ?? project.id,
        );
        await message(id, at(lastMessage));
      }

      await projectChat('Old favorite', 5, isBookmarked: true);
      await projectChat('Newest', 60);
      await projectChat('Tied A', 30);
      await projectChat('Tied B', 30);
      await projectChat('New favorite', 40, isBookmarked: true);
      await projectChat(
        'Elsewhere',
        70,
        isBookmarked: true,
        projectId: other.id,
      );
      await chat('Never answered', createdAt: at(20), projectId: project.id);
      await chat('Unfiled favorite', createdAt: at(80), isBookmarked: true);

      final tab = await titles(
        repository.watchConversationsByProject(project.id),
      );
      expect(tab, [
        'New favorite',
        'Old favorite',
        'Newest',
        'Tied B',
        'Tied A',
        'Never answered',
      ]);
      final home = ProjectFilter(
        project.id,
      ).apply(await repository.watchAllConversations().first);
      expect([for (final conversation in home) conversation.title], tab);
    });

    test('a streaming reply does not re-emit an unchanged list', () async {
      final id = await chat('Streaming', createdAt: at(0));
      final reply = await message(id, at(1));
      final emissions = <List<String>>[];
      final subscription = repository.watchAllConversations().listen(
        (list) => emissions.add([for (final c in list) c.title]),
      );
      addTearDown(subscription.cancel);
      await pumpEventQueue();
      for (var i = 0; i < 3; i++) {
        await (db.update(db.messages)..where((row) => row.id.equals(reply)))
            .write(MessagesCompanion(content: Value('chunk $i')));
        await pumpEventQueue();
      }
      expect(emissions, [
        ['Streaming'],
      ]);
    });
  });

  group('activity projection', () {
    test('holds every live local chat once', () async {
      final answered = await chat('Answered', createdAt: at(0));
      await message(answered, at(20));
      await message(answered, at(25), isDeleted: true);
      final empty = await chat('Empty', createdAt: at(10), updatedAt: at(90));
      await chat(
        'Hermes',
        createdAt: at(0),
        updatedAt: at(40),
        kind: ConversationKind.hermesRelay,
      );
      expect(await reader.watchLocalConversationActivity().first, {
        answered: at(20),
        empty: at(10),
      });
    });

    test('a row reads its activity, Hermes its updatedAt', () {
      final local = buildTestConversation(updatedAt: at(90));
      expect(ConversationActivity.of(local, localActivity: at(5)), at(5));
      expect(
        ConversationActivity.of(local),
        at(90),
        reason: 'until the projection has the row',
      );
      final hermes = local.copyWith(kind: ConversationKind.hermesRelay);
      expect(ConversationActivity.of(hermes, localActivity: at(5)), at(90));
    });
  });

  test('each list and the projection is one query on the index', () async {
    final project = await insertTestProject(db);
    final id = await chat('Chat', createdAt: at(0), projectId: project.id);
    await message(id, at(1));
    final queries = <String, Future<Object?> Function()>{
      'all': () => repository.watchAllConversations().first,
      'project': () => repository.watchConversationsByProject(project.id).first,
      'projection': () => reader.watchLocalConversationActivity().first,
    };
    for (final query in queries.entries) {
      statements.clear();
      await query.value();
      expect(statements.selects, hasLength(1), reason: query.key);
      final statement = statements.selects.single;
      final plan = [
        for (final row
            in await db
                .customSelect(
                  'EXPLAIN QUERY PLAN ${statement.sql}',
                  variables: [
                    for (final arg in statement.args)
                      Variable.withInt(arg! as int),
                  ],
                )
                .get())
          row.read<String>('detail'),
      ];
      final lookups = plan.where(
        (detail) => RegExp(r'^(SCAN|SEARCH) m\b').hasMatch(detail),
      );
      expect(lookups, hasLength(1), reason: '${query.key}: $plan');
      expect(
        lookups.single,
        anyOf(
          contains('USING INDEX idx_messages_conversation'),
          contains('USING COVERING INDEX idx_messages_conversation'),
        ),
        reason: '${query.key}: $plan',
      );
      expect(
        lookups.single,
        contains('(conversation_id=?)'),
        reason: '${query.key}: one seek per chat, not a walk of its history',
      );
    }
  });
}

class _StatementLog extends QueryInterceptor {
  final selects = <({String sql, List<Object?> args})>[];

  void clear() => selects.clear();

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    if (!statement.startsWith('EXPLAIN')) {
      selects.add((sql: statement, args: args));
    }
    return executor.runSelect(statement, args);
  }
}
