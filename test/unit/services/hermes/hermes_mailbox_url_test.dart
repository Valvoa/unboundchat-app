// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/application/pairing_controller.dart';
import 'package:unboundchat/features/e2e/data/e2e_pairing_provider.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final scheme in ['https', 'wss']) {
    for (final host in ['mailbox.example', '127.0.0.1', '[::1]']) {
      for (final port in [-1, 0, 65536]) {
        test('rejects $scheme mailbox $host port $port', () {
          expect(
            () => validateHermesMailboxUrl('$scheme://$host:$port/e2e/v1'),
            throwsA(
              isA<FormatException>().having(
                (error) => error.message,
                'code',
                'invalid_mailbox_url',
              ),
            ),
          );
        });
      }
      for (final port in ['', ':1', ':65535']) {
        test('accepts $scheme mailbox $host port "$port"', () {
          expect(
            validateHermesMailboxUrl('$scheme://$host$port/e2e/v1'),
            Uri.parse('wss://$host$port/e2e/v1'),
          );
        });
      }
    }
  }

  test(
    'pairing rejects port zero before transport and logs its failure',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final fixture = protocolMap(
        jsonDecode(
          File('test/fixtures/protocol/e2e-v1.json').readAsStringSync(),
        ),
      );
      final connector = fixture['list']['body']['connector'];
      final now = DateTime.now().millisecondsSinceEpoch;
      final qr = {
        'v': 1,
        'url': 'https://private-mailbox-canary.example:0/e2e/v1',
        'binding': 'gw-port-zero',
        'mode': 'e2e_v1',
        'pair_id': '11' * 16,
        'secret': '22' * 32,
        'issued': now,
        'expires': now + 600000,
        'connector_id': connector['id'],
        'connector_key_id': connector['key_id'],
        'connector_sign': connector['sign_key'],
        'connector_enc': connector['enc_key'],
      };
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var connections = 0;
      final container = ProviderContainer(
        overrides: [
          e2ePairingMailboxConnectorProvider.overrideWithValue(({
            required String url,
            required String binding,
            required String endpoint,
            required Future<Signature> Function(List<int>) sign,
            required int epoch,
            required String routing,
            String? pairId,
            int Function()? now,
          }) async {
            connections++;
            throw StateError('Transport must not be reached');
          }),
        ],
      );
      addTearDown(container.dispose);
      final subscription = container.listen(
        e2ePairingControllerProvider(null).notifier,
        (_, _) {},
      );
      addTearDown(subscription.close);
      final controller = subscription.read();
      await controller.start(canonicalString(qr), null);
      expect(connections, 0);
      expect(controller.stage, PairingStage.stopped);
      expect(controller.unavailable, isTrue);
      final failure = logs.singleWhere(
        (line) => line.contains('event=api.hermes_pairing.failed'),
      );
      expect(failure, contains('phase=start'));
      expect(failure, contains('failureCategory=protocol'));
      expect(failure, contains('errorRuntimeType=FormatException'));
      expect(failure, contains('errorCode=provider_invalid_request'));
      expect(logs.join(), isNot(contains('private-mailbox-canary')));
      expect(logs.join(), isNot(contains(qr['secret'] as String)));
    },
  );
}
