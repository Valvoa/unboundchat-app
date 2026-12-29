// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/telemetry_buffer_store.dart';
import 'package:unboundchat/services/analytics/telemetry_token_bucket.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

const _private = 'private_storage_failure_canary';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AnalyticsService(emitRemotely: false).setEnabled(true);
    AppLogger.instance.clearRemoteSink();
    AppLogger.instance.clearSessionSink();
  });
  tearDown(() => AppLogger.instance.clearSessionSink());

  for (final replay in [false, true]) {
    test('bucket persistence failure is contained: replay=$replay', () async {
      final previous = SharedPreferencesStorePlatform.instance;
      final storage = _FailingBucketStore();
      SharedPreferencesStorePlatform.instance = storage;
      addTearDown(() => SharedPreferencesStorePlatform.instance = previous);
      var now = DateTime.utc(2026, 11, 9);
      final bucket = TelemetryTokenBucket(
        preferences: await SharedPreferences.getInstance(),
        clock: () => now,
        refillTokensPerHour: 0,
      );
      final lines = <String>[];
      final calls = <String>[];
      var offline = replay;
      final analytics = AnalyticsService(
        emitRemotely: true,
        tokenBucket: bucket,
        bufferStore: _MemoryStore(),
        clock: () => now,
        rpc: (_, params) async {
          calls.add(params['p_client_row_id'] as String);
          if (offline) throw const SocketException(_private);
          return 'recorded';
        },
      );
      await analytics.initialize();
      addTearDown(analytics.dispose);
      AppLogger.instance.installSessionSink(lines.add);
      String? savedId;
      if (replay) {
        await analytics.logEvent('api_call');
        savedId =
            analytics.pendingLogsForTesting.single['client_row_id'] as String;
        offline = false;
      }
      for (var i = 0; i < (replay ? 8 : 9); i++) {
        expect(await bucket.tryConsume(), isTrue);
      }
      lines.clear();
      calls.clear();
      storage.fail = true;
      // Admission's tenth consumption must persist before any remote call.
      now = now.add(const Duration(seconds: 61));
      if (replay) {
        await analytics.flushForTesting();
      } else {
        await analytics.logEvent('api_call');
      }
      expect(storage.failures, 1);
      expect(calls, isEmpty);
      expect(analytics.pendingLogsForTesting, hasLength(1));
      final id = analytics.pendingLogsForTesting.single['client_row_id'];
      if (replay) expect(id, savedId);
      final receipt = lines.singleWhere(
        (line) => line.contains('event=analytics.remote_upload.degraded'),
      );
      expect(receipt, contains('phase=${replay ? 'buffer_replay' : 'direct'}'));
      expect(receipt, contains('errorType='));
      expect(receipt, contains('errorCode=api_unclassified'));
      expect(lines.join('\n'), isNot(contains(_private)));

      storage.fail = false;
      now = now.add(const Duration(minutes: 3));
      await analytics.flushForTesting();
      expect(calls, [id]);
      expect(analytics.pendingLogsForTesting, isEmpty);
    });
  }
}

class _FailingBucketStore extends InMemorySharedPreferencesStore {
  _FailingBucketStore() : super.empty();
  bool fail = false;
  int failures = 0;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (fail && key.endsWith(TelemetryTokenBucket.statePreferenceKey)) {
      failures++;
      throw StateError(_private);
    }
    return super.setValue(valueType, key, value);
  }
}

class _MemoryStore implements TelemetryBufferStore {
  String? encoded;
  @override
  Future<String?> read() async => encoded;
  @override
  Future<void> write(String value) async => encoded = value;
  @override
  Future<void> delete() async => encoded = null;
}
