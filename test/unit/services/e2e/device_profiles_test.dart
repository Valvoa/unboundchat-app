// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/device_profiles.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> logs;
  setUp(() {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() => AppLogger.instance.clearSessionSink());

  test(
    'old connectors receive one protocol check per refresh and no profile requests',
    () async {
      final calls = <String>[];
      final client = DeviceProfilesClient(
        readLocal: () async => LocalDeviceProfile('PRIVATE HOST', 'linux'),
        request: (op, body) async {
          calls.add(op);
          return {'capabilities': <String>[]};
        },
      );
      await client.negotiate({'capabilities': <String>[]});
      expect(client.local?.name, 'PRIVATE HOST');
      expect(await client.load(), isEmpty);
      expect(calls, ['protocol']);
      expect(await client.load(), isEmpty);
      expect(calls, ['protocol', 'protocol']);
      expect(logs.join(), contains('api.device_profiles.degraded'));
      expect(logs.join(), isNot(contains('PRIVATE HOST')));
    },
  );
  test(
    'unsupported profiles have their own code without a fake exception',
    () async {
      final client = DeviceProfilesClient(
        readLocal: () async => LocalDeviceProfile('PRIVATE HOST', 'linux'),
        request: (_, _) async => {'capabilities': <String>[]},
      );
      await client.load();
      final unsupported = logs.singleWhere(
        (line) => line.contains('stage=unsupported'),
      );
      expect(unsupported, contains('errorCode=device_profiles_unsupported'));
      expect(unsupported, isNot(contains('FormatException')));
      expect(unsupported, isNot(contains('async_read_failed')));
    },
  );

  test(
    'next refresh discovers the last peer upgrade without reconnecting',
    () async {
      var upgraded = false;
      final calls = <String>[];
      final client = DeviceProfilesClient(
        readLocal: () async => LocalDeviceProfile('PRIVATE HOST', 'linux'),
        request: (op, body) async {
          calls.add(op);
          if (op == 'protocol') {
            expect(body['maxVersion'], 3);
            expect(
              body['accept'],
              containsAll([
                'device_profiles_v1',
                'agent_profile_v1',
                'agent_credentials_v1',
                'history_import_v1',
                'trusted_add_code_v1_r6',
                'membership_leave_v1',
              ]),
            );
            return {
              'capabilities': [if (upgraded) deviceProfilesCapability],
            };
          }
          return op == 'device_profiles'
              ? {
                  'devices': [
                    {'id': 'aa' * 16, 'name': 'PRIVATE PEER'},
                  ],
                }
              : {};
        },
      );
      await client.negotiate({'capabilities': <String>[]});
      expect(await client.load(), isEmpty);
      expect(client.supported, isFalse);
      expect(calls, ['protocol']);
      upgraded = true;
      expect((await client.load()).single.name, 'PRIVATE PEER');
      expect(client.supported, isTrue);
      expect(calls, [
        'protocol',
        'protocol',
        'device_profile_set',
        'device_profiles',
      ]);
      await client.load();
      expect(calls.where((op) => op == 'protocol'), hasLength(2));
      expect(
        logs.join(),
        contains('api.device_profiles.observed supported=true'),
      );
      expect(logs.join(), isNot(contains('PRIVATE')));
    },
  );
  for (final error in [
    StateError('PRIVATE PROBE'),
    TimeoutException('PRIVATE PROBE'),
  ]) {
    test(
      'failed protocol recheck preserves fallback and logs ${error.runtimeType}',
      () async {
        final calls = <String>[];
        final client = DeviceProfilesClient(
          readLocal: () async => LocalDeviceProfile('PRIVATE HOST', 'linux'),
          request: (op, body) async {
            calls.add(op);
            throw error;
          },
        );
        await client.negotiate({'capabilities': <String>[]});
        expect(await client.load(), isEmpty);
        expect(client.supported, isFalse);
        expect(calls, ['protocol']);
        expect(
          logs.join(),
          contains(
            error is TimeoutException
                ? 'api.device_profiles.timed_out stage=connect'
                : 'api.device_profiles.degraded stage=connect',
          ),
        );
        expect(logs.join(), contains('errorRuntimeType='));
        expect(logs.join(), contains('errorCode='));
        expect(logs.join(), isNot(contains('PRIVATE')));
      },
    );
  }
  test('publishes once per connection and again only on change', () async {
    var name = 'PRIVATE HOST';
    final calls = <String>[];
    DeviceProfilesClient connect() => DeviceProfilesClient(
      readLocal: () async => LocalDeviceProfile(name, 'linux'),
      request: (op, body) async {
        calls.add(op);
        return op == 'device_profiles' ? {'devices': []} : {};
      },
    );
    final client = connect();
    await client.negotiate({
      'capabilities': ['device_profiles_v1'],
    });
    await client.load();
    await client.load();
    expect(calls.where((op) => op == 'device_profile_set'), hasLength(1));
    name = 'NEW PRIVATE HOST';
    await client.load();
    expect(calls.where((op) => op == 'device_profile_set'), hasLength(2));
    await connect().negotiate({
      'capabilities': ['device_profiles_v1'],
    });
    expect(calls.where((op) => op == 'device_profile_set'), hasLength(3));
    expect(logs.join(), isNot(contains('PRIVATE HOST')));
  });
  testWidgets('protocol recheck is bounded and ignores a late upgrade reply', (
    tester,
  ) async {
    final reply = Completer<Map<String, dynamic>>();
    final calls = <String>[];
    final client = DeviceProfilesClient(
      readLocal: () async => LocalDeviceProfile('PRIVATE HOST', 'linux'),
      request: (op, body) {
        calls.add(op);
        return reply.future;
      },
    );
    await client.negotiate({'capabilities': <String>[]});
    final loading = client.load();
    await tester.pump(const Duration(seconds: 60));
    expect(await loading, isEmpty);
    expect(client.supported, isFalse);
    expect(calls, ['protocol']);
    expect(
      logs.join(),
      contains('api.device_profiles.timed_out stage=connect'),
    );
    expect(logs.join(), contains('errorCode=provider_timeout'));
    reply.complete({
      'capabilities': [deviceProfilesCapability],
    });
    await tester.pump();
    expect(client.supported, isFalse);
    expect(calls, ['protocol']);
  });
  for (final error in [
    StateError('PRIVATE HOST'),
    TimeoutException('PRIVATE HOST'),
  ]) {
    test(
      'failed profile load falls back with typed diagnostics ${error.runtimeType}',
      () async {
        final client = DeviceProfilesClient(
          readLocal: () async => LocalDeviceProfile('PRIVATE HOST', 'linux'),
          request: (op, body) async {
            if (op == 'device_profiles') throw error;
            return {};
          },
        );
        await client.negotiate({
          'capabilities': ['device_profiles_v1'],
        });
        expect(await client.load(), isEmpty);
        expect(
          logs.join(),
          contains(
            error is TimeoutException
                ? 'api.device_profiles.timed_out'
                : 'api.device_profiles.degraded',
          ),
        );
        expect(logs.join(), contains('errorRuntimeType='));
        expect(logs.join(), contains('errorCode='));
        expect(logs.join(), isNot(contains('PRIVATE HOST')));
      },
    );
  }
  test(
    'a failed set retries once on the next trigger and stops after success',
    () async {
      var sends = 0;
      final client = DeviceProfilesClient(
        readLocal: () async => LocalDeviceProfile('PRIVATE SET', 'linux'),
        request: (op, body) async {
          if (op == 'device_profile_set') {
            sends++;
            if (sends == 1) throw StateError('PRIVATE SET');
          }
          return {'devices': []};
        },
      );
      await client.negotiate({
        'capabilities': ['device_profiles_v1'],
      });
      expect(sends, 1);
      await client.load();
      expect(sends, 2);
      await client.load();
      expect(sends, 2);
      expect(logs.join(), contains('api.device_profiles.degraded stage=set'));
      expect(logs.join(), isNot(contains('PRIVATE SET')));
    },
  );
  for (final error in [
    StateError('PRIVATE SET'),
    TimeoutException('PRIVATE SET'),
  ]) {
    test('failed publication has one attempt per natural trigger: '
        '${error.runtimeType}', () async {
      var sends = 0;
      final client = DeviceProfilesClient(
        readLocal: () async => LocalDeviceProfile('PRIVATE SET', 'linux'),
        request: (op, body) async {
          if (op == 'protocol') {
            return {
              'capabilities': [deviceProfilesCapability],
            };
          }
          if (op == 'device_profile_set') {
            sends++;
            throw error;
          }
          return {'devices': []};
        },
      );
      // Support discovery and its publication are one natural trigger.
      await client.load();
      expect(sends, 1);
      await client.load();
      expect(sends, 2);
      expect(
        logs.join(),
        contains(
          error is TimeoutException
              ? 'api.device_profiles.timed_out stage=set'
              : 'api.device_profiles.degraded stage=set',
        ),
      );
      expect(logs.join(), contains('errorRuntimeType='));
      expect(logs.join(), contains('errorCode='));
      expect(logs.join(), isNot(contains('PRIVATE SET')));
    });
  }

  test('concurrent triggers share an in-flight publication', () async {
    final started = Completer<void>();
    final reply = Completer<Map<String, dynamic>>();
    var sends = 0;
    final client = DeviceProfilesClient(
      readLocal: () async => LocalDeviceProfile('PRIVATE SET', 'linux'),
      request: (op, body) {
        if (op == 'device_profile_set') {
          sends++;
          started.complete();
          return reply.future;
        }
        return Future.value({'devices': []});
      },
    );
    final negotiating = client.negotiate({
      'capabilities': [deviceProfilesCapability],
    });
    await started.future;
    final loading = client.load();
    expect(sends, 1);
    reply.complete({});
    await Future.wait([negotiating, loading]);
    await client.load();
    expect(sends, 1);
  });

  test(
    'local I/O failure and malformed remote profiles log fallback outcomes',
    () async {
      final client = DeviceProfilesClient(
        readLocal: () async => throw StateError('PRIVATE LOCAL'),
        request: (op, body) async => {
          'devices': [
            {'id': 'aa' * 16, 'name': 'PRIVATE REMOTE', 'platform': 'invalid'},
          ],
        },
      );
      await client.negotiate({
        'capabilities': ['device_profiles_v1'],
      });
      expect(client.local, isNull);
      expect(await client.load(), isEmpty);
      expect(logs.join(), contains('api.device_profiles.degraded stage=local'));
      expect(logs.join(), contains('api.device_profiles.degraded stage=load'));
      expect(logs.join(), isNot(contains('PRIVATE')));
    },
  );
  test('normalizes names with a Unicode 64 character bound', () {
    expect(LocalDeviceProfile(' \nHOST\u0085 ', 'linux').name, 'HOST');
    expect(LocalDeviceProfile('😀' * 65, 'ios').name.runes.length, 64);
    expect(() => LocalDeviceProfile('\n ', 'linux'), throwsFormatException);
    expect(() => LocalDeviceProfile('name', 'plan9'), throwsFormatException);
  });
}
