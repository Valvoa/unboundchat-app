// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/cloud/cloud_family_repository.dart';
import 'package:unboundchat/services/cloud/cloud_grant_client.dart';
import 'package:unboundchat/services/cloud/service_grant.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

final class _Signer implements CloudDeviceSigner {
  @override
  Future<String> publicKey() async => cloudBase64(List.filled(32, 1));
  @override
  Future<List<int>> sign(List<int> bytes) async => List.filled(64, 2);
}

final class _Transport implements CloudGrantTransport {
  final actions = <String>[];
  final data = <Map<String, dynamic>>[];
  Object? failure;
  Map<String, dynamic> result = {'status': 'ok', 'expires_in': 600};
  @override
  Future<Map<String, dynamic>> post(
    String route,
    Map<String, dynamic> body,
  ) async {
    if (failure != null) throw failure!;
    if (route == 'prove') return result;
    actions.add(body['action'] as String);
    final payload = Map<String, dynamic>.from(body['data'] as Map);
    data.add(Map.of(payload));
    if (payload.remove('token') case final String token) {
      payload['token_hash'] = (await Sha256().hash(
        utf8.encode(token),
      )).bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    }
    return {
      'challenge_id': 'challenge',
      'message': [
        'unbound-cloud.challenge.v1',
        'challenge',
        cloudBase64(List.filled(32, 0)),
        body['action'],
        body['device_key'],
        cloudBase64(utf8.encode(jsonEncode(payload))),
      ].join('\n'),
    };
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Transport transport;
  late CloudFamilyRepository repository;
  final logs = <String>[];
  setUp(() {
    logs.clear();
    AppLogger.instance.installSessionSink(logs.add);
    transport = _Transport();
    repository = CloudFamilyRepository(
      CloudGrantClient(transport: transport, signer: _Signer()),
    );
  });
  tearDown(AppLogger.instance.clearSessionSink);

  test(
    'family mutations use the signed Cloud endpoints and fresh invite codes',
    () async {
      await repository.createFamily();
      final first = await repository.createInvite();
      final second = await repository.createInvite();
      expect(cloudDecode64(first.code).length, 32);
      expect(first.code, isNot(second.code));
      expect(first.expiresIn, const Duration(minutes: 10));
      await repository.join(first.code);
      await repository.removeMember('22222222-2222-4222-8222-222222222222');
      expect(transport.actions, [
        'enroll',
        'invite',
        'invite',
        'join',
        'revoke_member',
      ]);
      expect(transport.data[3], {'token': first.code});
      for (final value in [
        first.code,
        second.code,
        '22222222-2222-4222-8222-222222222222',
      ]) {
        expect(logs.join(), isNot(contains(value)));
      }
    },
  );

  test('family errors are typed and logged without backend payloads', () async {
    transport.failure = StateError('secret-id-and-token-canary');
    await expectLater(
      repository.createInvite(),
      throwsA(isA<CloudFamilyException>()),
    );
    expect(logs.join(), contains('subscription.cloud_family.failed'));
    expect(logs.join(), isNot(contains('secret-id-and-token-canary')));
  });

  test(
    'revoked enrollment and malformed invite replies cannot report success',
    () async {
      transport.result = {'status': 'revoked'};
      await expectLater(
        repository.createFamily(),
        throwsA(isA<CloudFamilyException>()),
      );
      transport.result = {'status': 'ok', 'expires_in': 601};
      await expectLater(
        repository.createInvite(),
        throwsA(isA<CloudFamilyException>()),
      );
      expect(logs.join(), contains('subscription.cloud_family.failed'));
    },
  );

  test(
    'a family timeout has an unknown result, with a timeout event',
    () async {
      transport.failure = TimeoutException('private-family-timeout-canary');
      await expectLater(
        repository.createInvite(),
        throwsA(
          isA<CloudFamilyException>().having(
            (error) => error.failure,
            'failure',
            CloudFamilyFailure.outcomeUnknown,
          ),
        ),
      );
      expect(logs.join(), contains('subscription.cloud_family.timed_out'));
      expect(logs.join(), isNot(contains('private-family-timeout-canary')));
    },
  );

  test(
    'missing roster and leave endpoints fail explicitly, never fake success',
    () async {
      await expectLater(
        repository.listMembersAndDevices(),
        throwsA(isA<CloudFamilyException>()),
      );
      await expectLater(
        repository.leave(),
        throwsA(isA<CloudFamilyException>()),
      );
      expect(transport.actions, isEmpty);
      expect(
        logs.where((s) => s.contains('subscription.cloud_family.failed')),
        hasLength(2),
      );
    },
  );
}
