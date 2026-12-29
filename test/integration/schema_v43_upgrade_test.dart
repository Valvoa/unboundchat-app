// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';

/// Real file-backed upgrade-path test for the Hermes schema introduced in v43.
void main() {
  late Directory tempDir;
  late File dbFile;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('v43_upgrade_test');
    dbFile = File('${tempDir.path}/upgrade.sqlite');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('v42 -> current preserves rows and creates the Hermes schema', () async {
    var db = AppDatabase.forTesting(NativeDatabase(dbFile));
    final conversationId = await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(title: 'Existing chat'));
    final messageId = await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            conversationId: conversationId,
            content: 'Existing answer',
            role: MessageRole.assistant,
            status: MessageStatus.sent,
          ),
        );

    // Recreate the final v42 shape while keeping real user rows in the file.
    // Remove later media children before rebuilding their legacy parents.
    // v71's eligibility triggers also reference those children. They did not
    // exist in v42 and must go before SQLite executes cascading parent drops.
    final unreadTriggers = await db
        .customSelect(
          "SELECT name FROM sqlite_master WHERE type='trigger' "
          "AND name LIKE 'hermes_unread_%'",
        )
        .get();
    expect(unreadTriggers, hasLength(11));
    for (final trigger in unreadTriggers) {
      await db.customStatement('DROP TRIGGER ${trigger.read<String>('name')}');
    }
    for (final trigger in [
      'hermes_media_receipt_sequence_insert',
      'hermes_media_receipt_sequence_update',
      'hermes_media_immutable_identity',
      'hermes_media_binding_insert',
      'hermes_media_binding_update',
      'hermes_media_saved_insert',
      'hermes_media_saved_update',
    ]) {
      await db.customStatement('DROP TRIGGER $trigger');
    }
    await db.customStatement('DROP TABLE hermes_message_media');
    await db.customStatement('DROP TABLE hermes_media_assets');
    await db.customStatement('DROP TABLE hermes_outbox_items');
    await db.customStatement('DROP TABLE hermes_message_bindings');
    await db.customStatement('DROP TABLE hermes_channel_bindings');
    await db.customStatement('DROP TABLE hermes_gateway_accounts');
    await db.customStatement('ALTER TABLE conversations DROP COLUMN kind');
    await db.customStatement('PRAGMA user_version = 42');
    await db.close();

    db = AppDatabase.forTesting(NativeDatabase(dbFile));

    final message = await (db.select(
      db.messages,
    )..where((table) => table.id.equals(messageId))).getSingle();
    expect(message.content, 'Existing answer');
    expect(message.role, MessageRole.assistant);
    expect(message.status, MessageStatus.sent);
    expect(message.hermesTextVisible, isTrue);
    expect(message.hermesUnreadEligible, isFalse);

    final conversation = await (db.select(
      db.conversations,
    )..where((table) => table.id.equals(conversationId))).getSingle();
    expect(conversation.title, 'Existing chat');
    expect(conversation.kind, ConversationKind.local);

    final kindColumn =
        (await db.customSelect('PRAGMA table_info(conversations)').get())
            .singleWhere((row) => row.read<String>('name') == 'kind');
    expect(kindColumn.read<int>('notnull'), 1);
    expect(kindColumn.read<String>('dflt_value'), "'local'");

    // Selecting every generated column proves that each v43 table exists with
    // the schema expected by Drift, not merely that a same-named table exists.
    await db.select(db.hermesGatewayAccounts).get();
    await db.select(db.hermesChannelBindings).get();
    await db.select(db.hermesMessageBindings).get();
    await db.select(db.hermesOutboxItems).get();
    await db.select(db.hermesMessageMedia).get();
    final upgradedTriggers = await db
        .customSelect(
          "SELECT name FROM sqlite_master WHERE type='trigger' "
          "AND name LIKE 'hermes_unread_%'",
        )
        .get();
    expect(
      upgradedTriggers.map((row) => row.read<String>('name')),
      unorderedEquals(unreadTriggers.map((row) => row.read<String>('name'))),
      reason: 'The upgrade must restore all v71 unread dependency triggers.',
    );
    expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);

    final version = await db.customSelect('PRAGMA user_version').getSingle();
    expect(version.read<int>('user_version'), AppDatabase.currentSchemaVersion);
    await db.close();
  });

  // Sparse pre-Hermes files exercise the ladder plus dependency repair.
  // Later fixtures retain their dependency tables, removing v71 additions.
  // The populated v42 fixture above separately verifies row preservation.
  for (final from in [29, 31, 35, 42, 52, 60, 70]) {
    test('v$from upgrade restores unread triggers and reopens', () async {
      if (from >= 43) {
        final fixture = AppDatabase.forTesting(NativeDatabase(dbFile));
        try {
          final triggers = await fixture
              .customSelect(
                "SELECT name FROM sqlite_master WHERE type='trigger' "
                "AND name LIKE 'hermes_unread_%'",
              )
              .get();
          for (final trigger in triggers) {
            await fixture.customStatement(
              'DROP TRIGGER ${trigger.read<String>('name')}',
            );
          }
          await fixture.customStatement(
            'DROP INDEX idx_messages_hermes_unread',
          );
          await fixture.customStatement('DROP TABLE conversation_read_cursors');
          for (final column in [
            'hermes_text_visible',
            'hermes_unread_eligible',
          ]) {
            await fixture.customStatement(
              'ALTER TABLE messages DROP COLUMN $column',
            );
          }
          await fixture.customStatement(
            'ALTER TABLE conversation_preferences DROP COLUMN read_cursor_json',
          );
          await fixture.customStatement('PRAGMA user_version = $from');
        } finally {
          await fixture.close();
        }
      }
      var db = AppDatabase.forTesting(
        NativeDatabase(
          dbFile,
          setup: from < 43
              ? (raw) => raw.execute('PRAGMA user_version = $from')
              : null,
        ),
      );
      addTearDown(() => db.close());
      final version = await db.customSelect('PRAGMA user_version').getSingle();
      expect(
        version.read<int>('user_version'),
        AppDatabase.currentSchemaVersion,
      );
      await db.select(db.hermesMessageMedia).get();
      await db.select(db.conversationReadCursors).get();
      expect(
        await db
            .customSelect(
              "SELECT name FROM sqlite_master WHERE type='trigger' "
              "AND name LIKE 'hermes_unread_%'",
            )
            .get(),
        hasLength(11),
      );
      // Both INSERT and UPDATE exercise the installed trigger expressions.
      final conversation = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Upgraded chat'));
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: conversation,
              content: 'Retained after reopen',
              role: MessageRole.assistant,
              status: MessageStatus.sent,
            ),
          );
      await db.customStatement('UPDATE messages SET hermes_text_visible = 1');
      await db.close();
      db = AppDatabase.forTesting(NativeDatabase(dbFile));
      expect(
        (await db.select(db.messages).getSingle()).content,
        'Retained after reopen',
      );
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    });
  }
}
