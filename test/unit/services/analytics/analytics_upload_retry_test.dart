// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/utils/log_ref.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/analytics_upload_failure.dart';
import 'package:unboundchat/services/analytics/telemetry_buffer_store.dart';
import 'package:unboundchat/services/analytics/telemetry_token_bucket.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

const _private = 'private_row_and_error_canary';
const _firstId = '00000000-0000-4000-8000-000000000001';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AnalyticsService(emitRemotely: false).setEnabled(true);
    AppLogger.instance.clearSessionSink();
    AppLogger.instance.clearRemoteSink();
  });

  tearDown(() {
    AppLogger.instance.clearSessionSink();
    AppLogger.instance.clearRemoteSink();
  });

  test('database receipt keeps safe codes and says status is unknown', () {
    final failure = AnalyticsUploadFailure.from(
      const PostgrestException(
        message: _private,
        details: _private,
        hint: _private,
        code: '23514',
      ),
    );
    expect(failure.fields['databaseCode']?.encoded, '23514');
    expect(failure.fields['databaseClass']?.encoded, '23');
    expect(failure.httpStatus, 0);
    expect(failure.fields['httpStatusKnown']?.encoded, 'false');
    expect(failure.fields.toString(), isNot(contains(_private)));
  });

  test('PostgREST codes survive; malformed codes and prose do not', () {
    for (final code in ['PGRST204', _private, '23514 $_private', '00235']) {
      final failure = AnalyticsUploadFailure.from(
        PostgrestException(message: _private, code: code),
      );
      expect(failure.httpStatus, 0);
      expect(failure.fields.toString(), isNot(contains(_private)));
      if (code == 'PGRST204') {
        expect(failure.databaseCode, code);
        expect(failure.fields['databaseCode']?.encoded, code);
        expect(failure.databaseClass, isNull);
      }
    }
    final http = AnalyticsUploadFailure.from(
      const PostgrestException(message: _private, code: '503'),
    );
    expect(http.httpStatus, 503);
    expect(http.httpStatusKnown, isTrue);
  });

  test('only known permanent database faults may drop a row', () {
    for (final code in [
      '08006',
      '08P01',
      '40001',
      '40P01',
      '53300',
      '55P03',
      '57014',
      '57P01',
      'XX000',
      'PGRST000',
      'PGRST003',
      'PGRST204',
      '429',
      '503',
    ]) {
      final failure = AnalyticsUploadFailure.from(
        PostgrestException(message: _private, code: code),
      );
      expect(failure.isPermanentDatabaseFailure, isFalse, reason: code);
    }
    for (final code in ['23514', '23502', '22P02', '42703', '42501']) {
      final failure = AnalyticsUploadFailure.from(
        PostgrestException(message: _private, code: code),
      );
      expect(failure.isPermanentDatabaseFailure, isTrue, reason: code);
    }
  });

  _testWithTime('saved queue drains after 60 seconds without a manual flush', (
    tester,
  ) async {
    var fail = true;
    final lines = <String>[];
    final calls = <String>[];
    final analytics = _service(tester, calls, () => fail);
    _services.add(analytics);
    await analytics.initialize();
    AppLogger.instance.installSessionSink(lines.add);
    AppLogger.instance.installRemoteSink(analytics);
    addTearDown(analytics.dispose);

    await analytics.logEvent('api_call');
    final id = analytics.pendingLogsForTesting.single['client_row_id'];
    fail = false;
    await tester.elapse(const Duration(seconds: 59));
    expect(calls, [id]);
    await tester.elapse(const Duration(seconds: 1));
    expect(calls, [id, id]);
    expect(analytics.pendingLogsForTesting, isEmpty);
    expect(lines.join('\n'), contains('retryState=scheduled'));
    expect(lines.join('\n'), contains('retryState=attempt'));
    expect(lines.join('\n'), contains('retryState=drained'));
    expect(lines.join('\n'), isNot(contains(_private)));
  });

  _testWithTime('first poison row is dropped on replay three; other 23 drain', (
    tester,
  ) async {
    final now = tester.now();
    final store = _MemoryStore()
      ..encoded = jsonEncode({
        'version': 1,
        'rows': List.generate(24, (i) => _row(i + 1, now)),
      });
    final lines = <String>[];
    final sent = <String>[];
    var firstAttempts = 0;
    final analytics = AnalyticsService(
      emitRemotely: true,
      bufferStore: store,
      clock: tester.now,
      rpc: (_, params) async {
        final id = params['p_client_row_id'] as String;
        if (id == _firstId) {
          firstAttempts++;
          throw const PostgrestException(
            message: _private,
            details: _private,
            hint: _private,
            code: '23514',
          );
        }
        if (params['p_event'] == LogEvents.apiHermesReconciliationObserved.id) {
          sent.add(id);
        }
        return 'recorded';
      },
    );
    _services.add(analytics);
    await analytics.initialize();
    AppLogger.instance.installSessionSink(lines.add);
    AppLogger.instance.installRemoteSink(analytics);
    addTearDown(analytics.dispose);

    await analytics.replayAfterStartup();
    expect(firstAttempts, 1);
    await tester.elapse(const Duration(seconds: 60));
    expect(firstAttempts, 2);
    expect(sent, isEmpty);
    await tester.elapse(const Duration(seconds: 120));
    expect(firstAttempts, 3);
    expect(sent, hasLength(23));
    expect(analytics.pendingLogsForTesting, isEmpty);
    final blocked = lines.singleWhere(
      (line) => line.contains('event=analytics.remote_upload.blocked'),
    );
    expect(blocked, contains('dropped=1'));
    expect(blocked, contains('rowRef=${LogRef.uuid(_firstId).token}'));
    final failures = lines.where(
      (line) => line.contains('event=analytics.remote_upload.degraded'),
    );
    expect(failures, hasLength(3));
    expect(failures.last, contains('databaseCode=23514'));
    expect(failures.last, contains('databaseClass=23'));
    expect(failures.last, contains('httpStatusKnown=false'));
    expect(failures.last, contains('phase=buffer_replay'));
    expect(failures.last, contains('attempted=1'));
    expect(failures.last, contains('attempt=3'));
    expect(lines.join('\n'), isNot(contains(_private)));
    expect(lines.join('\n'), isNot(contains(_firstId)));
    await tester.elapse(const Duration(milliseconds: 250));
    expect(store.encoded, isNull);
  });

  _testWithTime('transient failure keeps all rows through repeated retries', (
    tester,
  ) async {
    final store = _MemoryStore()
      ..encoded = jsonEncode({
        'version': 1,
        'rows': List.generate(24, (i) => _row(i + 1, tester.now())),
      });
    var fail = true;
    final calls = <String>[];
    final analytics = _service(tester, calls, () => fail, store: store);
    _services.add(analytics);
    await analytics.initialize();
    addTearDown(analytics.dispose);
    await analytics.replayAfterStartup();
    final ids = analytics.pendingLogsForTesting
        .map((row) => row['client_row_id'])
        .toList();
    for (final seconds in [60, 120, 240]) {
      await tester.elapse(Duration(seconds: seconds));
      expect(
        analytics.pendingLogsForTesting.map((row) => row['client_row_id']),
        ids,
      );
    }
    expect(calls, hasLength(4));
    fail = false;
    await tester.elapse(const Duration(seconds: 480));
    expect(analytics.pendingLogsForTesting, isEmpty);
  });

  _testWithTime('consent withdrawal stops a scheduled retry', (tester) async {
    final calls = <String>[];
    final lines = <String>[];
    final analytics = _service(tester, calls, () => true);
    _services.add(analytics);
    await analytics.initialize();
    AppLogger.instance.installSessionSink(lines.add);
    await analytics.logEvent('api_call');
    await analytics.setEnabled(false);
    await tester.elapse(const Duration(hours: 1));
    expect(calls, hasLength(1));
    expect(analytics.pendingLogsForTesting, isEmpty);
    expect(lines.join('\n'), contains('reason=consent_withdrawn'));
  });

  for (final code in [
    '08006',
    '40001',
    '55P03',
    '57014',
    '429',
    '503',
    'PGRST204',
  ]) {
    _testWithTime('$code keeps its saved row through four replay failures', (
      time,
    ) async {
      final store = _MemoryStore()
        ..encoded = jsonEncode({
          'version': 1,
          'rows': [_row(1, time.now())],
        });
      final lines = <String>[];
      var calls = 0;
      final analytics = AnalyticsService(
        emitRemotely: true,
        bufferStore: store,
        clock: time.now,
        rpc: (_, params) async {
          calls++;
          throw PostgrestException(message: _private, code: code);
        },
      );
      _services.add(analytics);
      await analytics.initialize();
      AppLogger.instance.installSessionSink(lines.add);
      await analytics.replayAfterStartup();
      for (final seconds in [60, 120, 240]) {
        await time.elapse(Duration(seconds: seconds));
      }
      expect(calls, 4);
      expect(
        analytics.pendingLogsForTesting.map((row) => row['client_row_id']),
        contains(_firstId),
      );
      expect(
        lines.join('\n'),
        isNot(contains('event=analytics.remote_upload.blocked')),
      );
      expect(
        lines.join('\n'),
        contains('databaseCode=${code.length == 3 ? 'unknown' : code}'),
      );
      expect(lines.join('\n'), isNot(contains(_private)));
    });
  }

  _testWithTime('transient fault resets a poison row failure streak', (
    time,
  ) async {
    final store = _MemoryStore()
      ..encoded = jsonEncode({
        'version': 1,
        'rows': [_row(1, time.now())],
      });
    final lines = <String>[];
    var calls = 0;
    final analytics = AnalyticsService(
      emitRemotely: true,
      bufferStore: store,
      clock: time.now,
      rpc: (_, params) async {
        if (params['p_client_row_id'] != _firstId) return 'recorded';
        calls++;
        throw PostgrestException(
          message: _private,
          code: calls == 3 ? '40001' : '23514',
        );
      },
    );
    _services.add(analytics);
    await analytics.initialize();
    AppLogger.instance.installSessionSink(lines.add);
    await analytics.replayAfterStartup();
    for (final seconds in [60, 120, 240, 480]) {
      await time.elapse(Duration(seconds: seconds));
      expect(analytics.pendingLogsForTesting, isNotEmpty);
      expect(
        lines.join('\n'),
        isNot(contains('event=analytics.remote_upload.blocked')),
      );
    }
    await time.elapse(const Duration(seconds: 900));
    expect(calls, 6);
    expect(analytics.pendingLogsForTesting, isEmpty);
    expect(lines.join('\n'), contains('rowFailures=3'));
  });

  _testWithTime('background pauses retry; foreground resumes it', (
    tester,
  ) async {
    var fail = true;
    final calls = <String>[];
    final lines = <String>[];
    final analytics = _service(tester, calls, () => fail);
    _services.add(analytics);
    await analytics.initialize();
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(analytics.dispose);
    await analytics.logEvent('api_call');
    _background();
    await tester.elapse(const Duration(minutes: 5));
    expect(calls, hasLength(1));
    fail = false;
    _foreground();
    await tester.elapse();
    expect(calls, hasLength(2));
    expect(analytics.pendingLogsForTesting, isEmpty);
    expect(lines.join('\n'), contains('reason=background'));
    expect(lines.join('\n'), contains('foreground=false'));
    expect(lines.join('\n'), contains('foreground=true'));
  });

  _testWithTime('retry waits grow, stay capped, and use one timer', (
    tester,
  ) async {
    final calls = <String>[];
    final lines = <String>[];
    final analytics = _service(tester, calls, () => true);
    _services.add(analytics);
    await analytics.initialize();
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(analytics.dispose);
    await analytics.logEvent('api_call');
    for (var i = 0; i < 10; i++) {
      await analytics.logEvent('api_call');
    }
    expect(calls, hasLength(1));
    var count = 1;
    for (final seconds in [60, 120, 240, 480, 900, 900]) {
      await tester.elapse(Duration(seconds: seconds - 1));
      expect(calls, hasLength(count));
      await tester.elapse(const Duration(seconds: 1));
      expect(calls, hasLength(++count));
      expect(analytics.pendingLogsForTesting, hasLength(11));
    }
    final scheduled = lines.where(
      (line) => line.contains('retryState=scheduled'),
    );
    expect(scheduled, hasLength(7));
    expect(scheduled.last, contains('retryAfterMs=900000'));
  });

  _testWithTime('dispose cancels retry and foreground cannot revive it', (
    tester,
  ) async {
    final calls = <String>[];
    final lines = <String>[];
    final store = _MemoryStore();
    final analytics = _service(tester, calls, () => true, store: store);
    _services.add(analytics);
    await analytics.initialize();
    AppLogger.instance.installSessionSink(lines.add);
    await analytics.logEvent('api_call');
    final rowId = analytics.pendingLogsForTesting.single['client_row_id'];
    analytics.dispose();
    await tester.elapse();
    expect(
      (jsonDecode(store.encoded!)['rows'] as List).single['client_row_id'],
      rowId,
    );
    _background();
    _foreground();
    await tester.elapse(const Duration(hours: 1));
    expect(calls, hasLength(1));
    expect(lines.join('\n'), contains('reason=disposed'));
  });

  _testWithTime('replay owner logs a pre-RPC fault and schedules recovery', (
    time,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    var failAdmission = false;
    final admission = TelemetryTokenBucket(
      preferences: prefs,
      clock: () {
        if (failAdmission) throw StateError(_private);
        return time.now();
      },
    );
    final lines = <String>[];
    var offline = true;
    var calls = 0;
    final analytics = AnalyticsService(
      emitRemotely: true,
      bufferStore: _MemoryStore(),
      tokenBucket: admission,
      clock: time.now,
      rpc: (_, params) async {
        calls++;
        if (offline) throw const SocketException(_private);
        return 'recorded';
      },
    );
    _services.add(analytics);
    await analytics.initialize();
    AppLogger.instance.installSessionSink(lines.add);
    await analytics.logEvent('api_call');
    failAdmission = true;
    offline = false;
    await time.elapse(const Duration(seconds: 60));
    expect(calls, 1);
    expect(analytics.pendingLogsForTesting, hasLength(1));
    final receipt = lines.singleWhere(
      (line) =>
          line.contains('event=analytics.remote_upload.degraded') &&
          line.contains('phase=buffer_replay'),
    );
    expect(receipt, contains('event=analytics.remote_upload.degraded'));
    expect(receipt, contains('errorCode=api_unclassified'));
    expect(receipt, contains('errorType='));
    expect(receipt, contains('phase=buffer_replay'));
    expect(receipt, contains('attempted=1'));
    expect(lines.join('\n'), isNot(contains(_private)));
    failAdmission = false;
    await time.elapse(const Duration(seconds: 120));
    expect(calls, 2);
    expect(analytics.pendingLogsForTesting, isEmpty);
  });

  _testWithTime('stalled direct send times out and retries the same row ID', (
    time,
  ) async {
    final first = Completer<String>();
    final lines = <String>[];
    final calls = <String>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      bufferStore: _MemoryStore(),
      clock: time.now,
      remoteReplayDeadline: const Duration(seconds: 1),
      rpc: (_, params) {
        calls.add(params['p_client_row_id'] as String);
        return calls.length == 1 ? first.future : Future.value('duplicate');
      },
    );
    _services.add(analytics);
    await analytics.initialize();
    AppLogger.instance.installSessionSink(lines.add);
    final direct = analytics.logEvent('api_call');
    await time.elapse();
    await time.elapse(const Duration(seconds: 1));
    await direct;
    expect(analytics.pendingLogsForTesting, hasLength(1));
    expect(
      lines.join('\n'),
      contains('event=analytics.remote_upload.timed_out'),
    );
    expect(lines.join('\n'), contains('errorCode=provider_timeout'));
    await time.elapse(const Duration(seconds: 60));
    expect(calls, [calls.first, calls.first]);
    expect(analytics.pendingLogsForTesting, isEmpty);
    first.complete('recorded');
    await time.elapse();
    expect(analytics.pendingLogsForTesting, isEmpty);
  });

  for (final reply in ['recorded', 'error', 'unexpected_result']) {
    _testWithTime('retired startup $reply reply keeps the new row retry', (
      time,
    ) async {
      final store = _MemoryStore()
        ..encoded = jsonEncode({
          'version': 1,
          'rows': [_row(1, time.now())],
        });
      final held = Completer<String>();
      final calls = <String>[];
      String? freshId;
      final analytics = AnalyticsService(
        emitRemotely: true,
        bufferStore: store,
        clock: time.now,
        rpc: (_, params) async {
          final id = params['p_client_row_id'] as String;
          calls.add(id);
          if (id == _firstId) return held.future;
          if (params['p_event'] == _enabledEvent && freshId == null) {
            freshId = id;
            throw const SocketException(_private);
          }
          return 'recorded';
        },
      );
      _services.add(analytics);
      await analytics.initialize();
      final replay = analytics.replayAfterStartup();
      await time.elapse(const Duration(seconds: 2));
      expect(calls, [_firstId]);
      await analytics.setEnabled(false);
      expect(analytics.pendingLogsForTesting, isEmpty);
      await time.elapse(const Duration(seconds: 1));
      await analytics.setEnabled(true);
      expect(freshId, isNotNull);
      await time.elapse(const Duration(seconds: 5));
      if (reply == 'error') {
        held.completeError(const SocketException(_private));
      } else {
        held.complete(reply);
      }
      await replay;

      await time.elapse(const Duration(seconds: 51));
      final saved = (jsonDecode(store.encoded!)['rows'] as List).map(
        (row) => row['client_row_id'],
      );
      expect(saved, contains(freshId));
      expect(saved, isNot(contains(_firstId)));
      await time.elapse(const Duration(seconds: 3));
      expect(calls.where((id) => id == freshId), hasLength(1));
      await time.elapse(const Duration(seconds: 1));
      expect(calls.where((id) => id == freshId), hasLength(2));
      await time.elapse(const Duration(seconds: 837));
      expect(calls.where((id) => id == freshId), hasLength(2));
      expect(calls.where((id) => id == _firstId), hasLength(1));
      expect(analytics.pendingLogsForTesting, isEmpty);
    });
  }

  _testWithTime('retired retry-timer reply still saves the new row', (
    time,
  ) async {
    final store = _MemoryStore();
    final held = Completer<String>();
    final calls = <String>[];
    String? freshId;
    final analytics = AnalyticsService(
      emitRemotely: true,
      bufferStore: store,
      clock: time.now,
      rpc: (_, params) async {
        final id = params['p_client_row_id'] as String;
        calls.add(id);
        if (calls.length == 1) throw const SocketException(_private);
        if (id == calls.first) return held.future;
        if (params['p_event'] == _enabledEvent && freshId == null) {
          freshId = id;
          throw const SocketException(_private);
        }
        return 'recorded';
      },
    );
    _services.add(analytics);
    await analytics.initialize();
    await analytics.logEvent('api_call');
    final oldId = calls.single;
    await time.elapse(const Duration(seconds: 60));
    expect(calls, [oldId, oldId]);
    await analytics.setEnabled(false);
    await time.elapse(const Duration(seconds: 1));
    await analytics.setEnabled(true);
    expect(freshId, isNotNull);
    await time.elapse(const Duration(seconds: 5));
    held.complete('recorded');
    await time.elapse();

    await time.elapse(const Duration(seconds: 1));
    final saved = (jsonDecode(store.encoded!)['rows'] as List).map(
      (row) => row['client_row_id'],
    );
    expect(saved, [freshId]);
    await time.elapse(const Duration(seconds: 53));
    expect(calls.where((id) => id == freshId), hasLength(1));
    await time.elapse(const Duration(seconds: 1));
    expect(calls.where((id) => id == freshId), hasLength(2));
    expect(calls.where((id) => id == oldId), hasLength(2));
    expect(analytics.pendingLogsForTesting, isEmpty);
  });
}

const _enabledEvent = 'analytics.analytics_enabled.emitted';

AnalyticsService _service(
  _TestClock tester,
  List<String> calls,
  bool Function() fail, {
  TelemetryBufferStore? store,
}) => AnalyticsService(
  emitRemotely: true,
  bufferStore: store ?? _MemoryStore(),
  clock: tester.now,
  rpc: (_, params) async {
    calls.add(params['p_client_row_id'] as String);
    if (fail()) throw const SocketException(_private);
    return 'recorded';
  },
);

Map<String, dynamic> _row(int index, DateTime at) => {
  'level': 'error',
  'event': LogEvents.apiHermesReconciliationObserved.id,
  'error_code': null,
  'fields': {'reason': _private},
  'stack_digest': null,
  'session_id': null,
  'client_row_id':
      '00000000-0000-4000-8000-${index.toString().padLeft(12, '0')}',
  'device_id': 'persisted-device',
  'device_model': _private,
  'os_version': _private,
  'app_version': '1.5.90+475',
  'buffered_at': at.toUtc().toIso8601String(),
};

final class _MemoryStore implements TelemetryBufferStore {
  String? encoded;
  @override
  Future<String?> read() async => encoded;
  @override
  Future<void> write(String value) async => encoded = value;
  @override
  Future<void> delete() async => encoded = null;
}

final _services = <AnalyticsService>[];
final _binding = TestWidgetsFlutterBinding.ensureInitialized();

void _testWithTime(String name, Future<void> Function(_TestClock time) body) {
  test(name, () async {
    final time = _TestClock();
    await runZoned(
      () async {
        try {
          await body(time);
        } finally {
          for (final service in _services) {
            await service.persistBufferForTesting();
            service.dispose();
          }
          _services.clear();
        }
      },
      // Only time is fake. Real microtasks let the shared persistence queue
      // settle between tests instead of belonging to a retired widget clock.
      zoneSpecification: ZoneSpecification(createTimer: time.createTimer),
    );
  });
}

final class _TestClock {
  DateTime _now = DateTime.utc(2026, 10, 24);
  final timers = <_TestTimer>[];
  DateTime now() => _now;

  Timer createTimer(
    Zone self,
    ZoneDelegate parent,
    Zone zone,
    Duration wait,
    void Function() callback,
  ) {
    final timer = _TestTimer(_now.add(wait), zone.bindCallback(callback));
    timers.add(timer);
    return timer;
  }

  Future<void> elapse([Duration duration = Duration.zero]) async {
    final end = _now.add(duration);
    while (true) {
      timers.removeWhere((timer) => !timer.isActive);
      timers.sort((a, b) => a.due.compareTo(b.due));
      if (timers.isEmpty || timers.first.due.isAfter(end)) break;
      final timer = timers.removeAt(0);
      _now = timer.due;
      timer.fire();
      await Zone.root.run(() => Future<void>.delayed(Duration.zero));
    }
    _now = end;
    await Zone.root.run(() => Future<void>.delayed(Duration.zero));
  }
}

final class _TestTimer implements Timer {
  _TestTimer(this.due, this.callback);
  final DateTime due;
  final void Function() callback;
  @override
  bool isActive = true;
  @override
  int tick = 0;
  @override
  void cancel() => isActive = false;
  void fire() {
    if (!isActive) return;
    isActive = false;
    tick++;
    callback();
  }
}

void _background() {
  for (final state in [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
  ]) {
    _binding.handleAppLifecycleStateChanged(state);
  }
}

void _foreground() {
  for (final state in [
    AppLifecycleState.hidden,
    AppLifecycleState.inactive,
    AppLifecycleState.resumed,
  ]) {
    _binding.handleAppLifecycleStateChanged(state);
  }
}
