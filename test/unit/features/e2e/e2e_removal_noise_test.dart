// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/services/e2e/e2e_binding_removal.dart';
import 'package:unboundchat/services/e2e/e2e_binding_removal_provider.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/hermes/hermes_relay_session.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'remove then stale and removed provider routes emit zero ERROR events',
    () async {
      SharedPreferences.setMockInitialValues({});
      const identity = LocalDataIdentity.guest();
      final pairedRoutes = <String, dynamic>{
        'gw-one': {
          'mode': 'e2e_v1',
          'url': 'wss://mailbox.example/e2e/v1',
          'routing': 'hosted',
        },
      };
      FlutterSecureStorage.setMockInitialValues({
        'unboundchat.guest.e2e_gateways_v1': jsonEncode(pairedRoutes),
        for (final kind in ['state', 'authority'])
          'unboundchat.guest.e2e_v1.gw-one.$kind': jsonEncode({'v': 1}),
      });
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final repository = DriftHermesMessengerRepository(db);
      final store = HermesE2eGatewayStore(
        identity: identity,
        requireCurrent: () {},
      );
      SecureProtocolStore protocolStore(String binding) => SecureProtocolStore(
        identity: identity,
        binding: binding,
        requireCurrent: () {},
      );
      var publishedRoutes = <String, dynamic>{};
      late ProviderContainer container;
      final session = _PushSession();
      final removal = E2eBindingRemoval(
        store: store,
        protocolStoreFor: protocolStore,
        requireCurrent: () {},
        stopBinding: (binding) =>
            container.read(hermesE2eRuntimeOwnerProvider).stopBinding(binding),
        deleteHostedMailbox: (_) async {
          session.deleted = true;
          return true;
        },
        clearPushTarget: (_) async =>
            fail('relay deletion already clears push'),
        publishRemoval: () async {
          // Reproduce the queued snapshot delivered while removal was settling.
          publishedRoutes = pairedRoutes;
          container.invalidate(hermesE2eGatewaysProvider);
          await container.read(hermesE2eRuntimeProvider.future);
          publishedRoutes = await store.gateways();
          container.invalidate(hermesE2eGatewaysProvider);
          await container.read(hermesE2eRuntimeProvider.future);
        },
      );
      container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          hermesE2eRepositoryProvider.overrideWithValue(repository),
          hermesE2eGatewayStoreProvider.overrideWithValue(store),
          hermesE2eGatewaysProvider.overrideWith((_) async => publishedRoutes),
          e2eBindingRemovalProvider.overrideWithValue(removal),
          hermesPushTokenSourceProvider.overrideWithValue(_Source()),
          hermesAndroidFcmBridgeProvider.overrideWithValue(null),
        ],
      );
      final subscription = container.listen(
        hermesE2eRuntimeProvider,
        (_, _) {},
      );
      final runtime = await container.read(hermesE2eRuntimeProvider.future);
      final push = container.read(e2ePushRegistrationProvider)!;
      addTearDown(() async {
        subscription.close();
        container.dispose();
        await runtime.close();
        await push.close();
        await repository.settleIconAssignments();
        await db.close();
      });
      var connections = 0;
      await push.authenticated('gw-one', () async {
        connections++;
        await protocolStore('gw-one').readSnapshot();
        return session;
      });
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      expect(
        await removal.removeHostedBinding('gw-one'),
        AgentRemovalOutcome.removedEverywhere,
      );
      await push.settled;
      expect(runtime.ownsGateway('gw-one'), isFalse);
      expect(await store.gateways(), isEmpty);
      expect(logs.join(), contains('api.agent_removal.ok'));
      expect(logs.where((line) => line.contains('ERROR')), isEmpty);
      expect(
        connections,
        1,
        reason: 'removed bindings must not reconnect to clear',
      );
      expect(
        session.clears,
        0,
        reason: 'relay deletion already cleared its target',
      );
      expect(session.closed, isTrue);
    },
  );
}

class _Source implements HermesPushTokenSource {
  @override
  Stream<HermesPushToken?> get tokenChanges => const Stream.empty();
  @override
  Future<HermesPushToken?> currentToken() async =>
      const HermesPushToken(HermesPushProvider.fcm, 'cPRIVATE_FID_CANARY_12');
}

class _PushSession implements HermesMailboxSession {
  bool deleted = false, closed = false;
  int clears = 0;
  @override
  void send(Map<String, dynamic> frame) {
    if (frame['body']['target'] == null) clears++;
  }

  @override
  Future<Map<String, dynamic>> next() async => deleted
      ? {'type': 'error', 'code': 'mailbox_deleted'}
      : {'type': 'push_target_ok'};
  @override
  Future<void> close() async => closed = true;
  @override
  Future<void> publish(List<int> envelope) async =>
      throw StateError('not_chat');
  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) async => throw StateError('not_chat');
}
