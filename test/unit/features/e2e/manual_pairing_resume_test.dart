// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/application/manual_pairing_controller.dart';
import 'package:unboundchat/features/e2e/data/manual_pairing_provider.dart';
import 'package:unboundchat/services/byoc/boot_admission_providers.dart';
import 'package:unboundchat/services/byoc/boot_pairing_coordinator.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/deployment_fixtures.dart';
import '../../services/byoc/provider_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    BackendBuildProfile.debugSelectedOverride = BackendBuildProfile.fromValues(
      DeploymentFixtures.values('production'),
    );
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);

  for (final interruption in ['route', 'background', 'lock', 'restart']) {
    test('$interruption returns to the same pairing and completes', () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final home = await Directory('build').createTemp('manual-resume-');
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
      expect(await output.moveNext(), isTrue);
      expect(jsonDecode(output.current), {'ready': true});

      final waiting = Completer<void>();
      final install = Completer<void>();
      final operations = <String>[];
      var interrupted = false;
      late ManualPairingController controller;
      final adapter = FixtureAdapter((r) async {
        final request = protocolMap(jsonDecode(r.data as String));
        final operation = request['operation'] as String;
        operations.add(operation);
        if (operation == 'server' && !interrupted) {
          interrupted = true;
          waiting.complete();
          await install.future;
          // A killed actor's request cannot publish or drive the connector.
          if (interruption == 'restart') return reply({});
        }
        child.stdin.writeln(
          jsonEncode({
            'operation': operation,
            'body': request['body'],
            'binding': r.uri.queryParameters['binding'],
            if (operation == 'server') ...{
              'home': home.absolute.path,
              'code': (controller.state as ManualPairingWaitingForServer)
                  .command
                  .split("'")[1],
            },
          }),
        );
        expect(await output.moveNext(), isTrue);
        final result = protocolMap(jsonDecode(output.current));
        expect(result['error'], isNull, reason: '${result['stage']}');
        return reply(protocolMap(result['result']));
      });

      ProviderContainer scope() {
        final container = ProviderContainer(
          overrides: [
            guestAdmissionEnabledProvider.overrideWithValue(true),
            hermesRelayBaseUriProvider.overrideWithValue(
              Uri.parse('https://mailbox.example'),
            ),
            bootMailboxFactoryProvider.overrideWithValue(
              (token, admission) => ByocBootMailbox(
                token,
                admission: admission,
                adapter: adapter,
              ),
            ),
          ],
        );
        container
            .read(localDataPartitionAccessProvider.notifier)
            .setAccess(LocalDataPartitionAccess.ready);
        addTearDown(container.dispose);
        return container;
      }

      var container = scope();
      final provider = manualPairingControllerProvider(null);
      final listener = container.listen(provider, (_, _) {});
      controller = listener.read();
      var running = controller.start();
      await Future.any([waiting.future, running]);
      expect(controller.state, isA<ManualPairingWaitingForServer>());
      final original = controller.state as ManualPairingWaitingForServer;
      final originalController = controller;
      listener.close();
      await container.pump();

      // ChangeNotifier catches what a listener throws, so the listener only
      // records; the restart check runs after the pairing completes.
      final resumed = <ManualPairingWaitingForServer>[];
      if (interruption == 'restart') {
        container.dispose();
        install.complete();
        await running;
        container = scope();
        controller = container.read(provider);
        controller.addListener(() {
          if (controller.state case ManualPairingWaitingForServer value) {
            resumed.add(value);
          }
        });
        running = controller.start();
      } else {
        if (interruption != 'route') {
          final binding = WidgetsBinding.instance;
          binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
          binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
          binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
          binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
          binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
          binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        }
        expect(container.read(provider), same(originalController));
        expect(controller.state, same(original));
        install.complete();
      }
      await running;
      if (interruption == 'restart') {
        expect(resumed, isNotEmpty);
        for (final value in resumed) {
          expect(value.command, original.command);
          expect(value.expiresAt, original.expiresAt);
        }
      }
      expect(controller.state, isA<ManualPairingPaired>());
      expect(operations.where((op) => op == 'grant'), hasLength(1));
      expect(operations.where((op) => op == 'reserve'), hasLength(1));
      expect(operations, isNot(contains('cancel')));
      expect(logs.join(), contains('phase=paired'));
      expect(logs.join(), isNot(contains('ubp1.')));
      expect(logs.join(), isNot(contains(original.command)));
    });
  }
}
