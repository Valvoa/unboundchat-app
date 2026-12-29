// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';

import '../../helpers/test_data_builders.dart';
import '../../helpers/test_database.dart';

void main() {
  late AppDatabase db;
  late MessageRepositoryImpl repo;
  late int conversationId;

  setUp(() async {
    db = createTestDatabase();
    repo = MessageRepositoryImpl(db);
    conversationId = (await insertTestConversation(db)).id;
  });

  tearDown(() => db.close());

  for (final useFts in [true, false]) {
    final mode = useFts ? 'FTS' : 'LIKE';

    test('$mode keeps the ordinary and runtime v2 writer times', () async {
      final ordinary = (await repo.createMessage(
        conversationId: conversationId,
        content: 'Ferry ordinary question',
        role: MessageRole.user,
      ))!;
      // AgentRuntimeFacadeImpl uses this same writer for its placeholder,
      // then saves metadata and completes the streamed answer.
      final runtime = (await repo.createMessage(
        conversationId: conversationId,
        content: '',
        role: MessageRole.assistant,
        status: MessageStatus.streaming,
      ))!;
      await repo.updateRequestMetadata(runtime.id, '{"agentRuntimeVersion":2}');
      await repo.completeStreamingMessage(runtime.id, 'Ferry runtime answer');

      final stored = await db
          .customSelect(
            'SELECT id, created_at, typeof(created_at) AS storage_type '
            'FROM messages ORDER BY id',
          )
          .get();
      for (final row in stored) {
        final message = (await repo.getMessage(row.read<int>('id')))!;
        expect(row.read<String>('storage_type'), 'integer');
        expect(
          row.read<int>('created_at'),
          message.createdAt.millisecondsSinceEpoch ~/ 1000,
        );
      }

      if (!useFts) await db.customStatement('DROP TABLE messages_fts');
      final results = await repo.searchMessages('Ferry');
      expect(results, hasLength(2));
      for (final result in results) {
        final typed = (await repo.getMessage(result.message.id))!;
        expect(
          DateFormat.Hm().format(result.message.createdAt),
          DateFormat.Hm().format(typed.createdAt),
        );
        expect(result.message, typed);
      }
      expect(
        results.map((result) => result.message.id),
        containsAll([ordinary.id, runtime.id]),
      );
    });

    test('$mode keeps explicit local, UTC and older dates', () async {
      final timestamps = [
        DateTime(2026, 9, 30, 9, 36, 12),
        DateTime(2026, 9, 30, 9, 42, 58),
        DateTime.utc(2026, 9, 27, 23, 42, 18),
      ];
      for (final timestamp in timestamps) {
        await db
            .into(db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: conversationId,
                content: 'Café ferry schedule',
                role: MessageRole.assistant,
                status: MessageStatus.sent,
                createdAt: Value(timestamp),
                syncedAt: Value(timestamp.add(const Duration(minutes: 1))),
              ),
            );
      }

      if (!useFts) await db.customStatement('DROP TABLE messages_fts');
      // LIKE cannot match the unaccented word, so this also proves the FTS
      // result did not silently fall back after a mapping error.
      final results = await repo.searchMessages(useFts ? 'cafe' : 'ferry');
      expect(results, hasLength(3));
      for (final result in results) {
        final typed = (await repo.getMessage(result.message.id))!;
        expect(
          DateFormat.Hm().format(result.message.createdAt),
          DateFormat.Hm().format(typed.createdAt),
        );
        expect(
          DateFormat.yMMMd().format(result.message.createdAt),
          DateFormat.yMMMd().format(typed.createdAt),
        );
        expect(result.message.syncedAt, typed.syncedAt);
        expect(result.message.createdAt.isUtc, typed.createdAt.isUtc);
        expect(result.message, typed);
      }
    });
  }
}
