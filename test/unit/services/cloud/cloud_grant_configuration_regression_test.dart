// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/cloud/cloud_grant_runtime.dart';
import 'package:unboundchat/services/cloud/cloud_grant_session.dart';
import 'package:unboundchat/services/cloud/service_grant.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final logs = <String>[];
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    logs.clear();
    AppLogger.instance.installSessionSink(logs.add);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.marko.unboundchat/hermes_fcm/methods'),
          (_) async => <Object>[],
        );
  });
  tearDown(AppLogger.instance.clearSessionSink);

  test(
    'empty build keys report once across owners and refresh triggers',
    () async {
      for (var owner = 0; owner < 2; owner++) {
        final runtime = CloudGrantRuntime(
          identity: const LocalDataIdentity.guest(),
          requireCurrent: () {},
        );
        addTearDown(runtime.dispose);
        final plans = <CloudCurrentPlan>[];
        final listener = runtime.session.changes.listen(
          (state) => plans.add(state.plan),
        );
        addTearDown(listener.cancel);
        await runtime.session.initialize();
        for (var attempt = 0; attempt < 3; attempt++) {
          await runtime.session.refresh();
        }
        runtime.session.setActive(false);
        runtime.session.setActive(true);
        await runtime.session.refresh();
        expect(runtime.session.current.plan, CloudCurrentPlan.free);
        expect(runtime.token(), isNull);
        expect(runtime.session.headers(), isEmpty);
        expect(plans, isNotEmpty);
        expect(plans, everyElement(CloudCurrentPlan.free));
      }
      expect(
        logs.where(
          (line) => line.contains(' WARNING ') || line.contains(' ERROR '),
        ),
        isEmpty,
      );
      final observed = logs.where(
        (line) => line.contains('subscription.cloud_grant_config.observed'),
      );
      expect(observed, hasLength(1));
      expect(observed.single, contains('state=unconfigured'));
      expect(observed.single, contains(' INFO '));
      expect(
        logs.where(
          (line) => line.contains('subscription.cloud_refresh.started'),
        ),
        isEmpty,
      );
    },
  );

  test(
    'configured transport failure has one terminal event per attempt',
    () async {
      final fixture =
          jsonDecode(
                File('test/fixtures/cloud_grant_v1.json').readAsStringSync(),
              )
              as Map<String, dynamic>;
      final key = fixture['publicKey'] as String;
      var calls = 0;
      final session = CloudGrantSession(
        fetch: () async {
          calls++;
          throw StateError('private-transport-canary');
        },
        deviceKey: () async => key,
        verifier: CloudGrantVerifier(keys: {'test-v1': key}),
        cache: CloudGrantCache(key: 'regression-cloud'),
      );
      addTearDown(session.dispose);
      for (var attempt = 1; attempt <= 3; attempt++) {
        await session.refresh();
        expect(calls, attempt);
        expect(
          logs.where(
            (line) => line.contains('.degraded') || line.contains('.failed'),
          ),
          hasLength(attempt),
        );
        expect(session.current.plan, CloudCurrentPlan.free);
        expect(session.headers(), isEmpty);
      }
      expect(logs.join(), isNot(contains('private-transport-canary')));
    },
  );
}
