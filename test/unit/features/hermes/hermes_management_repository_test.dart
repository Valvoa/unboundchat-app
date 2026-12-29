// SPDX-License-Identifier: MIT
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/hermes_management_controller.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';

import '../../../helpers/test_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  test(
    'one shared repository keeps recovery state in management cache',
    () async {
      final db = createTestDatabase();
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      addTearDown(() async {
        container.dispose();
        await db.close();
      });

      final messenger = container.read(hermesMessengerRepositoryProvider);
      final recovery = container.read(hermesRecoveryRepositoryProvider);
      final cache = container.read(hermesManagementCacheRepositoryProvider);
      expect(identical(messenger, recovery), isTrue);
      expect(identical(messenger, cache), isTrue);

      await messenger.applyTopologySnapshot(_topology());
      final adopted = await recovery.adoptRecipient(
        const HermesRecipientAdoption(
          gatewayId: 'gateway-one',
          registeredRecipientId: '11111111-1111-4111-8111-111111111111',
          registeredDeviceGeneration: '22222222-2222-4222-8222-222222222222',
          protocol: HermesRecipientProtocol.version2,
          expectedStoredEpoch: HermesStoredRecipientEpoch(
            recipientId: '11111111-1111-4111-8111-111111111111',
            deviceGeneration: null,
          ),
        ),
      );
      await recovery.blockRecovery(
        adopted.fence,
        state: HermesRecoveryState.cursorAhead,
      );

      final cached = await cache.watchManagementTopology().first;
      expect(cached.gateways.single.recoveryBlocked, isTrue);
      expect(
        cached.gateways.single.channels.single.localConversationId,
        isNotNull,
      );
    },
  );

  test(
    'cold cache never invents server dates connection or home state',
    () async {
      final db = createTestDatabase();
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          hermesManagementAccessProvider.overrideWithValue(
            HermesManagementAccess.offline,
          ),
          hermesManagementRemoteRepositoryProvider.overrideWithValue(null),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await db.close();
      });
      await container
          .read(hermesMessengerRepositoryProvider)
          .applyTopologySnapshot(_topology());
      final subscription = container.listen(
        hermesManagementControllerProvider,
        (previous, next) {},
        fireImmediately: true,
      );
      addTearDown(subscription.close);
      await container.read(hermesCachedManagementTopologyProvider.future);
      await Future<void>.delayed(Duration.zero);

      final state = container.read(hermesManagementControllerProvider);
      final gateway = state.gateways.single;
      final channel = gateway.channels.single;
      expect(state.freshness, HermesTopologyFreshness.coldLocal);
      expect(gateway.connected, isNull);
      expect(gateway.serverCreatedAt, isNull);
      expect(channel.serverCreatedAt, isNull);
      expect(channel.home, isNull);
      expect(channel.archived, isFalse);
    },
  );

  test(
    'the cached topology hides only bare agents the relay dropped',
    () async {
      final db = createTestDatabase();
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      addTearDown(() async {
        container.dispose();
        await db.close();
      });
      final messenger = container.read(hermesMessengerRepositoryProvider);
      final recovery = container.read(hermesRecoveryRepositoryProvider);
      final cache = container.read(hermesManagementCacheRepositoryProvider);

      await messenger.applyTopologySnapshot(
        const HermesTopologySnapshot(
          localDeviceId: _localDeviceId,
          gateways: [
            HermesTopologyGateway(gatewayId: 'dropped-bare', channels: []),
            HermesTopologyGateway(
              gatewayId: 'dropped-recovering',
              channels: [],
            ),
            HermesTopologyGateway(
              gatewayId: 'dropped-bound',
              channels: [
                HermesTopologyChannel(
                  channelId: 'channel-bound',
                  displayName: 'Saved history',
                  archived: false,
                ),
              ],
            ),
            HermesTopologyGateway(gatewayId: 'live-bare', channels: []),
          ],
        ),
      );
      final adopted = await recovery.adoptRecipient(
        const HermesRecipientAdoption(
          gatewayId: 'dropped-recovering',
          registeredRecipientId: '11111111-1111-4111-8111-111111111111',
          registeredDeviceGeneration: '22222222-2222-4222-8222-222222222222',
          protocol: HermesRecipientProtocol.version2,
          expectedStoredEpoch: HermesStoredRecipientEpoch(
            recipientId: '11111111-1111-4111-8111-111111111111',
            deviceGeneration: null,
          ),
        ),
      );
      await recovery.blockRecovery(
        adopted.fence,
        state: HermesRecoveryState.cursorAhead,
      );

      // The relay now lists only one agent: the other three go unavailable.
      await messenger.applyTopologySnapshot(
        const HermesTopologySnapshot(
          localDeviceId: _localDeviceId,
          gateways: [
            HermesTopologyGateway(gatewayId: 'live-bare', channels: []),
          ],
        ),
      );

      final cached = await cache.watchManagementTopology().first;
      final gatewayIds = cached.gateways
          .map((gateway) => gateway.gatewayId)
          .toList();

      expect(gatewayIds, isNot(contains('dropped-bare')));
      expect(gatewayIds, contains('dropped-bound'));
      expect(gatewayIds, contains('dropped-recovering'));
      expect(gatewayIds, contains('live-bare'));
    },
  );
}

const _localDeviceId = '11111111-1111-4111-8111-111111111111';

HermesTopologySnapshot _topology() => const HermesTopologySnapshot(
  localDeviceId: '11111111-1111-4111-8111-111111111111',
  gateways: [
    HermesTopologyGateway(
      gatewayId: 'gateway-one',
      channels: [
        HermesTopologyChannel(
          channelId: 'channel-one',
          displayName: 'General',
          archived: false,
        ),
      ],
    ),
  ],
);
