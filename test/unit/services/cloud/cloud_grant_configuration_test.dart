// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/cloud/cloud_grant_client.dart';
import 'package:unboundchat/services/cloud/cloud_grant_configuration.dart';
import 'package:unboundchat/services/cloud/cloud_grant_runtime.dart';
import 'package:unboundchat/services/cloud/cloud_grant_session.dart';
import 'package:unboundchat/services/cloud/service_grant.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

final class _Signer implements CloudDeviceSigner {
  _Signer(this.key);
  final String key;
  @override
  Future<String> publicKey() async => key;
  @override
  Future<List<int>> sign(List<int> message) async => List.filled(64, 0);
}

final class _FailingTransport implements CloudGrantTransport {
  _FailingTransport(this.error);
  final Object error;
  int calls = 0;
  @override
  Future<Map<String, dynamic>> post(
    String route,
    Map<String, dynamic> body,
  ) async {
    calls++;
    throw error;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fixture =
      jsonDecode(File('test/fixtures/cloud_grant_v1.json').readAsStringSync())
          as Map<String, dynamic>;
  final key = fixture['publicKey'] as String;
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

  for (final raw in [
    '{}',
    '{"test-v1":"private-key-canary"}',
    'not-json',
    '[]',
    '{"test-v1":7}',
    '{"test-v1":"AA"}',
  ]) {
    testWidgets(
      'configuration $raw never acquires or retries when unavailable',
      (tester) async {
        final config = CloudGrantConfiguration.parse(raw);
        final malformed = raw != '{}';
        expect(
          config.state,
          malformed
              ? CloudGrantConfigurationState.invalid
              : CloudGrantConfigurationState.unconfigured,
        );
        var transports = 0;
        var ownerChecks = 0;
        for (var owner = 0; owner < 2; owner++) {
          final runtime = CloudGrantRuntime(
            identity: const LocalDataIdentity.guest(),
            requireCurrent: () {
              ownerChecks++;
            },
            configuration: config,
            transportFactory: (_) {
              transports++;
              throw StateError('transport must not be constructed');
            },
          );
          final plans = <CloudPlanState>[];
          final listener = runtime.session.changes.listen(plans.add);
          await runtime.session.initialize();
          await runtime.session.refresh();
          await runtime.session.refreshAfterStoreChange();
          await tester.pump(const Duration(minutes: 5));
          runtime.session.setActive(false);
          runtime.session.setActive(true);
          await tester.pump(const Duration(minutes: 5));
          expect(runtime.session.current.plan, CloudCurrentPlan.free);
          expect(runtime.session.headers(), isEmpty);
          expect(runtime.token(), isNull);
          expect(plans, isNotEmpty);
          expect(
            plans.every((state) => state.plan == CloudCurrentPlan.free),
            isTrue,
          );
          unawaited(listener.cancel());
          runtime.dispose();
        }
        expect(transports, 0);
        expect(ownerChecks, 0);
        final faults = logs.where(
          (line) => line.contains(' WARNING ') || line.contains(' ERROR '),
        );
        if (malformed) {
          expect(faults, hasLength(1));
          expect(faults.single, contains(' ERROR '));
          expect(
            faults.single,
            contains('subscription.cloud_grant_config.failed'),
          );
          expect(
            faults.single,
            contains('errorCode=${AppErrorCode.cloudGrantConfigInvalid}'),
          );
          expect(faults.single, contains('errorRuntimeType='));
        } else {
          expect(faults, isEmpty);
          final info = logs.where(
            (line) => line.contains('subscription.cloud_grant_config.observed'),
          );
          expect(info, hasLength(1));
          expect(info.single, contains('state=unconfigured'));
          expect(info.single, contains(' INFO '));
        }
        expect(logs.join(), isNot(contains('private-key-canary')));
        expect(
          logs.join(),
          isNot(contains('subscription.cloud_refresh.started')),
        );
      },
    );
  }

  test('configured keys are validated synchronously and copied', () {
    final keys = {'test-v1': key};
    final config = CloudGrantConfiguration.fromKeys(keys);
    keys.clear();
    expect(config.canAcquire, isTrue);
    expect(config.keys, {'test-v1': key});
    expect(() => config.keys.clear(), throwsUnsupportedError);
  });

  CloudGrantSession session(
    Future<String> Function() fetch, {
    Duration? budget,
  }) => CloudGrantSession(
    fetch: fetch,
    deviceKey: () async => key,
    verifier: CloudGrantVerifier(keys: {'test-v1': key}),
    cache: CloudGrantCache(key: 'config-test'),
    budget: budget ?? const Duration(seconds: 45),
  );

  for (final timeout in [false, true]) {
    test(
      'client transport ${timeout ? 'timeout' : 'failure'} is reported once per refresh',
      () async {
        final transport = _FailingTransport(
          timeout
              ? TimeoutException('private-transport-canary')
              : StateError('private-transport-canary'),
        );
        final client = CloudGrantClient(
          transport: transport,
          signer: _Signer(key),
        );
        final value = session(
          () async =>
              (await client.execute(CloudOperation.enroll))['grant'] as String,
        );
        addTearDown(value.dispose);
        for (var attempt = 1; attempt <= 3; attempt++) {
          await value.refresh();
          expect(transport.calls, attempt);
          final outcomes = logs.where(
            (line) => line.contains(' WARNING ') || line.contains(' ERROR '),
          );
          expect(outcomes, hasLength(attempt));
          expect(
            outcomes.last,
            contains(
              timeout
                  ? 'subscription.cloud_operation.timed_out'
                  : 'subscription.cloud_operation.failed',
            ),
          );
          expect(outcomes.last, contains('errorCode='));
          expect(value.current.plan, CloudCurrentPlan.free);
          expect(value.headers(), isEmpty);
        }
        expect(logs.join(), isNot(contains('private-transport-canary')));
      },
    );
  }

  test(
    'verifier failure retains its specific diagnostic without duplicates',
    () async {
      final value = session(() async => 'private-grant-canary');
      addTearDown(value.dispose);
      await value.refresh();
      final outcomes = logs.where(
        (line) => line.contains(' WARNING ') || line.contains(' ERROR '),
      );
      expect(outcomes, hasLength(1));
      expect(outcomes.single, contains('subscription.cloud_verify.failed'));
      expect(value.current.plan, CloudCurrentPlan.free);
      expect(value.headers(), isEmpty);
      expect(logs.join(), isNot(contains('private-grant-canary')));
    },
  );

  test('session deadline reports one unknown outcome', () async {
    final pending = Completer<String>();
    final value = session(
      () => pending.future,
      budget: const Duration(milliseconds: 10),
    );
    addTearDown(value.dispose);
    await value.refresh();
    final outcomes = logs.where(
      (line) => line.contains(' WARNING ') || line.contains(' ERROR '),
    );
    expect(outcomes, hasLength(1));
    expect(outcomes.single, contains('subscription.cloud_refresh.timed_out'));
    expect(value.current.plan, CloudCurrentPlan.free);
    pending.completeError(StateError('private-late-canary'));
    await Future<void>.delayed(Duration.zero);
    expect(outcomes, hasLength(1));
    expect(logs.join(), isNot(contains('private-late-canary')));
  });
}
