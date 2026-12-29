// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';

void main() {
  test(
    'v48 Hermes bindings gain unknown parent metadata without data loss',
    () async {
      final tempDir = await Directory.systemTemp.createTemp('v48_upgrade_test');
      addTearDown(() => tempDir.delete(recursive: true));
      final file = File('${tempDir.path}/upgrade.sqlite');

      var db = AppDatabase.forTesting(NativeDatabase(file));
      final conversationId = await db
          .into(db.conversations)
          .insert(
            ConversationsCompanion.insert(
              title: 'Existing child transcript',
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
      await db
          .into(db.hermesChannelBindings)
          .insert(
            HermesChannelBindingsCompanion.insert(
              gatewayAccountId: gatewayId,
              conversationId: conversationId,
              channelId: 'channel-existing',
              displayName: 'Existing child',
            ),
          );
      // v48 predates the v71 unread triggers. Remove them before their media
      // dependencies so SQLite can validate the legacy schema during ALTER.
      final unreadTriggers = await db
          .customSelect(
            "SELECT name FROM sqlite_master WHERE type='trigger' "
            "AND name LIKE 'hermes_unread_%'",
          )
          .get();
      for (final trigger in unreadTriggers) {
        await db.customStatement(
          'DROP TRIGGER ${trigger.read<String>('name')}',
        );
      }
      await db.customStatement('DROP TABLE hermes_message_media');
      await db.customStatement('DROP TABLE hermes_media_assets');
      await db.customStatement('DROP TABLE hermes_message_tombstones');
      await db.customStatement(
        'ALTER TABLE hermes_channel_bindings DROP COLUMN remote_parent_channel_id',
      );
      await db.customStatement(
        'ALTER TABLE hermes_channel_bindings DROP COLUMN remote_parent_known',
      );
      await db.customStatement('PRAGMA user_version = 48');
      await db.close();

      db = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(() => db.close());
      final binding = await db.select(db.hermesChannelBindings).getSingle();
      expect(binding.channelId, 'channel-existing');
      expect(binding.remoteParentKnown, isFalse);
      expect(binding.remoteParentChannelId, isNull);
      final upgradedUnreadTriggers = await db
          .customSelect(
            "SELECT name FROM sqlite_master WHERE type='trigger' "
            "AND name LIKE 'hermes_unread_%'",
          )
          .get();
      expect(unreadTriggers, isNotEmpty);
      expect(
        upgradedUnreadTriggers.map((row) => row.read<String>('name')),
        unorderedEquals(unreadTriggers.map((row) => row.read<String>('name'))),
        reason: 'The real upgrade must restore every v71 unread trigger.',
      );
      expect(
        (await db.select(db.conversations).getSingle()).title,
        'Existing child transcript',
      );
      expect(
        (await db.customSelect('PRAGMA user_version').getSingle()).read<int>(
          'user_version',
        ),
        AppDatabase.currentSchemaVersion,
      );
    },
  );
}
