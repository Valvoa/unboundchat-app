// SPDX-License-Identifier: MIT
import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/diagnostics_sdk_test_bridge.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/agent/trace/agent_tool_fault.dart';
import 'package:unboundchat/services/analytics/analytics_log_fields.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart'
    as telemetry;
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/analytics/telemetry_buffer_store.dart';
import 'package:unboundchat/services/analytics/telemetry_token_bucket.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AnalyticsService(emitRemotely: false).setEnabled(true);
    FlutterSecureStorage.setMockInitialValues({});
    AppLogger.instance.clearRemoteSink();
    AppLogger.instance.clearSessionSink();
  });

  test(
    'warning storms leave budget for content-free provider failures',
    () async {
      final calls = <Map<String, dynamic>>[];
      final now = DateTime.utc(2026);
      final bucket = TelemetryTokenBucket(
        preferences: await SharedPreferences.getInstance(),
        clock: () => now,
        refillTokensPerHour: 0,
      );
      final analytics = AnalyticsService(
        emitRemotely: true,
        tokenBucket: bucket,
        rpc: (_, parameters) async {
          calls.add(Map<String, dynamic>.from(parameters));
          return 'recorded';
        },
      );
      await analytics.initialize();
      addTearDown(analytics.dispose);
      calls.clear();
      for (var i = 0; i < 100; i++) {
        await analytics.logEvent(
          LogEvents.apiProviderDegraded.id,
          level: telemetry.LogLevel.warning,
        );
      }
      await analytics.logEvent(
        LogEvents.apiProviderFailed.id,
        level: telemetry.LogLevel.error,
        errorCode: AppErrorCode.providerInvalidRequest,
        fields: {'statusCode': LogValue.number(400)},
      );
      final failures = calls.where(
        (c) => c['p_event'] == LogEvents.apiProviderFailed.id,
      );
      expect(failures, hasLength(1));
      expect(
        failures.single['p_error_code'],
        AppErrorCode.providerInvalidRequest,
      );
      expect(calls.length, lessThanOrEqualTo(60));
    },
  );

  test(
    'ordinary events send and queue an unreviewed code as unknown',
    () async {
      final sent = <Map<String, dynamic>>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        rpc: (_, parameters) async {
          if (parameters['p_event'] == LogEvents.apiProviderFailed.id) {
            sent.add(Map<String, dynamic>.from(parameters));
            // Leave the live row queued so both boundaries can be checked.
            throw const SocketException('offline');
          }
          return 'recorded';
        },
      );
      addTearDown(analytics.dispose);
      await analytics.initialize();
      await analytics.logEvent(
        LogEvents.apiProviderFailed.id,
        level: telemetry.LogLevel.error,
        errorCode: 'open_caller_code',
        fields: {'statusCode': LogValue.number(400)},
      );
      expect(sent.single['p_error_code'], 'unknown');
      expect(analytics.pendingLogsForTesting.single['error_code'], 'unknown');
    },
  );

  test(
    'a restored ordinary row replays an unreviewed code as unknown',
    () async {
      final store = _MemoryTelemetryBufferStore()
        ..encoded = _encodedTelemetryBuffer([
          _persistedTelemetryRow(
            level: 'error',
            event: LogEvents.apiProviderFailed.id,
            errorCode: 'open_caller_code',
          ),
        ]);
      final sent = <Map<String, dynamic>>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        bufferStore: store,
        rpc: (_, parameters) async {
          sent.add(Map<String, dynamic>.from(parameters));
          return 'recorded';
        },
      );
      addTearDown(analytics.dispose);
      await analytics.initialize();
      expect(analytics.pendingLogsForTesting.single['error_code'], 'unknown');
      await analytics.flushForTesting();
      final replayed = sent.where(
        (row) => row['p_event'] == LogEvents.apiProviderFailed.id,
      );
      expect(replayed.single['p_error_code'], 'unknown');
    },
  );

  test(
    'a v2 restore rewrites an unreviewed short code to unknown on disk',
    () async {
      // A current-version document: only the code rewrite can request a save.
      final store = _MemoryTelemetryBufferStore()
        ..encoded = jsonEncode({
          'version': 2,
          'toolFaultDropped': 0,
          'rows': [
            _persistedTelemetryRow(
              level: 'error',
              event: LogEvents.apiProviderFailed.id,
              errorCode: 'qx_odd',
            ),
          ],
        });
      final analytics = AnalyticsService(
        emitRemotely: true,
        bufferStore: store,
        bufferPersistDebounce: Duration.zero,
        rpc: (_, _) async => 'recorded',
      );
      addTearDown(analytics.dispose);
      await analytics.initialize();
      // Read the restore's own zero-debounce save. persistBufferForTesting()
      // writes the repaired memory rows even when no save was requested.
      await Future<void>.delayed(Duration.zero);
      final decoded = jsonDecode(store.encoded!) as Map<String, dynamic>;
      expect((decoded['rows'] as List).single['error_code'], 'unknown');
    },
  );

  test('auth callers share bootstrap before optional identity work', () async {
    final auth = Completer<SupabaseClient?>();
    final optional = Completer<void>();
    var calls = 0;
    final analytics = AnalyticsService(
      rpc: (_, _) async => 'recorded',
      authBootstrap: () {
        calls++;
        return auth.future;
      },
      identityLoadBarrier: optional.future,
    );
    var selected = false;
    final first = analytics.bootstrapAuth();
    final second = analytics.bootstrapAuth();
    expect(identical(first, second), isTrue);
    final selection = first.then((_) => selected = true);
    final initialization = analytics.initialize();
    await Future<void>.delayed(Duration.zero);
    expect(calls, 1);
    expect(selected, isFalse);
    auth.complete(null);
    await selection;
    expect(selected, isTrue);
    expect(analytics.initializedForTesting, isFalse);
    await analytics.bootstrapAuth();
    expect(calls, 1);
    optional.complete();
    await initialization;
  });

  test(
    'failed auth bootstrap stays failed and never enables consent',
    () async {
      var calls = 0;
      final analytics = AnalyticsService(
        authBootstrap: () async {
          calls++;
          throw StateError('auth unavailable');
        },
      );
      await expectLater(analytics.bootstrapAuth(), throwsStateError);
      await expectLater(analytics.bootstrapAuth(), throwsStateError);
      await analytics.initialize();
      expect(calls, 1);
      expect(analytics.isEnabled, isFalse);
    },
  );

  test(
    'telemetry storage cannot hold restored auth or change opt-out',
    () async {
      final gate = Completer<void>();
      final store = _MemoryTelemetryBufferStore()..readGate = gate;
      final analytics = AnalyticsService(
        emitRemotely: true,
        rpc: (_, _) async => 'recorded',
        bufferStore: store,
        authBootstrap: () async => null,
      );
      var finished = false;
      final optional = analytics.initialize().then((_) => finished = true);
      await analytics.bootstrapAuth();
      await Future<void>.delayed(Duration.zero);
      expect(store.readCalls, 1);
      expect(finished, isFalse);
      await analytics.setEnabled(false);
      await analytics.bootstrapAuth();
      expect(analytics.isEnabled, isFalse);
      gate.complete();
      await optional;
      expect(analytics.isEnabled, isFalse);
    },
  );

  test(
    'Android ignores the last freeze until a later one follows opt-in',
    () async {
      BackendBuildProfile.debugSelectedOverride =
          BackendBuildProfile.fromValues({
            ...DeploymentFixtures.publicCopyValues('production'),
            BackendBuildProfileDefines.sentryDsn:
                'https://public@example.invalid/1148',
          });
      addTearDown(() => BackendBuildProfile.debugSelectedOverride = null);
      final cache = await Directory.systemTemp.createTemp('anr-');
      addTearDown(() => cache.delete(recursive: true));
      // Android 8.49.0 uses the positive BigInteger form of SHA-1. This test
      // address has two leading zeroes, which are absent from the SDK path.
      final marker = File(
        '${cache.path}/sentry/88b0769ad60dfb19c9373365c6d3de2b79b213/last_anr_report',
      );
      await marker.parent.create(recursive: true);
      final before = DateTime.now().millisecondsSinceEpoch;
      await marker.writeAsString('${before - 5000}');
      final native = await Directory(
        '${marker.parent.path}/.sentry-native',
      ).create();
      await File('${native.path}/last_crash').writeAsString('old');
      await discardAndroidCrashQueue(cache);
      final after = DateTime.now().millisecondsSinceEpoch;
      expect(await native.exists(), isFalse);
      expect(await marker.exists(), isTrue);
      final bytes = await marker.readAsBytes();
      final cutoff = int.parse(ascii.decode(bytes));
      expect(bytes, ascii.encode(cutoff.toString()));
      // A normal SDK start must not hide a later freeze or rewind the SDK's
      // own last reported timestamp. A cache eviction loses both safeguards.
      await ensureAndroidAnrMarker(cache);
      expect(await marker.readAsBytes(), bytes);
      await marker.writeAsString('${after + 1}');
      await ensureAndroidAnrMarker(cache);
      expect(await marker.readAsBytes(), ascii.encode('${after + 1}'));
      await marker.delete();
      await ensureAndroidAnrMarker(cache);
      expect(
        int.parse(ascii.decode(await marker.readAsBytes())),
        greaterThanOrEqualTo(after),
      );
      expect(cutoff, inInclusiveRange(before, after));
      // ApplicationExitInfoHistoryDispatcher skips the newest timestamp too
      // when it is less than or equal to AndroidEnvelopeCache.lastReportedAnr.
      expect(
        [
          before - 5000,
          before - 1,
          cutoff,
          after + 1,
        ].where((timestamp) => timestamp > cutoff),
        [after + 1],
      );
    },
  );

  test('Android drops only the native crash queue before opt-in', () async {
    final cache = await Directory.systemTemp.createTemp('reports-');
    addTearDown(() => cache.delete(recursive: true));
    final queue = await Directory(
      '${cache.path}/sentry/outbox',
    ).create(recursive: true);
    await File('${queue.path}/old.envelope').writeAsString('old');
    final other = await File('${cache.path}/other').create();
    await discardAndroidCrashQueue(cache);
    await discardAndroidCrashQueue(cache);
    expect(await queue.exists(), isFalse);
    expect(await other.exists(), isTrue);
  });

  test('an old yes cannot replay buffered events after a new yes', () async {
    SharedPreferences.setMockInitialValues({
      AnalyticsService.enabledPreferenceKey: true,
    });
    final store = _MemoryTelemetryBufferStore()
      ..encoded = _encodedTelemetryBuffer([_persistedTelemetryRow()]);
    final events = <Object?>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      authBootstrap: () async => null,
      bufferStore: store,
      rpc: (_, params) async {
        events.add(params['p_event']);
        return 'recorded';
      },
    );
    addTearDown(analytics.dispose);
    await analytics.initialize();
    await analytics.replayAfterStartup();
    expect(analytics.telemetryChoice, TelemetryChoiceState.unanswered);
    expect(store.encoded, isNull);
    await analytics.logEvent('app_started');
    await analytics.setEnabled(true);
    await analytics.flushForTesting();
    expect(events, ['analytics.analytics_enabled.emitted']);
  });

  test('restores analytics opt-out before remote services start', () async {
    SharedPreferences.setMockInitialValues({
      AnalyticsService.enabledPreferenceKey: false,
    });
    final analytics = AnalyticsService();

    await analytics.initialize();

    expect(analytics.isEnabled, isFalse);
  });

  test('analytics opt-out also disables crash reporting', () async {
    final analytics = AnalyticsService();
    await analytics.setEnabled(false);
    final sentry = SentryService(analytics: analytics);
    var appRunnerCalls = 0;

    await sentry.initialize(() => appRunnerCalls++);

    expect(sentry.isEnabled, isFalse);
    expect(appRunnerCalls, 1);
  });

  test('stalled replay does not hold local initialization barrier', () async {
    final store = _MemoryTelemetryBufferStore()
      ..encoded = _encodedTelemetryBuffer([_persistedTelemetryRow()]);
    final releaseRemoteCall = Completer<String>();
    var remoteCallStarted = false;
    final analytics = AnalyticsService(
      emitRemotely: true,
      bufferStore: store,
      rpc: (name, parameters) {
        remoteCallStarted = true;
        return releaseRemoteCall.future;
      },
    );
    addTearDown(() {
      if (!releaseRemoteCall.isCompleted) {
        releaseRemoteCall.complete('recorded');
      }
    });

    var initializationCompleted = false;
    final initialization = analytics.initialize().whenComplete(
      () => initializationCompleted = true,
    );
    while (!analytics.initializedForTesting) {
      await Future<void>.delayed(Duration.zero);
    }
    await Future<void>.delayed(Duration.zero);

    expect(initializationCompleted, isTrue);
    expect(remoteCallStarted, isFalse);
    await initialization;
  });

  test(
    'legacy crash-report opt-out migrates to unified telemetry consent',
    () async {
      SharedPreferences.setMockInitialValues({
        AnalyticsService.enabledPreferenceKey: true,
        'sentry_crash_reporting_enabled': false,
      });
      final analytics = AnalyticsService(authBootstrap: () async => null);
      final sentry = SentryService(analytics: analytics);

      await analytics.initialize();
      await sentry.initialize(() {});

      final preferences = await SharedPreferences.getInstance();
      expect(analytics.isEnabled, isFalse);
      expect(sentry.isEnabled, isFalse);
      expect(
        preferences.getBool(AnalyticsService.enabledPreferenceKey),
        isFalse,
      );
      expect(
        preferences.containsKey('sentry_crash_reporting_enabled'),
        isFalse,
      );
    },
  );
  test(
    'legacy crash-report opt-out stays off without a usage answer',
    () async {
      SharedPreferences.setMockInitialValues({
        'sentry_crash_reporting_enabled': false,
      });
      final analytics = AnalyticsService(authBootstrap: () async => null);
      await analytics.initialize();
      final sentry = SentryService(analytics: analytics);

      await sentry.initialize(() {});

      final preferences = await SharedPreferences.getInstance();
      expect(analytics.isEnabled, isFalse);
      expect(sentry.isEnabled, isFalse);
      expect(
        preferences.containsKey('sentry_crash_reporting_enabled'),
        isFalse,
      );
      expect(
        preferences.getBool(AnalyticsService.enabledPreferenceKey),
        isNot(isTrue),
      );
    },
  );
  test(
    'debug build gate drops every analytics path without buffering',
    () async {
      const secret = 'PRIVATE_PROMPT_BODY_SHOULD_NOT_LEAVE_DEVICE';
      final remoteCalls = <Map<String, dynamic>>[];
      final analytics = AnalyticsService(
        rpc: (name, parameters) async {
          remoteCalls.add(parameters);
          return 'recorded';
        },
      );
      await analytics.initialize();

      await analytics.logEvent('api_call');
      await analytics.logError('platform_error', StateError(secret));
      await analytics.logFatal('zone_error', StateError(secret));
      await analytics.flushForTesting();

      expect(remoteCalls, isEmpty);
      expect(analytics.pendingLogsForTesting, isEmpty);
    },
  );

  test('v2 accepts only the exact add_auto prefix exception', () async {
    final remoteCalls = <Map<String, dynamic>>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      rpc: (name, parameters) async {
        expect(name, 'record_app_log_v2');
        remoteCalls.add(Map<String, dynamic>.from(parameters));
        return 'recorded';
      },
    );
    await analytics.initialize();
    addTearDown(analytics.dispose);
    remoteCalls.clear();

    await analytics.logEvent(
      'add_auto.ticket.blocked',
      level: telemetry.LogLevel.warning,
    );
    expect(remoteCalls.single['p_event'], 'add_auto.ticket.blocked');
    remoteCalls.clear();

    for (final event in [
      'add_auto_x.a.b',
      'add_auto..b',
      'ADD_auto.a.b',
      'foo_bar.a.b',
    ]) {
      await analytics.logEvent(event, level: telemetry.LogLevel.warning);
      expect(remoteCalls, isEmpty, reason: event);
      expect(analytics.pendingLogsForTesting, isEmpty, reason: event);
    }
  });

  // Preservation check for the legacy payload and its session binding.
  test('v2 legacy payload is exact and unsafe metadata never leaks', () async {
    const secret = 'PRIVATE_PROMPT_BODY_SHOULD_NOT_LEAVE_DEVICE';
    final remoteCalls = <Map<String, dynamic>>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      rpc: (name, parameters) async {
        expect(name, 'record_app_log_v2');
        remoteCalls.add(Map<String, dynamic>.from(parameters));
        return 'recorded';
      },
    );
    await analytics.initialize();
    remoteCalls.clear();
    analytics.bindSessionId('mtest123');

    await analytics.logFatal('zone_error', StateError(secret), {
      'prompt': secret,
      'duration_ms': 42,
    });
    final fatal = remoteCalls.single;
    expect(fatal.length, 11);
    expect(
      fatal.keys,
      unorderedEquals(const {
        'p_event',
        'p_level',
        'p_error_code',
        'p_fields',
        'p_stack_digest',
        'p_device_id',
        'p_device_model',
        'p_os_version',
        'p_app_version',
        'p_client_row_id',
        'p_session_id',
      }),
    );
    expect(fatal['p_event'], isA<String>());
    expect(fatal['p_level'], isA<String>());
    expect(fatal['p_error_code'], isNull);
    expect(fatal['p_fields'], isA<Map<String, dynamic>>());
    expect(fatal['p_stack_digest'], isNull);
    expect(fatal['p_device_id'], isA<String>());
    expect(fatal['p_device_model'], anyOf(isNull, isA<String>()));
    expect(fatal['p_os_version'], anyOf(isNull, isA<String>()));
    expect(fatal['p_app_version'], anyOf(isNull, isA<String>()));
    expect(fatal['p_client_row_id'], isA<String>());
    expect(fatal['p_session_id'], isA<String>());
    expect(fatal, {
      'p_event': 'app.zone_error.emitted',
      'p_level': 'fatal',
      'p_error_code': null,
      'p_fields': {'legacyEvent': 'zone_error'},
      'p_stack_digest': null,
      'p_session_id': 'mtest123',
      'p_device_id': fatal['p_device_id'],
      'p_device_model': fatal['p_device_model'],
      'p_os_version': fatal['p_os_version'],
      'p_app_version': fatal['p_app_version'],
      'p_client_row_id': fatal['p_client_row_id'],
    });
    expect(fatal.toString(), isNot(contains(secret)));
    expect(analytics.uncodedErrorCountForTesting, 1);

    remoteCalls.clear();
    await analytics.logEvent(
      'api_call',
      extraData: {
        'prompt': secret,
        'duration_ms': 42,
        'status_code': 500,
        'arbitrary_count': 7,
        'category': 'api',
      },
    );
    expect(remoteCalls.single['p_fields'], {
      'legacyEvent': 'api_call',
      'durationMs': 42,
      'statusCode': 500,
    });
    expect(remoteCalls.single.toString(), isNot(contains(secret)));
  });

  test('RPC failure stays local and queued until one recovery drain', () async {
    var now = DateTime.utc(2026, 10, 23);
    var fail = false;
    final attempts = <String>[];
    final lines = <String>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      clock: () => now,
      rpc: (_, params) async {
        attempts.add(params['p_client_row_id'] as String);
        if (fail) {
          throw const PostgrestException(message: 'PRIVATE', code: '503');
        }
        return 'recorded';
      },
    );
    await analytics.initialize();
    attempts.clear();
    AppLogger.instance.installSessionSink(lines.add);
    AppLogger.instance.installRemoteSink(analytics);
    addTearDown(() async {
      AppLogger.instance.clearRemoteSink();
      AppLogger.instance.clearSessionSink();
      await analytics.setEnabled(false);
    });
    fail = true;
    await analytics.logEvent('api_call');
    expect(analytics.pendingLogsForTesting, hasLength(1));
    final held = analytics.pendingLogsForTesting.single['client_row_id'];
    final receipts = lines.where(
      (s) => s.contains('event=analytics.remote_upload.degraded'),
    );
    expect(receipts, hasLength(1));
    expect(receipts.single, contains('rpcCode=service_unavailable'));
    expect(receipts.single, contains('retryState=queued'));
    expect(receipts.single, isNot(contains('PRIVATE')));
    fail = false;
    now = now.add(const Duration(minutes: 2));
    await analytics.flushForTesting();
    await analytics.flushForTesting();
    expect(attempts, [held, held]);
    expect(analytics.pendingLogsForTesting, isEmpty);
    final recovered = lines.singleWhere(
      (s) => s.contains('event=analytics.remote_upload.ok'),
    );
    expect(recovered, contains('retryState=drained'));
    expect(recovered, contains('drained=1'));
    expect(recovered, contains('pending=0'));
    expect(
      lines.where((s) => s.contains('event=analytics.remote_upload.ok')),
      hasLength(1),
    );
  });

  test('partial upload recovery records each settled batch locally', () async {
    var now = DateTime.utc(2026, 10, 23);
    var mode = 'ok';
    var resumedCalls = 0;
    final attempted = <String>[];
    final lines = <String>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      clock: () => now,
      rpc: (_, params) async {
        attempted.add(params['p_client_row_id'] as String);
        if (mode == 'fail' || mode == 'partial' && resumedCalls++ > 0) {
          throw const PostgrestException(message: 'PRIVATE', code: '503');
        }
        return 'recorded';
      },
    );
    await analytics.initialize();
    attempted.clear();
    AppLogger.instance.installSessionSink(lines.add);
    AppLogger.instance.installRemoteSink(analytics);
    addTearDown(() async {
      AppLogger.instance.clearRemoteSink();
      AppLogger.instance.clearSessionSink();
      await analytics.setEnabled(false);
    });
    mode = 'fail';
    await analytics.logEvent('api_call');
    await analytics.logEvent('api_call');
    final ids = analytics.pendingLogsForTesting
        .map((row) => row['client_row_id'])
        .toList();
    expect(ids, hasLength(2));
    mode = 'partial';
    now = now.add(const Duration(minutes: 2));
    await analytics.flushForTesting();
    expect(analytics.pendingLogsForTesting, hasLength(1));
    final partial = lines.singleWhere(
      (line) =>
          line.contains('event=analytics.remote_upload.observed') &&
          line.contains('retryState=partial_retry_queued'),
    );
    expect(partial, contains('retryState=partial_retry_queued'));
    expect(partial, contains('drained=1'));
    expect(partial, contains('pending=1'));
    mode = 'ok';
    now = now.add(const Duration(minutes: 2));
    await analytics.flushForTesting();
    expect(analytics.pendingLogsForTesting, isEmpty);
    expect(attempted, [ids[0], ids[0], ids[1], ids[1]]);
    final recovered = lines.singleWhere(
      (line) => line.contains('event=analytics.remote_upload.ok'),
    );
    expect(recovered, contains('drained=1'));
    expect(recovered, contains('pending=0'));
  });

  // Preservation check for row identity.
  test('client_row_id remains stable across a buffered retry', () async {
    var now = DateTime.utc(2026, 7, 30, 12);
    var fail = false;
    final attemptedIds = <String>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      clock: () => now,
      localDebugSink: (_) {},
      rpc: (name, parameters) async {
        attemptedIds.add(parameters['p_client_row_id']! as String);
        if (fail) throw const SocketException('offline');
        return 'recorded';
      },
    );
    await analytics.initialize();
    attemptedIds.clear();
    fail = true;

    await analytics.logEvent('api_call');
    expect(analytics.pendingLogsForTesting, hasLength(1));
    final bufferedId =
        analytics.pendingLogsForTesting.single['client_row_id'] as String;

    fail = false;
    now = now.add(const Duration(minutes: 2));
    await analytics.flushForTesting();

    expect(attemptedIds, [bufferedId, bufferedId]);
    expect(analytics.pendingLogsForTesting, isEmpty);
  });

  // Shipped client producer codes dropped by the closed fault vocabulary.
  const shippedFaultCodes = [
    'agent_browser_host_blocked_or_unresolved',
    'agent_browser_page_bridge_unavailable',
    'agent_browser_session_busy',
    'agent_browser_session_not_found',
    'browser_native_action_timeout',
    'browser_native_action_unknown',
    'browser_native_boundary_unavailable',
    'browser_native_cancelled',
    'browser_native_document_changed',
    'browser_native_failure',
    'browser_native_invalid_request',
    'browser_native_queue_full',
    'browser_native_reply_invalid',
    'browser_native_session_missing',
    'cleanup_failed',
    'earlier_result_not_retained',
    'empty_content',
    'image_cleanup_failed',
    'image_fetch_failed',
    'outcome_unknown',
    'redirect_limit',
    'web_extract_failed',
  ];
  const privateFaultCodes = [
    'invented_private_code',
    'browser_native_private_label',
    'agent_browser_private_label',
  ];
  for (final code in [...shippedFaultCodes, ...privateFaultCodes]) {
    final expected = privateFaultCodes.contains(code) ? 'unknown' : code;
    test('live fault admission queues $code as $expected', () async {
      final analytics = AnalyticsService(
        emitRemotely: true,
        rpc: (_, params) async {
          if (params['p_event'] == LogEvents.agentToolFaultFailed.id) {
            throw const SocketException('offline');
          }
          return 'recorded';
        },
      );
      addTearDown(analytics.dispose);
      await analytics.initialize();

      await analytics.logEvent(
        LogEvents.agentToolFaultFailed.id,
        level: telemetry.LogLevel.error,
        errorCode: code,
      );

      expect(
        analytics.pendingLogsForTesting.single,
        allOf(
          containsPair('event', LogEvents.agentToolFaultFailed.id),
          containsPair('error_code', expected),
        ),
      );
    });

    test('legacy fault replay restores and sends $code as $expected', () async {
      final store = _MemoryTelemetryBufferStore()
        ..encoded = _encodedTelemetryBuffer([
          _persistedTelemetryRow(
            level: 'error',
            event: LogEvents.agentToolFaultFailed.id,
            errorCode: code,
          ),
        ]);
      final sent = <Object?>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        bufferStore: store,
        rpc: (_, params) async {
          if (params['p_event'] == LogEvents.agentToolFaultFailed.id) {
            sent.add(params['p_error_code']);
          }
          return 'recorded';
        },
      );
      addTearDown(analytics.dispose);
      await analytics.initialize();

      expect(analytics.pendingLogsForTesting.single['error_code'], expected);
      await analytics.flushForTesting();
      expect(sent, [expected]);
    });
  }

  test(
    'direct fault reporting maps tool labels before upload and retry',
    () async {
      const name = 'send_email_to_ivan_about_divorce';
      final now = DateTime.utc(2026);
      final store = _MemoryTelemetryBufferStore();
      final sent = <Object?>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        clock: () => now,
        bufferStore: store,
        rpc: (_, params) async {
          if (params['p_event'] == LogEvents.agentToolFaultFailed.id) {
            sent.add(params['p_fields']);
            throw const SocketException('offline');
          }
          return 'recorded';
        },
      );
      addTearDown(analytics.dispose);
      await analytics.initialize();
      await analytics.logEvent(
        LogEvents.agentToolFaultFailed.id,
        level: telemetry.LogLevel.error,
        errorCode: 'timeout',
        fields: {'tool': LogValue.token(name)},
      );
      await analytics.persistBufferForTesting();
      expect(sent.single, containsPair('tool', 'unknown_tool'));
      expect(
        analytics.pendingLogsForTesting.single['fields'],
        containsPair('tool', 'unknown_tool'),
      );
      expect(store.encoded, isNot(contains(name)));
    },
  );

  test(
    'restart rewrites legacy tool labels before replay and another retry',
    () async {
      const name = 'send_email_to_ivan_about_divorce';
      final now = DateTime.now().toUtc();
      final store = _MemoryTelemetryBufferStore()
        ..encoded = _encodedTelemetryBuffer([
          _persistedTelemetryRow(
            level: 'error',
            event: LogEvents.agentToolFaultFailed.id,
            errorCode: 'timeout',
            fields: {
              'tool': name,
              'firstAt':
                  '${now.subtract(const Duration(minutes: 11)).millisecondsSinceEpoch}',
            },
          ),
        ]);
      final sent = <Object?>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        clock: () => now,
        bufferStore: store,
        rpc: (_, params) async {
          if (params['p_event'] == LogEvents.agentToolFaultFailed.id) {
            sent.add(params['p_fields']);
            throw const SocketException('offline');
          }
          return 'recorded';
        },
      );
      addTearDown(analytics.dispose);
      await analytics.initialize();
      await analytics.flushForTesting();
      await analytics.persistBufferForTesting();
      expect(sent.single, containsPair('tool', 'unknown_tool'));
      expect(
        analytics.pendingLogsForTesting.single['fields'],
        containsPair('tool', 'unknown_tool'),
      );
      expect(store.encoded, isNot(contains(name)));
    },
  );

  test(
    'fault admission validates original spelling and diagnostic fields',
    () async {
      final analytics = AnalyticsService(
        emitRemotely: true,
        rpc: (_, _) async => throw const SocketException('offline'),
      );
      addTearDown(analytics.dispose);
      await analytics.initialize();
      await analytics.logEvent(
        LogEvents.agentToolFaultFailed.id,
        level: telemetry.LogLevel.error,
        errorCode: 'private_fault',
        fields: {
          'tool': LogValue.token('READ_FILE'),
          'origin': LogValue.token('kernel.arguments.private_key'),
          'name': LogValue.token('private_name'),
        },
      );
      final row = analytics.pendingLogsForTesting.single;
      expect(row['error_code'], 'unknown');
      expect(
        row['fields'],
        allOf(
          containsPair('tool', 'unknown_tool'),
          containsPair('origin', 'kernel_arguments'),
          isNot(contains('name')),
        ),
      );
    },
  );

  // Preservation check for the saved format and fault coalescing.
  test(
    'restores safe rows and rewrites an open legacy fault before replay',
    () async {
      final now = DateTime.utc(2026, 11, 21);
      final fault = _persistedTelemetryRow(
        level: 'error',
        event: LogEvents.agentToolFaultFailed.id,
        errorCode: 'timeout',
        deviceId: null,
        deviceModel: null,
        osVersion: null,
        appVersion: null,
        fields: {
          'tool': 'memory',
          'count': '1',
          'firstAt': '${now.millisecondsSinceEpoch}',
        },
      );
      final legacyApi = _persistedTelemetryRow(
        event: 'api.api_call.emitted',
        clientRowId: '00000000-0000-4000-8000-000000000302',
        fields: {'tool': 'private_tool', 'name': 'private_name', 'attempt': 1},
      );
      final store = _MemoryTelemetryBufferStore()
        ..encoded = _encodedTelemetryBuffer([
          {...fault, 'fields': []},
          fault,
          legacyApi,
          {...legacyApi, 'buffered_at': 'broken'},
        ]);
      var calls = 0;
      final analytics = AnalyticsService(
        emitRemotely: true,
        clock: () => now,
        bufferStore: store,
        bufferPersistDebounce: Duration.zero,
        rpc: (_, _) async {
          calls++;
          throw const SocketException('offline');
        },
      );
      addTearDown(analytics.dispose);
      await analytics.initialize();
      final logs = analytics.pendingLogsForTesting;
      expect(logs, hasLength(2));
      expect(logs.first['fields'], containsPair('tool', 'unknown_tool'));
      expect(logs.last['fields'], {'attempt': 1});
      await store.writeStarted.future;
      expect(jsonDecode(store.encoded!)['version'], 2);
      for (final raw in ['memory', 'private_tool', 'private_name']) {
        expect(store.encoded, isNot(contains(raw)));
      }
      expect(calls, 0);
      await analytics.logEvent(
        LogEvents.agentToolFaultFailed.id,
        level: telemetry.LogLevel.error,
        errorCode: 'timeout',
        fields: {
          'tool': LogValue.token('unknown_tool'),
          'count': LogValue.count(1),
          'firstAt': LogValue.count(now.millisecondsSinceEpoch),
          'lastAt': LogValue.count(now.millisecondsSinceEpoch),
        },
      );
      expect(analytics.pendingLogsForTesting, hasLength(2));
      expect(
        analytics.pendingLogsForTesting.first['fields'],
        containsPair('count', '2'),
      );
      expect(calls, 1);
    },
  );

  for (final version in [1, 2]) {
    final now = DateTime.utc(2026, 11, 26, 12);
    final bufferedAt = now.subtract(const Duration(minutes: 1));
    final legacyApi = {
      ..._persistedTelemetryRow(
        event: 'api.api_call.emitted',
        errorCode: AppErrorCode.providerInvalidRequest,
        fields: {'legacyEvent': 'api_call', 'statusCode': 503},
        sessionId: 'savedsession',
      ),
      'buffered_at': bufferedAt.toIso8601String(),
    };
    final retired = {
      ..._persistedTelemetryRow(
        event: 'ui.home_mode_load.failed',
        level: 'error',
        errorCode: 'foreign_code',
        fields: {'origin': 'foreign_origin'},
        clientRowId: '00000000-0000-4000-8000-000000000302',
        appVersion: '1.5.173+558',
      ),
      'buffered_at': bufferedAt.toIso8601String(),
    };
    late SharedPreferencesTelemetryBufferStore store;
    late AnalyticsService analytics;
    late List<Map<String, dynamic>> sent;
    late List<String> lines;

    group('v$version queued retired event', () {
      setUp(() async {
        store = SharedPreferencesTelemetryBufferStore(
          await SharedPreferences.getInstance(),
        );
        await store.write(
          jsonEncode({
            'version': version,
            if (version == 2) 'toolFaultDropped': 0,
            'rows': [retired, legacyApi],
          }),
        );
        sent = [];
        lines = [];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        analytics = AnalyticsService(
          emitRemotely: true,
          clock: () => now,
          bufferStore: store,
          bufferPersistDebounce: Duration.zero,
          rpc: (name, params) async {
            expect(name, 'record_app_log_v2');
            sent.add(params);
            return 'recorded';
          },
        );
        addTearDown(analytics.dispose);
        await analytics.initialize();
      });

      test('restore drops and counts the 1.5.173 row, then rewrites', () async {
        // Yield to the scheduled zero-debounce write before any drain.
        await Future<void>.delayed(Duration.zero);
        final encoded = await store.read();
        expect(
          (
            analytics.rejectedPayloadCountForTesting,
            analytics.pendingLogsForTesting.length,
            encoded ==
                jsonEncode({
                  'version': 2,
                  'toolFaultDropped': 0,
                  'rows': [legacyApi],
                }),
          ),
          (1, 1, true),
          reason: 'one rejection, one retained row and a rewritten document',
        );
        expect(sent, isEmpty);
        final diagnostic = lines.where(
          (line) => line.contains(LogEvents.analyticsRejectObserved.id),
        );
        expect(diagnostic, hasLength(1));
        expect(
          diagnostic.single.contains('reason=buffered_validation'),
          isTrue,
        );
        expect(diagnostic.single.contains('count=1'), isTrue);
      });

      test(
        'RPC excludes the retired row and preserves the legacy payload',
        () async {
          await analytics.flushForTesting();
          expect(
            sent.length,
            1,
            reason: 'only the mapped legacy row reaches RPC',
          );
          final payload = sent.single;
          expect(payload['p_event'] == legacyApi['event'], isTrue);
          // Preservation checks for the saved row ID, identity and ordinary code.
          expect(
            payload['p_client_row_id'] == legacyApi['client_row_id'],
            isTrue,
          );
          expect(payload['p_device_id'] == legacyApi['device_id'], isTrue);
          expect(payload['p_session_id'] == legacyApi['session_id'], isTrue);
          expect(payload['p_error_code'] == legacyApi['error_code'], isTrue);
          expect(
            mapEquals(
              payload['p_fields'] as Map<String, dynamic>,
              legacyApi['fields'] as Map<String, dynamic>,
            ),
            isTrue,
          );
        },
      );
    });
  }

  for (final probe in [
    (
      label: 'grammar-valid foreign provider',
      key: 'provider',
      value: 'foreign_provider',
      grammarValid: true,
    ),
    (
      label: 'grammar-valid model rejected by the redactor',
      key: 'model',
      value: List.filled(12, 'aZ7').join(),
      grammarValid: true,
    ),
    (
      label: 'malformed model',
      key: 'model',
      value: 'model with spaces',
      grammarValid: false,
    ),
  ]) {
    test('fault RPC projects ${probe.label} to unknown', () async {
      var now = DateTime.utc(2026, 11, 26, 12);
      final at = now.millisecondsSinceEpoch.toString();
      final sent = <Map<String, dynamic>>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        clock: () => now,
        rpc: (name, params) async {
          expect(name, 'record_app_log_v2');
          sent.add(params);
          return 'recorded';
        },
      );
      addTearDown(analytics.dispose);
      await analytics.initialize();
      const provider = 'openrouter';
      const model = '~Catalog/model-v3:beta';
      await analytics.recordAgentToolFault(
        const AgentToolFault(
          toolLabel: AgentToolLabel.unknown,
          faultCode: AgentFaultCode.timeout,
          stage: AgentFaultStage.timeout,
          providerId: provider,
          modelId: model,
          durationMs: 1,
        ),
      );
      final queued = analytics.pendingLogsForTesting.single;
      final fields = queued['fields'] as Map<String, dynamic>;
      fields[probe.key] = probe.value;
      expect(
        analyticsLogFieldsValid(
          fields,
          event: LogEvents.agentToolFaultFailed.id,
        ),
        probe.grammarValid,
      );
      if (probe.key == 'model') {
        expect(LogValue.modelId(probe.value).encoded == 'unknown', isTrue);
      }
      now = now.add(const Duration(minutes: 11));
      await analytics.flushForTesting();
      expect(sent.length, 1, reason: 'the projected queued fault reaches RPC');
      final rpc = sent.single;
      expect(rpc['p_client_row_id'] == queued['client_row_id'], isTrue);
      expect(
        mapEquals(rpc['p_fields'] as Map<String, dynamic>, {
          'tool': 'unknown_tool',
          'stage': 'timeout',
          'reason': 'timeout',
          'provider': probe.key == 'provider' ? 'unknown' : provider,
          'origin': 'unknown',
          'model': probe.key == 'model' ? 'unknown' : model,
          'count': '1',
          'firstAt': at,
          'lastAt': at,
          'recoveredCount': '0',
          'unknownEffectCount': '0',
          'durationMs': '1',
          'droppedByQuota': '0',
        }),
        isTrue,
        reason:
            'RPC fields match the fault payload with the identifier projected',
      );
      expect(fields[probe.key] == probe.value, isTrue);
    });
  }

  test('RPC scrubs its own copy when queued fault fields are unsafe', () async {
    var now = DateTime.utc(2026);
    final sent = <Object?>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      clock: () => now,
      rpc: (_, params) async {
        sent.add(params['p_fields']);
        return 'recorded';
      },
    );
    addTearDown(analytics.dispose);
    await analytics.initialize();
    await analytics.recordAgentToolFault(
      const AgentToolFault(
        toolLabel: AgentToolLabel.unknown,
        faultCode: AgentFaultCode.timeout,
        stage: AgentFaultStage.timeout,
        durationMs: 1,
      ),
    );
    final fields =
        analytics.pendingLogsForTesting.single['fields']
            as Map<String, dynamic>;
    fields.addAll({
      'tool': 'private_tool',
      'name': 'private_name',
      'origin': 'kernel.arguments.private_key',
    });
    now = now.add(const Duration(minutes: 11));
    await analytics.flushForTesting();
    expect(
      sent.single,
      allOf(
        containsPair('tool', 'unknown_tool'),
        containsPair('origin', 'kernel.arguments'),
        isNot(contains('name')),
      ),
    );
  });

  for (final (version, envelopeOnly) in [(1, false), (2, false), (2, true)]) {
    final title = envelopeOnly
        ? 'historical v2 attachment envelope alone triggers repair'
        : 'historical v$version attachment row is repaired before retry';
    test(title, () async {
      const envelopeProbe = 'synthetic_attachment_envelope_probe';
      const codeProbe = 'synthetic_attachment_field_probe';
      const aliasProbe = 'synthetic_attachment_alias_probe';
      const carryProbe = 'synthetic_attachment_carried_probe';
      const stageProbe = 'synthetic_attachment_stage_probe';
      const probes = [
        envelopeProbe,
        codeProbe,
        aliasProbe,
        carryProbe,
        stageProbe,
      ];
      final event = version == 1
          ? LogEvents.syncAttachmentDownloadDegraded.id
          : LogEvents.syncAttachmentDownloadTimedOut.id;
      const rowId = '00000000-0000-4000-8000-000000000301';
      final safeFields = {
        'stage': envelopeOnly ? 'download' : 'unknown',
        'errorCode': 'unknown',
        'errorRuntimeType': 'unknown',
        'runRef': 'a123456789',
        'sourceFailureRef': 'b123456789',
        'httpStatus': '429',
        'trail': '$event-0',
      };
      var now = DateTime.utc(2026, 12, 2);
      final original = _persistedTelemetryRow(
        level: 'warning',
        clientRowId: rowId,
        event: event,
        errorCode: envelopeProbe,
        sessionId: 'originalsession',
        stackDigest: 'a123456789b123456789',
        fields: {
          ...safeFields,
          if (!envelopeOnly) ...{
            'stage': stageProbe,
            'errorCode': codeProbe,
            'errorRuntimeType': aliasProbe,
            'privateCarry': carryProbe,
          },
        },
      )..['buffered_at'] = now.toIso8601String();
      final store = _MemoryTelemetryBufferStore()
        ..encoded = jsonEncode({
          'version': version,
          'rows': [original],
        });
      final attempts = <Map<String, dynamic>>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        clock: () => now,
        bufferStore: store,
        bufferPersistDebounce: Duration.zero,
        rpc: (name, params) async {
          expect(name, 'record_app_log_v2');
          attempts.add(params);
          if (attempts.length == 1) {
            throw const PostgrestException(message: 'offline', code: '503');
          }
          return 'recorded';
        },
      );
      addTearDown(analytics.dispose);
      await analytics.initialize();
      // Let the restore-triggered rewrite run before asking for replay.
      await Future<void>.delayed(Duration.zero);
      final restoredDocument = store.encoded!;
      final wroteOnRestore = store.writeCalls > 0;
      await analytics.flushForTesting();
      expect(attempts.length, 1);
      expect(analytics.pendingLogsForTesting.single['client_row_id'], rowId);
      final retryDocument = store.encoded!;
      // Reintroduce a valid-shaped field after repair to exercise RPC replay.
      final retryFields =
          analytics.pendingLogsForTesting.single['fields']
              as Map<String, dynamic>;
      retryFields['privateCarry'] = carryProbe;
      expect(analyticsLogFieldsValid(retryFields, event: event), isTrue);
      now = now.add(const Duration(minutes: 2));
      await analytics.flushForTesting();
      await analytics.persistBufferForTesting();
      expect(attempts.length, 2);
      expect(analytics.pendingLogsForTesting.isEmpty, isTrue);
      expect(store.encoded == null, isTrue);

      expect(wroteOnRestore, isTrue);
      for (final document in [restoredDocument, retryDocument]) {
        expect(probes.any(document.contains), isFalse);
        final decoded = jsonDecode(document) as Map<String, dynamic>;
        final row = (decoded['rows'] as List).single as Map;
        expect(decoded['version'], 2);
        expect(row['client_row_id'], rowId);
        expect(row['error_code'] == 'unknown', isTrue);
        expect(jsonEncode(row['fields']) == jsonEncode(safeFields), isTrue);
      }
      final expected = {
        'p_event': event,
        'p_level': 'warning',
        'p_error_code': 'unknown',
        'p_fields': safeFields,
        'p_stack_digest': original['stack_digest'],
        'p_device_id': original['device_id'],
        'p_device_model': original['device_model'],
        'p_os_version': original['os_version'],
        'p_app_version': original['app_version'],
        'p_client_row_id': rowId,
        'p_session_id': original['session_id'],
      };
      for (final attempt in attempts) {
        expect(probes.any(jsonEncode(attempt).contains), isFalse);
        expect(jsonEncode(attempt) == jsonEncode(expected), isTrue);
      }
    });
  }

  test(
    'attachment projection preserves the 2048-byte admission cutoff',
    () async {
      final calls = <Map<String, dynamic>>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        rpc: (_, params) async {
          calls.add(params);
          return 'recorded';
        },
      );
      addTearDown(analytics.dispose);
      await analytics.initialize();
      final event = LogEvents.syncAttachmentDownloadDegraded.id;
      final ordinary = {
        'stage': LogValue.token('verify'),
        'runRef': LogValue.token('synthetic_run_reference_probe'),
        'sourceFailureRef': LogValue.token('synthetic_source_reference_probe'),
        for (var index = 0; index < 12; index++)
          'padding$index': LogValue.eventTrail(List.filled(80, 'a').join()),
      };
      final compact = jsonEncode(
        ordinary.map((key, value) => MapEntry(key, value.encoded)),
      );
      final jsonbBytes = compact.length + 2 * ordinary.length - 1;
      // The added JSONB entry costs 13 bytes besides the ASCII value.
      final trailLength = 2048 - jsonbBytes - ', "trail": ""'.length;
      for (final length in [trailLength, trailLength + 1]) {
        await analytics.logEvent(
          event,
          level: telemetry.LogLevel.warning,
          fields: {
            ...ordinary,
            'trail': LogValue.eventTrail(List.filled(length, 't').join()),
          },
        );
        expect(calls.length, 1);
      }
      expect(analytics.rejectedPayloadCountForTesting, 1);
      expect(
        jsonEncode(calls.single['p_fields']) == '{"stage":"verify"}',
        isTrue,
      );
    },
  );

  test('AppLogger admits a normalized tool breadcrumb', () {
    final logger = AppLogger.instance;
    Map<String, Object?>? breadcrumb;
    logger.installBreadcrumbSink((event, {category, type, data}) {
      if (event == LogEvents.agentToolFaultFailed.id) breadcrumb = data;
    });
    addTearDown(logger.clearBreadcrumbSink);
    logger.event(
      LogEvents.agentToolFaultFailed,
      fields: {
        'tool': LogValue.token('private_tool'),
        'origin': LogValue.token('kernel.arguments.private_key'),
      },
    );
    expect(breadcrumb, containsPair('tool', 'unknown_tool'));
    expect(breadcrumb, containsPair('origin', 'kernel_arguments'));
  });

  test('direct logger drops undeclared tool breadcrumb fields', () {
    _silenceDebugPrint();
    final logger = AppLogger.instance;
    Map<String, Object?>? breadcrumb;
    logger.installBreadcrumbSink((event, {category, type, data}) {
      if (event == LogEvents.agentToolFaultFailed.id) breadcrumb = data;
    });
    addTearDown(logger.clearBreadcrumbSink);
    const declared = {
      'tool': 'read_file',
      'origin': 'kernel.arguments',
      'faultCode': AgentFaultCode.timeout,
      'reason': AgentFaultCode.timeout,
    };
    logger.addBreadcrumb(
      LogEvents.agentToolFaultFailed.id,
      data: {...declared, 'tool_name': 'additional_tool'},
    );

    expect(breadcrumb!.containsKey('tool_name'), isFalse);
    for (final entry in declared.entries) {
      expect(breadcrumb![entry.key] == entry.value, isTrue, reason: entry.key);
    }
  });

  test('typed logger drops undeclared tool breadcrumb fields', () {
    _silenceDebugPrint();
    final logger = AppLogger.instance;
    Map<String, Object?>? breadcrumb;
    logger.installBreadcrumbSink((event, {category, type, data}) {
      if (event == LogEvents.agentToolFaultFailed.id) breadcrumb = data;
    });
    addTearDown(logger.clearBreadcrumbSink);
    logger.event(
      LogEvents.agentToolFaultFailed,
      fields: {
        'tool': LogValue.token('read_file'),
        'origin': LogValue.token('kernel.arguments'),
        'faultCode': LogValue.errorCode(AgentFaultCode.timeout),
        'reason': LogValue.errorCode(AgentFaultCode.timeout),
        'arbitrary': LogValue.flag(true),
      },
    );

    expect(breadcrumb!.containsKey('arbitrary'), isFalse);
    const declared = {
      'tool': 'read_file',
      'origin': 'kernel_arguments',
      'faultCode': AgentFaultCode.timeout,
      'reason': AgentFaultCode.timeout,
    };
    for (final entry in declared.entries) {
      expect(breadcrumb![entry.key] == entry.value, isTrue, reason: entry.key);
    }
  });

  test('capability execution filters direct logger crumbs', () {
    _silenceDebugPrint();
    final logger = AppLogger.instance;
    const event = LogEvents.agentCapabilityExecutionStarted;
    Map<String, Object?>? crumb;
    logger.installBreadcrumbSink((message, {category, type, data}) {
      if (message == event.id) crumb = data;
    });
    addTearDown(logger.clearBreadcrumbSink);
    const declared = {
      'name': 'read_file',
      'blockingCategory': 'read',
      'decision': 'allowed',
      'phase': 'result',
      'operationId': '1',
      'elapsedMs': '1',
      'jobId': '1',
      'outputLimitBytes': '1',
      'retentionDays': '1',
      'count': '1',
    };
    logger.addBreadcrumb(
      event.id,
      data: {...declared, 'tool_name': 'additional_tool'},
    );
    final data = crumb!;
    expect(data.containsKey('tool_name'), isFalse);
    expect(data.keys, unorderedEquals(declared.keys));
    for (final entry in declared.entries) {
      expect(data[entry.key] == entry.value, isTrue, reason: entry.key);
    }
  });

  test('capability execution filters typed logger crumbs', () {
    _silenceDebugPrint();
    final logger = AppLogger.instance;
    const event = LogEvents.agentCapabilityExecutionBlocked;
    Map<String, Object?>? crumb;
    logger.installBreadcrumbSink((message, {category, type, data}) {
      if (message == event.id) crumb = data;
    });
    addTearDown(logger.clearBreadcrumbSink);

    logger.event(
      event,
      fields: {
        'name': LogValue.token('read_file'),
        'attempt': LogValue.count(1),
        'arbitrary': LogValue.flag(true),
      },
    );

    final data = crumb!;
    expect(data.containsKey('arbitrary'), isFalse);
    expect(data.keys, unorderedEquals(['name', 'attempt']));
    expect(data['name'] == 'read_file', isTrue, reason: 'name');
    expect(data['attempt'] == '1', isTrue, reason: 'attempt');
  });

  test('logger drops structured values before the legacy breadcrumb sink', () {
    _silenceDebugPrint();
    final logger = AppLogger.instance;
    final event = LogEvents.toolsUrlFetchDegraded.id;
    Map<String, Object?>? crumb;
    logger.installBreadcrumbSink((message, {category, type, data}) {
      if (message == event) crumb = data;
    });
    addTearDown(logger.clearBreadcrumbSink);

    logger.addBreadcrumb(
      event,
      data: {
        'origin': ['review@example.invalid'],
        'phase': 'decode',
      },
    );

    expect(crumb!.containsKey('origin'), isFalse);
    expect(crumb!['phase'] == 'decode', isTrue, reason: 'phase');
  });

  test('typed URL fetch crumbs retain their declared fields', () {
    _silenceDebugPrint();
    final logger = AppLogger.instance;
    final crumbs = <String, Map<String, Object?>?>{};
    logger.installBreadcrumbSink((event, {category, type, data}) {
      crumbs[event] = data;
    });
    addTearDown(logger.clearBreadcrumbSink);
    final fieldsByEvent = {
      LogEvents.toolsUrlFetchStarted: {
        'operationId': LogValue.count(1),
        'entityKind': LogValue.token('skill_download'),
      },
      LogEvents.toolsUrlFetchOk: {
        'operationId': LogValue.count(1),
        'entityKind': LogValue.token('skill_download'),
        'byteCount': LogValue.count(2),
        'elapsedMs': LogValue.elapsed(const Duration(milliseconds: 3)),
      },
      LogEvents.toolsUrlFetchDegraded: {
        'failureType': LogValue.token('FormatException'),
        'phase': LogValue.token('decode'),
        'errorCode': LogValue.errorCode(AppErrorCode.operationInvalidFormat),
        'origin': LogValue.token('web_extract.executor'),
        'cleanupPhase': LogValue.token('response_cleanup'),
      },
      LogEvents.toolsUrlFetchTimedOut: {
        'operationId': LogValue.count(1),
        'entityKind': LogValue.token('skill_download'),
        'failureType': LogValue.token('TimeoutException'),
        'reason': LogValue.token('timeout'),
        'errorRuntimeType': LogValue.token('TimeoutException'),
        'errorCode': LogValue.errorCode(AppErrorCode.operationTimedOut),
        'elapsedMs': LogValue.elapsed(const Duration(milliseconds: 3)),
        'timedOut': LogValue.flag(true),
      },
    };
    for (final entry in fieldsByEvent.entries) {
      logger.event(
        entry.key,
        fields: {...entry.value, 'arbitrary': LogValue.flag(true)},
      );
      final crumb = crumbs[entry.key.id]!;
      expect(crumb.length, entry.value.length);
      for (final field in entry.value.entries) {
        expect(
          crumb[field.key] == field.value.encodedForField(field.key),
          isTrue,
          reason: '${entry.key.id} ${field.key}',
        );
      }
    }
  });

  test('logger drops redactor matches before forwarding legacy results', () {
    _silenceDebugPrint();
    final logger = AppLogger.instance;
    final crumbs = <Map<String, Object?>?>[];
    logger.installBreadcrumbSink((event, {category, type, data}) {
      if (event == LogEvents.analyticsSentryInitializationObserved.id) {
        crumbs.add(data);
      }
    });
    addTearDown(logger.clearBreadcrumbSink);
    const opaque =
        'aB7q'
        'W6zN'
        'm3Kt'
        'C9xV'
        'e5Hs'
        'P1uJ'
        'd8Lg'
        'R4yF';
    logger.event(
      LogEvents.analyticsSentryInitializationObserved,
      fields: {'result': LogValue.eventTrail(opaque)},
    );
    logger.event(
      LogEvents.analyticsSentryInitializationObserved,
      fields: {'result': LogValue.eventTrail('initialized')},
    );

    expect(crumbs.length, 2);
    expect(crumbs.first!.containsKey('result'), isFalse);
    expect(crumbs.last!['result'] == 'initialized', isTrue);
  });

  test('concurrent startup replays share one idempotent drain', () async {
    final store = _MemoryTelemetryBufferStore()
      ..encoded = _encodedTelemetryBuffer([_persistedTelemetryRow()]);
    final releaseReplay = Completer<String>();
    final replayStarted = Completer<void>();
    var persistedRowCalls = 0;
    var appStartedCalls = 0;
    final analytics = AnalyticsService(
      emitRemotely: true,
      bufferStore: store,
      rpc: (name, parameters) {
        if (parameters['p_event'] ==
            LogEvents.apiHermesReconciliationObserved.id) {
          persistedRowCalls += 1;
          if (!replayStarted.isCompleted) replayStarted.complete();
          return releaseReplay.future;
        }
        if (parameters['p_event'] == 'app.app_started.emitted') {
          appStartedCalls += 1;
        }
        return Future<String>.value('recorded');
      },
    );
    addTearDown(() {
      if (!releaseReplay.isCompleted) releaseReplay.complete('recorded');
    });
    await analytics.initialize();

    final first = analytics.replayAfterStartup();
    final second = analytics.replayAfterStartup();
    await replayStarted.future;

    expect(persistedRowCalls, 1);
    releaseReplay.complete('recorded');
    await Future.wait([first, second]);
    await analytics.replayAfterStartup();

    expect(persistedRowCalls, 1);
    expect(appStartedCalls, 1);
    expect(analytics.pendingLogsForTesting, isEmpty);
  });

  test('timed out replay keeps its stable id for a duplicate retry', () async {
    const bufferedId = '00000000-0000-4000-8000-000000000301';
    final store = _MemoryTelemetryBufferStore()
      ..encoded = _encodedTelemetryBuffer([_persistedTelemetryRow()]);
    final firstAttempt = Completer<String>();
    final attemptedIds = <String>[];
    final logLines = <String>[];
    var persistedRowCalls = 0;
    AppLogger.instance.installSessionSink(logLines.add);
    final analytics = AnalyticsService(
      emitRemotely: true,
      bufferStore: store,
      remoteReplayDeadline: const Duration(milliseconds: 100),
      localDebugSink: (_) {},
      rpc: (name, parameters) {
        if (parameters['p_event'] !=
            LogEvents.apiHermesReconciliationObserved.id) {
          return Future<String>.value('recorded');
        }
        persistedRowCalls += 1;
        attemptedIds.add(parameters['p_client_row_id']! as String);
        if (persistedRowCalls == 1) return firstAttempt.future;
        return Future<String>.value('duplicate');
      },
    );
    addTearDown(() {
      if (!firstAttempt.isCompleted) firstAttempt.complete('recorded');
    });
    await analytics.initialize();

    await analytics.replayAfterStartup();

    expect(
      analytics.pendingLogsForTesting.map((row) => row['event']),
      containsAll([
        LogEvents.apiHermesReconciliationObserved.id,
        'app.app_started.emitted',
      ]),
    );
    expect(store.encoded, isNotNull);
    expect(
      logLines.where(
        (line) => line.contains(LogEvents.analyticsLogBufferDrainTimedOut.id),
      ),
      hasLength(1),
    );
    analytics.clearRemoteCooldownForTesting();

    await analytics.replayAfterStartup();

    expect(attemptedIds, [bufferedId, bufferedId]);
    expect(analytics.pendingLogsForTesting, isEmpty);
    expect(store.encoded, isNull);
  });

  test('timed out app-start row is durable and keeps its id', () async {
    final store = _MemoryTelemetryBufferStore();
    final firstAttempt = Completer<String>();
    final attemptedIds = <String>[];
    var appStartedCalls = 0;
    final analytics = AnalyticsService(
      emitRemotely: true,
      bufferStore: store,
      remoteReplayDeadline: const Duration(milliseconds: 100),
      localDebugSink: (_) {},
      rpc: (name, parameters) {
        if (parameters['p_event'] != 'app.app_started.emitted') {
          return Future<String>.value('recorded');
        }
        appStartedCalls += 1;
        attemptedIds.add(parameters['p_client_row_id']! as String);
        if (appStartedCalls == 1) return firstAttempt.future;
        return Future<String>.value('duplicate');
      },
    );
    addTearDown(() {
      if (!firstAttempt.isCompleted) firstAttempt.complete('recorded');
    });
    await analytics.initialize();

    await analytics.replayAfterStartup();

    expect(analytics.pendingLogsForTesting, hasLength(1));
    expect(
      analytics.pendingLogsForTesting.single['event'],
      'app.app_started.emitted',
    );
    expect(store.encoded, isNotNull);
    analytics.clearRemoteCooldownForTesting();

    await analytics.replayAfterStartup();

    expect(attemptedIds, hasLength(2));
    expect(attemptedIds.first, attemptedIds.last);
    expect(analytics.pendingLogsForTesting, isEmpty);
    expect(store.encoded, isNull);
  });

  test(
    'offline replay remains durable and succeeds on the next attempt',
    () async {
      var now = DateTime.utc(2026, 9, 8, 12);
      var offline = true;
      final store = _MemoryTelemetryBufferStore()
        ..encoded = _encodedTelemetryBuffer([_persistedTelemetryRow()]);
      final attemptedIds = <String>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        bufferStore: store,
        clock: () => now,
        localDebugSink: (_) {},
        rpc: (name, parameters) async {
          if (parameters['p_event'] ==
              LogEvents.apiHermesReconciliationObserved.id) {
            attemptedIds.add(parameters['p_client_row_id']! as String);
            if (offline) throw const SocketException('offline');
          }
          return 'recorded';
        },
      );
      await analytics.initialize();

      await analytics.replayAfterStartup();

      expect(
        analytics.pendingLogsForTesting.map((row) => row['event']),
        containsAll([
          LogEvents.apiHermesReconciliationObserved.id,
          'app.app_started.emitted',
        ]),
      );
      expect(store.encoded, isNotNull);

      offline = false;
      now = now.add(const Duration(minutes: 2));
      await analytics.replayAfterStartup();

      expect(attemptedIds, [
        '00000000-0000-4000-8000-000000000301',
        '00000000-0000-4000-8000-000000000301',
      ]);
      expect(analytics.pendingLogsForTesting, isEmpty);
      expect(store.encoded, isNull);
    },
  );

  // Preservation check for identity binding across replay.
  test('rebind keeps a buffered row with its original session owner', () async {
    final store = _MemoryTelemetryBufferStore()
      ..encoded = _encodedTelemetryBuffer([
        _persistedTelemetryRow(sessionId: 'oldsession'),
      ]);
    final remoteCalls = <Map<String, dynamic>>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      bufferStore: store,
      rpc: (name, parameters) async {
        remoteCalls.add(Map<String, dynamic>.from(parameters));
        return 'recorded';
      },
    );
    await analytics.initialize();
    analytics.bindSessionId('newsession');

    await analytics.replayAfterStartup();

    final replayed = remoteCalls.singleWhere(
      (row) => row['p_event'] == LogEvents.apiHermesReconciliationObserved.id,
    );
    final appStarted = remoteCalls.singleWhere(
      (row) => row['p_event'] == 'app.app_started.emitted',
    );
    expect(replayed['p_session_id'], 'oldsession');
    expect(appStarted['p_session_id'], 'newsession');
  });

  test(
    'opt-out during replay clears data and stops later launch sends',
    () async {
      final store = _MemoryTelemetryBufferStore()
        ..encoded = _encodedTelemetryBuffer([_persistedTelemetryRow()]);
      final replayStarted = Completer<void>();
      final releaseReplay = Completer<String>();
      final remoteEvents = <String>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        bufferStore: store,
        rpc: (name, parameters) {
          final event = parameters['p_event']! as String;
          remoteEvents.add(event);
          if (event == LogEvents.apiHermesReconciliationObserved.id) {
            replayStarted.complete();
            return releaseReplay.future;
          }
          return Future<String>.value('recorded');
        },
      );
      addTearDown(() {
        if (!releaseReplay.isCompleted) releaseReplay.complete('recorded');
      });
      await analytics.initialize();

      final replay = analytics.replayAfterStartup();
      await replayStarted.future;
      await analytics.setEnabled(false);
      releaseReplay.complete('recorded');
      await replay;

      expect(analytics.isEnabled, isFalse);
      expect(analytics.pendingLogsForTesting, isEmpty);
      expect(store.encoded, isNull);
      expect(remoteEvents, [LogEvents.apiHermesReconciliationObserved.id]);
    },
  );

  for (final replayFromBuffer in [true, false]) {
    test(
      'consent revoked during admission prevents ${replayFromBuffer ? 'replay' : 'direct'} RPC',
      () async {
        final store = _MemoryTelemetryBufferStore();
        if (replayFromBuffer) {
          store.encoded = _encodedTelemetryBuffer([_persistedTelemetryRow()]);
        }
        final prefs = await SharedPreferences.getInstance();
        late AnalyticsService analytics;
        Future<void>? optOut;
        var revokeOnAdmission = false;
        final bucket = TelemetryTokenBucket(
          preferences: prefs,
          clock: () {
            if (revokeOnAdmission) {
              revokeOnAdmission = false;
              optOut = analytics.setEnabled(false);
            }
            return DateTime.utc(2026, 9, 8);
          },
        );
        var remoteCalls = 0;
        analytics = AnalyticsService(
          emitRemotely: true,
          bufferStore: store,
          tokenBucket: bucket,
          rpc: (_, parameters) async {
            remoteCalls++;
            return 'recorded';
          },
        );
        await analytics.initialize();
        revokeOnAdmission = true;
        if (replayFromBuffer) {
          await analytics.replayAfterStartup();
        } else {
          await analytics.logEvent('api_call');
        }
        await optOut;
        expect(analytics.isEnabled, isFalse);
        expect(remoteCalls, 0);
        expect(analytics.pendingLogsForTesting, isEmpty);
        expect(store.encoded, isNull);
      },
    );
  }

  test('different logical records receive different client_row_ids', () async {
    final clientRowIds = <String>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      rpc: (name, parameters) async {
        clientRowIds.add(parameters['p_client_row_id']! as String);
        return 'recorded';
      },
    );
    await analytics.initialize();
    clientRowIds.clear();

    await analytics.logEvent('api_call', extraData: {'duration_ms': 1});
    await analytics.logEvent('api_call', extraData: {'duration_ms': 2});

    final rfc4122Pattern = RegExp(
      r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
    );
    expect(clientRowIds, hasLength(2));
    expect(clientRowIds, everyElement(matches(rfc4122Pattern)));
    expect(clientRowIds.first, isNot(clientRowIds.last));
  });

  test(
    'quota, capacity, and grammar rejection drop once per local episode',
    () async {
      final localLines = <String>[];
      final structuredLines = <String>[];
      AppLogger.instance.installSessionSink(structuredLines.add);
      var response = 'recorded';
      var rejectGrammar = false;
      var callCount = 0;
      final analytics = AnalyticsService(
        emitRemotely: true,
        localDebugSink: localLines.add,
        rpc: (name, parameters) async {
          callCount += 1;
          if (rejectGrammar) {
            throw const PostgrestException(
              message: 'Invalid log fields',
              code: '22023',
            );
          }
          return response;
        },
      );
      await analytics.initialize();
      localLines.clear();
      callCount = 0;

      response = 'quota_exceeded';
      await analytics.logEvent('api_call');
      await analytics.logEvent('api_call');
      expect(
        localLines.where((line) => line.contains('quota exceeded')),
        hasLength(1),
      );

      response = 'capacity_guard';
      await analytics.logEvent('api_call');
      await analytics.logEvent('api_call');
      expect(
        localLines.where((line) => line.contains('capacity guard')),
        hasLength(1),
      );

      response = 'recorded';
      await analytics.logEvent('api_call');
      rejectGrammar = true;
      await analytics.logEvent('api_call');
      await analytics.logEvent('api_call');
      expect(
        structuredLines.where(
          (line) => line.contains(LogEvents.analyticsRejectObserved.id),
        ),
        hasLength(1),
      );
      expect(analytics.rejectedPayloadCountForTesting, 2);
      expect(analytics.pendingLogsForTesting, isEmpty);
      expect(callCount, 7);
      expect(localLines.every((line) => !line.contains('[WARNING]')), isTrue);
    },
  );

  test(
    'remote failure uses only the local sink and logs once per episode',
    () async {
      final localLines = <String>[];
      var remoteCalls = 0;
      var fail = false;
      final analytics = AnalyticsService(
        emitRemotely: true,
        localDebugSink: localLines.add,
        rpc: (name, parameters) async {
          remoteCalls += 1;
          if (fail) throw const SocketException('offline');
          return 'recorded';
        },
      );
      await analytics.initialize();
      localLines.clear();
      remoteCalls = 0;
      fail = true;

      await analytics.logEvent('api_call');
      await analytics.logEvent('api_call');

      expect(remoteCalls, 1);
      expect(
        localLines.where((line) => line.contains('remote log send failed')),
        hasLength(1),
      );
    },
  );

  test('empty bucket keeps a buffered retry without another RPC', () async {
    var now = DateTime.utc(2026, 7, 30, 12);
    final localLines = <String>[];
    final structuredLines = <String>[];
    AppLogger.instance.installSessionSink(structuredLines.add);
    final preferences = await SharedPreferences.getInstance();
    final bucket = TelemetryTokenBucket(
      preferences: preferences,
      clock: () => now,
      localDebugSink: localLines.add,
      capacity: 2,
      refillTokensPerHour: 0,
    );
    var fail = false;
    var remoteCalls = 0;
    final analytics = AnalyticsService(
      emitRemotely: true,
      clock: () => now,
      localDebugSink: localLines.add,
      tokenBucket: bucket,
      rpc: (name, parameters) async {
        remoteCalls += 1;
        if (fail) throw const SocketException('offline');
        return 'recorded';
      },
    );
    await analytics.initialize();
    await analytics.replayAfterStartup();
    remoteCalls = 0;
    fail = true;

    await analytics.logEvent('api_call');
    expect(analytics.pendingLogsForTesting, hasLength(1));
    now = now.add(const Duration(minutes: 2));
    fail = false;
    await analytics.flushForTesting();

    expect(remoteCalls, 1);
    expect(analytics.pendingLogsForTesting, hasLength(1));
    expect(
      localLines.where((line) => line.contains('empty; dropping')),
      hasLength(1),
    );
    expect(structuredLines.join('\n'), contains('retryState=rate_limited'));
    expect(structuredLines.join('\n'), contains('attempted=0'));
  });

  test('durable buffer round trips across service instances', () async {
    final store = _MemoryTelemetryBufferStore();
    var offline = false;
    final first = AnalyticsService(
      emitRemotely: true,
      bufferStore: store,
      localDebugSink: (_) {},
      rpc: (name, parameters) async {
        if (offline) throw const SocketException('offline');
        return 'recorded';
      },
    );
    await first.initialize();
    offline = true;

    await first.logEvent('api_call', extraData: {'duration_ms': 17});
    await first.persistBufferForTesting();
    expect(store.encoded, isNotNull);

    final replayed = <Map<String, dynamic>>[];
    final second = AnalyticsService(
      emitRemotely: true,
      bufferStore: store,
      localDebugSink: (_) {},
      rpc: (name, parameters) async {
        replayed.add(Map<String, dynamic>.from(parameters));
        return 'recorded';
      },
    );
    await second.initialize();
    await second.replayAfterStartup();
    await second.persistBufferForTesting();

    expect(
      replayed.where((row) => row['p_event'] == 'api.api_call.emitted'),
      hasLength(1),
    );
    expect(second.pendingLogsForTesting, isEmpty);
    expect(store.encoded, isNull);
  });

  test('duplicate replay result is terminal and removed', () async {
    final store = _MemoryTelemetryBufferStore();
    var offline = false;
    final first = AnalyticsService(
      emitRemotely: true,
      bufferStore: store,
      localDebugSink: (_) {},
      rpc: (name, parameters) async {
        if (offline) throw const SocketException('offline');
        return 'recorded';
      },
    );
    await first.initialize();
    offline = true;
    await first.logEvent('api_call');
    await first.persistBufferForTesting();

    final logLines = <String>[];
    AppLogger.instance.installSessionSink(logLines.add);
    final second = AnalyticsService(
      emitRemotely: true,
      bufferStore: store,
      localDebugSink: (_) {},
      rpc: (name, parameters) async =>
          parameters['p_event'] == 'api.api_call.emitted'
          ? 'duplicate'
          : 'recorded',
    );
    await second.initialize();
    await second.replayAfterStartup();
    await second.persistBufferForTesting();

    expect(second.pendingLogsForTesting, isEmpty);
    expect(store.encoded, isNull);
    expect(
      logLines.singleWhere(
        (line) => line.contains(LogEvents.analyticsLogBufferDrainObserved.id),
      ),
      contains('duplicated=1'),
    );
  });

  test('full buffer preserves the causal first row and drops newest', () async {
    final preferences = await SharedPreferences.getInstance();
    final store = _MemoryTelemetryBufferStore();
    var offline = false;
    final first = AnalyticsService(
      emitRemotely: true,
      bufferStore: store,
      localDebugSink: (_) {},
      tokenBucket: TelemetryTokenBucket(
        preferences: preferences,
        capacity: 1000,
        refillTokensPerHour: 0,
      ),
      rpc: (name, parameters) async {
        if (offline) throw const SocketException('offline');
        return 'recorded';
      },
    );
    await first.initialize();
    offline = true;
    for (var index = 0; index <= 100; index++) {
      await first.logEvent('api_call', extraData: {'duration_ms': index});
    }
    await first.persistBufferForTesting();
    expect(first.pendingLogsForTesting, hasLength(100));

    final replayedDurations = <int>[];
    final second = AnalyticsService(
      emitRemotely: true,
      bufferStore: store,
      localDebugSink: (_) {},
      tokenBucket: TelemetryTokenBucket(
        preferences: preferences,
        capacity: 1000,
        refillTokensPerHour: 0,
      ),
      rpc: (name, parameters) async {
        final fields = parameters['p_fields'] as Map<String, dynamic>?;
        final duration = fields?['durationMs'];
        if (duration is int) replayedDurations.add(duration);
        return 'recorded';
      },
    );
    await second.initialize();
    await second.replayAfterStartup();

    expect(replayedDurations, contains(0));
    expect(replayedDurations, isNot(contains(100)));
  });

  test('persisted document never exceeds the hard byte ceiling', () async {
    final store = _MemoryTelemetryBufferStore();
    var offline = false;
    final analytics = AnalyticsService(
      emitRemotely: true,
      bufferStore: store,
      localDebugSink: (_) {},
      rpc: (name, parameters) async {
        if (offline) throw const SocketException('offline');
        return 'recorded';
      },
    );
    await analytics.initialize();
    offline = true;
    final fields = {
      for (var index = 0; index < 16; index++)
        'field$index': LogValue.token(List.filled(80, 'x').join()),
    };

    for (var index = 0; index < 100; index++) {
      await analytics.logEvent('api.byte_ceiling.observed', fields: fields);
    }
    await analytics.persistBufferForTesting();

    expect(analytics.pendingLogsForTesting.length, lessThan(100));
    expect(utf8.encode(store.encoded!).length, lessThanOrEqualTo(64 * 1024));
  });

  test('rows older than the age ceiling are counted and not sent', () async {
    var now = DateTime.utc(2026, 7, 1, 12);
    final store = _MemoryTelemetryBufferStore();
    var offline = false;
    final first = AnalyticsService(
      emitRemotely: true,
      bufferStore: store,
      clock: () => now,
      localDebugSink: (_) {},
      rpc: (name, parameters) async {
        if (offline) throw const SocketException('offline');
        return 'recorded';
      },
    );
    await first.initialize();
    offline = true;
    await first.logEvent('api_call');
    await first.persistBufferForTesting();

    now = now.add(AnalyticsService.bufferMaxAge + const Duration(seconds: 1));
    final replayedEvents = <String>[];
    final logLines = <String>[];
    AppLogger.instance.installSessionSink(logLines.add);
    final second = AnalyticsService(
      emitRemotely: true,
      bufferStore: store,
      clock: () => now,
      localDebugSink: (_) {},
      rpc: (name, parameters) async {
        replayedEvents.add(parameters['p_event']! as String);
        return 'recorded';
      },
    );
    await second.initialize();
    await second.replayAfterStartup();

    expect(replayedEvents, isNot(contains('api.api_call.emitted')));
    expect(second.pendingLogsForTesting, isEmpty);
    expect(
      logLines.singleWhere(
        (line) => line.contains(LogEvents.analyticsLogBufferDrainObserved.id),
      ),
      contains('droppedByAge=1'),
    );
  });

  test('corrupt persisted state degrades to an empty buffer', () async {
    final store = _MemoryTelemetryBufferStore()..encoded = '{not-json';
    final logLines = <String>[];
    final remoteEvents = <String>[];
    AppLogger.instance.installSessionSink(logLines.add);
    final analytics = AnalyticsService(
      emitRemotely: true,
      bufferStore: store,
      rpc: (name, parameters) async {
        remoteEvents.add(parameters['p_event']! as String);
        return 'recorded';
      },
    );

    await analytics.initialize();

    expect(analytics.pendingLogsForTesting, isEmpty);
    expect(remoteEvents, isNot(contains('api.api_call.emitted')));
    expect(store.encoded, isNull);
    expect(
      logLines.where(
        (line) => line.contains(LogEvents.analyticsLogBufferDrainDegraded.id),
      ),
      hasLength(1),
    );
  });

  test('persisted null device id is hydrated before replay', () async {
    final store = _MemoryTelemetryBufferStore()
      ..encoded = _encodedTelemetryBuffer([
        _persistedTelemetryRow(deviceId: null),
      ]);
    final remoteCalls = <Map<String, dynamic>>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      bufferStore: store,
      localDebugSink: (_) {},
      rpc: (name, parameters) async {
        remoteCalls.add(Map<String, dynamic>.from(parameters));
        return 'recorded';
      },
    );

    await analytics.initialize();
    await analytics.replayAfterStartup();

    final replayed = remoteCalls.where(
      (row) => row['p_event'] == LogEvents.apiHermesReconciliationObserved.id,
    );
    expect(replayed, hasLength(1));
    expect(replayed.single['p_device_id'], isA<String>());
    expect(replayed.single['p_device_id'], isNotEmpty);
    expect(analytics.pendingLogsForTesting, isEmpty);
  });

  test(
    'invalid persisted SQL values are locally rejected before RPC',
    () async {
      final tooManyFields = <String, Object>{
        for (var index = 0; index < 17; index++) 'field$index': index,
      };
      final oversizedFields = <String, Object>{
        'trail': List.filled(1024, 't').join(),
        for (var index = 0; index < 15; index++)
          'field$index': List.filled(80, 'v').join(),
      };
      final invalidRows = <Map<String, dynamic>>[
        _persistedTelemetryRow(deviceId: ''),
        _persistedTelemetryRow(clientRowId: 'not-a-uuid'),
        _persistedTelemetryRow(sessionId: 'contains-dash'),
        _persistedTelemetryRow(deviceId: List.filled(129, 'd').join()),
        _persistedTelemetryRow(deviceModel: List.filled(201, 'm').join()),
        _persistedTelemetryRow(osVersion: List.filled(201, 'o').join()),
        _persistedTelemetryRow(appVersion: List.filled(65, 'a').join()),
        _persistedTelemetryRow(errorCode: List.filled(65, 'e').join()),
        _persistedTelemetryRow(stackDigest: List.filled(65, 'a').join()),
        _persistedTelemetryRow(event: 'api.${List.filled(65, 'a').join()}.ok'),
        _persistedTelemetryRow(level: 'warn'),
        _persistedTelemetryRow(fields: <Object>[]),
        _persistedTelemetryRow(fields: tooManyFields),
        _persistedTelemetryRow(fields: {'value': List.filled(81, 'v').join()}),
        _persistedTelemetryRow(fields: oversizedFields),
      ];
      final store = _MemoryTelemetryBufferStore()
        ..encoded = _encodedTelemetryBuffer(invalidRows);
      final remoteCalls = <Map<String, dynamic>>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        bufferStore: store,
        localDebugSink: (_) {},
        rpc: (name, parameters) async {
          remoteCalls.add(Map<String, dynamic>.from(parameters));
          return 'recorded';
        },
      );

      await analytics.initialize();
      await analytics.replayAfterStartup();

      expect(
        remoteCalls.where(
          (row) =>
              row['p_event'] == LogEvents.apiHermesReconciliationObserved.id,
        ),
        isEmpty,
      );
      expect(analytics.rejectedPayloadCountForTesting, invalidRows.length);
      expect(analytics.pendingLogsForTesting, isEmpty);
    },
  );

  test(
    'terminal replay rejection emits one local diagnostic and is not drained',
    () async {
      const secret = 'PRIVATE_DATABASE_REJECTION_DETAIL';
      final store = _MemoryTelemetryBufferStore()
        ..encoded = _encodedTelemetryBuffer([
          _persistedTelemetryRow(event: LogEvents.apiProviderFailed.id),
        ]);
      final localLines = <String>[];
      final remoteEvents = <String>[];
      final rejectionStarted = Completer<void>();
      final releaseRejection = Completer<void>();
      AppLogger.instance.installSessionSink(localLines.add);
      final analytics = AnalyticsService(
        emitRemotely: true,
        bufferStore: store,
        localDebugSink: (_) {},
        rpc: (name, parameters) async {
          final event = parameters['p_event']! as String;
          remoteEvents.add(event);
          if (event == LogEvents.apiProviderFailed.id) {
            rejectionStarted.complete();
            await releaseRejection.future;
            throw const PostgrestException(message: secret, code: '22023');
          }
          return 'recorded';
        },
      );

      await analytics.initialize();
      final replay = analytics.replayAfterStartup();
      await rejectionStarted.future;
      AppLogger.instance.installRemoteSink(analytics);
      releaseRejection.complete();
      await replay;
      await Future<void>.delayed(Duration.zero);

      final rejectionLines = localLines.where(
        (line) => line.contains(LogEvents.analyticsRejectObserved.id),
      );
      expect(rejectionLines, hasLength(1));
      expect(rejectionLines.single, contains('reason=server_grammar'));
      expect(rejectionLines.single, contains('count=1'));
      expect(rejectionLines.single, isNot(contains(secret)));
      expect(
        remoteEvents.where(
          (event) => event == LogEvents.analyticsRejectObserved.id,
        ),
        isEmpty,
      );
      expect(
        remoteEvents.where((event) => event == LogEvents.apiProviderFailed.id),
        hasLength(1),
      );
      expect(
        localLines.singleWhere(
          (line) => line.contains(LogEvents.analyticsLogBufferDrainObserved.id),
        ),
        contains('drained=0'),
      );
      expect(analytics.pendingLogsForTesting, isEmpty);
    },
  );

  // Preservation check for consent before replay.
  test('launch opt-out deletes persisted rows without replay', () async {
    final store = _MemoryTelemetryBufferStore();
    var offline = false;
    final first = AnalyticsService(
      emitRemotely: true,
      bufferStore: store,
      localDebugSink: (_) {},
      rpc: (name, parameters) async {
        if (offline) throw const SocketException('offline');
        return 'recorded';
      },
    );
    await first.initialize();
    offline = true;
    await first.logEvent('api_call');
    await first.persistBufferForTesting();
    expect(store.encoded, isNotNull);

    SharedPreferences.setMockInitialValues({
      AnalyticsService.enabledPreferenceKey: false,
    });
    final replayed = <Map<String, dynamic>>[];
    final second = AnalyticsService(
      emitRemotely: true,
      bufferStore: store,
      rpc: (name, parameters) async {
        replayed.add(parameters);
        return 'recorded';
      },
    );
    await second.initialize();
    await second.replayAfterStartup();

    expect(second.isEnabled, isFalse);
    expect(replayed, isEmpty);
    expect(store.encoded, isNull);
    expect(store.deleteCalls, greaterThan(0));
  });

  test('log path does not await a debounced persistence write', () async {
    final store = _MemoryTelemetryBufferStore();
    var offline = false;
    final analytics = AnalyticsService(
      emitRemotely: true,
      bufferStore: store,
      bufferPersistDebounce: Duration.zero,
      localDebugSink: (_) {},
      rpc: (name, parameters) async {
        if (offline) throw const SocketException('offline');
        return 'recorded';
      },
    );
    await analytics.initialize();
    offline = true;
    store.writeGate = Completer<void>();

    await analytics.logEvent('api_call').timeout(const Duration(seconds: 1));
    await store.writeStarted.future.timeout(const Duration(seconds: 1));

    expect(store.writeGate!.isCompleted, isFalse);
    store.writeGate!.complete();
  });

  test('persist degradation is emitted once per failure episode', () async {
    final store = _MemoryTelemetryBufferStore()..failWrites = true;
    var offline = false;
    final logLines = <String>[];
    AppLogger.instance.installSessionSink(logLines.add);
    final analytics = AnalyticsService(
      emitRemotely: true,
      bufferStore: store,
      localDebugSink: (_) {},
      rpc: (name, parameters) async {
        if (offline) throw const SocketException('offline');
        return 'recorded';
      },
    );
    await analytics.initialize();
    offline = true;

    await analytics.logEvent('api_call');
    await analytics.persistBufferForTesting();
    await analytics.logEvent('api_call');
    await analytics.persistBufferForTesting();

    expect(
      logLines.where(
        (line) => line.contains(LogEvents.analyticsLogBufferPersistDegraded.id),
      ),
      hasLength(1),
    );
  });

  test(
    'errors buffered before identity are delivered once after initialization',
    () async {
      final store = _MemoryTelemetryBufferStore();
      final delivered = <Map<String, dynamic>>[];
      final allowIdentityLoad = Completer<void>();
      var invalidDeviceAttempts = 0;
      final analytics = AnalyticsService(
        emitRemotely: true,
        bufferStore: store,
        identityLoadBarrier: allowIdentityLoad.future,
        rpc: (name, parameters) async {
          final deviceId = parameters['p_device_id'];
          if (deviceId is! String || deviceId.isEmpty) {
            invalidDeviceAttempts += 1;
            throw const PostgrestException(
              message: 'Invalid device id',
              code: '22023',
            );
          }
          delivered.add(Map<String, dynamic>.from(parameters));
          return 'recorded';
        },
      );

      final initialization = analytics.initialize();
      while (!analytics.bufferReadyForTesting) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(analytics.initializedForTesting, isFalse);

      final log = analytics.logError(
        'platform_error',
        const _TestLoggableError('startup_test_error'),
      );
      expect(
        analytics.pendingLogsForTesting.single['event'],
        'app.platform_error.emitted',
      );
      expect(analytics.pendingLogsForTesting.single['device_id'], isNull);
      await log;
      allowIdentityLoad.complete();
      await initialization;
      await analytics.replayAfterStartup();

      expect(invalidDeviceAttempts, 0);
      expect(
        delivered.where(
          (row) => row['p_event'] == 'app.platform_error.emitted',
        ),
        hasLength(1),
      );
      expect(analytics.pendingLogsForTesting, isEmpty);
    },
  );

  test(
    'Sentry policy disables print breadcrumbs and strips content fields',
    () async {
      _silenceDebugPrint();
      const apiKey = 'sk-abc123456789';
      const jwt = 'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ1c2VyMTIzIn0.signature123';
      const email = 'private@example.test';
      const privatePath = '/home/private-user/project/lib/private.dart';
      const prompt = 'private prompt body should not leave device';
      final analytics = AnalyticsService(defaultEnabled: true);
      final sentry = SentryService(analytics: analytics);
      final options = SentryFlutterOptions();
      sentry.configurePrivacyOptionsForTesting(options);
      final stackTrace = SentryStackTrace(
        frames: [
          SentryStackFrame(
            absPath: privatePath,
            fileName: privatePath,
            function: 'safeFunction',
            contextLine: prompt,
            vars: {'prompt': prompt},
          ),
        ],
      );
      final event = SentryEvent(
        throwable: const _TestLoggableError('test_coded_error'),
        message: SentryMessage(prompt, template: email, params: [apiKey]),
        transaction: privatePath,
        culprit: prompt,
        platform: privatePath,
        logger: email,
        serverName: apiKey,
        release: privatePath,
        dist: email,
        environment: prompt,
        modules: {'private_module': jwt},
        tags: {
          'error_context': 'zone_error',
          'error_type': 'StateError',
          'backup_state': 'idle',
          'Bad-Key': 'idle',
          'api_token': apiKey,
        },
        user: SentryUser(id: jwt, email: email),
        contexts:
            Contexts(
                app: SentryApp(
                  name: 'UnboundChat',
                  version: '1.2.3',
                  identifier: 'com.unboundchat.app',
                  deviceAppHash: jwt,
                ),
                runtimes: [
                  SentryRuntime(
                    name: 'Dart',
                    version: '3.9.0',
                    rawDescription: privatePath,
                  ),
                ],
              )
              ..['private'] = prompt
              ..['response'] = {'body': prompt},
        // ignore: deprecated_member_use
        extra: {'prompt': prompt},
        request: SentryRequest(
          url: 'https://example.test/?key=$apiKey',
          headers: {'authorization': jwt},
          data: prompt,
        ),
        exceptions: [
          SentryException(
            type: 'TestLoggableError',
            value: prompt,
            throwable: StateError(prompt),
            stackTrace: stackTrace,
            mechanism: Mechanism(type: 'generic', handled: false),
          ),
        ],
        threads: [SentryThread(name: email, stacktrace: stackTrace)],
        breadcrumbs: [
          Breadcrumb(
            message: email,
            category: 'http',
            type: 'http',
            data: {
              'api_key': apiKey,
              'jwt': jwt,
              'email': email,
              'path': privatePath,
              'prompt': prompt,
              'attempt_count': 2,
              'backup_state': 'idle',
            },
          ),
        ],
      );

      final scrubbed = await Future.value(options.beforeSend!(event, Hint()));

      expect(options.enablePrintBreadcrumbs, isFalse);
      expect(options.nativeDatabasePath, isNull);
      final desktop = options.platform.isLinux || options.platform.isWindows;
      expect(options.autoInitializeNativeSdk, !desktop);
      expect(options.enableNativeCrashHandling, !desktop);
      expect(options.anrEnabled, isTrue);
      expect(options.enableTombstone, isFalse);
      expect(options.enableWatchdogTerminationTracking, isFalse);
      expect(options.enableAppHangTracking, isTrue);
      expect(options.enableAutoSessionTracking, isFalse);
      expect(options.enableAutoNativeBreadcrumbs, isFalse);
      expect(options.enableNdkScopeSync, isFalse);
      expect(options.enableNativeTraceSync, isFalse);
      expect(options.attachScreenshot, isFalse);
      expect((options as dynamic).attachViewHierarchy, isFalse);
      expect(options.reportViewHierarchyIdentifiers, isFalse);
      expect(options.captureFailedRequests, isFalse);
      expect(options.captureNativeFailedRequests, isFalse);
      expect(options.sendDefaultPii, isFalse);
      expect(options.replay.sessionSampleRate, 0);
      expect(options.replay.onErrorSampleRate, 0);
      expect(options.enableAutoPerformanceTracing, isFalse);
      expect(options.enableFramesTracking, isFalse);
      expect(scrubbed, isNotNull);
      expect(identical(scrubbed, event), isTrue);
      expect(scrubbed!.message!.formatted, 'zone_error');
      expect(scrubbed.message!.template, isNull);
      expect(scrubbed.message!.params, isNull);
      expect(scrubbed.transaction, isNull);
      expect(scrubbed.culprit, isNull);
      expect(scrubbed.platform, isNull);
      expect(scrubbed.logger, isNull);
      expect(scrubbed.serverName, isNull);
      expect(scrubbed.release, isNull);
      expect(scrubbed.dist, isNull);
      expect(scrubbed.environment, isNull);
      expect(scrubbed.modules, isNull);
      expect(scrubbed.user, isNull);
      expect(scrubbed.request, isNull);
      expect(scrubbed.contexts.app?.name, 'UnboundChat');
      expect(scrubbed.contexts.app?.version, '1.2.3');
      expect(scrubbed.contexts.runtimes.single.name, 'Dart');
      expect(scrubbed.contexts.runtimes.single.rawDescription, isNull);
      expect(scrubbed.contexts, isNot(contains('private')));
      expect(scrubbed.contexts, isNot(contains('response')));
      expect(
        mapEquals(scrubbed.tags, const {
          'error_context': 'zone_error',
          'error_coded': 'true',
          'error_code': 'test_coded_error',
        }),
        isTrue,
      );
      // ignore: deprecated_member_use
      expect(scrubbed.extra, isNull);
      expect(scrubbed.fingerprint, ['zone_error', 'test_coded_error']);
      expect(scrubbed.exceptions!.single.type, 'TestLoggableError');
      expect(scrubbed.exceptions!.single.value, 'test_coded_error');
      expect(scrubbed.exceptions!.single.throwable, isNull);
      expect(scrubbed.exceptions!.single.mechanism?.type, 'generic');
      final safeFrame = scrubbed.exceptions!.single.stackTrace!.frames.single;
      expect(safeFrame.absPath, isNull);
      expect(safeFrame.fileName, 'private.dart');
      expect(safeFrame.function, 'safeFunction');
      expect(safeFrame.contextLine, isNull);
      expect(safeFrame.vars, isEmpty);
      expect(scrubbed.breadcrumbs!.single.message, isNull);
      expect(scrubbed.breadcrumbs!.single.data, {
        'attempt_count': 2,
        'backup_state': 'idle',
      });
      final serialized = scrubbed.toJson();
      final serializedText = serialized.toString();
      for (final canary in [apiKey, jwt, email, privatePath, prompt]) {
        expect(serializedText, isNot(contains(canary)));
      }

      final adversarial = SentryEvent(
        tags: {'error_context': 'application_error'},
        exceptions: [
          SentryException(
            type: 'PrivateCustomerName',
            value: 'private payload',
          ),
        ],
      );
      final adversarialScrubbed = await Future.value(
        options.beforeSend!(adversarial, Hint()),
      );
      expect(adversarialScrubbed!.tags, {
        'error_context': 'application_error',
        'error_coded': 'false',
      });
      expect(adversarialScrubbed.fingerprint, [
        '{{ default }}',
        'application_error',
        'uncoded',
      ]);
      expect(
        adversarialScrubbed.exceptions!.single.type,
        'PrivateCustomerName',
      );
      expect(adversarialScrubbed.exceptions!.single.value, isNull);
      expect(
        adversarialScrubbed.toJson().toString(),
        isNot(contains('private payload')),
      );
    },
  );

  test('Sentry builds a fixed legacy migration outcome event', () {
    final sentry = _RecordingSentryService(
      analytics: AnalyticsService(defaultEnabled: true),
    );

    sentry.captureLegacyGuestMigrationOutcome(
      outcome: LegacyGuestMigrationOutcome.failed,
      stage: 'preparingAttachmentFiles',
      sanitizedErrorType: 'StateError',
      schemaFrom: 34,
      schemaTo: 40,
      itemCount: 10000,
      elapsedMs: 321,
      attempt: LegacyGuestMigrationAttempt.retry,
    );

    final event = sentry.events.single;
    expect(event.message!.formatted, 'legacy_guest_migration_outcome');
    expect(event.level, SentryLevel.error);
    expect(event.fingerprint, ['legacy_guest_migration_outcome', 'failed']);
    expect(event.tags, {
      'migration_outcome': 'failed',
      'migration_stage': 'preparingAttachmentFiles',
      'migration_error_type': 'StateError',
      'migration_schema_from': '34',
      'migration_schema_to': '40',
      'migration_item_count': '10000',
      'migration_elapsed_ms': '321',
      'migration_attempt': 'retry',
    });
  });

  test('Sentry maps an unknown legacy migration stage to unknown', () {
    final sentry = _RecordingSentryService(
      analytics: AnalyticsService(defaultEnabled: true),
    );

    sentry.captureLegacyGuestMigrationOutcome(
      outcome: LegacyGuestMigrationOutcome.fallback,
      stage: 'futureMigrationStage',
      sanitizedErrorType: null,
      schemaFrom: 34,
      schemaTo: 40,
      itemCount: 1,
      elapsedMs: 2,
      attempt: LegacyGuestMigrationAttempt.initial,
    );

    final event = sentry.events.single;
    expect(event.level, SentryLevel.info);
    expect(event.tags, containsPair('migration_outcome', 'fallback'));
    expect(event.tags, containsPair('migration_stage', 'unknown'));
  });

  test(
    'Sentry scrubber preserves only bounded legacy migration tags',
    () async {
      const secret = '/private/customer/workspace.sqlite';
      final sentry = SentryService(
        analytics: AnalyticsService(defaultEnabled: true),
      );
      final options = SentryFlutterOptions();
      sentry.configurePrivacyOptionsForTesting(options);
      final event = SentryEvent(
        message: SentryMessage('legacy_guest_migration_outcome'),
        tags: {
          'migration_outcome': 'degraded',
          'migration_stage': 'persistingCompletion',
          'migration_error_type': 'StateError',
          'migration_schema_from': '34',
          'migration_schema_to': '40',
          'migration_item_count': '10000',
          'migration_elapsed_ms': '321',
          'migration_attempt': 'initial',
          'workspace_path': secret,
          'migration_unknown': secret,
        },
        unknown: {'path': secret},
      );

      final scrubbed = await Future.value(options.beforeSend!(event, Hint()));

      expect(scrubbed, isNotNull);
      expect(scrubbed!.message!.formatted, 'legacy_guest_migration_outcome');
      expect(scrubbed.fingerprint, [
        'legacy_guest_migration_outcome',
        'degraded',
      ]);
      expect(scrubbed.tags, {
        'migration_outcome': 'degraded',
        'migration_stage': 'persistingCompletion',
        'migration_error_type': 'StateError',
        'migration_schema_from': '34',
        'migration_schema_to': '40',
        'migration_item_count': '10000',
        'migration_elapsed_ms': '321',
        'migration_attempt': 'initial',
      });
      expect(scrubbed.toJson().toString(), isNot(contains(secret)));

      final adversarial = SentryEvent(
        message: SentryMessage('legacy_guest_migration_outcome'),
        tags: {
          'migration_stage': secret,
          'migration_error_type': secret,
          'migration_schema_from': '-1',
          'migration_attempt': secret,
        },
      );
      final adversarialScrubbed = await Future.value(
        options.beforeSend!(adversarial, Hint()),
      );
      expect(adversarialScrubbed!.tags, {
        'migration_stage': 'unknown',
        'migration_error_type': 'ApplicationError',
      });
      expect(adversarialScrubbed.toJson().toString(), isNot(contains(secret)));
    },
  );

  test(
    'legacy migration event is not captured when telemetry is disabled',
    () async {
      final sentry = _RecordingSentryService(
        analytics: AnalyticsService(defaultEnabled: true),
      );
      await sentry.setEnabled(false);

      sentry.captureLegacyGuestMigrationOutcome(
        outcome: LegacyGuestMigrationOutcome.success,
        stage: 'persistingCompletion',
        sanitizedErrorType: null,
        schemaFrom: 40,
        schemaTo: 40,
        itemCount: 1,
        elapsedMs: 1,
        attempt: LegacyGuestMigrationAttempt.initial,
      );

      expect(sentry.events, isEmpty);
    },
  );
}

final class _RecordingSentryService extends SdkTestSentryService {
  _RecordingSentryService({required super.analytics});

  final events = <SentryEvent>[];

  @override
  bool get isActive => isEnabled;

  @override
  Future<SentryId> captureEvent(SentryEvent event) async {
    events.add(event);
    return const SentryId.empty();
  }
}

final class _TestLoggableError with LoggableError implements Exception {
  const _TestLoggableError(this.errorCode);

  @override
  final String errorCode;
}

String _encodedTelemetryBuffer(List<Map<String, dynamic>> rows) =>
    jsonEncode({'version': 1, 'rows': rows});

Map<String, dynamic> _persistedTelemetryRow({
  String level = 'info',
  String? event,
  String? errorCode,
  Object? fields = const {'attempt': 1},
  String? stackDigest,
  String? sessionId,
  String clientRowId = '00000000-0000-4000-8000-000000000301',
  String? deviceId = 'persisted-device',
  String? deviceModel = 'persisted model',
  String? osVersion = 'persisted os',
  String? appVersion = '1.5.90+475',
}) => {
  'level': level,
  'event': event ?? LogEvents.apiHermesReconciliationObserved.id,
  'error_code': errorCode,
  'fields': fields,
  'stack_digest': stackDigest,
  'session_id': sessionId,
  'client_row_id': clientRowId,
  'device_id': deviceId,
  'device_model': deviceModel,
  'os_version': osVersion,
  'app_version': appVersion,
  'buffered_at': DateTime.now().toUtc().toIso8601String(),
};

final class _MemoryTelemetryBufferStore implements TelemetryBufferStore {
  String? encoded;
  int readCalls = 0;
  int writeCalls = 0;
  int deleteCalls = 0;
  Completer<void>? readGate;
  Completer<void>? writeGate;
  Completer<void> writeStarted = Completer<void>();
  bool failWrites = false;

  @override
  Future<String?> read() async {
    readCalls += 1;
    await readGate?.future;
    return encoded;
  }

  @override
  Future<void> write(String value) async {
    writeCalls += 1;
    if (!writeStarted.isCompleted) writeStarted.complete();
    final gate = writeGate;
    if (gate != null) await gate.future;
    if (failWrites) throw StateError('fake write failure');
    encoded = value;
  }

  @override
  Future<void> delete() async {
    deleteCalls += 1;
    encoded = null;
  }
}

void _silenceDebugPrint() {
  final previous = debugPrint;
  debugPrint = (String? message, {int? wrapWidth}) {};
  addTearDown(() => debugPrint = previous);
}
