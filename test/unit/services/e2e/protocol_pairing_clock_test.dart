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
  final fixture = protocolMap(
    jsonDecode(File('test/fixtures/protocol/e2e-v1.json').readAsStringSync()),
  );
  final vector = protocolMap(fixture['pairing']);
  final transcript = protocolMap(vector['transcript']);
  final expires = transcript['expires'] as int;
  final challenge = {
    'transcript': transcript,
    'connector_proof': vector['connector_proof'],
    'connector_signature': vector['signatures']['connector'],
  };
  final qr = {...transcript}
    ..remove('owner_key')
    ..remove('device')
    ..remove('device_nonce')
    ..remove('connector_nonce');
  qr['secret'] = vector['secret'];
  late int wall;
  late Duration elapsed;
  late SimpleKeyPair key;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    wall = vector['now'] as int;
    elapsed = const Duration(hours: 2);
    key = await Ed25519().newKeyPairFromSeed(
      unhex(fixture['keys']['devices'][0]['sign_seed']),
    );
  });

  SecureProtocolStore store() => SecureProtocolStore(
    identity: const LocalDataIdentity.guest(),
    binding: transcript['binding'] as String,
    requireCurrent: () {},
  );
  PairingSession session() => PairingSession(
    store: store(),
    sign: (bytes) => Ed25519().sign(bytes, keyPair: key),
    now: () => wall,
    elapsed: () => elapsed,
  );
  Future<void> begin(PairingSession session) => session.begin(
    canonical(qr),
    protocolMap(transcript['device']),
    transcript['owner_key'] as String,
    deviceNonce: transcript['device_nonce'] as String,
  );

  for (final jump in [-3600000, 3600000]) {
    for (final authorizing in [false, true]) {
      test(
        'live SAS expiry after wall jump $jump; authorizing $authorizing',
        () async {
          final live = session();
          // Accepting the QR anchors time, regardless of session creation time.
          wall += 1000;
          final remaining = expires - wall;
          await begin(live);
          final comparison = await live.challenge(challenge);
          expect(comparison['sas'], vector['sas']);
          wall += jump;
          elapsed += Duration(milliseconds: remaining - 1);
          await live.expire();
          expect(
            await live.hello(),
            containsPair('device_nonce', transcript['device_nonce']),
          );
          if (authorizing) await live.confirm();
          var saved = await store().readSnapshot();
          expect(saved['pair']['qr']['expires'], expires);
          expect(
            saved['pair']['state'],
            authorizing ? 'authorizing' : 'comparing',
          );
          elapsed += const Duration(milliseconds: 1);
          await live.expire();
          saved = await store().readSnapshot();
          expect(saved.containsKey('pair'), isFalse);
          final row = (saved['pairs'] as List).single;
          expect(row['state'], authorizing ? 'unknown' : 'expired');
          expect(
            jsonEncode(saved),
            isNot(contains(vector['secret'] as String)),
          );
          if (authorizing) {
            expect(row['reconciliation']['transcript'], transcript);
          }
          await expectLater(live.confirm(), throwsFormatException);
        },
      );
    }

    test(
      'a wall jump $jump cannot weaken signed challenge freshness',
      () async {
        final live = session();
        await begin(live);
        wall += jump;
        await expectLater(
          live.challenge(challenge),
          throwsA(
            isA<FormatException>().having(
              (error) => error.message,
              'reason',
              jump < 0 ? 'clock_skew' : 'pair_expired',
            ),
          ),
        );
        final saved = await store().readSnapshot();
        expect(saved.containsKey('pair'), isFalse);
        expect(jsonEncode(saved), isNot(contains(vector['secret'] as String)));
      },
    );
  }

  for (final remaining in [0, 1]) {
    test(
      'restart checks original signed expiry with $remaining ms left',
      () async {
        final live = session();
        await begin(live);
        await live.challenge(challenge);
        wall = expires - remaining;
        elapsed += const Duration(hours: 1);
        final restored = session();
        await restored.expire();
        if (remaining == 1) {
          expect(await restored.hello(), isNotEmpty);
          final saved = await store().readSnapshot();
          expect(saved['pair']['qr']['expires'], expires);
          // Restart grants only the remaining millisecond from a new origin.
          wall -= 3600000;
          elapsed += const Duration(milliseconds: 1);
          await restored.expire();
        }
        final saved = await store().readSnapshot();
        expect(saved.containsKey('pair'), isFalse);
        expect((saved['pairs'] as List).single['state'], 'expired');
        expect(jsonEncode(saved), isNot(contains(vector['secret'] as String)));
        await expectLater(restored.confirm(), throwsFormatException);
      },
    );
  }

  test(
    'initial QR acceptance still rejects the original expired window',
    () async {
      wall = expires;
      await expectLater(begin(session()), throwsFormatException);
      expect((await store().readRecord()).snapshot?['pair'], isNull);
    },
  );
}
