// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'profile emissions survive an unavailable database and log snapshot failure',
    () async {
      FlutterSecureStorage.setMockInitialValues({
        'unboundchat.guest.e2e_gateways_v1': jsonEncode({
          'gw-vector': {
            'mode': 'e2e_v1',
            'url': 'wss://mailbox.example/e2e/v1',
            'routing': 'hosted',
            'agentProfile': AgentProfile.hermesDefaults.toJson(),
          },
        }),
      });
      final store = HermesE2eGatewayStore(
        identity: const LocalDataIdentity.guest(),
        requireCurrent: () {},
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          hermesE2eGatewayStoreProvider.overrideWithValue(store),
          databaseProvider.overrideWith(
            (ref) => throw StateError('unavailable'),
          ),
        ],
      );
      addTearDown(container.dispose);
      final subscription = container.listen(agentProfilesProvider, (_, _) {});
      addTearDown(subscription.close);

      final first = await container.read(agentProfilesProvider.future);
      expect(first['gw-vector']!.engine, AgentEngineKind.hermes);
      const next = AgentProfile(
        engine: AgentEngineKind.openclaw,
        state: AgentProfileState.ready,
        capabilities: AgentCapabilities.openclaw,
      );
      await store.saveAgentProfile('gw-vector', next);
      await pumpEventQueue();
      expect(
        container.read(agentProfileProvider('gw-vector')).engine,
        AgentEngineKind.openclaw,
      );
      final failures = logs
          .where((line) => line.contains('reason=snapshot_store_failed'))
          .toList();
      expect(failures, hasLength(2));
      for (final line in failures) {
        expect(line, contains('event=api.agent_profile.failed'));
        expect(line, contains('errorRuntimeType='));
        expect(line, contains('errorCode=agent_engine_snapshot_store_failed'));
      }
    },
  );
}
