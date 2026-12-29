// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/departed_account_erasure.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/hermes_management_visibility.dart';
import 'package:unboundchat/services/e2e/device_key_store.dart';
import 'package:unboundchat/services/e2e/e2e_binding_removal.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_read_cache.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final teardown in [false, true]) {
    test('remove here only then cold start keeps visibility fenced; '
        'account teardown=$teardown', () async {
      final identity = LocalDataIdentity.authenticated('cold-start-removal');
      final prefix = 'unboundchat.${identity.namespace}';
      FlutterSecureStorage.setMockInitialValues({
        '$prefix.e2e_gateways_v1': jsonEncode({
          'gw-removed': {
            'mode': 'e2e_v1',
            'url': 'wss://mailbox.example/e2e/v1',
            'routing': 'hosted',
          },
        }),
        '$prefix.e2e_v1.gw-removed.state': jsonEncode({
          'v': 1,
          'mode': 'e2e_v1',
          'private': 'private-state-canary',
        }),
      });
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      HermesE2eGatewayStore open() =>
          HermesE2eGatewayStore(identity: identity, requireCurrent: () {});
      final pins = open();
      const candidates = ['gw-removed', 'gw-simple'];
      final removal = E2eBindingRemoval(
        store: pins,
        requireCurrent: () {},
        protocolStoreFor: (binding) => SecureProtocolStore(
          identity: identity,
          binding: binding,
          requireCurrent: () {},
        ),
        stopBinding: (_) async {},
        clearPushTarget: (_) async {},
        deleteHostedMailbox: (_) async => false,
        publishRemoval: () async {},
      );
      expect(
        await removal.removeHostedBinding('gw-removed'),
        AgentRemovalOutcome.removedHereOnly,
      );
      expect(await hermesManagementVisibleGatewayIds(pins, candidates), {
        'gw-simple',
      });

      if (teardown) {
        // This is the production explicit sign-out erasure, while saved SQL
        // gateway/channel rows remain available on return to the account.
        await DeviceKeyStore.eraseDepartedAccount(
          DepartedAccountErasure.explicitSignOut(identity),
        );
        expect(
          (await const FlutterSecureStorage().readAll()).values,
          everyElement(jsonEncode({'v': 1, 'retired': true})),
        );
      }
      final removalLogs = logs.join();
      // A fresh handle alone is not a cold start: discard shared read caches
      // and diagnostics too, retaining only the plugin's persisted backend.
      SecureStorageReadCache.clearAll();
      logs.clear();
      final restarted = open();
      expect(await restarted.gateways(), isEmpty);
      expect(await hermesManagementVisibleGatewayIds(restarted, candidates), {
        'gw-simple',
      });
      await expectLater(
        restarted.requireLegacy('gw-removed'),
        throwsA(isA<HermesLegacyRouteBlocked>()),
      );
      await restarted.requireLegacy('gw-simple');
      expect(logs.join(), contains('bindingState=retired_or_blocked'));
      expect(logs.join(), contains('reason=downgrade_refused'));
      expect(logs.join(), contains('bindingState=legacy_allowed'));
      expect(logs.join(), isNot(contains('private-state-canary')));
      if (teardown) {
        expect(removalLogs, contains('stage=identity_wipe retainedCount=3'));
      }
    });
  }

  test('key erasure retains only secret-free retirement markers', () async {
    final identity = LocalDataIdentity.authenticated('retirement-privacy');
    final prefix = 'unboundchat.${identity.namespace}.e2e_v1';
    FlutterSecureStorage.setMockInitialValues({
      '$prefix.gw-active.state': jsonEncode({'v': 1, 'private': 'canary'}),
      '$prefix.gw-active.authority': jsonEncode({'v': 1, 'seed': 'canary'}),
      '$prefix.gw-corrupt.state': jsonEncode({
        'v': 1,
        'retired': true,
        'private': 'canary',
      }),
      '$prefix.gw-unreadable.state': '{',
      'unrelated-account-key': 'untouched',
    });
    final protocol = SecureProtocolStore(
      identity: identity,
      binding: 'gw-retired',
      requireCurrent: () {},
    );
    await protocol.retire();
    // Repeated erasures must preserve the same fence without preserving any
    // private content, even in malformed records that cannot be opened.
    for (var i = 0; i < 2; i++) {
      await DeviceKeyStore.eraseDepartedAccount(
        DepartedAccountErasure.explicitSignOut(identity),
      );
      expect(await const FlutterSecureStorage().readAll(), {
        '$prefix.gw-retired.state': jsonEncode({'v': 1, 'retired': true}),
        'unrelated-account-key': 'untouched',
      });
    }
  });
}
