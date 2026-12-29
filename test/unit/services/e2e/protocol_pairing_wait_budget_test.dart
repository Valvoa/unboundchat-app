// SPDX-License-Identifier: MIT
import '../../../support/e2e_controller_fixture.dart';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/application/pairing_controller.dart';
import 'package:unboundchat/features/e2e/application/protocol_pairing_actions.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('result wait can outlive the ordinary 20-second network budget', (
    tester,
  ) async {
    // Fake time drives the exchange's 21-second answer and the controller's
    // pairing clock together; nothing here reads the real clock.
    var elapsed = Duration.zero;
    Future<void> advance(Duration by) {
      elapsed += by;
      return tester.pump(by);
    }

    FlutterSecureStorage.setMockInitialValues({});
    final f = protocolMap(
      jsonDecode(File('test/fixtures/protocol/e2e-v1.json').readAsStringSync()),
    );
    final p = protocolMap(f['pairing']), t = protocolMap(p['transcript']);
    final qr = {...t}
      ..remove('owner_key')
      ..remove('device')
      ..remove('device_nonce')
      ..remove('connector_nonce');
    qr['secret'] = p['secret'];
    final signing = await Ed25519().newKeyPairFromSeed(
      unhex(f['keys']['devices'][0]['sign_seed']),
    );
    final connector = await Ed25519().newKeyPairFromSeed(
      unhex(f['keys']['connector_sign_seed']),
    );
    final owner = await Ed25519().newKeyPairFromSeed(
      unhex(f['keys']['owner_seed']),
    );
    final unsigned = {
      'body': {
        ...protocolMap(f['list']['body']),
        'devices': [t['device']],
      },
      'signer': 'owner',
    };
    final list = {
      ...unsigned,
      'signature': hex(
        (await Ed25519().sign([
          ...domain('device-list'),
          ...canonical(unsigned),
        ], keyPair: owner)).bytes,
      ),
    };
    final session = PairingSession(
      store: SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-vector',
        requireCurrent: () {},
      ),
      sign: (bytes) => Ed25519().sign(bytes, keyPair: signing),
      now: () => p['now'],
    );
    final exchange = _DelayedExchange((hello) async {
      final transcript = {...t, 'device_nonce': hello['device_nonce']};
      final proof = await pairing(transcript, unhex(p['secret']), p['now']);
      return {
        'transcript': transcript,
        'connector_proof': proof['connector_proof'],
        'connector_signature': hex(
          (await Ed25519().sign([
            ...domain('pair-transcript'),
            ...canonical(transcript),
          ], keyPair: connector)).bytes,
        ),
      };
    }, list);
    final actions = ProtocolPairingActions(
      now: () => p['now'],
      authorityForBinding: (_) async => PairingAuthority(
        session: session,
        device: protocolMap(t['device']),
        ownerKey: t['owner_key'],
        exchange: exchange,
      ),
    );
    final controllerFixture =
        E2eControllerFixture<PairingController, PairingState>(
          () => PairingController(
            (ref) => actions,
            now: () => DateTime.fromMillisecondsSinceEpoch(p['now']),
            elapsed: () => elapsed,
          ),
        );
    final controller = controllerFixture.notifier;

    await controller.start(canonicalString(qr), null);
    expect(controller.stage, PairingStage.comparing);
    var confirmed = false;
    final confirming = controller.confirm().then((_) => confirmed = true);

    // The ordinary network budget has passed; the result is still awaited.
    await advance(const Duration(seconds: 20));
    expect(controller.stage, PairingStage.waiting);
    expect(exchange.closed, isFalse);
    expect(confirmed, isFalse);

    await advance(const Duration(seconds: 1));
    expect(confirmed, isTrue);
    await confirming;
    expect(controller.stage, PairingStage.paired);
    expect(exchange.closed, isTrue);
  });
}

final class _DelayedExchange implements PairingExchange {
  _DelayedExchange(this.respond, this.result);
  final Future<Map<String, dynamic>> Function(Map<String, dynamic>) respond;
  final Map<String, dynamic> result;
  bool closed = false;
  @override
  List<Map<String, dynamic>> get chain => [];
  @override
  Future<Map<String, dynamic>> challenge(Map<String, dynamic> hello) =>
      respond(hello);
  @override
  Future<void> proof(Map<String, dynamic> proof) async {}
  @override
  Future<Map<String, dynamic>> confirm(
    Map<String, dynamic> confirmation,
    Future<Map<String, dynamic>> Function(Map<String, dynamic>) signCandidate,
  ) async {
    await Future<void>.delayed(const Duration(seconds: 21));
    return result;
  }

  @override
  Future<void> close() async {
    closed = true;
  }
}
