// SPDX-License-Identifier: MIT
import 'package:unboundchat/core/database/database.dart';
import 'package:drift/drift.dart' show Value;

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_transfer_queue.dart';

import '../../../helpers/test_database.dart';

void main() {
  test(
    'actual SQL queue and restart claim retain identity without policy metadata',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final repository = DriftHermesMessengerRepository(db);
      final conversation = await repository.bindChannel(
        gatewayId: 'gateway-1',
        localDeviceId: 'device-1',
        channelId: 'channel-1',
        displayName: 'Fixture',
      );
      final owner = HermesQueueTransferOwner(
        gatewayId: 'gateway-1',
        channelId: 'channel-1',
        deviceId: 'device-1',
        deviceGeneration: null,
        verifyCurrent: () {},
      );
      final queued = await withHermesOwnedQueue(
        owner,
        () => repository.queueText(
          conversationId: conversation.conversationId,
          text: 'Retained local fixture',
        ),
      );
      final message = await (db.select(
        db.messages,
      )..where((row) => row.id.equals(queued.localMessageId))).getSingle();
      expect(message.requestMetadata, isNull);
      final restarted = DriftHermesMessengerRepository(db);
      expect(
        (await restarted.claimEligibleOutboxAttempts('gateway-1')).attempts,
        isEmpty,
        reason:
            'A saved binding is unavailable until actual topology admission.',
      );
      await _admitTopology(restarted);
      final attempt = (await restarted.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      expect(attempt.requestMetadata, message.requestMetadata);
      await db
          .update(db.hermesOutboxItems)
          .write(
            const HermesOutboxItemsCompanion(
              state: Value(HermesOutboxState.needsReview),
            ),
          );
      final item = await db.select(db.hermesOutboxItems).getSingle();
      expect(item.state, HermesOutboxState.needsReview);
      final binding = await db.select(db.hermesMessageBindings).getSingle();
      expect(binding.clientMessageId, queued.clientMessageId);
      expect(
        (await db.select(db.messages).getSingle()).content,
        'Retained local fixture',
      );
      expect(
        (await restarted.claimEligibleOutboxAttempts('gateway-1')).attempts,
        isEmpty,
      );
    },
  );

  test(
    'a departed account or different gateway queue owner cannot write a message',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final repository = DriftHermesMessengerRepository(db);
      final conversation = await repository.bindChannel(
        gatewayId: 'gateway-1',
        localDeviceId: 'device-1',
        channelId: 'channel-1',
        displayName: 'Fixture',
      );
      for (final wrongGateway in [false, true]) {
        final owner = HermesQueueTransferOwner(
          gatewayId: wrongGateway ? 'gateway-2' : 'gateway-1',
          channelId: 'channel-1',
          deviceId: 'device-1',
          deviceGeneration: null,
          verifyCurrent: () {
            if (!wrongGateway) throw StateError('Original account departed');
          },
        );
        await expectLater(
          withHermesOwnedQueue(
            owner,
            () => repository.queueText(
              conversationId: conversation.conversationId,
              text: 'Never committed',
            ),
          ),
          throwsStateError,
        );
      }
      expect(await db.select(db.messages).get(), isEmpty);
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
    },
  );

  test('legacy local history receives no fabricated review binding', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final repository = DriftHermesMessengerRepository(db);
    final conversation = await repository.bindChannel(
      gatewayId: 'gateway-1',
      localDeviceId: 'device-1',
      channelId: 'channel-1',
      displayName: 'Fixture',
    );
    await repository.queueText(
      conversationId: conversation.conversationId,
      text: 'Old local draft',
    );
    expect((await db.select(db.messages).getSingle()).requestMetadata, isNull);
    expect(
      (await repository.claimEligibleOutboxAttempts('gateway-1')).attempts,
      isEmpty,
    );
    await _admitTopology(repository);
    expect(
      (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single.requestMetadata,
      isNull,
    );
  });
}

Future<void> _admitTopology(DriftHermesMessengerRepository repository) =>
    repository.applyTopologySnapshot(
      const HermesTopologySnapshot(
        localDeviceId: 'device-1',
        gateways: [
          HermesTopologyGateway(
            gatewayId: 'gateway-1',
            channels: [
              HermesTopologyChannel(
                channelId: 'channel-1',
                displayName: 'Fixture',
                archived: false,
              ),
            ],
          ),
        ],
      ),
    );
