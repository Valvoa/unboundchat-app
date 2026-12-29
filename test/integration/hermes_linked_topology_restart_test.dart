// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_management_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';

void main() {
  test(
    'linked parent identity and child transcript survive base refresh and restart',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'hermes_linked_restart_',
      );
      addTearDown(() => tempDir.delete(recursive: true));
      final file = File('${tempDir.path}/hermes.sqlite');

      var db = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(() => db.close());
      var repository = DriftHermesMessengerRepository(db);
      await repository.applyTopologySnapshot(_qualifiedSnapshot());
      var topology = await repository.watchManagementTopology().first;
      var child = _channel(topology, 'child');
      final parent = _channel(topology, 'root');
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: child.localConversationId!,
              content: 'durable child transcript',
              role: MessageRole.assistant,
              status: MessageStatus.sent,
            ),
          );
      expect(child.parent.localConversationId, parent.localConversationId);

      await repository.applyTopologySnapshot(
        const HermesTopologySnapshot(
          localDeviceId: 'device-1',
          gateways: [
            HermesTopologyGateway(
              gatewayId: 'gateway-1',
              channels: [
                HermesTopologyChannel(
                  channelId: 'child',
                  displayName: 'Child after base refresh',
                  archived: false,
                ),
              ],
            ),
          ],
        ),
      );
      await db.close();

      db = AppDatabase.forTesting(NativeDatabase(file));
      repository = DriftHermesMessengerRepository(db);
      topology = await repository.watchManagementTopology().first;
      child = _channel(topology, 'child');
      expect(child.parent.kind, HermesCachedManagementParentKind.child);
      expect(child.parent.remoteChannelId, 'root');
      expect(child.parent.localConversationId, parent.localConversationId);
      expect(
        (await (db.select(db.messages)..where(
                  (message) =>
                      message.conversationId.equals(child.localConversationId!),
                ))
                .getSingle())
            .content,
        'durable child transcript',
      );
    },
  );
}

HermesTopologySnapshot _qualifiedSnapshot() => const HermesTopologySnapshot(
  localDeviceId: 'device-1',
  gateways: [
    HermesTopologyGateway(
      gatewayId: 'gateway-1',
      channels: [
        HermesTopologyChannel(
          channelId: 'child',
          displayName: 'Child',
          archived: false,
          parent: HermesTopologyParent.child('root'),
        ),
        HermesTopologyChannel(
          channelId: 'root',
          displayName: 'Root',
          archived: false,
          parent: HermesTopologyParent.root(),
        ),
      ],
    ),
  ],
);

HermesCachedManagementChannel _channel(
  HermesCachedManagementTopology topology,
  String channelId,
) => topology.gateways.single.channels.singleWhere(
  (channel) => channel.channelId == channelId,
);
