// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/conversation_preferences_store.dart';
import 'package:unboundchat/core/database/conversation_read_cursor_store.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_unread_reader_provider.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/domain/conversation_read_boundary.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';

import '../../../helpers/test_database.dart';

void main() {
  final at = DateTime.utc(2026, 11, 7, 12);

  test(
    'v71 stores an exact read cursor and durable journal preconditions',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      expect(
        (await db.customSelect('PRAGMA user_version').getSingle()).read<int>(
          'user_version',
        ),
        AppDatabase.currentSchemaVersion,
      );
      expect(await db.tableExists('conversation_read_cursors'), isTrue);
      expect(await db.columnExists('messages', 'hermes_text_visible'), isTrue);
      expect(
        await db.columnExists('workspace_publication_stages', 'source_locator'),
        isTrue,
      );
    },
  );

  for (final kind in ['local', 'hermesRelay']) {
    test('$kind timestamp advances after exact cursor without losing precision', () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      addTearDown(container.dispose);
      await db.customStatement(
        "INSERT INTO conversations(id,title,kind,last_read_at) VALUES(1,'chat',?,10)",
        [kind],
      );
      await db.customStatement(
        "INSERT INTO messages(id,conversation_id,content,role,status,created_at,sync_id) VALUES(1,1,'seen','assistant','sent',10,'seen')",
      );
      await ConversationReadCursorStore(db).resolve(1, '{"seen":10}');
      final reader = container.read(conversationUnreadReaderProvider);
      Future<Set<int>> unread() =>
          (kind == 'local'
                  ? reader.watchUnseenLocalConversationIds()
                  : reader.watchUnseenHermesConversationIds())
              .first;
      if (kind == 'hermesRelay') {
        await db.customStatement(
          "INSERT INTO hermes_gateway_accounts(id,gateway_id,local_device_id) VALUES(1,'gateway','device')",
        );
        await db.customStatement(
          "INSERT INTO hermes_channel_bindings(id,gateway_account_id,conversation_id,channel_id,display_name) VALUES(1,1,1,'channel','Agent')",
        );
      }
      Future<void> bind(int id) async {
        if (kind == 'hermesRelay') {
          await db.customStatement(
            "INSERT INTO hermes_message_bindings(channel_binding_id,local_message_id,author,direction,relay_message_id) VALUES(1,?,'assistant','inbound',?)",
            [id, 'message-$id'],
          );
          await db.customStatement(
            'UPDATE messages SET hermes_text_visible=1 WHERE id=?',
            [id],
          );
        }
      }

      await bind(1);
      await db.customStatement(
        "INSERT INTO messages(id,conversation_id,content,role,status,created_at,sync_id) VALUES(5,1,'review scenario','assistant','sent',20,'review')",
      );
      await bind(5);
      expect(await unread(), {1});
      await db.customStatement(
        'UPDATE conversations SET last_read_at=30 WHERE id=1',
      );
      expect(await unread(), isEmpty); // Reviewer's t10/t20/t30 scenario.
      await db.customStatement('DELETE FROM messages WHERE id=5');
      // An older timestamp cannot make a cursor-covered message unread.
      await db.customStatement(
        'UPDATE conversations SET last_read_at=9 WHERE id=1',
      );
      expect(await unread(), isEmpty);
      await db.customStatement(
        "INSERT INTO messages(id,conversation_id,content,role,status,created_at,sync_id) VALUES(2,1,'same second unseen','assistant','sent',10,'unseen')",
      );
      await bind(2);
      await db.customStatement(
        'UPDATE conversations SET last_read_at=10 WHERE id=1',
      );
      expect(await unread(), {1}); // The exact mark owns its own second.
      await db.customStatement(
        'UPDATE conversations SET last_read_at=11 WHERE id=1',
      );
      expect(await unread(), isEmpty);
      await db.customStatement(
        "INSERT INTO messages(id,conversation_id,content,role,status,created_at,sync_id) VALUES(3,1,'later','assistant','sent',20,'later')",
      );
      await bind(3);
      expect(await unread(), {1});
      await db.customStatement(
        'UPDATE conversations SET last_read_at=20 WHERE id=1',
      );
      expect(await unread(), isEmpty); // Timestamp includes its final second.
      await db.customStatement(
        'UPDATE conversations SET last_read_at=30 WHERE id=1',
      );
      expect(await unread(), isEmpty); // Reviewer's t10/t20/t30 scenario.
      await db.customStatement(
        "INSERT INTO messages(id,conversation_id,content,role,status,created_at,sync_id) VALUES(4,1,'newer','assistant','sent',31,'newer')",
      );
      await bind(4);
      expect(await unread(), {1});
    });
  }

  for (final from in [68, 70]) {
    test('realistic v$from data upgrades atomically to v71 and reopens', () async {
      final directory = await Directory('build').createTemp('device-v71-');
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/app.sqlite');
      final before = AppDatabase.forTesting(NativeDatabase(file));
      await before.customStatement(
        "INSERT INTO conversations(id,title,sync_id,last_read_at) VALUES(1,'retained','conversation',100)",
      );
      await before.customStatement(
        "INSERT INTO messages(id,conversation_id,content,role,status,created_at,sync_id) VALUES(1,1,'retained answer','assistant','sent',101,'answer'),(2,1,'💬 Working','assistant','sent',101,'progress')",
      );
      await before.customStatement(
        "INSERT INTO conversation_preferences(identity,sync_id,is_bookmarked,edited_at_micros) VALUES('identity','preference',1,123)",
      );
      await before.customStatement(
        "UPDATE conversations SET kind='hermesRelay' WHERE id=1",
      );
      await before.customStatement(
        "INSERT INTO hermes_gateway_accounts(id,gateway_id,local_device_id) VALUES(1,'gateway','device')",
      );
      await before.customStatement(
        "INSERT INTO hermes_channel_bindings(id,gateway_account_id,conversation_id,channel_id,display_name) VALUES(1,1,1,'channel','Agent')",
      );
      await before.customStatement(
        "INSERT INTO hermes_message_bindings(channel_binding_id,local_message_id,author,direction,relay_message_id) VALUES(1,1,'assistant','inbound','answer'),(1,2,'assistant','inbound','progress')",
      );
      await before.customStatement(
        "INSERT INTO workspace_publication_stages(stage_uuid,partition_key,captured_generation,storage_kind,root_id,file_uuid,locator,temporary_locator,phase) VALUES('11111111-1111-4111-8111-111111111111','guest',7,'workspace','workspace','22222222-2222-4222-8222-222222222222','22222222-2222-4222-8222-222222222222/pulled-11111111-1111-4111-8111-111111111111.blob','22222222-2222-4222-8222-222222222222/pulled-11111111-1111-4111-8111-111111111111.blob.tmp','written')",
      );
      final triggers = await before
          .customSelect(
            "SELECT name FROM sqlite_master WHERE type='trigger' AND name LIKE 'hermes_unread_%'",
          )
          .get();
      for (final trigger in triggers) {
        await before.customStatement(
          'DROP TRIGGER ${trigger.read<String>('name')}',
        );
      }
      await before.customStatement('DROP INDEX idx_messages_hermes_unread');
      await before.customStatement('DROP TABLE conversation_read_cursors');
      for (final column in ['hermes_text_visible', 'hermes_unread_eligible']) {
        await before.customStatement(
          'ALTER TABLE messages DROP COLUMN $column',
        );
      }
      await before.customStatement(
        'ALTER TABLE conversation_preferences DROP COLUMN read_cursor_json',
      );
      for (final column in [
        'source_locator',
        'expected_revision',
        'expected_hash',
        'run_id',
        'workspace_file_id',
      ]) {
        await before.customStatement(
          'ALTER TABLE workspace_publication_stages DROP COLUMN $column',
        );
      }
      for (final table in [
        'workspace_publication_stages',
        'local_file_cleanup_intents',
      ]) {
        final definition =
            (await before
                    .customSelect(
                      "SELECT sql FROM sqlite_master WHERE type='table' AND name=?",
                      variables: [Variable(table)],
                    )
                    .getSingle())
                .read<String>('sql');
        final body = definition
            .substring(definition.indexOf('('))
            .replaceAll(
              "'workspace','projectVault','agentWorkspace'",
              "'workspace','projectVault'",
            )
            .replaceAll(
              "root_kind IN ('attachments','workspace','agentWorkspace')",
              "root_kind = 'attachments'",
            );
        await before.customStatement('CREATE TABLE legacy_journal $body');
        await before.customStatement(
          'INSERT INTO legacy_journal SELECT * FROM $table',
        );
        await before.customStatement('DROP TABLE $table');
        await before.customStatement(
          'ALTER TABLE legacy_journal RENAME TO $table',
        );
      }
      if (from == 68) {
        await before.customStatement('DROP TABLE local_file_cleanup_intents');
        await before.customStatement('DROP TABLE agent_scheduled_deliveries');
        for (final column in [
          'missed_from_at',
          'missed_through_at',
          'missed_count',
        ]) {
          await before.customStatement(
            'ALTER TABLE agent_schedule_occurrences DROP COLUMN $column',
          );
        }
      } else {
        await before.customStatement(
          "INSERT INTO local_file_cleanup_intents(owner_namespace,root_kind,relative_path,attempt_count) VALUES('guest','attachments','retained.bin',3)",
        );
      }
      await before.customStatement('PRAGMA user_version=$from');
      await before.close();
      final after = AppDatabase.forTesting(NativeDatabase(file));
      expect(
        (await after.customSelect('PRAGMA user_version').getSingle()).read<int>(
          'user_version',
        ),
        AppDatabase.currentSchemaVersion,
      );
      final rows = await (after.select(
        after.messages,
      )..orderBy([(m) => OrderingTerm.asc(m.id)])).get();
      expect(rows.map((m) => m.content), ['retained answer', '💬 Working']);
      expect(rows.map((m) => m.hermesTextVisible), [true, false]);
      expect(rows.map((m) => m.hermesUnreadEligible), [true, false]);
      final stage = await after
          .select(after.workspacePublicationStages)
          .getSingle();
      expect(stage.capturedGeneration, 7);
      expect(stage.phase, 'written');
      expect(stage.sourceLocator, isNull);
      expect(stage.expectedHash, isNull);
      expect(
        stage.locator,
        endsWith('11111111-1111-4111-8111-111111111111.blob'),
      );
      expect(
        (await after.select(after.conversationPreferences).getSingle())
            .isBookmarked,
        true,
      );
      expect(await after.select(after.conversationReadCursors).get(), isEmpty);
      if (from == 70) {
        expect(
          (await after.select(after.localFileCleanupIntents).getSingle())
              .attemptCount,
          3,
        );
      }
      await after.close();
      final reopened = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(reopened.close);
      expect(
        await reopened.customSelect('PRAGMA foreign_key_check').get(),
        isEmpty,
      );
      expect((await reopened.select(reopened.messages).get()).length, 2);
    });
  }

  test(
    'painted cursor leaves same-second follow-up and unfinished exchange unread',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      addTearDown(container.dispose);
      final reader = container.read(conversationUnreadReaderProvider);
      final conversation = await db
          .into(db.conversations)
          .insert(
            ConversationsCompanion.insert(
              title: 'chat',
              syncId: const Value('chat'),
            ),
          );
      Future<int> add(
        MessageRole role,
        String identity, {
        MessageStatus status = MessageStatus.sent,
      }) => db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: conversation,
              content: 'sentinel',
              role: role,
              status: status,
              createdAt: Value(at),
              syncId: Value(identity),
            ),
          );
      final first = await add(MessageRole.assistant, 'first');
      final repository = ConversationRepositoryImpl(db);
      await repository.markReadExact(conversation, (
        messageId: first,
        pendingMessageId: null,
      ), at);
      await add(MessageRole.assistant, 'followup');
      expect(await reader.watchUnseenLocalConversationIds().first, {
        conversation,
      });
      final shown = await db.select(db.messages).get();
      final boundary = readBoundaryFor(shown);
      final prompt = await add(MessageRole.user, 'prompt');
      final pending = await add(
        MessageRole.assistant,
        'pending',
        status: MessageStatus.streaming,
      );
      await repository.markReadExact(conversation, boundary, at);
      expect(await reader.watchUnseenLocalConversationIds().first, isEmpty);
      await (db.update(db.messages)..where((m) => m.id.equals(pending))).write(
        const MessagesCompanion(status: Value(MessageStatus.sent)),
      );
      expect(await reader.watchUnseenLocalConversationIds().first, {
        conversation,
      });
      expect(
        (await db.select(db.conversationReadCursors).getSingle()).messageId,
        lessThan(prompt),
      );
    },
  );

  test(
    'remote same-second read cannot cover an unseen earlier local ID',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      addTearDown(container.dispose);
      final id = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'chat'));
      await db.customStatement(
        "INSERT INTO messages(id,conversation_id,content,role,status,created_at,sync_id) VALUES(40,?,'unseen','assistant','sent',100,'unseen'),(41,?,'seen','assistant','sent',100,'seen')",
        [id, id],
      );
      await ConversationReadCursorStore(db).resolve(id, '{"seen":100}');
      final reader = container.read(conversationUnreadReaderProvider);
      expect(await reader.watchUnseenLocalConversationIds().first, {id});
    },
  );

  test('remote exact identities resolve despite different local IDs', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final id = await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(title: 'chat'));
    await db.customStatement(
      "INSERT INTO messages(id,conversation_id,content,role,status,created_at,sync_id) VALUES(40,?,'first','assistant','sent',100,'first'),(41,?,'second','assistant','sent',100,'second')",
      [id, id],
    );
    final endpoints = ConversationPreferencesStore.mergeCursorJson(
      '{"first":100}',
      '{"second":100}',
    );
    final store = ConversationReadCursorStore(db);
    await store.resolve(id, endpoints);
    expect(
      (await db.select(db.conversationReadCursors).getSingle()).messageId,
      41,
    );
    await store.resolve(id, '{"first":100}');
    expect(
      (await db.select(db.conversationReadCursors).getSingle()).messageId,
      41,
    );
  });

  test(
    'Hermes same-second messages use indexed eligibility without returning bodies',
    () async {
      final statements = _SelectStatements();
      final db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(statements),
      );
      addTearDown(db.close);
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      addTearDown(container.dispose);
      final reader = container.read(conversationUnreadReaderProvider);
      final repository = DriftHermesMessengerRepository(db, now: () => at);
      final chat = await repository.bindChannel(
        gatewayId: 'gateway',
        localDeviceId: 'device',
        channelId: 'channel',
        displayName: 'Hermes',
      );
      Future<void> deliver(int sequence, String text, {bool edit = false}) =>
          repository.applyRemoteEventBatch(
            gatewayId: 'gateway',
            nextCursor: sequence,
            events: [
              HermesRemoteEvent(
                kind: edit
                    ? HermesRemoteEventKind.edit
                    : HermesRemoteEventKind.message,
                channelId: 'channel',
                eventId: 'event-$sequence',
                relayMessageId: edit ? 'message-2' : 'message-$sequence',
                sequence: sequence,
                text: text,
                createdAt: at,
                direction: HermesMessageDirection.inbound,
              ),
            ],
          );
      await deliver(1, 'first');
      await repository.markConversationRead(
        chat.conversationId,
        readThrough: at,
      );
      await deliver(2, 'second');
      expect(await reader.watchUnseenHermesConversationIds().first, {
        chat.conversationId,
      });
      await deliver(3, '💬 Working', edit: true);
      expect(await reader.watchUnseenHermesConversationIds().first, isEmpty);
      statements.sql.clear();
      await reader.watchUnseenHermesConversationIds().first;
      expect(statements.sql, hasLength(1));
      expect(statements.sql.single, contains('SELECT c.id FROM conversations'));
      expect(statements.sql.single, isNot(contains('m.content')));
      final projectionSql = statements.sql.single;
      final plan = await db
          .customSelect('EXPLAIN QUERY PLAN $projectionSql')
          .get();
      expect(
        plan.map((r) => r.read<String>('detail')).join(),
        contains('idx_messages_hermes_unread'),
      );
    },
  );
}

class _SelectStatements extends QueryInterceptor {
  final sql = <String>[];
  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    sql.add(statement);
    return executor.runSelect(statement, args);
  }
}
