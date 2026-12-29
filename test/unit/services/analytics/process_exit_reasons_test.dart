// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/analytics/process_exit_reasons.dart';

import 'low_memory_exit_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(
    MethodChannelProcessExitReasonSource.channelName,
  );
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('reads only the native numeric process identity', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'currentProcessFingerprint');
      expect(call.arguments, isNull);
      return {
        'pid': 101,
        'startElapsedRealtimeMs': 5000,
        'bootCount': 3,
        'description': 'private text is never retained',
      };
    });
    final fingerprint = await const MethodChannelProcessExitReasonSource()
        .currentProcessFingerprint();
    expect(
      fingerprint,
      const ProcessFingerprint(
        pid: 101,
        startElapsedRealtimeMs: 5000,
        bootCount: 3,
      ),
    );
    expect(fingerprint?.toMap(), {
      'pid': 101,
      'startElapsedRealtimeMs': 5000,
      'bootCount': 3,
    });
  });

  test('unsupported native fingerprint is absent', () async {
    messenger.setMockMethodCallHandler(channel, (_) async => null);
    expect(
      await const MethodChannelProcessExitReasonSource()
          .currentProcessFingerprint(),
      isNull,
    );
  });

  test('malformed identities cannot match another process', () {
    for (final raw in [
      '101',
      <String, int>{},
      {'pid': 101, 'startElapsedRealtimeMs': 5000},
      {'pid': 0, 'startElapsedRealtimeMs': 5000, 'bootCount': 3},
      {'pid': 101, 'startElapsedRealtimeMs': -1, 'bootCount': 3},
      {'pid': 101, 'startElapsedRealtimeMs': 5000, 'bootCount': -1},
      {'pid': '101', 'startElapsedRealtimeMs': 5000, 'bootCount': 3},
    ]) {
      expect(ProcessFingerprint.fromMap(raw), isNull);
    }
  });

  test('a malformed native fingerprint reply surfaces to the caller', () async {
    messenger.setMockMethodCallHandler(channel, (_) async => {'pid': 101});
    await expectLater(
      const MethodChannelProcessExitReasonSource().currentProcessFingerprint(),
      throwsFormatException,
    );
  });

  test('fingerprint native failure surfaces to its caller', () async {
    messenger.setMockMethodCallHandler(channel, (_) async {
      throw PlatformException(code: 'unavailable');
    });
    await expectLater(
      const MethodChannelProcessExitReasonSource().currentProcessFingerprint(),
      throwsA(isA<PlatformException>()),
    );
  });

  test('maps native codes and drops everything but numbers', () async {
    MethodCall? call;
    messenger.setMockMethodCallHandler(channel, (received) async {
      call = received;
      return {
        'supported': true,
        'records': [
          {
            'reason': 10,
            'importance': 100,
            'status': 0,
            'timestampMs': 2000,
            'pssKb': 0,
            'pid': 5843,
            'description': 'swipe user@example.com /data/secret',
          },
          {
            'reason': 16,
            'importance': 400,
            'status': 15,
            'timestampMs': 5000,
            'pssKb': 2048 * 1024,
            'pid': -1,
          },
          {'reason': 4, 'importance': 125, 'status': 6, 'timestampMs': 900},
          {'reason': 99, 'importance': 7, 'timestampMs': 3000},
          {'reason': 'crash', 'timestampMs': 4000},
        ],
      };
    });

    final records = await const MethodChannelProcessExitReasonSource()
        .recentSince(1000);

    expect(call?.method, 'recentExitReasons');
    expect(call?.arguments, {'sinceMs': 1000});
    expect(records!.map((r) => r.reason), [
      'package_updated',
      'unrecognized',
      'user_requested',
    ]);
    expect(records.map((r) => r.importance), [
      'cached',
      'unrecognized',
      'foreground',
    ]);
    expect(records.first.status, 15);
    expect(processPssBucket(records.first.pssKb), 'gte_1gb');
    expect(records.last.pssKb, 0);
    expect(records.last.pid, 5843);
    expect(records.first.pid, isNull);
    expect(records[1].pid, isNull);
  });

  test('Android 16 history maps LOW_MEMORY and keeps newest first', () async {
    final reply = lowMemoryExitReply(killedAtMs: 100000000);
    final raw = (reply['records'] as List).cast<Map<String, Object>>();
    expect(raw, hasLength(17));
    expect(
      raw.where((r) => r['processName'] != 'com.marko.unboundchat'),
      hasLength(2),
    );
    expect(raw.where((r) => r['reason'] == 8), hasLength(1));
    messenger.setMockMethodCallHandler(channel, (_) async => reply);
    final records = await const MethodChannelProcessExitReasonSource()
        .recentSince(100000000 - 18105);
    expect(records, hasLength(2));
    expect(records!.map((r) => r.reason), ['low_memory', 'low_memory']);
    expect(records.map((r) => r.importance), ['cached', 'cached']);
    expect(records.map((r) => r.timestampMs), [100000000, 99999995]);
  });

  test(
    'native channel filters sibling processes before numeric projection',
    () {
      final native = File(
        'android/app/src/main/kotlin/com/marko/unboundchat/'
        'ProcessExitReasonsChannel.kt',
      ).readAsStringSync();
      expect(
        native,
        contains(
          '.filter { it.processName == packageName && it.timestamp > sinceMs }',
        ),
      );
      expect(native.indexOf('.filter {'), lessThan(native.indexOf('.map {')));
      expect(native, contains('"pid" to it.pid'));
    },
  );

  test('below API 30 the source reports unsupported', () async {
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => {'supported': false},
    );
    expect(
      await const MethodChannelProcessExitReasonSource().recentSince(null),
      isNull,
    );
  });

  test('a native failure surfaces to the caller', () async {
    messenger.setMockMethodCallHandler(channel, (_) async {
      throw PlatformException(code: 'unavailable');
    });
    await expectLater(
      const MethodChannelProcessExitReasonSource().recentSince(null),
      throwsA(isA<PlatformException>()),
    );
  });

  test('every documented reason has its constant-name token', () {
    expect(List.generate(17, processExitReasonToken), [
      'unknown',
      'exit_self',
      'signaled',
      'low_memory',
      'crash',
      'crash_native',
      'anr',
      'initialization_failure',
      'permission_change',
      'excessive_resource_usage',
      'user_requested',
      'user_stopped',
      'dependency_died',
      'other',
      'freezer',
      'package_state_change',
      'package_updated',
    ]);
  });

  test('only a crash or ANR counts as crash evidence', () {
    final crashes = List.generate(
      17,
      processExitReasonToken,
    ).where(isProcessExitCrash);
    expect(crashes, ['crash', 'crash_native', 'anr']);
    expect(isProcessExitCrash(null), isFalse);
  });

  test('requested stops are exactly the user, permission and package ones', () {
    final requested = List.generate(
      17,
      processExitReasonToken,
    ).where(isRequestedProcessStop);
    expect(requested, [
      'permission_change',
      'user_requested',
      'user_stopped',
      'package_state_change',
      'package_updated',
    ]);
    expect(isRequestedProcessStop(null), isFalse);
    expect(isRequestedProcessStop('unrecognized'), isFalse);
  });
}
