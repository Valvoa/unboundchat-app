// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/engagement_analytics_service.dart';
import 'package:unboundchat/services/analytics/telemetry_buffer_store.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'analytics_platform_fix_applied': true,
    });
    await AnalyticsService(emitRemotely: false).setEnabled(true);
  });

  for (final persist in [true, false]) {
    test(
      'live retention prunes before ${persist ? 'persistence' : 'upload'}',
      () async {
        var now = DateTime.utc(2026, 7, 1);
        var offline = true;
        final sent = <String>[];
        final logs = <String>[];
        final store = _MemoryStore();
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final analytics = AnalyticsService(
          emitRemotely: true,
          clock: () => now,
          bufferStore: store,
          rpc: (_, parameters) async {
            if (offline) throw const SocketException('offline');
            sent.add(parameters['p_event'] as String);
            return 'recorded';
          },
        );
        addTearDown(analytics.dispose);
        await analytics.initialize();
        await analytics.logEvent('api.expired.observed');
        await analytics.persistBufferForTesting();
        now = now.add(AnalyticsService.bufferMaxAge);
        await analytics.persistBufferForTesting();
        expect(analytics.pendingLogsForTesting, hasLength(1));
        now = now.add(const Duration(seconds: 1));
        if (persist) {
          await analytics.persistBufferForTesting();
          expect(store.encoded, isNull);
        } else {
          offline = false;
          analytics.clearRemoteCooldownForTesting();
          await analytics.flushForTesting();
          expect(sent, isEmpty);
        }
        expect(analytics.pendingLogsForTesting, isEmpty);
        expect(logs.join('\n'), contains('droppedByAge=1'));
      },
    );
  }

  test('retention is rechecked after a queued persistence wait', () async {
    var now = DateTime.utc(2026, 7, 1);
    final store = _MemoryStore();
    final analytics = AnalyticsService(
      emitRemotely: true,
      clock: () => now,
      bufferStore: store,
      rpc: (_, _) async => throw const SocketException('offline'),
    );
    addTearDown(analytics.dispose);
    await analytics.initialize();
    await analytics.logEvent('api.queued.observed');
    store.writeGate = Completer<void>();
    final first = analytics.persistBufferForTesting();
    await store.writeStarted.future;
    final second = analytics.persistBufferForTesting();
    now = now.add(AnalyticsService.bufferMaxAge + const Duration(seconds: 1));
    store.writeGate!.complete();
    await first;
    await second;
    expect(store.encoded, isNull);
    expect(analytics.pendingLogsForTesting, isEmpty);
  });

  test('queued disposal persistence preserves quota drop receipts', () async {
    final store = _MemoryStore()
      ..encoded = jsonEncode({'version': 1, 'rows': [], 'toolFaultDropped': 3});
    final analytics = AnalyticsService(
      emitRemotely: true,
      bufferStore: store,
      rpc: (_, _) async => 'recorded',
    );
    await analytics.initialize();
    analytics.dispose();
    await analytics.persistBufferForTesting();
    expect(jsonDecode(store.encoded!)['toolFaultDropped'], 3);
  });

  test('retention is rechecked between replay RPCs', () async {
    var now = DateTime.utc(2026, 7, 1);
    var offline = true;
    final sent = <String>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      clock: () => now,
      bufferStore: _MemoryStore(),
      rpc: (_, parameters) async {
        if (offline) throw const SocketException('offline');
        sent.add(parameters['p_event'] as String);
        now = now.add(
          AnalyticsService.bufferMaxAge + const Duration(seconds: 1),
        );
        return 'recorded';
      },
    );
    addTearDown(analytics.dispose);
    await analytics.initialize();
    await analytics.logEvent('api.first.observed');
    await analytics.logEvent('api.second.observed');
    offline = false;
    analytics.clearRemoteCooldownForTesting();
    await analytics.flushForTesting();
    expect(sent, ['api.first.observed']);
    expect(analytics.pendingLogsForTesting, isEmpty);
  });

  test('expired rows cannot block admission to a full live buffer', () async {
    var now = DateTime.utc(2026, 7, 1);
    final analytics = AnalyticsService(
      emitRemotely: true,
      clock: () => now,
      bufferStore: _MemoryStore(),
      rpc: (_, _) async => throw const SocketException('offline'),
    );
    addTearDown(analytics.dispose);
    await analytics.initialize();
    for (var i = 0; i < 100; i++) {
      await analytics.logEvent('api.old.observed');
    }
    expect(analytics.pendingLogsForTesting, hasLength(100));
    now = now.add(AnalyticsService.bufferMaxAge + const Duration(seconds: 1));
    await analytics.logEvent('api.fresh.observed');
    expect(
      analytics.pendingLogsForTesting.single['event'],
      'api.fresh.observed',
    );
  });

  for (final endWhileDisabled in [true, false]) {
    test(
      'consent retires session timing: disabled end=$endWhileDisabled',
      () async {
        var now = DateTime.utc(2026, 7, 1);
        final increments = <int>[];
        final analytics = _DeviceAnalytics();
        await analytics.setEnabled(true);
        final engagement = EngagementAnalyticsService(
          analytics: analytics,
          emitRemotely: true,
          clock: () => now,
          rpc: (_, parameters) async {
            if (parameters['p_field'] == 'total_duration_seconds') {
              increments.add(parameters['p_increment'] as int);
            }
            return 'recorded';
          },
        );
        addTearDown(engagement.dispose);
        await engagement.initialize();
        await engagement.onSessionStart();
        now = now.add(const Duration(seconds: 10));
        final withdrawal = analytics.setEnabled(false);
        if (endWhileDisabled) await engagement.onSessionEnd();
        await withdrawal;
        now = now.add(const Duration(hours: 1));
        await analytics.setEnabled(true);
        await engagement.onSessionEnd();
        expect(increments, isEmpty);
        await engagement.onSessionStart();
        now = now.add(const Duration(seconds: 7));
        await engagement.onSessionEnd();
        await engagement.onSessionEnd();
        expect(increments, [7]);
      },
    );
  }
}

class _DeviceAnalytics extends AnalyticsService {
  @override
  String get deviceId => 'anonymous-device';
}

class _MemoryStore implements TelemetryBufferStore {
  String? encoded;
  Completer<void>? writeGate;
  final writeStarted = Completer<void>();
  @override
  Future<String?> read() async => encoded;
  @override
  Future<void> write(String value) async {
    if (!writeStarted.isCompleted) writeStarted.complete();
    await writeGate?.future;
    encoded = value;
  }

  @override
  Future<void> delete() async => encoded = null;
}
