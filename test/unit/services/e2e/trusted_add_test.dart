// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/application/pairing_controller.dart';
import 'package:unboundchat/features/e2e/data/e2e_pairing_provider.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart'
    show hermesRelayBaseUriProvider;
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final vectors = protocolMap(
    jsonDecode(File('protocol/vectors/trusted-add-v1.json').readAsStringSync()),
  );
  for (final hosted in [false, true]) {
    test(
      'production trusted join routing hosted=$hosted sends no hello without a chain',
      () async {
        FlutterSecureStorage.setMockInitialValues({});
        final fixture = protocolMap(
          jsonDecode(File('protocol/vectors/e2e-v1.json').readAsStringSync()),
        );
        final invite = protocolMap(
          jsonDecode(jsonEncode(vectors['positive'][0]['invitation'])),
        );
        final body = protocolMap(invite['body']);
        final now = DateTime.now().millisecondsSinceEpoch;
        body['qr']['url'] = 'wss://mailbox.example/e2e/v1';
        body['qr']['issued'] = now;
        body['qr']['expires'] = now + 600000;
        final connector = await Ed25519().newKeyPairFromSeed(
          unhex(fixture['keys']['connector_sign_seed']),
        );
        invite['signature'] = hex(
          (await Ed25519().sign([
            ...utf8.encode('UnboundChat/trusted_add_v1/invitation\x00'),
            ...canonical(body),
          ], keyPair: connector)).bytes,
        );
        final mailbox = _MissingChain();
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        String? selectedRouting;
        final container = ProviderContainer(
          overrides: [
            hermesRelayBaseUriProvider.overrideWithValue(
              hosted
                  ? Uri.parse(
                      body['qr']['url'] as String,
                    ).replace(scheme: 'https', path: '')
                  : null,
            ),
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
              selectedRouting = routing;
              return mailbox;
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
        await controller.start(canonicalString(invite), null);
        expect(selectedRouting, hosted ? 'hosted' : 'embedded');
        expect(
          logs.join(),
          contains('routing=${hosted ? 'hosted' : 'embedded'}'),
        );
        expect(logs.join(), contains('api.hermes_pairing.failed'));
        expect(controller.stage, PairingStage.stopped);
        expect(controller.unavailable, isTrue);
        expect(mailbox.sent, 1, reason: 'Only the chain request was released');
        final binding = body['qr']['binding'] as String;
        final keys = BindingKeys(
          SecureProtocolStore(
            identity: const LocalDataIdentity.guest(),
            binding: binding,
            record: ProtocolRecord.authority,
            requireCurrent: () {},
          ),
        );
        expect(await keys.ownerPublicKey(), isNull);
        expect((await keys.publicDevice())['admin'], isFalse);
        final state = await SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: binding,
          requireCurrent: () {},
        ).readSnapshot();
        expect(state['pair'], isNull);
        expect(state['list'], isNull);
      },
    );
  }
  for (final v in vectors['positive']) {
    test('trusted add positive: ${v['id']}', () async {
      final invite = await parseTrustedAddInvitation(
        canonical(v['invitation']),
        vectors['now'] as int,
      );
      await verifyTrustedAddChain(
        invite,
        (v['chain'] as List).map(protocolMap).toList(),
      );
    });
  }
  for (final v in vectors['negative']) {
    test('trusted add negative: ${v['id']}', () async {
      await expectLater(
        () async {
          final invite = await parseTrustedAddInvitation(
            canonical(v['invitation']),
            (v['now'] ?? vectors['now']) as int,
          );
          await verifyTrustedAddChain(
            invite,
            (v['chain'] as List).map(protocolMap).toList(),
          );
        },
        throwsA(
          isA<FormatException>().having((e) => e.message, 'code', v['code']),
        ),
      );
    });
  }
  for (final v in vectors['pages']['positive']) {
    test('trusted page positive: ${v['id']}', () async {
      expect(
        await verifyTrustedAddPage(
          protocolMap(v['invitation']),
          v['after'] as int,
          protocolMap(v['page']),
        ),
        hasLength(2),
      );
    });
  }
  for (final v in vectors['pages']['negative']) {
    test('trusted page negative: ${v['id']}', () async {
      await expectLater(
        verifyTrustedAddPage(
          protocolMap(v['invitation']),
          v['after'] as int,
          protocolMap(v['page']),
        ),
        throwsA(
          isA<FormatException>().having((e) => e.message, 'code', v['code']),
        ),
      );
    });
  }
}

class _MissingChain implements HermesMailboxSession {
  int sent = 0;
  @override
  void send(Map<String, dynamic> frame) {
    sent++;
  }

  @override
  Future<Map<String, dynamic>> next() async =>
      throw StateError('Chain unavailable');
  @override
  Future<void> close() async {}
  @override
  Future<void> publish(List<int> envelope) async =>
      throw StateError('Pairing only');
  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) async => throw StateError('Pairing only');
}
