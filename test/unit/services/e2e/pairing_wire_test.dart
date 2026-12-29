// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final f = protocolMap(
    jsonDecode(File('test/fixtures/protocol/e2e-v1.json').readAsStringSync()),
  );
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  SecureProtocolStore store() => SecureProtocolStore(
    identity: const LocalDataIdentity.guest(),
    binding: 'gw-vector',
    requireCurrent: () {},
  );
  test(
    'bootstrap persists exact sealed retries and never puts the QR secret on wire',
    () async {
      final p = f['pairing'], t = protocolMap(p['transcript']);
      final qr = {
        for (final k in [
          'v',
          'url',
          'binding',
          'mode',
          'pair_id',
          'issued',
          'expires',
          'connector_id',
          'connector_key_id',
          'connector_sign',
          'connector_enc',
        ])
          k: t[k],
        'secret': p['secret'],
      };
      final device = protocolMap(t['device']);
      final pair = await Ed25519().newKeyPairFromSeed(
        unhex(f['keys']['devices'][0]['sign_seed']),
      );
      Future<Signature> sign(List<int> bytes) =>
          Ed25519().sign(bytes, keyPair: pair);
      final session = PairingSession(
        store: store(),
        sign: sign,
        now: () => p['now'],
      );
      await session.begin(
        canonical(qr),
        device,
        t['owner_key'],
        deviceNonce: t['device_nonce'],
      );
      Future<PairingWire> wire() async => PairingWire(
        qr: qr,
        device: device,
        owner: t['owner_key'],
        store: store(),
        recipient: await HpkeRecipient.fromSeed(
          unhex(f['keys']['devices'][0]['enc_seed']),
        ),
        sign: sign,
      );
      final hello = await session.hello();
      final sealed = await (await wire()).seal('hello', hello, p['now']);
      expect(await (await wire()).seal('hello', hello, p['now'] + 1), sealed);
      expect(utf8.decode(sealed).contains(p['secret']), isFalse);
      await expectLater(
        (await wire()).seal('hello', {
          ...hello,
          'device_nonce': 'ff' * 32,
        }, p['now']),
        throwsFormatException,
      );
      final e = protocolMap(parseCanonical(sealed))['envelope'];
      final bootstrap = {
        'body': {
          ...protocolMap(f['list']['body']),
          'devices': [device],
        },
      };
      final opened = await openEnvelope(
        protocolMap(e),
        t['connector_id'],
        await HpkeRecipient.fromSeed(unhex(f['keys']['connector_enc_seed'])),
        bootstrap,
      );
      expect(opened, {'kind': 'pair', 'operation': 'hello', 'body': hello});
    },
  );
}
