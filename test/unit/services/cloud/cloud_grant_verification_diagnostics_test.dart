// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/cloud/cloud_grant_failure.dart';
import 'package:unboundchat/services/cloud/cloud_grant_headers.dart';
import 'package:unboundchat/services/cloud/cloud_grant_runtime.dart';
import 'package:unboundchat/services/cloud/cloud_grant_session.dart';
import 'package:unboundchat/services/cloud/service_grant.dart';
import 'package:unboundchat/services/e2e/device_key_store.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'verification failure preserves every consumer diagnostic reason',
    () async {
      final fixture =
          jsonDecode(
                File('test/fixtures/cloud_grant_v1.json').readAsStringSync(),
              )
              as Map<String, dynamic>;
      final key = fixture['publicKey'] as String;
      final logs = <String>[];
      FlutterSecureStorage.setMockInitialValues({});
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final verifier = CloudGrantVerifier(keys: {'test-v1': key});
      const invalid = 'private-invalid-grant-canary';
      final verifierFailure = allOf(
        contains('failureCategory=FormatException'),
        contains('errorCode=unknown_general'),
        isNot(contains('reason=')),
      );

      Future<String> rejected() async {
        await verifier.verifyForDisplay(
          invalid,
          deviceKey: key,
          now: DateTime.now(),
        );
        fail('Invalid grant unexpectedly verified');
      }

      List<String> failures() => logs
          .where(
            (line) =>
                line.contains('subscription.cloud_verify.failed') ||
                line.contains('subscription.cloud_refresh.degraded'),
          )
          .toList();

      // Refresh propagates the verifier's reporter marker without another event.
      final session = CloudGrantSession(
        fetch: () async => invalid,
        deviceKey: () async => key,
        verifier: verifier,
        cache: CloudGrantCache(key: 'verification-diagnostics'),
      );
      addTearDown(session.dispose);
      await session.refresh();
      expect(session.headers(), isEmpty);
      expect(failures(), hasLength(1));
      expect(failures().single, verifierFailure);
      expect(failures().single, contains('check=encoding'));

      // Cached verification has the bounded storage reporter and cache boundary.
      logs.clear();
      await session.cache.write(invalid);
      await session.initialize();
      final cached = failures();
      expect(cached, hasLength(4));
      expect(cached[0], verifierFailure);
      expect(cached[1], contains('reason=cache_verify'));
      expect(cached[2], contains('reason=cache_read'));
      expect(cached[3], verifierFailure);
      expect(session.headers(), isEmpty);

      logs.clear();
      expect(await cloudGrantHeaders(rejected), isEmpty);
      expect(failures(), hasLength(2));
      expect(failures()[0], verifierFailure);
      expect(failures()[1], contains('reason=request_header'));

      // The headless reader needs configured build keys, supplied by the test
      // command from this public fixture, and existing device authority.
      if (configuredCloudGrantKeys().isNotEmpty) {
        await DeviceKeyStore(
          identity: const LocalDataIdentity.guest(),
        ).loadOrCreate();
        await CloudGrantCache(
          key: 'unboundchat.guest.cloud_grant_v1',
        ).write(invalid);
        logs.clear();
        expect(await readCachedCloudGrant(), isNull);
        expect(failures(), hasLength(2));
        expect(failures()[0], verifierFailure);
        expect(failures()[1], contains('reason=cached_header'));
      }
      expect(logs.join(), isNot(contains(invalid)));

      // Pin the marker on the actual verifier output as well as its consumers.
      await expectLater(
        rejected(),
        throwsA(isA<CloudGrantVerificationFailure>()),
      );
    },
  );
}
