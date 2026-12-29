// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/hermes/hermes_android_fcm.dart';
import 'package:unboundchat/services/hermes/hermes_native_wake_log.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> logs;
  setUp(() {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() {
    AppLogger.instance.clearSessionSink();
    debugDefaultTargetPlatformOverride = null;
  });

  test(
    'outbound worker failures survive process death in exported counters',
    () {
      for (final reason in [
        'outbox_schedule_failed',
        'outbox_device_locked',
        'outbox_worker_started',
        'outbox_engine_failed',
        'outbox_worker_timed_out',
        'outbox_worker_ok',
        'outbox_worker_retry',
        'outbox_worker_interrupted',
      ]) {
        recordHermesNativeWakeCounters([
          {
            'outcome': 'native_wake',
            'reason': reason,
            'count': 2,
            'timestampMs': 1234,
          },
        ]);
        expect(logs.join(), contains('reason=$reason'));
      }
      expect(logs.join(), contains('count=2'));
    },
  );

  test(
    'foreground bridge drains native reason counters with counts and last time',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final platform = _StoredCounters();
      final bridge = HermesAndroidFcmBridge(
        platform: platform,
        observePreviewOutcomesForTesting: true,
      );
      addTearDown(bridge.dispose);
      await bridge.outcomeDrain;
      expect(platform.records, isEmpty);
      for (final reason in [
        'payload_invalid',
        'binding_unknown',
        'context_empty',
        'app_foreground',
        'channel_disabled',
        'posted',
        'direct_boot_received',
        'direct_boot_posted',
        'direct_boot_cancelled',
        'direct_boot_recovery_started',
        'direct_boot_recovery_ok',
        'direct_boot_failed',
        'direct_boot_recovery_failed',
      ]) {
        final line = logs.singleWhere(
          (line) => line.contains('reason=$reason'),
        );
        expect(
          line,
          contains(
            reason == 'posted' ||
                    (reason.startsWith('direct_boot_') &&
                        !reason.endsWith('failed'))
                ? 'api.e2e_native_wake.ok'
                : 'api.e2e_native_wake.degraded',
          ),
        );
        expect(line, contains('count=3'));
        expect(line, contains('timestampMs=1234'));
        if (reason != 'posted' &&
            reason != 'app_foreground' &&
            (!reason.startsWith('direct_boot_') || reason.endsWith('failed'))) {
          expect(line, contains('errorRuntimeType=StateError'));
          expect(line, contains('errorCode=e2e_wake_rejected'));
        }
      }
      expect(logs.join(), isNot(contains('PRIVATE_BINDING')));
      final count = logs.length;
      await bridge.drainPreviewOutcomes();
      expect(logs, hasLength(count));
    },
  );

  test(
    'device-protected counters survive a full preceding native drain',
    () async {
      final platform = _StoredCounters()
        ..records = [
          for (var i = 0; i < 40; i++) null,
          {
            'outcome': 'native_wake',
            'reason': 'direct_boot_cancelled',
            'count': 1,
            'timestampMs': 4567,
          },
        ];
      final bridge = HermesAndroidFcmBridge(platform: platform);
      addTearDown(bridge.dispose);
      await bridge.drainPreviewOutcomes();
      expect(logs.single, contains('reason=direct_boot_cancelled'));
    },
  );

  test('native recovery timeout exports a distinct timeout event', () async {
    final platform = _StoredCounters()
      ..records = [
        {
          'outcome': 'native_wake',
          'reason': 'direct_boot_recovery_timed_out',
          'count': 1,
          'timestampMs': 4567,
        },
      ];
    final bridge = HermesAndroidFcmBridge(platform: platform);
    addTearDown(bridge.dispose);
    await bridge.drainPreviewOutcomes();
    expect(logs.single, contains('event=api.e2e_wake.timed_out'));
    expect(logs.single, contains('errorRuntimeType=TimeoutException'));
    expect(logs.single, contains('errorCode=e2e_wake_failed'));
  });

  test(
    'native counters reject unknown reasons and invalid counts without logging data',
    () async {
      final platform = _StoredCounters()
        ..records = [
          {
            'outcome': 'native_wake',
            'reason': 'PRIVATE_BINDING',
            'count': 2,
            'timestampMs': 1,
          },
          {
            'outcome': 'native_wake',
            'reason': 'binding_unknown',
            'count': -1,
            'timestampMs': 1,
          },
          {
            'outcome': 'native_wake',
            'reason': 'binding_unknown',
            'count': 'PRIVATE_BINDING',
            'timestampMs': 1,
          },
        ];
      final bridge = HermesAndroidFcmBridge(platform: platform);
      addTearDown(bridge.dispose);
      await bridge.drainPreviewOutcomes();
      expect(logs, isEmpty);
    },
  );
}

class _StoredCounters implements HermesAndroidFcmPlatform {
  List<Object?> records = [
    for (final reason in [
      'payload_invalid',
      'binding_unknown',
      'context_empty',
      'app_foreground',
      'channel_disabled',
      'posted',
      'direct_boot_received',
      'direct_boot_posted',
      'direct_boot_cancelled',
      'direct_boot_recovery_started',
      'direct_boot_recovery_ok',
      'direct_boot_failed',
      'direct_boot_recovery_failed',
    ])
      {
        'outcome': 'native_wake',
        'reason': reason,
        'count': 3,
        'timestampMs': 1234,
      },
  ];
  @override
  Stream<Object?> get events => const Stream.empty();
  @override
  Future<Object?> invokeMethod(String method, [Object? arguments]) async {
    if (method != 'drainPreviewOutcomes') return <Object?>[];
    final drained = records;
    records = [];
    return drained;
  }

  @override
  Future<void> dispose() async {}
}
