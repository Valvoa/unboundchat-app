// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/services/byoc/boot_admission.dart';
import 'package:unboundchat/services/byoc/boot_pairing_coordinator.dart';
import 'package:unboundchat/services/e2e/device_key_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/application/boot_pairing_actions.dart';
import 'package:unboundchat/features/e2e/application/manual_pairing_controller.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';

import '../../unit/services/byoc/provider_fixtures.dart';

/// Real manual controller, crypto, relay and connector; only transport is IPC.
Future<
  ({
    ManualPairingController controller,
    Future<void> Function() pair,
    Future<void> Function() commandReady,
    List<String> guestRequests,
  })
>
manualPairingFixture({bool guestAdmission = false}) async {
  FlutterSecureStorage.setMockInitialValues({});
  final home = await Directory('build').createTemp('onboarding-pair-');
  final child = await Process.start('bun', [
    'test/support/manual_pairing_bridge.ts',
  ]);
  final output = StreamIterator(
    utf8.decoder.bind(child.stdout).transform(const LineSplitter()),
  );
  final errors = utf8.decoder.bind(child.stderr).join();
  final serverReady = Completer<void>();
  final commandReady = Completer<void>();
  final guestRequests = <String>[];
  late ManualPairingController controller;
  Future<Map<String, dynamic>> request(
    String url,
    String binding,
    String operation,
    Map<String, dynamic> body,
  ) async {
    if (operation == 'server') {
      if (!commandReady.isCompleted) commandReady.complete();
      await serverReady.future;
    }
    child.stdin.writeln(
      jsonEncode({
        'operation': operation,
        'body': body,
        'binding': binding,
        if (operation == 'server') ...{
          'home': home.absolute.path,
          'code': (controller.state as ManualPairingWaitingForServer).command
              .split("'")[1],
        },
      }),
    );
    expect(
      await output.moveNext(),
      isTrue,
      reason: 'Manual pairing bridge closed during $operation',
    );
    final reply = protocolMap(jsonDecode(output.current));
    expect(
      reply['error'],
      isNull,
      reason: 'Manual pairing bridge $operation failed at ${reply['stage']}',
    );
    return protocolMap(reply['result']);
  }

  final guestMailbox = ByocBootMailbox(
    () async => null,
    admission: BootAdmission(
      keys: DeviceKeyStore(identity: const LocalDataIdentity.guest()),
      origin: Uri.parse('https://mailbox.example'),
    ),
    adapter: FixtureAdapter((options) async {
      final frame = protocolMap(jsonDecode(options.data as String));
      final operation = frame['operation'] as String;
      if (operation == 'grant' || operation == 'reserve') {
        // Fake Guest ingress accepts only a real device proof, bound to these
        // exact bytes and destination. The IPC relay supplies boot responses.
        expect(options.headers.containsKey('Authorization'), isFalse);
        final proof = protocolMap(
          parseCanonical(
            base64Url.decode(
              base64Url.normalize(
                options.headers['X-Unbound-Boot-Proof'] as String,
              ),
            ),
          ),
        );
        expect(proof['url'], options.uri.toString());
        expect(
          proof['body_sha256'],
          hex(await sha256(utf8.encode(options.data as String))),
        );
        final unsigned = Map<String, dynamic>.of(proof)..remove('signature');
        expect(
          await verifySignature(proof['admission_key'], [
            ...domain('boot-admission'),
            ...canonical(unsigned),
          ], proof['signature']),
          isTrue,
        );
        guestRequests.add(operation);
      }
      return reply(
        await request(
          options.uri.toString(),
          options.uri.queryParameters['binding']!,
          operation,
          protocolMap(frame['body']),
        ),
      );
    }),
  );
  controller = ManualPairingController(
    mailboxUrl: 'wss://mailbox.example/e2e/v1',
    releaseBaseUrl: 'https://mailbox.example/connector',
    connectorVersion: '0.2.10',
    pollInterval: Duration.zero,
    ownerForOperation: (id) {
      SecureProtocolStore store(ProtocolRecord record) => SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-byoc-$id',
        record: record,
        requireCurrent: () {},
      );
      return BootPairingActions(
        store: store(ProtocolRecord.state),
        keys: BindingKeys(store(ProtocolRecord.authority)),
        now: () => DateTime.now().millisecondsSinceEpoch,
      );
    },
    mailbox: guestAdmission ? guestMailbox.request : request,
    onPaired: (owner) async {
      final actions = owner as BootPairingActions;
      await HermesE2eGatewayStore(
        identity: const LocalDataIdentity.guest(),
        requireCurrent: () {},
      ).paired(
        actions.store,
        url: 'wss://mailbox.example/e2e/v1',
        routing: 'hosted',
      );
    },
  );
  addTearDown(() async {
    await controller.cancel();
    controller.dispose();
    guestMailbox.retire();
    await child.stdin.close();
    expect(await child.exitCode, 0, reason: await errors);
    await output.cancel();
    await home.delete(recursive: true);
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
  // Start in the real async zone; the routed screen sees the same ongoing
  // controller. Hold the simulated server until the test reaches pairing.
  final running = controller.start();
  return (
    controller: controller,
    commandReady: () =>
        commandReady.future.timeout(const Duration(seconds: 30)),
    guestRequests: guestRequests,
    pair: () async {
      serverReady.complete();
      await running.timeout(const Duration(seconds: 30));
    },
  );
}
