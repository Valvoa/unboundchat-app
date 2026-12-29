// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';

/// File-backed regression test for the Hermes sidecar migrations.
void main() {
  late Directory tempDir;
  late File dbFile;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('v46_upgrade_test');
    dbFile = File('${tempDir.path}/upgrade.sqlite');
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  test('v46 Hermes history stays literal and gains empty sidecars', () async {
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
            content: '{"textFormat":"markdown","replyToMessageId":"not-wire"}',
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
            eventId: const Value('event-existing'),
            sequence: const Value(4),
          ),
        );

    // The fixture is the current shape minus the tables added after v46.
    await db.customStatement('DROP TABLE hermes_message_media');
    await db.customStatement('DROP TABLE hermes_media_assets');
    await db.customStatement('DROP TABLE hermes_message_rich_states');
    await db.customStatement('DROP TABLE hermes_message_tombstones');
    await db.customStatement('PRAGMA user_version = 46');
    await db.close();

    db = AppDatabase.forTesting(NativeDatabase(dbFile));
    final message = await db.select(db.messages).getSingle();
    expect(
      message.content,
      '{"textFormat":"markdown","replyToMessageId":"not-wire"}',
    );
    final binding = await db.select(db.hermesMessageBindings).getSingle();
    expect((binding.eventId, binding.sequence), ('event-existing', 4));
    expect(await db.select(db.hermesMessageRichStates).get(), isEmpty);
    expect(await db.select(db.hermesMessagePromptStates).get(), isEmpty);
    expect(
      (await db.customSelect('PRAGMA user_version').getSingle()).read<int>(
        'user_version',
      ),
      AppDatabase.currentSchemaVersion,
    );
    await db.close();
  });
}
