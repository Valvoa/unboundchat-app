// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';

/// File-backed regression test for the Hermes relay timestamp migration.
void main() {
  late Directory tempDir;
  late File dbFile;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('v44_upgrade_test');
    dbFile = File('${tempDir.path}/upgrade.sqlite');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('current upgrade chain preserves Hermes rows and adds a nullable relay '
      'timestamp', () async {
    var db = AppDatabase.forTesting(NativeDatabase(dbFile));
    final conversationId = await db
        .into(db.conversations)
        .insert(
          ConversationsCompanion.insert(
            title: 'Hermes history',
            kind: const Value(ConversationKind.hermesRelay),
          ),
        );
    final gatewayId = await db
        .into(db.hermesGatewayAccounts)
        .insert(
          HermesGatewayAccountsCompanion.insert(
            gatewayId: 'gateway-existing',
            localDeviceId: '11111111-1111-4111-8111-111111111111',
          ),
        );
    final channelId = await db
        .into(db.hermesChannelBindings)
        .insert(
          HermesChannelBindingsCompanion.insert(
            gatewayAccountId: gatewayId,
            conversationId: conversationId,
            channelId: 'channel-existing',
            displayName: 'Hermes',
          ),
        );
    final messageId = await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            conversationId: conversationId,
            content: 'Existing relay message',
            role: MessageRole.assistant,
            status: MessageStatus.sent,
          ),
        );
    await db
        .into(db.hermesMessageBindings)
        .insert(
          HermesMessageBindingsCompanion.insert(
            channelBindingId: channelId,
            localMessageId: messageId,
            author: HermesMessageAuthor.assistant,
            direction: HermesMessageDirection.inbound,
            relayMessageId: const Value('relay-existing'),
          ),
        );

    // Isolate the v44 change with the latest schema minus its timestamp column;
    // this fixture is not a frozen copy of the full historical v43 schema.
    await db.customStatement(
      'ALTER TABLE hermes_message_bindings DROP COLUMN relay_created_at_ms',
    );
    await db.customStatement('PRAGMA user_version = 43');
    await db.close();

    db = AppDatabase.forTesting(NativeDatabase(dbFile));

    final binding = await db.select(db.hermesMessageBindings).getSingle();
    expect(binding.relayMessageId, 'relay-existing');
    expect(binding.relayCreatedAtMs, null);
    final message = await (db.select(
      db.messages,
    )..where((table) => table.id.equals(messageId))).getSingle();
    expect(message.content, 'Existing relay message');

    final columns = await db
        .customSelect('PRAGMA table_info(hermes_message_bindings)')
        .get();
    final relayTimestamp = columns.singleWhere(
      (row) => row.read<String>('name') == 'relay_created_at_ms',
    );
    expect(relayTimestamp.read<int>('notnull'), 0);
    final version = await db.customSelect('PRAGMA user_version').getSingle();
    expect(version.read<int>('user_version'), AppDatabase.currentSchemaVersion);
    await db.close();
  });
}
