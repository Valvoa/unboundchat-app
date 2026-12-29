// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';

void main() {
  test('v47 Hermes data survives while the prompt sidecar is added', () async {
    final tempDir = await Directory.systemTemp.createTemp('v47_upgrade_test');
    addTearDown(() => tempDir.delete(recursive: true));
    final file = File('${tempDir.path}/upgrade.sqlite');

    var db = AppDatabase.forTesting(NativeDatabase(file));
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
            content: 'existing message',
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
    await db.customStatement('DROP TABLE hermes_message_media');
    await db.customStatement('DROP TABLE hermes_media_assets');
    await db.customStatement('DROP TABLE hermes_message_prompt_states');
    await db.customStatement('PRAGMA user_version = 47');
    await db.close();

    db = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(() => db.close());
    expect(
      (await db.select(db.messages).getSingle()).content,
      'existing message',
    );
    final binding = await db.select(db.hermesMessageBindings).getSingle();
    expect((binding.eventId, binding.sequence), ('event-existing', 4));
    expect(await db.select(db.hermesMessagePromptStates).get(), isEmpty);
    expect(
      (await db.customSelect('PRAGMA user_version').getSingle()).read<int>(
        'user_version',
      ),
      AppDatabase.currentSchemaVersion,
    );
  });
}
