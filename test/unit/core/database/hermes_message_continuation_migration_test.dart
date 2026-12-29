// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';

void main() {
  test(
    'v73 Hermes replies survive upgrade with unknown continuation',
    () async {
      final root = await Directory('build').createTemp('hermes-continuation-');
      addTearDown(() => root.delete(recursive: true));
      final file = File('${root.path}/v73.sqlite');
      final before = AppDatabase.forTesting(NativeDatabase(file));
      try {
        final repository = DriftHermesMessengerRepository(before);
        await repository.bindChannel(
          gatewayId: 'gateway',
          localDeviceId: 'device',
          channelId: 'channel',
          displayName: 'Agent chat',
        );
        await repository.applyRemoteEventBatch(
          gatewayId: 'gateway',
          nextCursor: 1,
          events: [
            HermesRemoteEvent(
              kind: HermesRemoteEventKind.message,
              channelId: 'channel',
              eventId: 'first-event',
              relayMessageId: 'independent:2',
              sequence: 1,
              direction: HermesMessageDirection.inbound,
              text: 'Saved answer',
              createdAt: DateTime.utc(2026, 11),
            ),
          ],
        );
        await repository.settleIconAssignments();
        if (await before.columnExists(
          'hermes_message_bindings',
          'desktop_notification_sequence',
        )) {
          await before.customStatement(
            'DROP INDEX idx_hermes_desktop_notification_sequence',
          );
          await before.customStatement(
            'ALTER TABLE hermes_message_bindings '
            'DROP COLUMN desktop_notification_sequence',
          );
        }
        await before.customStatement('PRAGMA user_version = 73');
      } finally {
        await before.close();
      }

      final after = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(after.close);
      final row = await after.customSelect('''
      SELECT b.relay_message_id, b.sequence, b.desktop_notification_sequence,
        m.content
      FROM hermes_message_bindings b
      JOIN messages m ON m.id = b.local_message_id
    ''').getSingle();
      expect(row.data, {
        'relay_message_id': 'independent:2',
        'sequence': 1,
        'desktop_notification_sequence': null,
        'content': 'Saved answer',
      });
      final version = await after
          .customSelect('PRAGMA user_version')
          .getSingle();
      expect(version.read<int>('user_version'), 74);
    },
  );
}
