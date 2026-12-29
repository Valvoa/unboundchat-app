// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_list_provider.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/e2e/application/manual_pairing_controller.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/data/manual_pairing_provider.dart';
import 'package:unboundchat/features/hermes/agent_display_name_provider.dart';
import 'package:unboundchat/features/e2e/data/hermes_migration_store.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_management_controller.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/byoc/boot_admission.dart';
import 'package:unboundchat/services/byoc/boot_admission_providers.dart';
import 'package:unboundchat/services/byoc/boot_pairing_coordinator.dart';
import 'package:unboundchat/services/e2e/manual_pairing_clock.dart';
import 'package:unboundchat/services/e2e/device_key_store.dart';
import 'package:unboundchat/features/e2e/data/e2e_relay_clock_provider.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/test_database.dart';
import '../../services/byoc/provider_fixtures.dart';

void main() {
  final verifiedProfiles = <String, AgentProfile>{};
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    verifiedProfiles.clear();
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
  });

  ProviderContainer containerFor(
    FixtureAdapter adapter, {
    BootAdmission? admission,
    AppDatabase? db,
    DriftHermesMessengerRepository? repository,
    ManualPairingClock Function()? clockFactory,
  }) {
    final container = ProviderContainer(
      overrides: [
        if (admission != null)
          bootAdmissionProvider.overrideWithValue(admission),
        if (clockFactory != null)
          manualPairingClockFactoryProvider.overrideWithValue(clockFactory),
        if (db != null) databaseProvider.overrideWithValue(db),
        if (repository != null) ...[
          hermesManagementCacheRepositoryProvider.overrideWithValue(repository),
          hermesManagementAccessProvider.overrideWithValue(
            HermesManagementAccess.signedOut,
          ),
          hermesManagementRemoteRepositoryProvider.overrideWithValue(null),
          modelsProvider.overrideWithValue([]),
          // The picker lists an agent only once its verified profile is known.
          cachedAgentProfilesProvider.overrideWith(
            (_) => Map.of(verifiedProfiles),
          ),
          agentDisplayNamesProvider.overrideWithValue({}),
          hermesDiscoveredGatewaysProvider.overrideWith((_) => []),
        ],
        guestAdmissionEnabledProvider.overrideWithValue(true),
        hermesRelayBaseUriProvider.overrideWithValue(
          Uri.parse('https://mailbox.example'),
        ),
        bootMailboxFactoryProvider.overrideWithValue(
          (token, admission) =>
              ByocBootMailbox(token, admission: admission, adapter: adapter),
        ),
      ],
    );
    container
        .read(localDataPartitionAccessProvider.notifier)
        .setAccess(LocalDataPartitionAccess.ready);
    addTearDown(container.dispose);
    return container;
  }

  for (final jump in [const Duration(hours: -1), const Duration(hours: 1)]) {
    test('live manual pairing survives wall-clock jump $jump', () async {
      var wall = DateTime.utc(2026, 11, 3);
      final issued = wall;
      final server = Completer<void>();
      final releaseServer = Completer<void>();
      final container = containerFor(
        clockFactory: () => ManualPairingClock(
          wallNow: () => wall.millisecondsSinceEpoch,
          elapsed: () => Duration.zero,
        ),
        FixtureAdapter((r) async {
          final request = protocolMap(jsonDecode(r.data as String));
          final operation = request['operation'];
          if (operation == 'grant') {
            return reply({
              'type': 'boot_grant',
              'grant': '31' * 32,
              'candidate_token': '32' * 32,
            });
          }
          if (operation == 'reserve') {
            wall = wall.add(jump);
            return reply({'type': 'reserved'});
          }
          if (operation == 'server') {
            server.complete();
            await releaseServer.future;
          }
          return reply({});
        }),
      );
      final controller = container.read(manualPairingControllerProvider(null));
      final running = controller.start();
      await Future.any([server.future, running]);
      try {
        expect(controller.state, isA<ManualPairingWaitingForServer>());
        expect(server.isCompleted, isTrue);
        expect(
          (controller.state as ManualPairingWaitingForServer).expiresAt.toUtc(),
          issued.add(const Duration(minutes: 10)),
        );
        expect(
          (controller.state as ManualPairingWaitingForServer).now!().toUtc(),
          issued,
        );
      } finally {
        await controller.cancel();
        releaseServer.complete();
        await running;
      }
    });
  }

  for (final jump in [const Duration(hours: -1), const Duration(hours: 1)]) {
    test(
      'manual expiry follows elapsed time despite wall jump $jump',
      () async {
        var wall = DateTime.utc(2026, 11, 3);
        final issued = wall;
        var elapsed = Duration.zero;
        final polled = Completer<void>();
        final response = Completer<Map<String, dynamic>>();
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final container = containerFor(
          clockFactory: () => ManualPairingClock(
            wallNow: () => wall.millisecondsSinceEpoch,
            elapsed: () => elapsed,
          ),
          FixtureAdapter((r) async {
            final request = protocolMap(jsonDecode(r.data as String));
            return reply(switch (request['operation']) {
              'grant' => {
                'type': 'boot_grant',
                'grant': '31' * 32,
                'candidate_token': '32' * 32,
              },
              'reserve' => {'type': 'reserved'},
              'server' => await () async {
                wall = wall.add(jump);
                elapsed = const Duration(minutes: 9, seconds: 59);
                return <String, dynamic>{};
              }(),
              'poll' => await () async {
                expect(
                  request['body']['expires'],
                  issued.millisecondsSinceEpoch +
                      elapsed.inMilliseconds +
                      30000,
                );
                polled.complete();
                return response.future;
              }(),
              _ => <String, dynamic>{},
            });
          }),
        );
        final controller = container.read(
          manualPairingControllerProvider(null),
        );
        final running = controller.start();
        await Future.any([polled.future, running]);
        try {
          expect(controller.state, isA<ManualPairingWaitingForServer>());
          expect(polled.isCompleted, isTrue);
        } finally {
          elapsed = const Duration(minutes: 10);
          response.complete({'candidates': []});
          await running;
        }
        expect(controller.state, isA<ManualPairingExpired>());
        expect(
          logs.any(
            (line) =>
                line.contains('event=api.hermes_pairing.timed_out') &&
                line.contains('phase=expired') &&
                line.contains('errorCode=boot_pair_expired'),
          ),
          isTrue,
        );
      },
    );
  }

  test('leaving the setup route retains the same live pairing', () async {
    final polled = Completer<void>();
    final response = Completer<Map<String, dynamic>>();
    final operations = <String>[];
    final container = containerFor(
      FixtureAdapter((r) async {
        final request = protocolMap(jsonDecode(r.data as String));
        final operation = request['operation'] as String;
        operations.add(operation);
        return reply(switch (operation) {
          'grant' => {
            'type': 'boot_grant',
            'grant': '31' * 32,
            'candidate_token': '32' * 32,
          },
          'reserve' => {'type': 'reserved'},
          'poll' => await () async {
            if (!polled.isCompleted) polled.complete();
            return response.future;
          }(),
          _ => <String, dynamic>{},
        });
      }),
    );
    final provider = manualPairingControllerProvider(null);
    final subscription = container.listen(provider, (_, _) {});
    final controller = subscription.read();
    final running = controller.start();
    await Future.any([polled.future, running]);
    expect(controller.state, isA<ManualPairingWaitingForServer>());
    final waiting = controller.state as ManualPairingWaitingForServer;
    subscription.close();
    await container.pump();
    try {
      expect(operations, isNot(contains('cancel')));
      expect(container.read(provider), same(controller));
      expect(controller.state, same(waiting));
    } finally {
      await controller.cancel();
      response.complete({'candidates': []});
      await running;
    }
  });

  test(
    'unavailable protected identity hides Guest entry and logs its code',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      FlutterSecureStorage.setMockInitialValues({
        'e2e_device_keys_v1': 'private-corrupt-canary',
      });
      final container = containerFor(FixtureAdapter((_) => reply({})));
      await expectLater(
        container.read(bootAdmissionKeyAvailableProvider.future),
        throwsA(anything),
      );
      expect(
        lines.any(
          (l) =>
              l.contains('api.boot_admission.failed') &&
              l.contains('device_key_record_invalid'),
        ),
        isTrue,
      );
      expect(lines.join(), isNot(contains('private-corrupt-canary')));
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.switching);
      expect(() => container.read(bootAdmissionProvider), throwsA(anything));
      expect(
        lines.any(
          (l) =>
              l.contains('api.boot_admission.failed') &&
              l.contains('local_data_work_admission_blocked'),
        ),
        isTrue,
      );
    },
  );

  test('boot signer uses the existing same-origin relay sample', () async {
    final container = containerFor(FixtureAdapter((_) => reply({})));
    final relayNow = DateTime.now().millisecondsSinceEpoch + 600000;
    container
        .read(e2eRelayClockProvider)
        .record('https://other.example/e2e/v1', relayNow + 600000);
    container
        .read(e2eRelayClockProvider)
        .record('https://mailbox.example/e2e/v1', relayNow);
    final admission = container.read(bootAdmissionProvider);
    final header = await admission.proof('https://mailbox.example/e2e/v1', []);
    final proof = protocolMap(
      parseCanonical(base64Url.decode(base64Url.normalize(header))),
    );
    expect(proof['time'] as int, inInclusiveRange(relayNow, relayNow + 5000));
  });

  test('one manual attempt owns a local admission failure', () async {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final adapter = FixtureAdapter((_) => reply({}));
    final container = containerFor(
      adapter,
      admission: BootAdmission(
        keys: DeviceKeyStore(identity: const LocalDataIdentity.guest()),
        origin: Uri.parse('https://mailbox.example'),
        nonce: () => [],
      ),
    );
    final controller = container.read(manualPairingControllerProvider(null));
    await controller.start();
    final failures = lines
        .where(
          (line) =>
              line.contains('errorCode=boot_proof_invalid') &&
              line.contains('ERROR'),
        )
        .toList();
    expect(failures, hasLength(1));
    expect(failures.single, contains('event=api.hermes_pairing.failed'));
    expect(failures.single, contains('reason=invalid_nonce'));
    expect(failures.single, contains('operationId='));
    final id = RegExp(
      r'operationId=([a-z0-9]+)',
    ).firstMatch(failures.single)!.group(1)!;
    for (final start in lines.where(
      (line) =>
          line.contains('event=api.boot_admission.started') ||
          line.contains('phase=reserving'),
    )) {
      expect(start, contains('operationId=$id'));
    }
    expect(adapter.requests, isEmpty);
  });

  for (final failure in BootAdmissionFailure.values) {
    test(
      'Guest manual provider exposes ${failure.code} and logs no secrets',
      () async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final adapter = FixtureAdapter((r) {
          final request = protocolMap(jsonDecode(r.data as String));
          return request['operation'] == 'grant'
              ? reply({
                  'error': failure.code,
                }, status: failure == BootAdmissionFailure.disabled ? 403 : 429)
              : reply({'type': 'cancelled'});
        });
        final container = containerFor(adapter);
        final subscription = container.listen(
          manualPairingControllerProvider(null),
          (_, _) {},
        );
        addTearDown(subscription.close);
        final controller = subscription.read();
        await controller.start();
        expect((controller.state as ManualPairingFailed).code, failure.code);
        final failures = lines
            .where(
              (line) =>
                  line.contains('ERROR') &&
                  line.contains('errorCode=${failure.code}'),
            )
            .toList();
        expect(failures, hasLength(1));
        expect(failures.single, contains('reason=relay_rejected'));
        expect(failures.single, contains('operationId='));
        expect(adapter.requests.first.headers['authorization'], isNull);
        expect(
          adapter.requests.first.headers['X-Unbound-Boot-Proof'],
          isA<String>(),
        );
        expect(
          lines.any(
            (l) =>
                l.contains('operation=manual_pairing') &&
                l.contains('errorCode=${failure.code}'),
          ),
          isTrue,
        );
        expect(lines.join(), isNot(contains('mailbox.example')));
        expect(
          lines.join(),
          isNot(
            contains(
              adapter.requests.first.headers['X-Unbound-Boot-Proof'] as String,
            ),
          ),
        );
      },
    );
  }

  for (final legacySource in <String?>[
    null,
    'gw-b0000000-0000-4000-8000-000000000000',
  ]) {
    test(
      'hosted manual pairing does not trust unverified migration source=$legacySource',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final home = await Directory('build').createTemp('guest-manual-');
        addTearDown(() => home.delete(recursive: true));
        final child = await Process.start('bun', [
          'test/support/manual_pairing_bridge.ts',
        ]);
        final output = StreamIterator(
          utf8.decoder.bind(child.stdout).transform(const LineSplitter()),
        );
        final errors = utf8.decoder.bind(child.stderr).join();
        addTearDown(() async {
          await child.stdin.close();
          expect(await child.exitCode, 0, reason: await errors);
          await output.cancel();
        });
        expect(
          await output.moveNext(),
          isTrue,
          reason: 'Manual pairing bridge closed before readiness',
        );
        expect(
          jsonDecode(output.current),
          {'ready': true},
          reason: 'Manual pairing bridge did not signal readiness',
        );
        late ManualPairingController controller;
        final adapter = FixtureAdapter((r) async {
          final request = protocolMap(jsonDecode(r.data as String));
          final operation = request['operation'];
          final body = protocolMap(request['body']);
          if (operation == 'grant' || operation == 'reserve') {
            final proof = protocolMap(
              parseCanonical(
                base64Url.decode(
                  base64Url.normalize(
                    r.headers['X-Unbound-Boot-Proof'] as String,
                  ),
                ),
              ),
            );
            final unsigned = Map<String, dynamic>.of(proof)
              ..remove('signature');
            expect(
              await verifySignature(proof['admission_key'], [
                ...domain('boot-admission'),
                ...canonical(unsigned),
              ], proof['signature']),
              isTrue,
            );
            expect(proof['url'], r.uri.toString());
            expect(
              proof['body_sha256'],
              hex(await sha256(utf8.encode(r.data as String))),
            );
          }
          child.stdin.writeln(
            jsonEncode({
              'operation': operation,
              'body': body,
              'binding': r.uri.queryParameters['binding'],
              if (operation == 'server') 'home': home.absolute.path,
              if (operation == 'server')
                'code': (controller.state as ManualPairingWaitingForServer)
                    .command
                    .split("'")[1],
            }),
          );
          expect(
            await output.moveNext(),
            isTrue,
            reason: 'Manual pairing bridge closed during $operation',
          );
          final result = protocolMap(jsonDecode(output.current));
          expect(
            result['error'],
            isNull,
            reason:
                'Manual pairing bridge $operation failed at ${result['stage']}',
          );
          return reply(protocolMap(result['result']));
        });
        final db = createTestDatabase();
        final repository = DriftHermesMessengerRepository(db);
        addTearDown(() async {
          await repository.settleIconAssignments();
          await db.close();
        });
        final oldChat = legacySource == null
            ? null
            : await repository.bindChannel(
                gatewayId: legacySource,
                localDeviceId: 'legacy-device',
                channelId: 'default',
                displayName: 'Old Simple chat',
              );
        if (oldChat != null) {
          await repository.queueText(
            conversationId: oldChat.conversationId,
            text: 'Old Simple transcript sentinel',
          );
        }
        final oldMessages = oldChat == null
            ? null
            : await repository
                  .watchConversationMessages(oldChat.conversationId)
                  .first;
        final container = containerFor(adapter, db: db, repository: repository);
        final subscription = container.listen(
          manualPairingControllerProvider(legacySource),
          (_, _) {},
        );
        addTearDown(subscription.close);
        controller = subscription.read();
        await controller.start();
        expect(controller.state, isA<ManualPairingPaired>());
        final binding = (controller.state as ManualPairingPaired).binding;
        verifiedProfiles[binding] = AgentProfile.hermesDefaults;
        container.invalidate(cachedAgentProfilesProvider);
        final store = container.read(hermesE2eGatewayStoreProvider);
        await repository.bindChannel(
          gatewayId: binding,
          localDeviceId: 'encrypted-device',
          channelId: 'default',
          displayName: 'Encrypted chat',
        );
        // A fresh provider graph models restart without injecting route pins.
        for (final reopenedScope in [
          container,
          containerFor(adapter, db: db, repository: repository),
        ]) {
          expect(
            await reopenedScope.read(hermesMigrationsProvider.future),
            legacySource == null ? isEmpty : {legacySource: binding},
          );
          final pickerSubscription = reopenedScope.listen(
            availableConversationEnginesProvider,
            (_, _) {},
          );
          final managementSubscription = reopenedScope.listen(
            hermesManagementControllerProvider,
            (_, _) {},
          );
          addTearDown(pickerSubscription.close);
          addTearDown(managementSubscription.close);
          final picker = await reopenedScope.read(
            availableConversationEnginesProvider.future,
          );
          expect(
            picker.map((row) => row.engine),
            unorderedEquals([
              HermesEngine(gatewayId: binding),
              if (legacySource != null) HermesEngine(gatewayId: legacySource),
            ]),
          );
          expect(
            picker.singleWhere((row) => row.usesE2e).engine,
            HermesEngine(gatewayId: binding),
          );
          await reopenedScope.read(
            hermesCachedManagementTopologyProvider.future,
          );
          expect(
            reopenedScope
                .read(hermesManagementControllerProvider)
                .gateways
                .map((gateway) => gateway.gatewayId),
            unorderedEquals([binding, ?legacySource]),
          );
        }
        expect((await store.gateways())[binding]['legacySource'], isNull);
        expect(
          logs.any(
            (line) =>
                line.contains('event=api.hermes_pairing.started') &&
                line.contains('stage=gateway_pin'),
          ),
          isTrue,
        );
        expect(
          logs.any(
            (line) =>
                line.contains('event=api.hermes_pairing.ok') &&
                line.contains('stage=gateway_pin') &&
                line.contains('migration=false'),
          ),
          isTrue,
        );
        if (legacySource != null) {
          await store.requireLegacy(legacySource);
          expect(logs.join(), contains('reason=migration_identity_unverified'));
          expect(
            logs.join(),
            contains('errorCode=hermes_migration_identity_unverified'),
          );
        }
        if (oldChat != null) {
          await store.removeBinding(binding);
          expect(await store.gateways(), isEmpty);
          expect(oldMessages, isNotEmpty);
          expect(
            await repository
                .watchConversationMessages(oldChat.conversationId)
                .first,
            oldMessages,
          );
          expect(
            (await repository.loadConversationBinding(
              oldChat.conversationId,
            )).gatewayId,
            legacySource,
          );
          // Pairing a different connector must leave this unrelated Simple
          // route eligible, including after the new encrypted binding is removed.
          final reopened = HermesE2eGatewayStore(
            identity: const LocalDataIdentity.guest(),
            requireCurrent: () {},
          );
          await reopened.requireLegacy(legacySource!);
          final afterRemoval = containerFor(
            adapter,
            db: db,
            repository: repository,
          );
          final pickerSubscription = afterRemoval.listen(
            availableConversationEnginesProvider,
            (_, _) {},
          );
          final managementSubscription = afterRemoval.listen(
            hermesManagementControllerProvider,
            (_, _) {},
          );
          addTearDown(pickerSubscription.close);
          addTearDown(managementSubscription.close);
          expect(
            await afterRemoval.read(
              availableConversationEnginesProvider.future,
            ),
            hasLength(1),
          );
          await afterRemoval.read(
            hermesCachedManagementTopologyProvider.future,
          );
          expect(
            afterRemoval
                .read(hermesManagementControllerProvider)
                .gateways
                .single
                .gatewayId,
            legacySource,
          );
        }
        expect(
          adapter.requests.where(
            (r) => r.headers.containsKey('X-Unbound-Boot-Proof'),
          ),
          hasLength(2),
        );
      },
    );
  }

  test(
    'Guest manual cancellation before admission sends no allocation',
    () async {
      final gate = Completer<void>(), started = Completer<void>();
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final adapter = FixtureAdapter((_) => reply({'type': 'unused'}));
      final container = ProviderContainer(
        overrides: [
          guestAdmissionEnabledProvider.overrideWithValue(true),
          hermesRelayBaseUriProvider.overrideWithValue(
            Uri.parse('https://mailbox.example'),
          ),
          bootMailboxFactoryProvider.overrideWithValue(
            (token, admission) => ByocBootMailbox(
              () async {
                if (!started.isCompleted) started.complete();
                await gate.future;
                return token();
              },
              admission: admission,
              adapter: adapter,
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.ready);
      final subscription = container.listen(
        manualPairingControllerProvider(null),
        (_, _) {},
      );
      addTearDown(subscription.close);
      final controller = subscription.read();
      final operation = controller.start();
      await started.future;
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.switching);
      gate.complete();
      await operation;
      expect(
        adapter.requests.where(
          (r) => r.headers.containsKey('X-Unbound-Boot-Proof'),
        ),
        isEmpty,
      );
      expect(controller.state, isNot(isA<ManualPairingPaired>()));
      expect(
        lines.any(
          (l) =>
              l.contains('byoc_state_conflict') ||
              l.contains('state=cancelled'),
        ),
        isTrue,
      );
    },
  );

  test(
    'partition replacement fences old Guest admission after secure await',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final adapter = FixtureAdapter((_) => reply({'type': 'unused'}));
      final container = containerFor(adapter);
      final signer = container.read(bootAdmissionProvider);
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(LocalDataIdentity.authenticated('other'));
      await expectLater(
        signer.proof('https://mailbox.example/e2e/v1?binding=gw-old', []),
        throwsA(anything),
      );
      expect(adapter.requests, isEmpty);
      expect(
        lines.any(
          (l) =>
              l.contains('api.boot_admission.failed') &&
              l.contains('local_data_work_admission_blocked'),
        ),
        isTrue,
      );
    },
  );
}
