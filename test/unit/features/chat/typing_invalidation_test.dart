// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/conversation_store_watch.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/chat/data/repositories/attachment_repository.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';

import '../../../helpers/test_app.dart';
import '../../../helpers/test_provider_overrides.dart';

class _Queries extends QueryInterceptor {
  int windows = 0;
  int lists = 0;
  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String sql,
    List<Object?> args,
  ) {
    if (sql.contains('activity_at') && sql.contains('mutation_kind')) lists++;
    if (sql.replaceAll('"', '').startsWith('SELECT * FROM messages')) windows++;
    return executor.runSelect(sql, args);
  }
}

Future<void> _drain() async {
  for (var i = 0; i < 12; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

class _InvalidationDatabase extends AppDatabase {
  _InvalidationDatabase({Future<void> Function()? onCancel})
    : updates = StreamController<Set<TableUpdate>>(onCancel: onCancel),
      super.forTesting(NativeDatabase.memory());
  final StreamController<Set<TableUpdate>> updates;

  @override
  Stream<Set<TableUpdate>> tableUpdates([
    TableUpdateQuery query = const TableUpdateQuery.any(),
  ]) => updates.stream;
}

void main() {
  test('invalidation cleanup errors are logged after detaching', () async {
    final db = _InvalidationDatabase(
      onCancel: () async => throw StateError('PRIVATE fixture'),
    );
    addTearDown(db.close);
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final first = watchConversationStore(
      db,
      const TableUpdateQuery.any(),
      () async => 7,
    ).first;
    await expectLater(first, completion(7));
    await _drain();
    expect(logs.join(), contains('phase=invalidation_cancel'));
    expect(logs.join(), contains('errorCode=conversation_list_load_failed'));
    expect(logs.join(), isNot(contains('PRIVATE')));
    expect(db.updates.hasListener, isFalse);
    await db.updates.close();
  });

  test(
    'an invalidation error is logged and equal recovery is delivered',
    () async {
      final db = _InvalidationDatabase();
      addTearDown(db.close);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final values = <int>[];
      final errors = <Object>[];
      final sub = watchConversationStore(
        db,
        const TableUpdateQuery.any(),
        () async => 7,
        equivalent: (a, b) => a == b,
      ).listen(values.add, onError: (Object error) => errors.add(error));
      await _drain();
      db.updates.addError(StateError('PRIVATE fixture'), StackTrace.current);
      await _drain();
      expect(errors, hasLength(1));
      expect(logs.join(), contains('errorCode=conversation_list_load_failed'));
      expect(logs.join(), contains('phase=invalidation'));
      expect(logs.join(), isNot(contains('PRIVATE')));
      db.updates.add({});
      await _drain();
      expect(values, [7, 7]);
      await sub.cancel();
      await db.updates.close();
    },
  );

  for (final kind in ['attachment', 'citation', 'search_image']) {
    test('unrelated $kind rows do not rebuild a message bubble', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final chat = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Representative'));
      Future<int> message() => db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: chat,
              role: MessageRole.assistant,
              status: MessageStatus.sent,
              content: 'Representative',
            ),
          );
      final active = await message();
      final other = await message();
      final messages = MessageRepositoryImpl(db);
      final attachments = AttachmentRepository(db);
      final Stream<Object> stream = switch (kind) {
        'attachment' => attachments.watchAttachments(active),
        'citation' => messages.watchCitations(active),
        _ => messages.watchSearchImages(active),
      };
      var snapshots = 0;
      final sub = stream.listen((_) => snapshots++);
      addTearDown(sub.cancel);
      await _drain();
      Future<void> child(int id) async {
        switch (kind) {
          case 'attachment':
            await db
                .into(db.attachments)
                .insert(
                  AttachmentsCompanion.insert(
                    messageId: id,
                    filePath: 'representative-unavailable',
                    fileName: 'representative.txt',
                    type: AttachmentType.document,
                    fileSize: 24,
                  ),
                );
          case 'citation':
            await messages.addCitation(
              messageId: id,
              url: 'https://example.com',
            );
          default:
            await messages.addSearchImage(
              messageId: id,
              url: 'https://example.com/image',
            );
        }
      }

      for (var i = 0; i < 20; i++) {
        await child(other);
      }
      await _drain();
      expect(snapshots, 1);
      await child(active);
      await _drain();
      expect(snapshots, 2);
    });
  }

  test(
    'an equal snapshot after a read failure still clears the error',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await db.customSelect('SELECT 1').get();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var broken = false;
      final values = <int>[];
      final errors = <Object>[];
      final sub = watchConversationStore(
        db,
        TableUpdateQuery.onTable(db.messages),
        () async {
          if (broken) throw StateError('PRIVATE fixture');
          return 7;
        },
        coalesce: true,
        equivalent: (a, b) => a == b,
      ).listen(values.add, onError: (Object error) => errors.add(error));
      addTearDown(sub.cancel);
      await _drain();
      broken = true;
      db.notifyUpdates({TableUpdate.onTable(db.messages)});
      await _drain();
      expect(errors, hasLength(1));
      expect(logs.join(), contains('errorCode=conversation_list_load_failed'));
      expect(logs.join(), isNot(contains('PRIVATE')));
      broken = false;
      db.notifyUpdates({TableUpdate.onTable(db.messages)});
      await _drain();
      expect(values, [7, 7]);
    },
  );

  test(
    'an unrelated sync burst reads each window once and emits no transcript',
    () async {
      final queries = _Queries();
      final db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(queries),
      );
      addTearDown(db.close);
      final active = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Active'));
      final other = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Other'));
      await db.batch((batch) {
        for (var i = 0; i < 300; i++) {
          batch.insert(
            db.messages,
            MessagesCompanion.insert(
              conversationId: active,
              role: MessageRole.user,
              status: MessageStatus.sent,
              content: 'Representative $i',
            ),
          );
        }
      });
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      addTearDown(container.dispose);
      final snapshots = <List<Message>>[];
      final fullSnapshots = <List<Message>>[];
      final full = MessageRepositoryImpl(
        db,
      ).watchMessages(active).listen(fullSnapshots.add);
      addTearDown(full.cancel);
      final sub = container
          .read(messageWindowWatchProvider)(active, null)
          .listen(snapshots.add);
      addTearDown(sub.cancel);
      await _drain();
      expect(snapshots, hasLength(1));
      expect(fullSnapshots, hasLength(1));
      queries.windows = 0;
      for (var i = 0; i < 20; i++) {
        await db
            .into(db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: other,
                role: MessageRole.assistant,
                status: MessageStatus.sent,
                content: 'Background $i',
              ),
            );
      }
      await _drain();
      expect(
        queries.windows,
        2,
        reason: 'invalidations are hints, not twenty queued snapshots',
      );
      expect(
        snapshots,
        hasLength(1),
        reason: 'equal rows must not rebuild the transcript',
      );
      expect(fullSnapshots, hasLength(1));
      await (db.update(db.messages)
            ..where((t) => t.conversationId.equals(active)))
          .write(const MessagesCompanion(content: Value('Edited')));
      await _drain();
      expect(snapshots, hasLength(2));
      expect(fullSnapshots, hasLength(2));
      expect(fullSnapshots.last.first.content, 'Edited');
      expect(snapshots.last.first.content, 'Edited');
    },
  );

  test(
    'a covered list does no projection even while send admission keeps its port alive',
    () async {
      await initTestPreferences();
      final defaults = createTestOverrides();
      addTearDown(defaults.db.close);
      final queries = _Queries();
      final db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(queries),
      );
      addTearDown(db.close);
      final active = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Active'));
      final container = ProviderContainer(
        overrides: {
          for (final o in defaults.overrides) o.origin: o,
          databaseProvider: databaseProvider.overrideWithValue(db),
        }.values.toList(),
      );
      addTearDown(container.dispose);
      final list = container.listen(conversationListViewProvider, (_, _) {});
      addTearDown(list.close);
      final send = container.listen(
        conversationListSendBlockedProvider(active),
        (_, _) {},
      );
      addTearDown(send.close);
      await _drain();
      expect(
        container.read(conversationListViewProvider).requireValue,
        hasLength(1),
      );
      list.pause();
      await _drain();
      queries.lists = 0;
      for (var i = 0; i < 20; i++) {
        await db
            .into(db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: active,
                role: MessageRole.assistant,
                status: MessageStatus.sent,
                content: 'Latest reply $i',
              ),
            );
      }
      await _drain();
      expect(
        queries.lists,
        0,
        reason:
            'the port must forward downstream pause to its list subscription',
      );
      list.resume();
      for (var microtask = 0; microtask < 100; microtask++) {
        await Future<void>.value();
      }
      expect(
        queries.lists,
        0,
        reason: 'resuming a retained list must leave the return frame free',
      );
      list.pause();
      list.resume();
      await _drain();
      expect(queries.lists, lessThanOrEqualTo(2));
      expect(
        container
            .read(conversationListViewProvider)
            .requireValue
            .single
            .preview,
        'Latest reply 19',
      );
    },
  );
}
