// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SecureProtocolStore store;
  late List<String> states;
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    store = SecureProtocolStore(
      identity: const LocalDataIdentity.guest(),
      binding: 'gw-lifecycle',
      requireCurrent: () {},
    );
    states = [];
    AppLogger.instance.installBreadcrumbSink((event, {category, type, data}) {
      if (data?['operation'] == 'trusted_add') {
        states.add(data!['state'] as String);
      }
    });
  });
  tearDown(AppLogger.instance.clearBreadcrumbSink);

  Future<void> save(int expiry) => store.transaction((s) async {
    final qr = {
      'secret': 'private-bearer',
      'pair_id': 'ab' * 16,
      'expires': expiry,
    };
    s['deviceAdd'] = {
      'actionId': 'cd' * 16,
      'qr': qr,
      'invitation': {
        'body': {'qr': qr},
      },
    };
    s['offeredPairs'] = [
      {'id': 'ab' * 16},
    ];
  });

  test(
    'trusted add failure logs its stage, error type, code and gateway ref',
    () {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      trustedAddEvent(
        'startup_cleanup_unknown',
        error: const FormatException('PRIVATE-CONTENT'),
        binding: 'gw-byoc-1234567890abcdef1234567890abcdef',
      );
      expect(
        logs.single,
        allOf(
          contains('api.hermes_connect.degraded'),
          contains('stage=trusted_add'),
          contains('errorRuntimeType=FormatException'),
          contains('errorCode=remote_operation_outcome_unknown_unclassified'),
          contains('gateway='),
        ),
      );
      expect(logs.single, isNot(contains('PRIVATE-CONTENT')));
      expect(logs.single, isNot(contains('1234567890abcdef')));
    },
  );

  test(
    'cancel receipts never become key plans, including delayed receipts',
    () {
      final id = 'ab' * 16;
      final receipt = {'plan_id': id, 'clientActionId': id};
      expect(
        isTrustedAddCancellationHandle({
          'deviceAdd': {'actionId': id, 'state': 'cancel_pending'},
        }, receipt),
        isTrue,
      );
      expect(
        isTrustedAddCancellationHandle({
          'offeredPairs': [
            {'actionId': id, 'state': 'cancelled'},
          ],
        }, receipt),
        isTrue,
      );
      expect(isTrustedAddCancellationHandle({}, receipt), isFalse);
      expect(
        isTrustedAddCancellationHandle(
          {
            'offeredPairs': [
              {'actionId': id},
            ],
          },
          {'plan_id': id, 'clientActionId': 'cd' * 16},
        ),
        isFalse,
      );
    },
  );

  test('next startup erases both saved copies even before expiry', () async {
    await save(DateTime.now().millisecondsSinceEpoch + 600000);
    // A new handle models a process that died directly after secure save.
    final restarted = SecureProtocolStore(
      identity: const LocalDataIdentity.guest(),
      binding: store.binding,
      requireCurrent: () {},
    );
    await sweepTrustedAddSecrets(restarted, startup: true);
    final state = await restarted.readSnapshot();
    expect(jsonEncode(state), isNot(contains('private-bearer')));
    expect(state['deviceAdd']['state'], 'cancel_pending');
    expect(states, contains('cancel_pending'));
  });

  test(
    'gateway startup sweeps the saved secret before publishing routes',
    () async {
      await save(DateTime.now().millisecondsSinceEpoch + 600000);
      await store.transaction((s) async {
        s['mode'] = 'e2e_v1';
        s['list'] = {
          'body': {'binding': store.binding},
        };
      });
      await HermesE2eGatewayStore(
        identity: const LocalDataIdentity.guest(),
        requireCurrent: () {},
      ).paired(store, url: 'wss://mailbox.example/e2e/v1', routing: 'embedded');
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final routes = await container.read(hermesE2eGatewaysProvider.future);
      expect(routes, contains(store.binding));
      expect(
        jsonEncode(await store.readSnapshot()),
        isNot(contains('private-bearer')),
      );
      expect(states, contains('cancel_pending'));
    },
  );

  test(
    'startup cleanup failure is logged and routes remain unavailable',
    () async {
      await save(DateTime.now().millisecondsSinceEpoch + 600000);
      await store.transaction((s) async {
        s['mode'] = 'e2e_v1';
        s['list'] = {
          'body': {'binding': store.binding},
        };
      });
      await HermesE2eGatewayStore(
        identity: const LocalDataIdentity.guest(),
        requireCurrent: () {},
      ).paired(store, url: 'wss://mailbox.example/e2e/v1', routing: 'embedded');
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final routes = container.listen(hermesE2eGatewaysProvider, (_, _) {});
      addTearDown(routes.close);
      final pins = container.read(hermesE2eGatewayStoreProvider);
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.switching);
      await expectLater(
        pins.gateways(),
        throwsA(isA<HermesRuntimeNotReadyException>()),
      );
      await expectLater(
        container.read(hermesE2eGatewaysProvider.future),
        throwsA(isA<HermesRuntimeNotReadyException>()),
      );
      expect(container.read(hermesE2eGatewaysProvider).hasError, isTrue);
      expect(container.read(hermesE2eGatewaysProvider).isLoading, isFalse);
      expect(states, contains('startup_cleanup_unknown'));
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.ready);
      expect(
        await container.read(hermesE2eGatewaysProvider.future),
        contains(store.binding),
      );
    },
  );

  test('sweep erases expired legacy bearer without a display', () async {
    final expires = DateTime.now().millisecondsSinceEpoch + 30;
    await save(expires);
    await sweepTrustedAddSecrets(store, now: expires);
    final state = await store.readSnapshot();
    expect(jsonEncode(state), isNot(contains('private-bearer')));
    expect(state['deviceAdd'], isNull);
    expect(state['offeredPairs'][0]['state'], 'expired');
    expect(states, contains('expired'));
  });

  test(
    'confirmed commit clears the bearer and keeps a permanent receipt',
    () async {
      await save(DateTime.now().millisecondsSinceEpoch + 600000);
      await sweepTrustedAddSecrets(store, committed: true);
      final state = await store.readSnapshot();
      expect(jsonEncode(state), isNot(contains('private-bearer')));
      expect(state['deviceAdd'], isNull);
      expect(state['offeredPairs'][0]['state'], 'paired');
      expect(states, contains('paired'));
    },
  );
}
