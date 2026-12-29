// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show SupabaseClient;
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/navigation/notification_open_timing.dart';
import 'package:unboundchat/core/navigation/notification_route_admission.dart';
import 'package:unboundchat/services/agent/trace/agent_tool_fault.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_event.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'package:unboundchat/services/logging/log_settings_provider.dart';
import 'package:unboundchat/services/sync/presigned_s3_blob_store.dart';
import 'package:unboundchat/services/sync/remote_blob_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({
      AnalyticsService.enabledPreferenceKey: true,
      'analytics_enabled_explicit': true,
    });
    AppLogger.instance.clearEventTrailForTesting();
    AppLogger.instance.clearBreadcrumbSink();
  });

  group('notification open telemetry', () {
    late List<({String name, Map<String, dynamic> parameters})> calls;

    setUp(() async {
      calls = [];
      final analytics = AnalyticsService(
        emitRemotely: true,
        rpc: (name, parameters) async {
          calls.add((name: name, parameters: parameters));
          return 'recorded';
        },
      );
      addTearDown(analytics.dispose);
      await analytics.initialize();
      calls.clear();
      final logger = AppLogger.instance;
      logger.installRemoteSink(analytics);
      addTearDown(logger.clearRemoteSink);
    });

    test('tap receipt sends only timing fields', () async {
      final timing = NotificationOpenTiming();
      timing.stage('tap_received');
      await Future<void>.delayed(Duration.zero);

      expect(calls, hasLength(1));
      final call = calls.single;
      expect(call.name, 'record_app_log_v2');
      expect(call.parameters['p_event'], 'ui.notification_open.ok');
      final fields = Map<String, dynamic>.from(
        call.parameters['p_fields'] as Map,
      )..remove('trail');
      expect(fields, {
        'operationId': timing.operationId.toString(),
        'decision': 'tap_received',
        'elapsedMs': matches(r'^\d+$'),
      });
    });

    testWidgets('chat route commit sends timing without target IDs', (
      tester,
    ) async {
      final router = GoRouter(
        routes: [
          GoRoute(path: '/', builder: (_, _) => const Text('Home')),
          GoRoute(path: '/chat/:id', builder: (_, _) => const Text('Chat')),
        ],
      );
      final admission = NotificationRouteAdmission();
      addTearDown(router.dispose);
      addTearDown(admission.dispose);
      await tester.pumpWidget(MaterialApp.router(routerConfig: router));
      await tester.pumpAndSettle();

      final timing = NotificationOpenTiming();
      timing.run(() => admission.go(router, '/chat/42?message=7'));
      await tester.pumpAndSettle();

      expect(find.text('Chat'), findsOneWidget);
      expect(calls, hasLength(1));
      final call = calls.single;
      expect(call.name, 'record_app_log_v2');
      expect(call.parameters['p_event'], 'ui.notification_open.ok');
      final fields = Map<String, dynamic>.from(
        call.parameters['p_fields'] as Map,
      )..remove('trail');
      expect(fields, {
        'operationId': timing.operationId.toString(),
        'decision': 'route_committed',
        'elapsedMs': matches(r'^\d+$'),
      });
    });
  });

  test(
    'failed structured event carries v2 id, code, fields, and stack digest',
    () async {
      final calls = <Map<String, dynamic>>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        rpc: (name, parameters) async {
          expect(name, 'record_app_log_v2');
          calls.add(Map<String, dynamic>.from(parameters));
          return 'recorded';
        },
      );
      await analytics.initialize();
      calls.clear();
      AppLogger.instance.clearEventTrailForTesting();
      final logger = AppLogger.instance;
      logger.installRemoteSink(analytics);
      addTearDown(logger.clearRemoteSink);
      const event = LogEvent(
        LogSubsystem.sync,
        'push',
        LogOutcome.failed,
        category: LogCategory.sync,
      );
      final stack = StackTrace.fromString(
        '#0 push (package:unboundchat/services/sync/sync_service.dart:10:4)\n'
        '#1 main (package:unboundchat/main.dart:20:8)\n'
        '#2 vendor (package:vendor/private.dart:30:1)',
      );

      logger.event(
        event,
        fields: {
          'attempt': LogValue.count(3),
          LogFields.errorCode: LogValue.errorCode('explicit_fallback'),
        },
        error: const _CodedError('sync_push_outcome_unknown'),
        stackTrace: stack,
      );
      await Future<void>.delayed(Duration.zero);

      final call = calls.single;
      expect(call['p_event'], 'sync.push.failed');
      expect(call['p_level'], 'error');
      expect(call['p_error_code'], 'sync_push_outcome_unknown');
      expect(call['p_fields'], {
        'attempt': '3',
        'errorCode': 'explicit_fallback',
        'trail': 'sync.push.failed-0',
      });
      expect(call['p_stack_digest'], '233359d9c95972eef370596c2e7fb620');
      expect(call.keys, {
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
      });
    },
  );

  test('opted-in info event reaches the RPC with fields intact', () async {
    final calls = <Map<String, dynamic>>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      rpc: (name, parameters) async {
        expect(name, 'record_app_log_v2');
        calls.add(Map<String, dynamic>.from(parameters));
        return 'recorded';
      },
    );
    await analytics.initialize();
    calls.clear();
    final logger = AppLogger.instance;
    logger.clearEventTrailForTesting();
    logger.installRemoteSink(analytics);
    addTearDown(logger.clearRemoteSink);

    logger.event(
      LogEvents.performanceStartupObserved,
      fields: startupTimingFields(
        logger: const Duration(milliseconds: 12),
        independentServices: const Duration(milliseconds: 1),
        engagementAnalytics: const Duration(milliseconds: 2),
        desktopServices: const Duration(milliseconds: 3),
        total: const Duration(milliseconds: 34),
        loggerSteps: const {
          'logger': Duration(milliseconds: 0),
          'preferences': Duration(milliseconds: 1),
          'service_providers': Duration(milliseconds: 1),
          'keyring': Duration(milliseconds: 0),
          'retired_home_preference': Duration(milliseconds: 1),
          'auth_restore': Duration(milliseconds: 3),
          'local_data': Duration(milliseconds: 5),
          'auth_callbacks': Duration(milliseconds: 1),
        },
      ),
    );
    await Future<void>.delayed(Duration.zero);

    expect(calls, hasLength(1));
    expect(calls.single['p_event'], 'performance.startup.observed');
    expect(calls.single['p_level'], 'info');
    expect(calls.single['p_fields'], {
      'loggerMs': '12',
      'totalMs': '34',
      'independentServicesMs': '1',
      'engagementAnalyticsMs': '2',
      'desktopServicesMs': '3',
      'loggerAdmissionMs': '0',
      'loggerPreferencesMs': '1',
      'loggerProvidersMs': '1',
      'loggerKeyringMs': '0',
      'loggerRetiredHomeMs': '1',
      'authRestoreMs': '3',
      'localDataRecoveryMs': '5',
      'authCallbacksMs': '1',
      'trail': 'performance.startup.observed-0',
    });
  });

  test('only opted-in info is remote and trace stays local', () async {
    final calls = <Map<String, dynamic>>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      rpc: (name, parameters) async {
        calls.add(Map<String, dynamic>.from(parameters));
        return 'recorded';
      },
    );
    await analytics.initialize();
    calls.clear();
    final logger = AppLogger.instance;
    final previousSettings = logger.settings;
    logger.clearEventTrailForTesting();
    logger.updateSettings(const LogSettings(debugEnabled: true));
    logger.installRemoteSink(analytics);
    addTearDown(() {
      logger.clearRemoteSink();
      logger.updateSettings(previousSettings);
    });

    logger.event(
      const LogEvent(
        LogSubsystem.sync,
        'ordinary_info',
        LogOutcome.observed,
        category: LogCategory.sync,
      ),
    );
    logger.event(
      const LogEvent(
        LogSubsystem.sync,
        'detail',
        LogOutcome.trace,
        category: LogCategory.sync,
      ),
    );
    logger.event(LogEvents.performanceStartupObserved);
    await Future<void>.delayed(Duration.zero);

    expect(calls, hasLength(1));
    expect(calls.single['p_event'], 'performance.startup.observed');
  });

  test('even an opted-in trace event stays local', () async {
    final calls = <Map<String, dynamic>>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      rpc: (name, parameters) async {
        calls.add(Map<String, dynamic>.from(parameters));
        return 'recorded';
      },
    );
    await analytics.initialize();
    calls.clear();
    final logger = AppLogger.instance;
    final previousSettings = logger.settings;
    logger.updateSettings(const LogSettings(debugEnabled: true));
    logger.installRemoteSink(analytics);
    addTearDown(() {
      logger.clearRemoteSink();
      logger.updateSettings(previousSettings);
    });
    final event =
        Function.apply(
              LogEvent.new,
              [
                LogSubsystem.performance,
                'remote_trace_probe',
                LogOutcome.trace,
              ],
              {#category: LogCategory.performance, #remote: true},
            )
            as LogEvent;

    logger.event(event);
    await Future<void>.delayed(Duration.zero);

    expect(calls, isEmpty);
  });

  test('opted-in info carries the preceding event trail', () async {
    final calls = <Map<String, dynamic>>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      rpc: (name, parameters) async {
        calls.add(Map<String, dynamic>.from(parameters));
        return 'recorded';
      },
    );
    await analytics.initialize();
    calls.clear();
    final logger = AppLogger.instance;
    logger.clearEventTrailForTesting();
    logger.installRemoteSink(analytics);
    addTearDown(logger.clearRemoteSink);

    logger.event(
      const LogEvent(
        LogSubsystem.sync,
        'prepare',
        LogOutcome.observed,
        category: LogCategory.sync,
      ),
    );
    logger.event(LogEvents.performanceStartupObserved);
    await Future<void>.delayed(Duration.zero);

    final trail = (calls.single['p_fields'] as Map)['trail'] as String;
    expect(trail, startsWith('sync.prepare.observed-'));
    expect(trail, contains('+performance.startup.observed-'));
  });

  for (final (start, stored, withdraw) in [
    ('a saved no', {AnalyticsService.enabledPreferenceKey: false}, false),
    ('no answer', <String, Object>{}, false),
    (
      'a withdrawn yes',
      {
        AnalyticsService.enabledPreferenceKey: true,
        'analytics_enabled_explicit': true,
      },
      true,
    ),
  ]) {
    test(
      'after $start an event without permission joins no later trail',
      () async {
        final calls = <Map<String, dynamic>>[];
        final analytics = AnalyticsService(
          emitRemotely: true,
          rpc: (name, parameters) async {
            calls.add(Map<String, dynamic>.from(parameters));
            return 'recorded';
          },
        );
        addTearDown(analytics.dispose);
        addTearDown(() async {
          if (!analytics.isEnabled) await analytics.setEnabled(true);
        });
        SharedPreferences.setMockInitialValues(stored);
        await analytics.initialize();
        if (withdraw) await analytics.setEnabled(false);
        expect(analytics.isEnabled, isFalse);
        calls.clear();
        final logger = AppLogger.instance;
        logger.clearEventTrailForTesting();
        logger.installRemoteSink(analytics);
        addTearDown(logger.clearRemoteSink);

        logger.event(
          const LogEvent(
            LogSubsystem.sync,
            'before_choice',
            LogOutcome.observed,
            category: LogCategory.sync,
          ),
        );
        await Future<void>.delayed(Duration.zero);
        await analytics.flushForTesting();
        expect(calls, isEmpty);
        expect(analytics.pendingLogsForTesting, isEmpty);

        await analytics.setEnabled(true);
        calls.clear();
        logger.event(
          const LogEvent(
            LogSubsystem.sync,
            'after_choice',
            LogOutcome.observed,
            category: LogCategory.sync,
          ),
        );
        logger.event(LogEvents.performanceStartupObserved);
        await Future<void>.delayed(Duration.zero);

        final trail = (calls.single['p_fields'] as Map)['trail'] as String;
        expect(trail, startsWith('sync.after_choice.observed-'));
        expect('$calls', isNot(contains('before_choice')));
      },
    );
  }

  test(
    'warning and error remain remote with code, digest, and trail',
    () async {
      final calls = <Map<String, dynamic>>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        rpc: (name, parameters) async {
          calls.add(Map<String, dynamic>.from(parameters));
          return 'recorded';
        },
      );
      await analytics.initialize();
      calls.clear();
      final logger = AppLogger.instance;
      logger.clearEventTrailForTesting();
      logger.installRemoteSink(analytics);
      addTearDown(logger.clearRemoteSink);

      logger.event(
        const LogEvent(
          LogSubsystem.sync,
          'pull',
          LogOutcome.degraded,
          category: LogCategory.sync,
        ),
        error: const _CodedError('sync_pull_outcome_unknown'),
      );
      logger.event(
        const LogEvent(
          LogSubsystem.sync,
          'push',
          LogOutcome.failed,
          category: LogCategory.sync,
        ),
        error: const _CodedError('sync_push_outcome_unknown'),
        stackTrace: StackTrace.fromString(
          '#0 push '
          '(package:unboundchat/services/sync/sync_service.dart:10:4)',
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(calls, hasLength(2));
      expect(calls.first['p_level'], 'warning');
      expect(calls.first['p_error_code'], 'sync_pull_outcome_unknown');
      expect(calls.last['p_level'], 'error');
      expect(calls.last['p_error_code'], 'sync_push_outcome_unknown');
      for (final call in calls) {
        expect(call['p_stack_digest'], matches(RegExp(r'^[a-f0-9]{32}$')));
        expect(call['p_fields'], contains('trail'));
      }
    },
  );

  for (final (explicit, releaseVisible) in [
    (true, false),
    (false, false),
    (false, true),
  ]) {
    for (final reviewed in [true, false]) {
      test(
        'analytics code slot explicit=$explicit releaseVisible=$releaseVisible '
        'reviewed=$reviewed',
        () async {
          const event = LogEvents.chatSendMessageFailed;
          final code = reviewed
              ? AppErrorCode.providerRateLimited
              : explicit
              ? 'fixture_explicit_code'
              : 'fixture_derived_code';
          final calls = <Map<String, dynamic>>[];
          final analytics = AnalyticsService(
            emitRemotely: true,
            rpc: (_, parameters) async {
              calls.add(Map<String, dynamic>.from(parameters));
              return 'recorded';
            },
          );
          await analytics.initialize();
          calls.clear();

          final logger = AppLogger.instance;
          logger.clearEventTrailForTesting();
          final lines = <String>[];
          final crumbs = <Map<String, Object?>>[];
          logger.installSessionSink(lines.add);
          logger.installBreadcrumbSink(
            (_, {category, type, data}) => crumbs.add(data!),
          );
          logger.installRemoteSink(analytics);
          addTearDown(logger.clearSessionSink);
          addTearDown(logger.clearBreadcrumbSink);
          addTearDown(logger.clearRemoteSink);

          logger.event(
            event,
            fields: {
              if (explicit) LogFields.errorCode: LogValue.errorCode(code),
              LogFields.errorRuntimeType: LogValue.errorType(_CodedError(code)),
            },
            error: explicit
                ? null
                : _FieldCarryingError(
                    errorCode: code,
                    fields: {'stage': LogValue.token('fixture_explicit_stage')},
                  ),
            releaseVisible: releaseVisible,
          );
          await Future<void>.delayed(Duration.zero);

          final expectedFields = [
            if (explicit) 'errorCode=$code',
            'errorRuntimeType=ApplicationError',
            if (!explicit) ...[
              'stage=fixture_explicit_stage',
              'errorCode=$code',
              'errorType=ApplicationError',
            ],
          ].join(' ');
          final line = lines.single;
          expect(
            line.substring(line.indexOf('] ') + 2) ==
                'ERROR   [CHAT] event=${event.id} $expectedFields',
            isTrue,
            reason: 'lane 1 local line bytes after the timestamp',
          );
          final crumbFields = {
            if (explicit) LogFields.errorCode: code,
            LogFields.errorRuntimeType: 'ApplicationError',
            if (!explicit) 'stage': 'fixture_explicit_stage',
          };
          expect(
            jsonEncode(crumbs) == jsonEncode([crumbFields]),
            isTrue,
            reason: 'lane 1 breadcrumb fields and order',
          );
          final call = calls.single;
          expect(call['p_event'], event.id);
          expect(
            jsonEncode(call['p_fields']) ==
                jsonEncode({
                  ...crumbFields,
                  LogFields.errorRuntimeType: code,
                  'trail': '${event.id}-0',
                }),
            isTrue,
            reason: 'lane 1 analytics fields and order',
          );

          final expectedCode = reviewed ? code : AgentFaultCode.unknown;
          expect(
            call['p_error_code'] == expectedCode,
            isTrue,
            reason: 'analytics code slot has the expected bytes',
          );
        },
      );
    }
  }

  test('LoggableError carried fields reach the remote payload', () async {
    final calls = <Map<String, dynamic>>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      rpc: (name, parameters) async {
        calls.add(Map<String, dynamic>.from(parameters));
        return 'recorded';
      },
    );
    await analytics.initialize();
    calls.clear();
    final logger = AppLogger.instance;
    logger.installRemoteSink(analytics);
    addTearDown(logger.clearRemoteSink);

    logger.event(
      const LogEvent(
        LogSubsystem.api,
        'provider_request',
        LogOutcome.failed,
        category: LogCategory.api,
      ),
      error: _FieldCarryingError(
        errorCode: 'provider_request_failed',
        fields: {
          'providerCode': LogValue.token('rate_limited'),
          'statusCode': LogValue.number(429),
        },
      ),
    );
    await Future<void>.delayed(Duration.zero);

    expect(
      calls.single['p_fields'],
      containsPair('providerCode', 'rate_limited'),
    );
    expect(calls.single['p_fields'], containsPair('statusCode', '429'));
  });

  test('call-site fields win over carried fields', () async {
    final calls = <Map<String, dynamic>>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      rpc: (name, parameters) async {
        calls.add(Map<String, dynamic>.from(parameters));
        return 'recorded';
      },
    );
    await analytics.initialize();
    calls.clear();
    final logger = AppLogger.instance;
    logger.installRemoteSink(analytics);
    addTearDown(logger.clearRemoteSink);

    logger.event(
      const LogEvent(
        LogSubsystem.api,
        'provider_request',
        LogOutcome.failed,
        category: LogCategory.api,
      ),
      fields: {'statusCode': LogValue.number(503)},
      error: _FieldCarryingError(
        errorCode: 'provider_request_failed',
        fields: {'statusCode': LogValue.number(429)},
      ),
    );
    await Future<void>.delayed(Duration.zero);

    expect(calls.single['p_fields'], containsPair('statusCode', '503'));
  });

  test('hostile carried fields are dropped independently', () async {
    final calls = <Map<String, dynamic>>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      rpc: (name, parameters) async {
        calls.add(Map<String, dynamic>.from(parameters));
        return 'recorded';
      },
    );
    await analytics.initialize();
    calls.clear();
    final logger = AppLogger.instance;
    logger.installRemoteSink(analytics);
    addTearDown(logger.clearRemoteSink);

    logger.event(
      const LogEvent(
        LogSubsystem.api,
        'provider_request',
        LogOutcome.failed,
        category: LogCategory.api,
      ),
      error: _HostileFieldCarryingError(),
    );
    logger.event(
      const LogEvent(
        LogSubsystem.api,
        'provider_request',
        LogOutcome.failed,
        category: LogCategory.api,
      ),
      error: _WrongTypeFieldCarryingError(),
    );
    await Future<void>.delayed(Duration.zero);

    final fields = calls.first['p_fields'] as Map<String, dynamic>;
    expect(fields, containsPair('validField', 'safe'));
    expect(fields, isNot(contains('Invalid-Key')));
    expect(fields, isNot(contains('invalidValue')));
    expect(fields, isNot(contains('overlongValue')));
    expect(calls.last['p_fields'], isNot(contains('wrongType')));
  });

  test('carried-field overflow is bounded and visible in the row', () async {
    final calls = <Map<String, dynamic>>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      rpc: (name, parameters) async {
        calls.add(Map<String, dynamic>.from(parameters));
        return 'recorded';
      },
    );
    await analytics.initialize();
    calls.clear();
    final logger = AppLogger.instance;
    logger.installRemoteSink(analytics);
    addTearDown(logger.clearRemoteSink);

    logger.event(
      const LogEvent(
        LogSubsystem.api,
        'provider_request',
        LogOutcome.failed,
        category: LogCategory.api,
      ),
      fields: {
        'field01': LogValue.count(1),
        'field02': LogValue.count(2),
        'field03': LogValue.count(3),
        'field04': LogValue.count(4),
        'field05': LogValue.count(5),
        'field06': LogValue.count(6),
        'field07': LogValue.count(7),
        'field08': LogValue.count(8),
        'field09': LogValue.count(9),
        'field10': LogValue.count(10),
        'field11': LogValue.count(11),
        'field12': LogValue.count(12),
        'field13': LogValue.count(13),
        'field14': LogValue.count(14),
        'field15': LogValue.count(15),
      },
      error: _FieldCarryingError(
        errorCode: 'provider_request_failed',
        fields: {
          'providerCode': LogValue.token('rate_limited'),
          'statusCode': LogValue.number(429),
        },
      ),
    );
    await Future<void>.delayed(Duration.zero);

    final fields = calls.single['p_fields'] as Map<String, dynamic>;
    expect(fields, hasLength(16));
    expect(fields, containsPair('field15', '15'));
    expect(fields, containsPair('carriedFieldsDropped', '2'));
    expect(fields, isNot(contains('trail')));
    expect(fields, isNot(contains('providerCode')));
    expect(fields, isNot(contains('statusCode')));
  });

  test(
    'attachment projection follows carry fit and trail precedence',
    () async {
      const carryProbe = 'synthetic_attachment_carry_probe';
      const event = LogEvents.syncAttachmentDownloadDegraded;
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
      await analytics.setEnabled(true);
      expect(calls.map((row) => row['p_event']), [
        'analytics.analytics_enabled.emitted',
      ]);
      calls.clear();
      final logger = AppLogger.instance..installRemoteSink(analytics);
      addTearDown(logger.clearRemoteSink);

      for (final explicitCount in [13, 14, 15]) {
        logger.clearEventTrailForTesting();
        logger.event(
          event,
          fields: {
            'stage': LogValue.token('verify'),
            for (var index = 1; index < explicitCount; index++)
              'probe$index': LogValue.count(index),
          },
          error: _FieldCarryingError(
            errorCode: AppErrorCode.attachmentDownloadFailed,
            fields: {
              'stage': LogValue.token('download'),
              'blobAction': LogValue.token('get'),
              'privateCarry': LogValue.token(carryProbe),
            },
          ),
          releaseVisible: true,
        );
        await Future<void>.delayed(Duration.zero);
      }

      expect(calls.length, 3);
      for (final (index, row) in calls.indexed) {
        expect(!jsonEncode(row).contains(carryProbe), isTrue);
        expect(row['p_event'], event.id);
        expect(row['p_error_code'], AppErrorCode.attachmentDownloadFailed);
        final expected = {
          'stage': 'verify',
          if (index == 0) 'blobAction': 'get' else 'carriedFieldsDropped': '2',
          if (index < 2) 'trail': '${event.id}-0',
        };
        expect(jsonEncode(row['p_fields']) == jsonEncode(expected), isTrue);
      }
    },
  );

  test(
    'attachment timeout reporters retain both deadline codes and S3 fields',
    () async {
      const event = LogEvents.syncAttachmentDownloadTimedOut;
      final calls = <Map<String, dynamic>>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        rpc: (_, params) async {
          if (params['p_event'] == event.id) calls.add(params);
          return 'recorded';
        },
      );
      addTearDown(analytics.dispose);
      await analytics.initialize();
      await analytics.setEnabled(true);
      final logger = AppLogger.instance..installRemoteSink(analytics);
      addTearDown(logger.clearRemoteSink);

      final upstream = _DownloadTimeoutStore();
      final bounded = BoundedRemoteBlobStore(upstream);
      for (final (error, code, reason) in [
        (
          TimeoutException('Fake deadline'),
          AppErrorCode.operationTimedOut,
          'deadline_exceeded',
        ),
        (
          _FieldCarryingError(
            errorCode: AppErrorCode.providerTimeout,
            fields: const {},
          ),
          AppErrorCode.providerTimeout,
          AppErrorCode.providerTimeout,
        ),
      ]) {
        logger.clearEventTrailForTesting();
        when(
          () => upstream.getObject('key', expectedSize: null),
        ).thenAnswer((_) async => throw error);
        await expectLater(bounded.getObject('key'), throwsA(isA<Exception>()));
        await Future<void>.delayed(Duration.zero);
        final row = calls.last;
        final fields = Map<String, dynamic>.from(row['p_fields'] as Map);
        expect(fields.keys, [
          'reason',
          'errorRuntimeType',
          'errorCode',
          'stage',
          'elapsedMs',
          'timedOut',
          'trail',
        ]);
        expect(row['p_error_code'], code);
        expect(fields.remove('elapsedMs'), matches(r'^\d+$'));
        expect(fields, {
          'reason': reason,
          'errorRuntimeType': code,
          'errorCode': code,
          'stage': 'download',
          'timedOut': 'true',
          'trail': '${event.id}-0',
        });
      }

      final dio = Dio()
        ..interceptors.add(
          InterceptorsWrapper(
            onRequest: (options, handler) => handler.reject(
              DioException(
                type: DioExceptionType.receiveTimeout,
                requestOptions: options,
              ),
            ),
          ),
        );
      addTearDown(() => dio.close(force: true));
      final client = SupabaseClient('https://example.test', 'test-anon-key')
        ..auth.stopAutoRefresh();
      addTearDown(client.dispose);
      final s3 = PresignedS3BlobStore(
        supabase: client,
        dio: dio,
        invokeFunction: (_, _) async => {'url': 'https://storage.test/blob'},
      );
      logger.clearEventTrailForTesting();
      await expectLater(
        s3.getObject('key'),
        throwsA(isA<RemoteBlobStoreException>()),
      );
      await Future<void>.delayed(Duration.zero);
      expect(calls, hasLength(3));
      final row = calls.last;
      final fields = Map<String, dynamic>.from(row['p_fields'] as Map);
      expect(fields.keys, [
        'stage',
        'elapsedMs',
        'errorCode',
        'blobAction',
        'syncPhase',
        'sourceFailureRef',
        'socketFault',
        'failureSubtype',
        'retriable',
        'trail',
      ]);
      expect(
        row['p_error_code'],
        AppErrorCode.attachmentDownloadOutcomeUnknown,
      );
      expect(fields.remove('elapsedMs'), matches(r'^\d+$'));
      expect(fields.remove('sourceFailureRef'), matches(r'^[a-f0-9]{10}$'));
      final trail = fields.remove('trail') as String;
      expect(
        trail.split('+').last,
        matches('^${RegExp.escape(event.id)}-\\d+\$'),
      );
      expect(fields, {
        'stage': 'download',
        'errorCode': AppErrorCode.attachmentDownloadOutcomeUnknown,
        'blobAction': 'get',
        'syncPhase': 'download',
        'socketFault': 'timeout',
        'failureSubtype': 'get_timeout',
        'retriable': 'true',
      });
    },
  );

  test(
    'warnings get stable fallback digests while trace and info stay local',
    () async {
      final calls = <Map<String, dynamic>>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        rpc: (name, parameters) async {
          calls.add(Map<String, dynamic>.from(parameters));
          return 'recorded';
        },
      );
      await analytics.initialize();
      calls.clear();
      final logger = AppLogger.instance;
      final previousSettings = logger.settings;
      logger.updateSettings(const LogSettings(debugEnabled: true));
      logger.installRemoteSink(analytics);
      addTearDown(() {
        logger.clearRemoteSink();
        logger.updateSettings(previousSettings);
      });

      void emitWarning() {
        logger.event(
          const LogEvent(
            LogSubsystem.performance,
            'digest_probe',
            LogOutcome.degraded,
            category: LogCategory.performance,
          ),
        );
      }

      logger.event(
        const LogEvent(
          LogSubsystem.performance,
          'digest_probe',
          LogOutcome.trace,
          category: LogCategory.performance,
        ),
      );
      logger.event(
        const LogEvent(
          LogSubsystem.performance,
          'digest_probe',
          LogOutcome.observed,
          category: LogCategory.performance,
        ),
      );
      emitWarning();
      emitWarning();
      await Future<void>.delayed(Duration.zero);

      expect(calls, hasLength(2));
      final digests = calls.map((call) => call['p_stack_digest']).toList();
      expect(digests, everyElement(matches(RegExp(r'^[a-f0-9]{32}$'))));
      expect(digests.toSet(), hasLength(1));
    },
  );

  test('releaseVisible structured event also reaches remote', () async {
    final calls = <Map<String, dynamic>>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      rpc: (name, parameters) async {
        calls.add(parameters);
        return 'recorded';
      },
    );
    await analytics.initialize();
    calls.clear();
    AppLogger.instance.clearEventTrailForTesting();
    final logger = AppLogger.instance;
    logger.installRemoteSink(analytics);
    addTearDown(logger.clearRemoteSink);

    logger.event(
      const LogEvent(
        LogSubsystem.ui,
        'boundary',
        LogOutcome.failed,
        category: LogCategory.ui,
      ),
      error: const _CodedError(AppErrorCode.asyncReadFailed),
      releaseVisible: true,
    );
    await Future<void>.delayed(Duration.zero);

    expect(calls.single['p_event'], 'ui.boundary.failed');
    expect(calls.single['p_error_code'], AppErrorCode.asyncReadFailed);
  });

  test('trace event stays local while failed event reaches remote', () async {
    final calls = <Map<String, dynamic>>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      rpc: (name, parameters) async {
        expect(name, 'record_app_log_v2');
        calls.add(Map<String, dynamic>.from(parameters));
        return 'recorded';
      },
    );
    await analytics.initialize();
    calls.clear();
    AppLogger.instance.clearEventTrailForTesting();
    final logger = AppLogger.instance;
    final previousSettings = logger.settings;
    logger.updateSettings(
      const LogSettings(debugEnabled: true, troubleshootingEnabled: true),
    );
    logger.installRemoteSink(analytics);
    addTearDown(() {
      logger.clearRemoteSink();
      logger.updateSettings(previousSettings);
    });

    logger.event(
      const LogEvent(
        LogSubsystem.sync,
        'push_detail',
        LogOutcome.trace,
        category: LogCategory.sync,
      ),
    );
    logger.event(
      const LogEvent(
        LogSubsystem.sync,
        'push',
        LogOutcome.failed,
        category: LogCategory.sync,
      ),
      error: const _CodedError('sync_push_outcome_unknown'),
    );
    await Future<void>.delayed(Duration.zero);

    expect(calls, hasLength(1));
    expect(calls.single['p_event'], 'sync.push.failed');
    expect(calls.single['p_level'], 'error');
    expect(calls.single['p_fields'], {'trail': 'sync.push.failed-0'});
  });

  test('a direct logFatal still carries the session id', () async {
    // The end-to-end join proof caught this: session_id was a per-call
    // parameter that only AppLogger's remote boundary passed, so the zone
    // error handler's analytics.logFatal wrote the single most important row
    // in the table with a null session and no way to reach its Sentry event.
    final calls = <Map<String, dynamic>>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      rpc: (name, parameters) async {
        calls.add(Map<String, dynamic>.from(parameters));
        return 'recorded';
      },
    );
    await analytics.initialize();
    calls.clear();
    final directory = await Directory.systemTemp.createTemp(
      'unboundchat-direct-logfatal-session-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final logger = AppLogger.forTesting(
      logFile: File('${directory.path}/app_logs.txt'),
      initialized: false,
    );
    addTearDown(logger.waitForPendingWrites);
    await logger.init();
    logger.installRemoteSink(analytics);
    addTearDown(logger.clearRemoteSink);

    await analytics.logFatal(
      'zone_error',
      const _CodedError('sync_push_outcome_unknown'),
    );

    expect(calls, hasLength(1));
    expect(logger.sessionId, isNotNull);
    expect(calls.single['p_session_id'], logger.sessionId);
  });

  test('a long trail survives the client field validator', () async {
    // Regression guard. Every other field value is capped at 80 characters
    // client-side, and a twenty-entry trail is ~400. Until the validator
    // learned the `trail` exception the server grants, every real trail was
    // dropped in AnalyticsService before the RPC and the whole feature did
    // nothing while looking implemented.
    final calls = <Map<String, dynamic>>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      rpc: (name, parameters) async {
        calls.add(Map<String, dynamic>.from(parameters));
        return 'recorded';
      },
    );
    await analytics.initialize();
    calls.clear();
    AppLogger.instance.clearEventTrailForTesting();
    final logger = AppLogger.instance;
    logger.installRemoteSink(analytics);
    addTearDown(logger.clearRemoteSink);

    for (var index = 0; index < 20; index++) {
      logger.event(
        LogEvent(
          LogSubsystem.sync,
          'push_step_$index',
          LogOutcome.observed,
          category: LogCategory.sync,
        ),
      );
    }
    logger.event(
      const LogEvent(
        LogSubsystem.sync,
        'push',
        LogOutcome.failed,
        category: LogCategory.sync,
      ),
      error: const _CodedError('sync_push_outcome_unknown'),
    );
    await Future<void>.delayed(Duration.zero);

    expect(calls, hasLength(1));
    final trail = (calls.single['p_fields'] as Map)['trail'] as String;
    expect(
      trail.length,
      greaterThan(80),
      reason: 'the case the 80-character validator used to reject',
    );
    expect(trail.length, lessThanOrEqualTo(1024));
    expect(RegExp(r'^[A-Za-z0-9_.+-]{1,1024}$').hasMatch(trail), isTrue);
    expect(trail, contains('sync.push.failed-'));
  });

  test('generic error sends no prose and derives code and digest', () async {
    const secret = 'PRIVATE_MESSAGE_MUST_STAY_LOCAL';
    final calls = <Map<String, dynamic>>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      rpc: (name, parameters) async {
        calls.add(Map<String, dynamic>.from(parameters));
        return 'recorded';
      },
    );
    await analytics.initialize();
    calls.clear();
    AppLogger.instance.clearEventTrailForTesting();
    final logger = AppLogger.instance;
    logger.installRemoteSink(analytics);
    addTearDown(logger.clearRemoteSink);

    logger.error(
      secret,
      const _CodedError('sync_push_outcome_unknown'),
      StackTrace.fromString(
        '#0 push (package:unboundchat/services/sync/sync_service.dart:10:4)',
      ),
      LogCategory.sync,
    );
    await Future<void>.delayed(Duration.zero);

    final call = calls.single;
    expect(call['p_event'], 'applog.app_log_error.emitted');
    expect(call['p_error_code'], 'sync_push_outcome_unknown');
    expect(call['p_fields'], {
      'legacyEvent': 'app_log_error',
      'category': 'sync',
    });
    expect(call['p_stack_digest'], hasLength(32));
    expect(call.toString(), isNot(contains(secret)));
  });

  test(
    'forwarded warnings send the logger session id including null',
    () async {
      final calls = <Map<String, dynamic>>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        rpc: (name, parameters) async {
          calls.add(Map<String, dynamic>.from(parameters));
          return 'recorded';
        },
      );
      await analytics.initialize();
      calls.clear();
      AppLogger.instance.clearEventTrailForTesting();
      final directory = await Directory.systemTemp.createTemp(
        'unboundchat-remote-session-id-',
      );
      addTearDown(() => directory.delete(recursive: true));

      final sessionFile = File('${directory.path}/with_session.txt');
      final loggerWithSession = AppLogger.forTesting(
        logFile: sessionFile,
        initialized: false,
      );
      addTearDown(loggerWithSession.waitForPendingWrites);
      await loggerWithSession.init();
      loggerWithSession.installRemoteSink(analytics);
      addTearDown(loggerWithSession.clearRemoteSink);
      loggerWithSession.warning('forwarded warning');
      await Future<void>.delayed(Duration.zero);

      expect(calls.single['p_session_id'], loggerWithSession.sessionId);
      expect(loggerWithSession.sessionId, isNotNull);

      calls.clear();
      final nullSessionFile = File('${directory.path}/without_session.txt');
      await nullSessionFile.create();
      final loggerWithoutSession = AppLogger.forTesting(
        logFile: nullSessionFile,
      );
      addTearDown(loggerWithoutSession.waitForPendingWrites);
      loggerWithoutSession.installRemoteSink(analytics);
      addTearDown(loggerWithoutSession.clearRemoteSink);
      loggerWithoutSession.warning('forwarded warning');
      await Future<void>.delayed(Duration.zero);

      expect(loggerWithoutSession.sessionId, isNull);
      expect(calls.single, containsPair('p_session_id', null));
    },
  );

  test('telemetry opt-out prevents forwarded warning RPCs', () async {
    final calls = <Map<String, dynamic>>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      rpc: (name, parameters) async {
        calls.add(Map<String, dynamic>.from(parameters));
        return 'recorded';
      },
    );
    addTearDown(analytics.dispose);
    addTearDown(() async {
      if (!analytics.isEnabled) await analytics.setEnabled(true);
    });
    await analytics.initialize();
    expect(analytics.isEnabled, isTrue);
    calls.clear();
    AppLogger.instance.clearEventTrailForTesting();
    await analytics.setEnabled(false);
    final directory = await Directory.systemTemp.createTemp(
      'unboundchat-opted-out-remote-session-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/app_logs.txt');
    await file.create();
    final logger = AppLogger.forTesting(logFile: file);
    logger.installRemoteSink(analytics);
    addTearDown(logger.clearRemoteSink);

    logger.warning('must remain local');
    await logger.waitForPendingWrites();

    expect(calls, isEmpty);
    expect(analytics.pendingLogsForTesting, isEmpty);
    expect(await file.readAsString(), contains('must remain local'));

    // Restore device-wide consent and prove the warning cannot replay.
    await analytics.setEnabled(true);
    await analytics.flushForTesting();
    expect(calls.map((row) => row['p_event']), [
      'analytics.analytics_enabled.emitted',
    ]);
  });
}

final class _CodedError with LoggableError implements Exception {
  const _CodedError(this.errorCode);

  @override
  final String errorCode;
}

final class _FieldCarryingError with LoggableError implements Exception {
  _FieldCarryingError({required this.errorCode, required this.fields});

  @override
  final String errorCode;

  @override
  final Map<String, LogValue> fields;
}

final class _DownloadTimeoutStore extends Mock implements RemoteBlobStore {}

final class _HostileFieldCarryingError with LoggableError implements Exception {
  @override
  String get errorCode => 'provider_request_failed';

  @override
  Map<String, LogValue> get fields => <String, LogValue>{
    'validField': LogValue.token('safe'),
    'Invalid-Key': LogValue.token('invalid_key'),
    'invalidValue': 'contains whitespace' as dynamic,
    'overlongValue': List.filled(81, 'x').join() as dynamic,
  };
}

final class _WrongTypeFieldCarryingError
    with LoggableError
    implements Exception {
  @override
  String get errorCode => 'provider_request_failed';

  @override
  Map<String, LogValue> get fields => <String, LogValue>{
    'wrongType': 7 as dynamic,
  };
}
