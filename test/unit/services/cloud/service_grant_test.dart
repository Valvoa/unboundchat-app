// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/cloud/service_grant.dart';
import 'package:unboundchat/services/cloud/cloud_grant_failure.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fixture =
      jsonDecode(File('test/fixtures/cloud_grant_v1.json').readAsStringSync())
          as Map<String, dynamic>;
  final publicKey = fixture['publicKey'] as String;
  final now = DateTime.fromMillisecondsSinceEpoch(
    (fixture['now'] as int) * 1000,
    isUtc: true,
  );
  final vectors = (fixture['vectors'] as List).cast<Map<String, dynamic>>();
  final verifier = CloudGrantVerifier(keys: {'test-v1': publicKey});
  final logs = <String>[];
  setUp(() => AppLogger.instance.installSessionSink(logs.add));
  tearDown(() {
    AppLogger.instance.clearSessionSink();
    logs.clear();
  });

  Future<CloudGrantAuthority> authority(ServiceGrant grant) async =>
      const CloudGrantAuthority(
        version: 3,
        memberActive: true,
        deviceActive: true,
      );

  Future<ServiceGrant> verify(
    String token, {
    String? device,
    Future<CloudGrantAuthority> Function(ServiceGrant)? current,
  }) => verifier.verify(
    token,
    deviceKey: device ?? publicKey,
    now: now,
    authority: current ?? authority,
  );

  Future<String> signed(
    void Function(Map<String, dynamic>) mutate, {
    Map<String, dynamic>? header,
  }) async {
    final claims =
        jsonDecode(jsonEncode(vectors.first['claims'])) as Map<String, dynamic>;
    mutate(claims);
    final pair = await Ed25519().newKeyPairFromSeed(
      List.generate(32, (i) => i),
    );
    String encode(Object value) => cloudBase64(utf8.encode(jsonEncode(value)));
    final input =
        '${encode(header ?? {'alg': 'EdDSA', 'typ': 'UBC-GRANT', 'kid': 'test-v1'})}.${encode(claims)}';
    final sig = await Ed25519().sign(utf8.encode(input), keyPair: pair);
    return '$input.${cloudBase64(sig.bytes)}';
  }

  for (final vector in vectors) {
    final claims = vector['claims'] as Map<String, dynamic>;
    test('reads server vector ${claims['plan']}/${claims['phase']}', () async {
      final grant = await verify(vector['token'] as String);
      expect(grant.familyId, claims['family_id']);
      expect(grant.memberId, claims['member_id']);
      expect(grant.deviceKey, publicKey);
      expect(grant.version, 3);
      expect(grant.phase.name, claims['phase']);
      expect(grant.limits, claims['limits']);
      expect(grant.expiresAt.isAfter(now), isTrue);
      expect(logs.join(), contains('subscription.cloud_verify.ok'));
    });
  }

  test('each failed check logs its stage without the token', () async {
    final token = vectors.first['token'] as String;
    final parts = token.split('.');
    final signature = cloudDecode64(parts[2]);
    signature[0] ^= 1;
    final badSig = '${parts[0]}.${parts[1]}.${cloudBase64(signature)}';
    final checks = <String, Future<void> Function()>{
      'encoding': () async => verify('private-token-canary'),
      'key': () async => verify(
        await signed(
          (g) {},
          header: {'alg': 'HS256', 'typ': 'UBC-GRANT', 'kid': 'test-v1'},
        ),
      ),
      'signature': () async => verify(badSig),
      'claims': () async =>
          verify(await signed((g) => g['exp'] = fixture['now'])),
      'device': () async => verify(token, device: 'other'),
      'revoked': () async => verify(
        token,
        current: (g) async => const CloudGrantAuthority(
          version: 4,
          memberActive: true,
          deviceActive: true,
        ),
      ),
    };
    for (final check in checks.entries) {
      logs.clear();
      await expectLater(
        check.value(),
        throwsA(isA<CloudGrantVerificationFailure>()),
      );
      expect(logs.join(), contains('subscription.cloud_verify.failed'));
      expect(logs.join(), contains(check.key));
      expect(logs.join(), contains('errorCode'));
      expect(logs.join(), isNot(contains(token)));
      expect(logs.join(), isNot(contains('private-token-canary')));
    }
  });

  test(
    'rejects lifetime, audience, plan limits, disabled authority and bad data',
    () async {
      final changes = <void Function(Map<String, dynamic>)>[
        (g) => g['exp'] = (fixture['now'] as int) + 901,
        (g) => g['iat'] = (fixture['now'] as int) + 1,
        (g) => g['aud'] = 'content_keys',
        (g) => g['v'] = 2,
        (g) => g['grant_version'] = 0,
        (g) => g['exp'] = 1.5,
        (g) => g['limits']['storage_bytes'] = 999999999999,
        (g) => g['limits']['devices'] = 100,
      ];
      for (final change in changes) {
        logs.clear();
        await expectLater(
          verify(await signed(change)),
          throwsA(isA<CloudGrantVerificationFailure>()),
        );
        expect(logs.join(), contains('subscription.cloud_verify.failed'));
      }
      for (final state in [
        const CloudGrantAuthority(
          version: 3,
          memberActive: false,
          deviceActive: true,
        ),
        const CloudGrantAuthority(
          version: 3,
          memberActive: true,
          deviceActive: false,
        ),
      ]) {
        logs.clear();
        await expectLater(
          verify(vectors.first['token'] as String, current: (g) async => state),
          throwsA(isA<CloudGrantVerificationFailure>()),
        );
        expect(logs.join(), contains('subscription.cloud_verify.failed'));
      }
      logs.clear();
      await expectLater(
        verify(
          vectors.first['token'] as String,
          current: (g) async => throw StateError('private-authority-canary'),
        ),
        throwsA(isA<CloudGrantVerificationFailure>()),
      );
      expect(logs.join(), contains('subscription.cloud_verify.failed'));
      expect(logs.join(), isNot(contains('private-authority-canary')));
      for (final bad in ['', 'x.y', 'x.y.z', 'A' * 4097]) {
        logs.clear();
        await expectLater(
          verify(bad),
          throwsA(isA<CloudGrantVerificationFailure>()),
        );
        expect(logs.join(), contains('subscription.cloud_verify.failed'));
      }
      expect(() => cloudDecode64('AA=='), throwsFormatException);
      expect(() => cloudDecode64('AB'), throwsFormatException);
    },
  );
}
