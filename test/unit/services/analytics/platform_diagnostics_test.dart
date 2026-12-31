// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';

import 'package:crypto/crypto.dart';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
// Sentry Flutter accepts this platform fixture through its transitive SDK.
// ignore: depend_on_referenced_packages
import 'package:sentry/src/platform/platform.dart' as sdk;
import 'package:sentry_flutter/src/integrations/flutter_error_integration.dart';
import 'package:sentry_flutter/src/integrations/on_error_integration.dart';
import 'package:sentry_flutter/src/utils/platform_dispatcher_wrapper.dart';
import 'package:sentry_flutter/sentry_flutter.dart' as sentry;
import 'package:unbound_platform/src/diagnostics.dart';
import 'package:unbound_platform/src/diagnostics_privacy.dart';
import 'package:unbound_platform/unbound_platform.dart' as play;
import 'package:unboundchat/main.dart' show handleFlutterError;
import 'package:unboundchat/services/agent/trace/agent_tool_fault.dart';
import 'package:unboundchat/services/analytics/agent_tool_fault_event.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/api/openrouter/diagnostic_breadcrumb_interceptor.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/failure_diagnostics.dart';
import 'package:unboundchat/services/logging/log_settings_provider.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

// The implementations deliberately share a package name. Import the other
// graph by source only in this cross-graph contract test.
// ignore: avoid_relative_lib_imports
import '../../../../packages/platform_foss/lib/unbound_platform.dart' as foss;

import '../../../helpers/public_copy.dart';
import '../../../support/sentry_boundary_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(sentry.Sentry.close);

  test('only the known callers name the framework error event', () {
    final parenthesized = _FrameworkCallCensus();
    parseString(
      content: 'void f() => call((LogEvents.uiFrameworkErrorFailed));',
    ).unit.accept(parenthesized);
    expect(parenthesized.calls, 1);
    const env = {'GIT_OPTIONAL_LOCKS': '0'};
    ProcessResult git(List<String> arguments) =>
        Process.runSync('git', arguments, environment: env);
    final search = ['grep', '-lz', '-e', 'uiFrameworkErrorFailed', 'HEAD'];
    final tracked = git([...search, '--', 'lib', 'packages']);
    expect(tracked.exitCode, 0);
    final counts = <String, int>{};
    for (final ref in (tracked.stdout as String).split('\u0000')) {
      // Generated Dart uses a generated suffix or a generated-file header.
      if (!ref.endsWith('.dart')) continue;
      if (ref.endsWith('.g.dart') || ref.endsWith('.freezed.dart')) continue;
      final source = git(['show', ref]);
      expect(source.exitCode, 0);
      final text = source.stdout as String;
      if (text.startsWith('// GENERATED CODE')) continue;
      final path = ref.substring('HEAD:'.length);
      final visitor = _FrameworkCallCensus();
      parseString(content: text).unit.accept(visitor);
      if (visitor.calls != 0) counts[path] = visitor.calls;
    }
    expect(counts, {
      'lib/main.dart': 2,
      'lib/shared/widgets/error_boundary.dart': 1,
    });
  });

  for (final consent in <bool?>[false, true, null]) {
    final name = consent == null
        ? 'non-framework local detail matches master byte for byte'
        : 'framework local record is metadata-only with telemetry ${consent ? 'on' : 'off'}';
    test(name, () async {
      final (logger, file) = _frameworkLogger();
      await logger.init();
      final rows = <Map<String, dynamic>>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        rpc: (_, row) async {
          final event = row['p_event'];
          if (event == 'ui.framework_error.failed' ||
              event == 'app.flutter_error.emitted') {
            rows.add(row);
          }
          return 'recorded';
        },
      );
      addTearDown(analytics.dispose);
      await analytics.setEnabled(consent ?? true);
      await analytics.initialize();
      logger.installRemoteSink(analytics);
      logger.clearEventTrailForTesting();
      final records = <String>[];
      logger.installSessionSink((line) {
        if (line.contains('] event=ui.')) records.add(line);
      });
      const frame = 'package:unboundchat/worker.dart:42';
      final stack = StackTrace.fromString('#0 run ($frame:3)');
      final error = StateError('framework diagnostic fixture');
      if (consent == null) {
        logger.event(
          LogEvents.uiPlatformErrorFailed,
          error: error,
          stackTrace: stack,
          localErrorDetail: true,
        );
        expect(
          _hash(_normalizeLogLine(records.single)) == _masterLocal,
          isTrue,
        );
        return;
      }
      handleFlutterError(
        analytics,
        FlutterErrorDetails(exception: error, stack: stack),
      );
      await analytics.flushForTesting();
      expect(rows.length, consent ? 2 : 0);
      final uuid = RegExp(r'^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$');
      for (final row in rows) {
        expect(row.remove('p_session_id') == logger.sessionId, isTrue);
        expect(uuid.hasMatch(row.remove('p_device_id') as String), isTrue);
        expect(uuid.hasMatch(row.remove('p_client_row_id') as String), isTrue);
      }
      expect(!consent || _hash(jsonEncode(rows)) == _masterRpc, isTrue);
      final record = records.single;
      final digest = _hash(frame).substring(0, 32);
      expect(
        _normalizeLogLine(record) ==
            '[timestamp] ERROR   [GENERAL] event=ui.framework_error.failed errorCode=unknown_general detail=$digest',
        isTrue,
      );
      await logger.waitForPendingWrites();
      final bytes = file.readAsBytesSync();
      expect(utf8.decode(bytes).split('\n').contains(record), isTrue);
    });
  }

  test(
    'framework pre-init separates exception and structured step buckets',
    () async {
      final (logger, file) = _frameworkLogger();
      final analytics = AnalyticsService(emitRemotely: false);
      final failure = StateError('framework diagnostic step=logger sample');
      handleFlutterError(analytics, FlutterErrorDetails(exception: failure));
      logger.event(
        LogEvents.uiFrameworkErrorFailed,
        fields: {'step': LogValue.token('logger')},
      );
      for (var index = 0; index < 64; index++) {
        logger.info('index=$index');
      }
      await logger.init();
      await logger.waitForPendingWrites();
      final text = utf8.decode(await file.readAsBytes());
      final summaries = LineSplitter.split(text)
          .where(_isFrameworkRecord)
          .where((line) => line.contains(' coalesced=true'))
          .toList();
      expect(summaries.length, 2);
      expect(
        summaries[0].endsWith(
          '] event=ui.framework_error.failed count=1 coalesced=true',
        ),
        isTrue,
      );
      expect(
        summaries[1].endsWith(
          '] event=ui.framework_error.failed count=1 step=logger coalesced=true',
        ),
        isTrue,
      );
      expect(' index='.allMatches(text).length, 64);
    },
  );

  test('framework console withholds FormatException message and source', () {
    _frameworkLogger();
    final presented = <FlutterErrorDetails>[];
    FlutterError.presentError = presented.add;
    final stack = StackTrace.fromString(
      '#0 run (package:unboundchat/x.dart:1)',
    );
    _emitFramework(
      const FormatException('sentinel-input-7f3', 'sentinel-source-7f3', 3),
      stack,
    );
    final other = FlutterErrorDetails(
      exception: StateError('framework diagnostic fixture'),
      stack: stack,
    );
    handleFlutterError(AnalyticsService(emitRemotely: false), other);
    expect(presented, hasLength(2));
    final safe = presented.first;
    expect(safe.exception, isA<FormatException>());
    expect((safe.exception as FormatException).offset, 3);
    expect(identical(safe.stack, stack), isTrue);
    expect(identical(presented.last, other), isTrue);
    final printed = <String>[];
    debugPrint = (message, {wrapWidth}) => printed.add(message ?? '');
    FlutterError.resetErrorCount();
    FlutterError.dumpErrorToConsole(safe);
    FlutterError.resetErrorCount();
    expect(printed.join().contains('run (package:unboundchat/x.dart'), isTrue);
    for (final text in [
      ...printed,
      safe.exception.toString(),
      safe.exceptionAsString(),
      safe.summary.toString(),
    ]) {
      expect(text.contains('sentinel'), isFalse);
    }
  });

  _frameworkDecisionTests();

  for (final hostPolicy in <bool?>[null, false, true]) {
    test(
      'record wire privacy and JSON keys with host policy $hostPolicy',
      () async {
        final lane = _RepeatHarness(hostPolicy: hostPolicy);
        final transport = _Transport();
        final beforeSend = lane.options.beforeSend!;
        sentry.SentryEvent? incoming;
        sentry.SentryEvent? outgoing;
        lane.options.beforeSend = (event, hint) async {
          incoming = event;
          return outgoing = await beforeSend(event, hint);
        };
        await lane.startSdk(transport);
        await lane.adapter.updateContext(
          play.DiagnosticContext(deviceId: 'fixture-device'),
        );
        await sentry.Sentry.configureScope((scope) async {
          scope.addEventProcessor(_RecordRequestProcessor());
          await scope.addBreadcrumb(sentry.Breadcrumb(category: 'fixture'));
        });
        await lane.adapter.capture(
          play.DiagnosticRecord(code: 'http', counts: {'count': 1}),
        );
        expect(incoming!.user?.id, 'fixture-device');
        expect(incoming!.request, isNotNull);
        expect(incoming!.breadcrumbs, isNotEmpty);
        expect(
          outgoing!.user,
          isNull,
          reason: 'record rebuild discarded scope user',
        );
        expect(outgoing!.request, isNull);
        expect(outgoing!.breadcrumbs, isEmpty);
        final item = transport.envelopes.single.items.single;
        final json = jsonDecode(utf8.decode(await item.dataFactory())) as Map;
        expect(
          json.keys,
          unorderedEquals([
            'event_id',
            'timestamp',
            'level',
            'tags',
            'message',
            'contexts',
          ]),
        );
      },
    );
  }

  test('Tool fault keeps one routing ID through SDK processing', () async {
    _muteConsoleOutput();
    final processor = _RoutingProcessor();
    final boundary = SentryBoundaryHarness();
    final host = await boundary.start(processor: processor);
    // ignore: invalid_use_of_internal_member
    final sdk = sentry.Sentry.currentHub.options;
    sdk.release = 'com.example.fixture@1.2.3';
    sdk.dist = '7';
    sdk.environment = 'verification';
    const fault = AgentToolFault(
      toolLabel: AgentToolLabel.unknown,
      faultCode: AgentFaultCode.timeout,
      stage: AgentFaultStage.execute,
      durationMs: 10,
    );
    final result = await host.captureAgentToolFault(fault);
    final original = processor.original!;
    final envelope = boundary.transport.envelopes.single;
    final item = await boundary.transport.singleEvent();
    expect(
      [
        result == original.eventId.toString(),
        envelope.header.eventId == original.eventId,
        item['event_id'] == original.eventId.toString(),
      ],
      everyElement(isTrue),
      reason: 'the original SDK submission owns the routing ID',
    );
    final projected = sentry.SentryEvent(
      eventId: original.eventId,
      timestamp: original.timestamp,
      release: 'com.example.fixture@1.2.3',
      dist: '7',
      environment: 'verification',
      message: sentry.SentryMessage('agent tool fault: unknown_tool timeout'),
      level: sentry.SentryLevel.warning,
      tags: {
        'tool': 'unknown_tool',
        'fault_code': 'timeout',
        'stage': 'execute',
        'recovered': 'unknown',
        'unknown_effect': 'false',
        'origin': 'unknown',
      },
      fingerprint: ['agent-tool-fault', 'unknown_tool', 'timeout'],
    );
    expect(item, projected.toJson());

    final report = AgentToolFaultEvent.fromFault(fault);
    processor.replace = false;
    for (final fingerprint in [
      report.fingerprint,
      <String>[],
      ['displaced', ...report.fingerprint],
    ]) {
      await sentry.Sentry.captureEvent(
        sentry.SentryEvent(
          eventId: original.eventId,
          message: sentry.SentryMessage(report.message),
          tags: report.tags,
          fingerprint: fingerprint,
        ),
      );
    }
    await sentry.Sentry.captureEvent(
      sentry.SentryEvent(
        message: sentry.SentryMessage('agent.tool_fault.failed'),
      ),
    );
    expect(
      boundary.transport.envelopes,
      hasLength(1),
      reason: 'literal event IDs and report shapes do not prove routing',
    );
  });

  test('Master policy supports closed scope and real HTTP records', () async {
    _muteConsoleOutput();
    final raw = File(
      'packages/platform_api/lib/src/diagnostics.dart',
    ).readAsBytesSync();
    // Decoding would hide a byte order mark, so only the copy is decoded.
    final api = isPublicCopy
        ? utf8.encode(withoutLicenceLine(utf8.decode(raw)))
        : raw;
    final blob = sha1.convert([
      ...ascii.encode('blob ${api.length}\x00'),
      ...api,
    ]);
    expect(
      blob.toString() == '90381d5e6fbfc6ffdac7993a32f072df36e7802e',
      isTrue,
      reason: 'the master platform API blob is pinned',
    );

    final processor = _RoutingProcessor();
    final boundary = SentryBoundaryHarness();
    final host = await boundary.start(processor: processor);
    final beforeBreadcrumb = boundary.options.beforeBreadcrumb!;
    final recordHints = <Object?>[];
    boundary.options.beforeBreadcrumb = (crumb, hint) {
      recordHints.add(hint.get('platform_record'));
      return beforeBreadcrumb(crumb, hint);
    };
    host.setTag('plan', 'pro');
    host.setTag('window_visible', 'unexpected_state');
    final interceptor = DiagnosticBreadcrumbInterceptor(
      diagnostics: boundary.adapter,
    );
    final request = RequestOptions(path: '/unused');
    interceptor.onRequest(request, RequestInterceptorHandler());
    interceptor.onError(DioException(requestOptions: request), _ErrorHandler());
    await Future<void>.delayed(Duration.zero);
    expect(recordHints, [null, null]);
    await sentry.Sentry.configureScope((scope) {
      expect(scope.tags['plan'], 'pro');
      expect(scope.tags['window_visible'], 'unknown');
      expect(scope.breadcrumbs, hasLength(2));
      expect(
        scope.breadcrumbs.map((crumb) {
          final json = crumb.toJson()..remove('timestamp');
          return json;
        }),
        [
          {'category': 'http', 'type': 'http', 'level': 'info'},
          {'category': 'http', 'type': 'http', 'level': 'error'},
        ],
      );
    });

    await boundary.adapter.capture(
      play.DiagnosticRecord(
        code: 'http',
        level: play.DiagnosticLevel.warning,
        counts: {'count': 1},
      ),
    );
    expect(
      processor.original?.contexts['counts'],
      isEmpty,
      reason: 'HTTP record counts are empty at SDK ingress',
    );
    expect(processor.recordHint, isNull, reason: 'SDK record hint stays empty');
    final record = await boundary.transport.singleEvent();
    expect(
      boundary.transport.envelopes.single.header.eventId,
      processor.original!.eventId,
    );
    final canonical = sentry.SentryEvent(
      eventId: processor.original!.eventId,
      timestamp: DateTime.parse(record['timestamp'] as String),
      message: sentry.SentryMessage('http'),
      level: sentry.SentryLevel.warning,
      tags: {'platform_record': 'true'},
      contexts: sentry.Contexts.fromJson({'counts': <String, int>{}}),
    );
    expect(record, canonical.toJson());

    final unregistered = play.DiagnosticRecord(code: 'unregistered.error');
    processor.calls = 0;
    boundary.ingress.clear();
    await boundary.adapter.capture(unregistered);
    await boundary.adapter.addBreadcrumb(unregistered);
    expect(processor.calls, 0, reason: 'unregistered record SDK processing');
    expect(
      boundary.ingress,
      isEmpty,
      reason: 'unregistered breadcrumb ingress',
    );

    processor.replace = false;
    for (final supplied in [
      unregistered,
      play.DiagnosticRecord(code: 'http', counts: {'count': 2}),
    ]) {
      final hint = sentry.Hint.withMap({'platform_record': supplied});
      expect(
        await sentry.Sentry.captureEvent(
          sentry.SentryEvent(
            eventId: processor.original!.eventId,
            message: sentry.SentryMessage(
              supplied == unregistered
                  ? unregistered.code
                  : 'agent.tool_fault.failed',
            ),
          ),
          hint: hint,
        ),
        const sentry.SentryId.empty(),
        reason: 'a caller record hint cannot authorize HTTP capture',
      );
      await sentry.Sentry.addBreadcrumb(
        sentry.Breadcrumb(category: supplied.code),
        hint: hint,
      );
    }
    expect(boundary.transport.envelopes, hasLength(1));
    await sentry.Sentry.configureScope((scope) {
      expect(scope.breadcrumbs, hasLength(2));
    });
  });

  test('typed HTTP breadcrumb counts are empty at SDK ingress', () async {
    _muteConsoleOutput();
    final boundary = SentryBoundaryHarness();
    await boundary.start();
    boundary.ingress.clear();
    await boundary.adapter.addBreadcrumb(
      play.DiagnosticRecord(
        code: 'http',
        level: play.DiagnosticLevel.warning,
        counts: {'count': 1},
      ),
    );
    // The harness snapshots the SDK object before the beforeBreadcrumb hook.
    final incoming = boundary.ingress.single;
    expect(
      incoming.toJson()..remove('timestamp'),
      {'category': 'http', 'type': 'http', 'level': 'warning'},
      reason: 'HTTP record ingress carries only category, type and level',
    );
    await sentry.Sentry.configureScope((scope) {
      expect(
        scope.breadcrumbs.map((crumb) => crumb.toJson()..remove('timestamp')),
        [
          {'category': 'http', 'type': 'http', 'level': 'warning'},
        ],
      );
    });
  });

  test('Throwing Play projection resolves locally', () async {
    _muteConsoleOutput();
    var projected = 0;
    final projectionError = StateError('projection');
    final reported = <(String, Object)>[];
    final processor = _RoutingProcessor();
    final boundary = SentryBoundaryHarness();
    SharedPreferences.setMockInitialValues({});
    final analytics = AnalyticsService(emitRemotely: false);
    await analytics.setEnabled(true);
    final host = SentryService(
      analytics: analytics,
      diagnostics: boundary.adapter,
    );
    addTearDown(analytics.dispose);
    addTearDown(host.dispose);
    final hostPolicy = host.privacyPolicy;
    await boundary.startSdk(
      play.DiagnosticsPrivacyPolicy(
        isEnabled: hostPolicy.isEnabled,
        errorCode: hostPolicy.errorCode,
        suppressionReason: hostPolicy.suppressionReason,
        redact: hostPolicy.redact,
        routeToken: hostPolicy.routeToken,
        sanitizeToolFault: (_) {
          projected++;
          throw projectionError;
        },
        sanitizeTag: hostPolicy.sanitizeTag,
        breadcrumbCategory: hostPolicy.breadcrumbCategory,
        breadcrumbType: hostPolicy.breadcrumbType,
        scrubFailure: (surface, error) {
          reported.add((surface, error));
          hostPolicy.scrubFailure(surface, error);
          throw StateError('reporter');
        },
      ),
      processor: processor,
    );
    final local = <String>[];
    AppLogger.instance.installSessionSink(local.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    boundary.watchBreadcrumbSink(host);
    final result = await boundary.adapter.captureReport(
      AgentToolFaultEvent.fromFault(
        const AgentToolFault(
          toolLabel: AgentToolLabel.unknown,
          faultCode: AgentFaultCode.timeout,
          stage: AgentFaultStage.execute,
          durationMs: 10,
        ),
      ),
    );
    expect(result, isNull);
    expect(projected, 1);
    expect(reported, hasLength(1));
    expect(reported.single.$1, 'event');
    expect(reported.single.$2, same(projectionError));
    expect(
      local.where(
        (line) => line.contains(
          'event=analytics.sentry_scrub.degraded payload=event',
        ),
      ),
      hasLength(1),
    );
    expect(boundary.sink, isEmpty, reason: 'scrub event must stay local');
    expect(boundary.ingress, isEmpty);
    expect(processor.calls, 0, reason: 'SDK processing must not start');
    expect(boundary.transport.envelopes, isEmpty);
  });

  _repeatLimiterTests();

  for (final reenable in <bool?>[null, false, true]) {
    test(
      'Play capture admission: withdraw=${reenable != null}, reenable=$reenable',
      () async {
        SharedPreferences.setMockInitialValues({});
        final analytics = AnalyticsService(emitRemotely: false);
        await analytics.setEnabled(true);
        final host = SentryService(analytics: analytics);
        final adapter = PlayDiagnostics();
        final options = sentry.SentryFlutterOptions();
        final config = play.DiagnosticsConfiguration(
          endpoint: 'https://public@example.invalid/1',
          consentGranted: true,
          privacy: host.privacyPolicy,
        );
        adapter.configureOptionsForTesting(options, config);
        final transport = _Transport();
        final held = _HeldProcessor();
        await sentry.Sentry.init((sdk) {
          sdk.dsn = options.dsn;
          sdk.transport = transport;
          sdk.beforeSend = (event, hint) => options.beforeSend!(event, hint);
          sdk.beforeBreadcrumb = (breadcrumb, hint) =>
              options.beforeBreadcrumb!(breadcrumb, hint);
          for (final integration in sdk.integrations) {
            sdk.removeIntegration(integration);
          }
          sdk.addEventProcessor(held);
        });
        final capture = adapter.captureReport(
          play.DiagnosticReport(message: 'application_error'),
        );
        expect(adapter.isActive, isTrue);
        await Future.any([
          held.entered.future,
          capture.then<void>(
            (_) => throw StateError('Capture ended before admission'),
          ),
        ]).timeout(const Duration(seconds: 2));
        if (reenable != null) adapter.withdrawConsent();
        if (reenable == true) {
          adapter.configureOptionsForTesting(options, config);
        }
        held.release.complete();
        await capture;
        expect(transport.envelopes, reenable == null ? hasLength(1) : isEmpty);
        host.dispose();
        await host.setEnabled(false);
      },
    );
  }

  test(
    'same HTTP seam uses Play SDK and FOSS no-op with a fake transport',
    () async {
      final transport = _Transport();
      await sentry.Sentry.init((options) {
        options.dsn = 'https://public@example.invalid/1';
        options.transport = transport;
        for (final integration in options.integrations) {
          options.removeIntegration(integration);
        }
      });
      for (final sink in [PlayDiagnostics(), foss.platformDiagnostics]) {
        final interceptor = DiagnosticBreadcrumbInterceptor(diagnostics: sink);
        final request = RequestOptions(path: 'https://private.invalid/secret');
        interceptor.onRequest(request, RequestInterceptorHandler());
        interceptor.onError(
          DioException(requestOptions: request, error: 'private body'),
          _ErrorHandler(),
        );
        await Future<void>.delayed(Duration.zero);
      }
      await sentry.Sentry.configureScope((scope) {
        final crumbs = scope.breadcrumbs.toList();
        expect(crumbs, hasLength(2));
        expect(crumbs.map((b) => b.category), everyElement('http'));
        expect(crumbs.map((b) => b.level), [
          sentry.SentryLevel.info,
          sentry.SentryLevel.error,
        ]);
        expect(crumbs.map((b) => b.message), everyElement(isNull));
        expect(crumbs.map((b) => b.data), everyElement(isEmpty));
      });
      expect(
        transport.envelopes,
        isEmpty,
        reason: 'Breadcrumbs do not send by themselves',
      );
      expect(foss.platformDiagnostics.isActive, isFalse);
    },
  );

  test(
    'inactive fake skips and active fake receives only static codes',
    () async {
      final fake = _Diagnostics();
      final interceptor = DiagnosticBreadcrumbInterceptor(diagnostics: fake);
      final request = RequestOptions(path: '/private-id', data: 'private body');
      interceptor.onRequest(request, RequestInterceptorHandler());
      expect(fake.records, isEmpty);
      fake.active = true;
      interceptor.onRequest(request, RequestInterceptorHandler());
      interceptor.onError(
        DioException(requestOptions: request),
        _ErrorHandler(),
      );
      await Future<void>.delayed(Duration.zero);
      expect(fake.records.map((r) => r.code), ['http', 'http']);
      expect(fake.records.map((r) => r.counts), everyElement(isEmpty));
    },
  );

  test(
    'FOSS cannot start reporting even with consent and an endpoint',
    () async {
      var runs = 0;
      await foss.platformDiagnostics.initialize(
        const play.DiagnosticsConfiguration(
          endpoint: 'https://private.invalid',
          consentGranted: true,
        ),
        () => runs++,
      );
      await foss.platformDiagnostics.capture(
        play.DiagnosticRecord(code: 'app.test.failed'),
      );
      await foss.platformDiagnostics.close();
      expect(runs, 1);
      expect(foss.platformDiagnostics.supported, isFalse);
      expect(sentry.Sentry.isEnabled, isFalse);
    },
  );

  test('Play absent consent does not enable the SDK', () async {
    var runs = 0;
    final diagnostics = PlayDiagnostics();
    await diagnostics.initialize(
      const play.DiagnosticsConfiguration(
        endpoint: 'https://public@example.invalid/1',
      ),
      () => runs++,
    );
    expect(runs, 1);
    expect(diagnostics.isActive, isFalse);
    expect(sentry.Sentry.isEnabled, isFalse);
  });

  test(
    'FOSS capabilities never fabricate store rights or push success',
    () async {
      const pushMethods = MethodChannel(
        'com.marko.unboundchat/hermes_fcm/methods',
      );
      const connector = MethodChannel(
        'org.unifiedpush.flutter.connector.PLUGIN_CHANNEL',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(pushMethods, (call) async {
        expect(call.method, 'pendingPushDeparture');
        return null;
      });
      messenger.setMockMethodCallHandler(connector, (call) async {
        return switch (call.method) {
          'getDistributor' => null,
          'getDistributors' => <String>[],
          _ => throw StateError(
            'Unexpected push registration without distributor',
          ),
        };
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(pushMethods, null);
        messenger.setMockMethodCallHandler(connector, null);
      });
      expect(foss.platformPurchases.supported, isFalse);
      expect(
        (await foss.platformPurchases.catalog()).status,
        play.PlatformStatus.unsupported,
      );
      expect(
        (await foss.platformPurchases.purchase('id')).status,
        play.PlatformStatus.unsupported,
      );
      expect((await foss.platformPurchases.restore()).value, isNull);
      expect(
        (await foss.platformPurchases.disconnect()).status,
        play.PlatformStatus.unsupported,
      );
      expect(
        (await foss.platformEntitlements.current()).status,
        play.PlatformStatus.unsupported,
      );
      expect(
        (await foss.platformUpdates.check()).status,
        play.PlatformStatus.unsupported,
      );
      expect(
        (await foss.platformGoogleAuth.authenticate()).status,
        play.PlatformStatus.unsupported,
      );
      expect(
        (await foss.platformGoogleAuth.restore()).status,
        play.PlatformStatus.unsupported,
      );
      final push = await foss.platformPush.current();
      expect(push.status, play.PlatformStatus.unavailable);
      expect(push.value, isNull);
    },
  );

  test('diagnostic records validate and freeze code/count data', () {
    expect(
      () => play.DiagnosticRecord(code: 'user message'),
      throwsArgumentError,
    );
    expect(
      () => play.DiagnosticRecord(code: 'http', counts: {'url path': 1}),
      throwsArgumentError,
    );
    expect(
      () => play.DiagnosticRecord(code: 'http', counts: {'count': -1}),
      throwsArgumentError,
    );
    final counts = {'count': 1};
    final record = play.DiagnosticRecord(code: 'http', counts: counts);
    counts['count'] = 2;
    expect(record.counts, {'count': 1});
    expect(() => record.counts['count'] = 3, throwsUnsupportedError);
  });
}

void _repeatLimiterTests() {
  test('first event leaves with master event item bytes', () async {
    sentry.SentryEvent occurrence() =>
        _exception()
          ..contexts.trace = sentry.SentryTraceContext(
            traceId: _fixedId,
            spanId: sentry.SpanId.fromId('2222222222222222'),
            operation: 'fixture',
          );

    final baseline = _RepeatHarness();
    baseline.options.beforeSend = (event, _) => baseline.master(event);
    final masterTransport = _Transport();
    await baseline.startSdk(masterTransport);
    await sentry.Sentry.captureEvent(occurrence());
    final master = await masterTransport.envelopes.single.items.single
        .dataFactory();
    await sentry.Sentry.close();

    final lane = _RepeatHarness();
    final transport = _Transport();
    await lane.startSdk(transport);
    await sentry.Sentry.captureEvent(occurrence());
    expect(await transport.envelopes.single.items.single.dataFactory(), master);
  });

  test('different keys leave during the same period', () async {
    final lane = _RepeatHarness();
    expect(await lane.send(_exception()), isNotNull);
    expect(await lane.send(_exception()), isNull);
    expect(await lane.send(_exception(line: 43)), isNotNull);
    expect(
      await lane.send(_exception(throwable: const _Coded('code_a'))),
      isNotNull,
    );
    expect(
      await lane.send(_exception(throwable: const _Coded('code_b'))),
      isNotNull,
    );
  });

  test(
    'different identities keep separate windows when both hashes collide',
    () async {
      final lane = _RepeatHarness(repeatHash: (_) => 1);
      sentry.SentryEvent first() => _exception();
      sentry.SentryEvent second() => _exception(line: 43);
      expect(await lane.send(first()), isNotNull);
      expect(await lane.send(second()), isNotNull);
      expect(await lane.send(first()), isNull);
      expect(await lane.send(first()), isNull);
      expect(await lane.send(second()), isNull);

      lane.elapsed = _hour;
      expect((await lane.send(first()))?.toJson()['extra'], {
        'dropped_repeat_count': 2,
      });
      expect((await lane.send(second()))?.toJson()['extra'], {
        'dropped_repeat_count': 1,
      });
    },
  );

  test(
    'unhandled Flutter TypeError flood retains one fatal event per hour',
    () async {
      final lane = _RepeatHarness();
      final transport = _Transport();
      await lane.startSdk(transport);

      for (var i = 0; i < 500; i++) {
        lane.elapsed = Duration(seconds: i);
        expect(
          await sentry.Sentry.captureEvent(_fatalFlutterTypeError()),
          i == 0
              ? isNot(const sentry.SentryId.empty())
              : const sentry.SentryId.empty(),
          reason: 'fatal occurrence ${i + 1}',
        );
      }
      expect(transport.envelopes, hasLength(1));
      final first = await _wireEvent(transport.envelopes.single);
      expect(first['level'], 'fatal');
      final exception =
          ((first['exception'] as Map)['values'] as List).single as Map;
      expect(exception['type'], 'TypeError');
      expect(exception['mechanism'], containsPair('type', 'FlutterError'));
      expect(exception['mechanism'], containsPair('handled', false));
      expect(first, isNot(contains('extra')));

      lane.elapsed = _hour;
      await sentry.Sentry.captureEvent(_fatalFlutterTypeError());
      expect(transport.envelopes, hasLength(2));
      expect((await _wireEvent(transport.envelopes.last))['extra'], {
        'dropped_repeat_count': 499,
      });
    },
  );

  test(
    'first-party Flutter fatal is emitted on every Sentry admission or drop',
    () async {
      _muteConsoleOutput();
      SharedPreferences.setMockInitialValues({});
      final rows = <Map<String, dynamic>>[];
      late Completer<void> firstPartyRow;
      final analytics = AnalyticsService(
        emitRemotely: true,
        rpc: (name, parameters) async {
          expect(name, 'record_app_log_v2');
          rows.add(Map.of(parameters));
          if (parameters['p_event'] == 'app.flutter_error.emitted') {
            firstPartyRow.complete();
          }
          return 'recorded';
        },
      );
      await analytics.setEnabled(true);
      await analytics.initialize();
      await analytics.flushForTesting();
      rows.clear();
      addTearDown(() => analytics.setEnabled(false));

      final lane = _RepeatHarness();
      late Completer<void> sent;
      final transport = _Transport(onSend: () => sent.complete());
      final beforeSend = lane.options.beforeSend!;
      late Completer<(sentry.SentryEvent?, int)> admitted;
      lane.options.beforeSend = (event, hint) async {
        final fatalCount = analytics.uncodedErrorCountForTesting;
        final result = await beforeSend(event, hint);
        admitted.complete((result, fatalCount));
        return result;
      };
      lane.options.markAutomaticallyCollectedErrorsAsFatal = true;
      await lane.startSdk(transport);

      final previous = FlutterError.onError;
      FlutterError.onError = (details) =>
          handleFlutterError(analytics, details);
      final frameworkHook = FlutterErrorIntegration();
      addTearDown(() {
        frameworkHook.close();
        FlutterError.onError = previous;
      });
      final fatalsAtCapture = <int>[];
      frameworkHook(
        _CaptureObservingHub(
          // ignore: invalid_use_of_internal_member
          sentry.Sentry.currentHub,
          () => fatalsAtCapture.add(analytics.uncodedErrorCountForTesting),
        ),
        lane.options,
      );

      final initialFatalCount = analytics.uncodedErrorCountForTesting;
      for (final (index, (elapsed, passes, count)) in [
        (Duration.zero, true, 1),
        (Duration.zero, false, 1),
        (_hour, true, 2),
      ].indexed) {
        lane.elapsed = elapsed;
        admitted = Completer();
        sent = Completer();
        firstPartyRow = Completer();
        FlutterError.reportError(
          FlutterErrorDetails(
            exception: _typeError(),
            stack: StackTrace.fromString(
              '#0      run (package:unboundchat/worker.dart:42:3)',
            ),
          ),
        );
        // The SDK starts capture before calling the app handler. logFatal
        // increments this counter synchronously for the fixture's TypeError.
        expect(fatalsAtCapture, hasLength(index + 1));
        expect(
          fatalsAtCapture.last,
          initialFatalCount + index,
          reason: 'The SDK starts capture before the app calls logFatal.',
        );
        final (admission, fatalsAtAdmission) = await admitted.future;
        expect(admission, passes ? isNotNull : isNull);
        expect(
          fatalsAtAdmission,
          initialFatalCount + index + 1,
          reason: 'The app calls logFatal before the Sentry admission check.',
        );
        if (passes) await sent.future;
        expect(transport.envelopes, hasLength(count));
        await firstPartyRow.future.timeout(const Duration(seconds: 5));
        expect(rows, hasLength(index + 1));
      }

      expect(
        rows.map((row) => row['p_event']),
        List.filled(3, 'app.flutter_error.emitted'),
      );
      expect(rows.map((row) => row['p_level']), List.filled(3, 'fatal'));
      expect(rows.map((row) => row['p_stack_digest']), everyElement(isNull));
    },
  );

  test('reports the exact number of dropped repeats', () async {
    final lane = _RepeatHarness();
    expect(await lane.send(_exception()), isNotNull);
    expect(await lane.send(_exception(line: 43)), isNotNull);
    for (var i = 0; i < 300; i++) {
      expect(await lane.send(_exception()), isNull);
      if (i < 3) expect(await lane.send(_exception(line: 43)), isNull);
    }
    lane.elapsed = _hour;
    final event = (await lane.send(_exception()))!;
    expect(event.toJson()['extra'], {'dropped_repeat_count': 300});
    expect(
      (event.toJson()['extra'] as Map)['dropped_repeat_count'],
      isA<int>(),
    );
    expect(
      _bytesWithoutAdditionalData(event),
      await _eventBytes((await lane.master(_exception()))!),
    );
  });

  test('unseen keys always leave at capacity and tracked keys count', () async {
    final lane = _RepeatHarness();
    for (var i = 1; i <= 64; i++) {
      expect(await lane.send(_exception(line: i)), isNotNull);
    }
    final master = await _eventBytes(
      (await lane.master(_exception(line: 65)))!,
    );
    for (var i = 0; i < 2; i++) {
      expect(
        await _eventBytes((await lane.send(_exception(line: 65)))!),
        master,
      );
      expect(await lane.send(_exception(line: 1)), isNull);
    }
    lane.elapsed = _hour;
    expect((await lane.send(_exception(line: 1)))!.toJson()['extra'], {
      'dropped_repeat_count': 2,
    });
  });

  test('admits at exactly one hour from the last admission', () async {
    final lane = _RepeatHarness();
    expect(await lane.send(_exception()), isNotNull);
    for (var period = 1; period <= 2; period++) {
      lane.elapsed = _hour * period - const Duration(microseconds: 1);
      expect(await lane.send(_exception()), isNull);
      lane.elapsed = _hour * period;
      expect((await lane.send(_exception()))!.toJson()['extra'], {
        'dropped_repeat_count': 1,
      });
    }
  });

  test('admits a first repeat one microsecond after the deadline', () async {
    final lane = _RepeatHarness();
    expect(await lane.send(_exception(line: 73)), isNotNull);
    lane.elapsed = _hour + const Duration(microseconds: 1);
    expect((await lane.send(_exception(line: 73)))?.toJson()['extra'], {
      'dropped_repeat_count': 0,
    });
  });

  test('quiet period reports zero and clears the previous count', () async {
    final lane = _RepeatHarness();
    expect(await lane.send(_exception()), isNotNull);
    expect(await lane.send(_exception()), isNull);
    lane.elapsed = _hour;
    expect((await lane.send(_exception()))!.toJson()['extra'], {
      'dropped_repeat_count': 1,
    });
    lane.elapsed += _hour;
    expect((await lane.send(_exception()))!.toJson()['extra'], {
      'dropped_repeat_count': 0,
    });
  });

  test(
    'automatic hooks distinguish own package paths and choose nearest',
    () async {
      final lane = _RepeatHarness();
      sentry.SentryEvent occurrence(String file, int caller) => _exception(
        frames: [
          _own(line: caller),
          _own(path: file),
          sentry.SentryStackFrame(package: 'flutter'),
        ],
        mechanism: 'FlutterError',
      );
      expect(await lane.send(occurrence('a/worker.dart', 12)), isNotNull);
      expect(await lane.send(occurrence('a/worker.dart', 13)), isNull);
      expect(await lane.send(occurrence('b/worker.dart', 12)), isNotNull);
    },
  );

  test(
    'one helper line is independent across framework and dispatcher hooks',
    () async {
      final lane = _RepeatHarness();
      for (final mechanism in ['FlutterError', 'PlatformDispatcher.onError']) {
        expect(await lane.send(_exception(mechanism: mechanism)), isNotNull);
        expect(await lane.send(_exception(mechanism: mechanism)), isNull);
      }
    },
  );

  test(
    'real SDK hooks deliver parsed own frames to repeat admission',
    () async {
      final lane = _RepeatHarness();
      final transport = _Transport();
      final beforeSend = lane.options.beforeSend!;
      late Completer<(String?, String?, sentry.SentryEvent?)> captured;
      lane.options.beforeSend = (event, hint) async {
        final exception = event.exceptions!.single;
        final mechanism = exception.mechanism?.type;
        final uri = exception.stackTrace?.frames.last.absPath;
        final admitted = await beforeSend(event, hint);
        captured.complete((mechanism, uri, admitted));
        return admitted;
      };
      await lane.startSdk(transport);
      final dispatcher = PlatformDispatcher.instance;
      final originalFlutter = FlutterError.onError;
      final originalDispatcher = dispatcher.onError;
      FlutterError.onError = (_) {};
      dispatcher.onError = (_, _) => true;
      final flutterHook = FlutterErrorIntegration();
      // The Flutter test binding's dispatcher setter is a no-op.
      // ignore: invalid_use_of_internal_member
      final dispatcherHook = OnErrorIntegration(
        dispatchWrapper: PlatformDispatcherWrapper(dispatcher),
      );
      addTearDown(() {
        flutterHook.close();
        dispatcherHook.close();
        FlutterError.onError = originalFlutter;
        dispatcher.onError = originalDispatcher;
      });
      // ignore: invalid_use_of_internal_member
      flutterHook(sentry.Sentry.currentHub, lane.options);
      // ignore: invalid_use_of_internal_member
      dispatcherHook(sentry.Sentry.currentHub, lane.options);
      for (final framework in [true, false]) {
        for (final (path, caller, passes) in [
          ('a/worker.dart', 12, true),
          ('a/worker.dart', 13, false),
          ('b/worker.dart', 12, true),
        ]) {
          captured = Completer();
          final stack = StackTrace.fromString(
            '#0      run (package:unboundchat/$path:42:3)\n'
            '#1      caller (package:unboundchat/caller.dart:$caller:3)',
          );
          final error = StateError('fixture');
          if (framework) {
            FlutterError.onError!(
              FlutterErrorDetails(exception: error, stack: stack),
            );
          } else {
            dispatcher.onError!(error, stack);
          }
          final (mechanism, uri, admitted) = await captured.future;
          expect(
            mechanism,
            framework ? 'FlutterError' : 'PlatformDispatcher.onError',
          );
          expect(uri, 'package:unboundchat/$path');
          expect(admitted, passes ? isNotNull : isNull);
          if (admitted != null) {
            final exception = admitted.exceptions!.single;
            expect(exception.type, 'StateError');
            expect(exception.stackTrace!.frames.last.absPath, isNull);
            expect(exception.stackTrace!.frames.last.lineNo, 42);
          }
        }
      }
    },
  );

  test(
    'real SDK Flutter hook limits split-debug-info stacks by address',
    () async {
      const releaseStack =
          '''*** *** *** *** *** *** *** *** *** *** *** *** *** *** *** ***
pid: 9437, tid: 10069, name 1.ui
os: android arch: arm64 comp: yes sim: no
build_id: 'bca64abfdfcc84d231bb8f1ccdbfbd8d'
isolate_dso_base: 752602b000, vm_dso_base: 752602b000
isolate_instructions: 7526344980, vm_instructions: 752633f000
#00 abs 00000075266c2fbf virt 0000000000697fbf _kDartIsolateSnapshotInstructions+0x37e63f
#01 abs 000000752685211f virt 000000000082711f _kDartIsolateSnapshotInstructions+0x50d79f
#02 abs 0000007526851cb3 virt 0000000000826cb3 _kDartIsolateSnapshotInstructions+0x50d333''';
      const topAddress = '00000075266c2fbf';
      const otherTopAddress = '00000075266c2fc3';
      final lane = _RepeatHarness();
      late Completer<void> sent;
      final transport = _Transport(onSend: () => sent.complete());
      final beforeSend = lane.options.beforeSend!;
      late Completer<(List<String?>?, bool)> observed;
      lane.options.beforeSend = (event, hint) async {
        final addresses = event.exceptions!.single.stackTrace?.frames
            .map((frame) => frame.instructionAddr)
            .toList();
        final admitted = await beforeSend(event, hint);
        observed.complete((addresses, admitted != null));
        return admitted;
      };
      await lane.startSdk(transport);
      final originalFlutter = FlutterError.onError;
      FlutterError.onError = (_) {};
      final flutterHook = FlutterErrorIntegration();
      addTearDown(() {
        flutterHook.close();
        FlutterError.onError = originalFlutter;
      });
      // ignore: invalid_use_of_internal_member
      flutterHook(sentry.Sentry.currentHub, lane.options);

      Future<void> capture(String stack, String top) async {
        observed = Completer();
        sent = Completer();
        FlutterError.onError!(
          FlutterErrorDetails(
            exception: StateError('fixture'),
            stack: StackTrace.fromString(stack),
          ),
        );
        final (addresses, admitted) = await observed.future;
        expect(addresses, [
          '0x0000007526851cb3',
          '0x000000752685211f',
          '0x$top',
        ]);
        if (admitted) await sent.future;
      }

      await capture(releaseStack, topAddress);
      expect(transport.envelopes, hasLength(1), reason: 'first occurrence');

      lane.elapsed = const Duration(minutes: 1);
      await capture(releaseStack, topAddress);
      expect(
        transport.envelopes,
        hasLength(1),
        reason: 'repeat inside the hour',
      );

      lane.elapsed = _hour + const Duration(microseconds: 1);
      await capture(releaseStack, topAddress);
      expect(
        transport.envelopes,
        hasLength(2),
        reason: 'repeat after one hour',
      );
      expect((await _wireEvent(transport.envelopes.last))['extra'], {
        'dropped_repeat_count': 1,
      });

      await capture(
        releaseStack.replaceFirst(topAddress, otherTopAddress),
        otherTopAddress,
      );
      expect(
        transport.envelopes,
        hasLength(3),
        reason: 'different top address',
      );
    },
  );

  test(
    'catch-all scope contexts without reliable identity pass every time',
    () async {
      final lane = _RepeatHarness();
      for (final context in [
        'zone_error',
        'application_error',
        'platform_error',
        'flutter_error',
      ]) {
        for (var i = 0; i < 2; i++) {
          expect(
            await lane.send(_exception(frames: [], context: context)),
            isNotNull,
          );
        }
      }
      expect(lane.clockReads, 0);
    },
  );

  for (final context in [
    'application_error',
    'flutter_error',
    'platform_error',
    'zone_error',
  ]) {
    test(
      'uncoded catch-all $context passes with the exception-port hint',
      () async {
        final lane = _RepeatHarness();
        for (var i = 0; i < 2; i++) {
          expect(
            await lane.send(
              _exception(frames: [], context: context),
              sentry.Hint.withMap({'diagnostics_exception_context': context}),
            ),
            isNotNull,
          );
        }
        expect(lane.clockReads, 0);
      },
    );
  }

  test(
    'stackless zone errors through the exception port both reach transport',
    () async {
      final lane = _RepeatHarness();
      final transport = _Transport();
      final stacks = <sentry.SentryStackTrace?>[];
      lane.options.attachStacktrace = false;
      final beforeSend = lane.options.beforeSend!;
      lane.options.beforeSend = (event, hint) {
        stacks.add(event.exceptions!.single.stackTrace);
        return beforeSend(event, hint);
      };
      await lane.startSdk(transport);
      for (var i = 0; i < 2; i++) {
        expect(
          await lane.adapter.captureException(
            throwable: StateError('fixture $i'),
            context: play.DiagnosticContext(
              tags: {'error_context': 'zone_error'},
            ),
          ),
          isNot(const sentry.SentryId.empty().toString()),
        );
      }
      expect(stacks, [null, null]);
      expect(transport.envelopes, hasLength(2));
      expect(lane.clockReads, 0);
    },
  );

  test('coded fallback uses the sanitized grouping identity', () async {
    final lane = _RepeatHarness();
    for (final context in ['zone_error', 'platform_error']) {
      sentry.SentryEvent occurrence() => _exception(
        frames: [],
        context: context,
        throwable: const _Coded('code_a'),
      );
      expect(await lane.send(occurrence()), isNotNull);
      expect(await lane.send(occurrence()), isNull);
    }
  });

  test(
    'only the exception port can establish a specific uncoded context',
    () async {
      final lane = _RepeatHarness();
      await lane.startSdk(_Transport());
      const context = 'fixture_operation';
      for (var i = 0; i < 2; i++) {
        expect(
          await lane.send(_exception(frames: [], context: context)),
          isNotNull,
        );
      }
      final matches = <String?>[];
      for (var i = 0; i < 2; i++) {
        matches.add(
          await lane.adapter.captureException(
            throwable: StateError('fixture'),
            stackTrace: StackTrace.fromString(
              '#0      run (dart:async/future.dart:42:3)',
            ),
            context: play.DiagnosticContext(tags: {'error_context': context}),
          ),
        );
      }
      expect(matches.first, isNot(const sentry.SentryId.empty().toString()));
      expect(matches.last, const sentry.SentryId.empty().toString());
    },
  );

  test(
    'synthetic and missing stacks do not group on the reporting frame',
    () async {
      final lane = _RepeatHarness();
      for (var i = 0; i < 2; i++) {
        expect(await lane.send(_exception(frames: [])), isNotNull);
        expect(await lane.send(_exception(snapshot: true)), isNotNull);
        expect(
          await lane.send(
            _exception(),
            sentry.Hint.withMap({sentry.TypeCheckHint.currentStackTrace: true}),
          ),
          isNotNull,
        );
      }
      expect(lane.clockReads, 0);
    },
  );

  test(
    'Android PlatformException with nested JVM causes passes unchanged',
    () async {
      final lane = _RepeatHarness();
      for (var i = 0; i < 2; i++) {
        final event = _exception(type: 'PlatformException');
        // The Android SDK processor adds JVM exceptions to the Dart root.
        // ignore: invalid_use_of_internal_member
        event.exceptions!.single.addException(
          sentry.SentryException(type: 'java.io.IOException', value: null),
        );
        expect(await lane.send(event), isNotNull);
      }
      expect(lane.clockReads, 0);
    },
  );

  test(
    'address-only zone stacks distinguish nearby callers and never add key data',
    () async {
      final lane = _RepeatHarness();
      sentry.SentryEvent occurrence(String caller) => _exception(
        context: 'zone_error',
        frames: [
          for (final address in ['0x41', caller, '0x43'])
            sentry.SentryStackFrame(
              instructionAddr: address,
              platform: 'native',
            ),
        ],
      );
      for (final caller in ['0xa1', '0xb1']) {
        final master = await lane.master(occurrence(caller));
        expect(
          await _eventBytes((await lane.send(occurrence(caller)))!),
          await _eventBytes(master!),
        );
        expect(await lane.send(occurrence(caller)), isNull);
      }
      lane.elapsed = _hour;
      final admitted = (await lane.send(occurrence('0xa1')))!;
      expect(admitted.toJson()['extra'], {'dropped_repeat_count': 1});
      expect(
        _bytesWithoutAdditionalData(admitted),
        await _eventBytes((await lane.master(occurrence('0xa1')))!),
      );
    },
  );

  test(
    'address keys take three newest usable addresses and add no wire or log data',
    () async {
      sentry.SentryEvent occurrence(String oldest, String third) => _exception(
        context: 'zone_error',
        frames: [
          for (final address in [oldest, third, '0x22', '0x33'])
            sentry.SentryStackFrame(
              instructionAddr: address,
              platform: 'native',
            ),
        ],
      )..contexts.trace = _fixtureTrace();

      Future<void> captureAll() async {
        await sentry.Sentry.captureEvent(occurrence('0x01', '0x11'));
        await sentry.Sentry.captureEvent(occurrence('0x02', '0x11'));
        await sentry.Sentry.captureEvent(occurrence('0x02', '0x12'));
      }

      final baseline = _RepeatHarness();
      final baselineTransport = _Transport();
      await baseline.startSdk(baselineTransport, scrubOnly: true);
      baseline.logs.clear();
      await captureAll();
      expect(baselineTransport.envelopes, hasLength(3));
      await sentry.Sentry.close();

      final lane = _RepeatHarness();
      final transport = _Transport();
      await lane.startSdk(transport);
      lane.logs.clear();
      final printed = <String>[];
      await runZoned(
        captureAll,
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => printed.add(line),
        ),
      );
      expect(transport.envelopes, hasLength(2));
      expect(
        await _wireBytes(transport.envelopes.first),
        await _wireBytes(baselineTransport.envelopes.first),
      );
      expect(
        await _wireBytes(transport.envelopes.last),
        await _wireBytes(baselineTransport.envelopes.last),
      );
      expect(printed, isEmpty, reason: 'repeat admission logged key data');
      expect(lane.logs, [
        ...baseline.logs.take(2),
        (
          level: sentry.SentryLevel.debug,
          message: 'SentryEvent was dropped by beforeSend callback',
          logger: null,
          exception: null,
          stackTrace: null,
        ),
        ...baseline.logs.skip(2),
      ]);
    },
  );

  test(
    'Guest failures group by stage and accept missing type as its own identity',
    () async {
      final lane = _RepeatHarness();
      await lane.startSdk(_Transport());
      for (final stage in ['replacingDatabaseFile', 'openingPortableStage']) {
        expect(
          await lane.report(stage: stage),
          isNot(const sentry.SentryId.empty().toString()),
        );
        expect(
          await lane.report(stage: stage),
          const sentry.SentryId.empty().toString(),
        );
      }
      expect(
        await lane.report(stage: 'replacingDatabaseFile', type: null),
        isNot(const sentry.SentryId.empty().toString()),
      );
      expect(
        await lane.report(stage: 'replacingDatabaseFile', type: null),
        const sentry.SentryId.empty().toString(),
      );
      for (var i = 0; i < 2; i++) {
        expect(
          await lane.report(stage: 'unknown'),
          isNot(const sentry.SentryId.empty().toString()),
        );
        expect(
          await lane.report(stage: 'openingPortableStage', outcome: 'success'),
          isNot(const sentry.SentryId.empty().toString()),
        );
      }
    },
  );

  test(
    'canonical tool faults repeat through Play with exact event item bytes',
    () async {
      final fault = AgentToolFaultEvent.fromFault(
        const AgentToolFault(
          toolLabel: AgentToolLabel.unknown,
          faultCode: AgentFaultCode.timeout,
          stage: AgentFaultStage.execute,
          durationMs: 10,
        ),
      );
      final lane = _RepeatHarness();
      final transport = _Transport();
      late sentry.SentryId originalId;

      await lane.startSdk(
        transport,
        normalizeEvent: (event) {
          originalId = event.eventId;
          _fixEventMetadata(event);
          event.environment = 'verification';
        },
      );
      for (var i = 0; i < 2; i++) {
        final returned = await lane.adapter.captureReport(fault);
        expect(returned, originalId.toString());
        expect(transport.envelopes, hasLength(i + 1));
        final envelope = transport.envelopes.last;
        expect(envelope.header.eventId, originalId);
        expect((await _wireEvent(envelope))['event_id'], returned);
        final expected = sentry.SentryEvent(
          eventId: originalId,
          timestamp: DateTime.utc(2026),
          environment: 'verification',
          message: sentry.SentryMessage(
            'agent tool fault: unknown_tool timeout',
          ),
          level: sentry.SentryLevel.warning,
          tags: {
            'tool': 'unknown_tool',
            'fault_code': 'timeout',
            'stage': 'execute',
            'recovered': 'unknown',
            'unknown_effect': 'false',
            'origin': 'unknown',
          },
          fingerprint: ['agent-tool-fault', 'unknown_tool', 'timeout'],
        );
        expect(await _wireBytes(envelope), await _eventBytes(expected));
      }

      expect(
        await sentry.Sentry.captureEvent(
          sentry.SentryEvent(
            message: sentry.SentryMessage(fault.message),
            tags: fault.tags,
            fingerprint: fault.fingerprint,
          ),
        ),
        const sentry.SentryId.empty(),
      );
      expect(transport.envelopes, hasLength(2));
    },
  );

  test(
    'Guest report identity requires the adapter origin, stage and attempt',
    () async {
      final lane = _RepeatHarness();
      await lane.startSdk(_Transport());
      for (var i = 0; i < 2; i++) {
        expect(
          await sentry.Sentry.captureEvent(
            sentry.SentryEvent(
              message: sentry.SentryMessage('legacy_guest_migration_outcome'),
              level: sentry.SentryLevel.error,
              fingerprint: ['legacy_guest_migration_outcome', 'failed'],
              tags: {
                'migration_outcome': 'failed',
                'migration_stage': 'replacingDatabaseFile',
                'migration_attempt': 'initial',
              },
            ),
          ),
          isNot(const sentry.SentryId.empty()),
        );
        expect(
          await lane.report(stage: null),
          isNot(const sentry.SentryId.empty().toString()),
        );
        expect(
          await lane.report(stage: 'replacingDatabaseFile', attempt: null),
          isNot(const sentry.SentryId.empty().toString()),
        );
      }
      expect(
        await lane.report(stage: 'replacingDatabaseFile', attempt: 'retry'),
        isNot(const sentry.SentryId.empty().toString()),
      );
      expect(
        await lane.report(stage: 'replacingDatabaseFile', attempt: 'initial'),
        isNot(const sentry.SentryId.empty().toString()),
      );
      expect(
        await lane.report(stage: 'replacingDatabaseFile', attempt: 'retry'),
        const sentry.SentryId.empty().toString(),
      );
    },
  );

  for (final hostPolicy in [null, false, true]) {
    test(
      'record byte parity and source code admission with host policy $hostPolicy',
      () async {
        final lane = _RepeatHarness(hostPolicy: hostPolicy);
        final transport = _Transport();
        late sentry.SentryId ingressId;
        await lane.startSdk(
          transport,
          normalizeEvent: (event) {
            ingressId = event.eventId;
            _fixEventMetadata(event);
          },
        );

        Future<sentry.SentryEnvelope?> send(
          String code, {
          play.DiagnosticLevel level = play.DiagnosticLevel.error,
        }) async {
          final before = transport.envelopes.length;
          await lane.adapter.capture(
            play.DiagnosticRecord(code: code, level: level),
          );
          return transport.envelopes.length == before
              ? null
              : transport.envelopes.last;
        }

        final actual = (await send('http'))!;
        final item = await _wireEvent(actual);
        final expected = sentry.SentryEvent(
          eventId: ingressId,
          timestamp: DateTime.parse(item['timestamp'] as String),
          message: sentry.SentryMessage('http'),
          level: sentry.SentryLevel.error,
          tags: {'platform_record': 'true'},
          breadcrumbs: const [],
          contexts: sentry.Contexts.fromJson({'counts': <String, int>{}}),
        );
        expect(await _wireBytes(actual), await _eventBytes(expected));
        for (var i = 0; i < 2; i++) {
          expect(await send('unregistered.error'), isNull);
          final before = transport.envelopes.length;
          expect(
            await sentry.Sentry.captureEvent(
              _exception(),
              hint: sentry.Hint.withMap({
                'platform_record': play.DiagnosticRecord(
                  code: 'unregistered.error',
                  level: play.DiagnosticLevel.error,
                ),
              }),
            ),
            const sentry.SentryId.empty(),
          );
          expect(transport.envelopes, hasLength(before));
          expect(
            await send('http', level: play.DiagnosticLevel.warning),
            isNotNull,
          );
        }
        expect(await send('http'), hostPolicy == false ? isNotNull : isNull);
        lane.elapsed = _hour;
        expect(
          (await _wireEvent((await send('http'))!))['extra'],
          hostPolicy == false ? isNull : {'dropped_repeat_count': 1},
        );
      },
    );
  }

  test('disabled, stale and rejected events spend no slots', () async {
    final lane = _RepeatHarness();
    final oldCallback = lane.options.beforeSend!;
    lane.enabled = false;
    expect(await lane.send(_exception()), isNull);
    lane.enabled = true;
    lane.configure();
    expect(await oldCallback(_exception(), sentry.Hint()), isNull);
    expect(
      await lane.send(
        _exception(),
        sentry.Hint.withMap({'diagnostics_revision': 1}),
      ),
      isNull,
    );
    lane.reject = true;
    expect(await lane.send(_exception()), isNull);
    lane.reject = false;
    lane.adapter.withdrawConsent();
    expect(await lane.send(_exception()), isNull);
    expect(lane.clockReads, 0);
    lane.configure();
    expect((await lane.send(_exception()))!.toJson()['extra'], isNull);
    expect(await lane.send(_exception()), isNull);
  });

  test(
    'SDK reconfiguration keeps the process window and pending count',
    () async {
      final lane = _RepeatHarness();
      expect(await lane.send(_exception()), isNotNull);
      expect(await lane.send(_exception()), isNull);
      lane.configure();
      expect(await lane.send(_exception()), isNull);
      expect(await _RepeatHarness().send(_exception()), isNotNull);
      lane.elapsed = _hour;
      expect((await lane.send(_exception()))!.toJson()['extra'], {
        'dropped_repeat_count': 2,
      });
    },
  );

  test('module entries keep only the file name', () async {
    final lane = _RepeatHarness();
    final event = _exception()
      ..debugMeta = sentry.DebugMeta(
        images: [
          sentry.DebugImage(
            type: 'elf',
            codeFile: '/home/fixture/plugins/libsample.so',
            debugFile: r'C:\Users\fixture\symbols/sample.debug',
            name: r'/home/fixture\libsample.so',
            debugId: 'debug-id',
            codeId: 'code-id',
            imageAddr: '0x1000',
            imageVmAddr: '0x2000',
            imageSize: 4096,
            arch: 'x86_64',
          ),
          sentry.DebugImage(
            type: 'pe',
            codeFile: r'C:\Users\fixture\extensions\sample.dll',
            debugFile: 'sample.pdb',
            name: 'sample.dll',
          ),
          sentry.DebugImage(type: 'macho'),
        ],
      );
    final accepted = await lane.send(event);
    expect(accepted!.debugMeta!.toJson()['images'], [
      {
        'type': 'elf',
        'code_file': 'libsample.so',
        'debug_file': 'sample.debug',
        'name': 'libsample.so',
        'debug_id': 'debug-id',
        'code_id': 'code-id',
        'image_addr': '0x1000',
        'image_vmaddr': '0x2000',
        'image_size': 4096,
        'arch': 'x86_64',
      },
      {
        'type': 'pe',
        'code_file': 'sample.dll',
        'debug_file': 'sample.pdb',
        'name': 'sample.dll',
      },
      {'type': 'macho'},
    ]);
  });

  for (final (os, native) in [
    (sdk.OperatingSystem.windows, false),
    (sdk.OperatingSystem.linux, false),
    (sdk.OperatingSystem.android, true),
    (sdk.OperatingSystem.ios, true),
    (sdk.OperatingSystem.macos, true),
  ]) {
    test('native crash reporting on ${os.name}', () {
      final options = sentry.SentryFlutterOptions(platform: _SdkPlatform(os));
      final lane = _RepeatHarness();
      lane.adapter.configureOptionsForTesting(
        options,
        play.DiagnosticsConfiguration(
          endpoint: lane.options.dsn!,
          consentGranted: true,
          privacy: lane.policy,
        ),
      );
      expect(options.autoInitializeNativeSdk, native);
      expect(options.enableNativeCrashHandling, native);
      expect(options.nativeDatabasePath, isNull);
    });
  }

  test(
    'desktop startup sends Dart errors over HTTP only with consent',
    () async {
      if (!Platform.isWindows && !Platform.isLinux) return;
      final lane = _RepeatHarness();
      final requests = <http.Request>[];
      final adapter = lane.adapter;
      var starts = 0;
      await http.runWithClient(
        () async {
          for (final consent in [false, true]) {
            await adapter.initialize(
              play.DiagnosticsConfiguration(
                endpoint: lane.options.dsn!,
                consentGranted: consent,
                privacy: lane.policy,
              ),
              () => starts++,
            );
            expect(adapter.isActive, consent);
            await adapter.captureReport(
              play.DiagnosticReport(message: 'application_error'),
            );
            expect(requests, hasLength(consent ? 1 : 0));
          }
          adapter.withdrawConsent();
          await adapter.captureReport(
            play.DiagnosticReport(message: 'platform_error'),
          );
          await adapter.close();
        },
        () => MockClient((request) async {
          requests.add(request);
          return http.Response('{}', 200);
        }),
      );
      expect(starts, 2);
      expect(requests.single.method, 'POST');
      expect(requests.single.url.path, endsWith('/envelope/'));
    },
  );

  test('withdrawal cancels HTTP sends still preparing the envelope', () async {
    final lane = _RepeatHarness();
    final wire = _RecordingClient();
    lane.options.httpClient = wire;
    final client = sentry.SentryClient(lane.options);
    addTearDown(client.close);
    sentry.SentryEnvelope envelope() =>
        sentry.SentryEnvelope.fromEvent(_exception(), lane.options.sdk);

    await client.captureEnvelope(envelope());
    expect(wire.posts, 1);
    // HttpTransport has accepted these but still awaits request creation.
    final pending = [
      for (var i = 0; i < 3; i++) client.captureEnvelope(envelope()),
    ];
    lane.adapter.withdrawConsent();
    await Future.wait(pending);
    expect(wire.posts, 1);
  });

  test(
    'withdrawal blocks queued envelopes at the native handoff across a new yes',
    () async {
      final lane = _RepeatHarness();
      final transport = _Transport();
      sentry.SentryClient start() {
        final options = sentry.SentryFlutterOptions()..transport = transport;
        lane.adapter.configureOptionsForTesting(
          options,
          play.DiagnosticsConfiguration(
            endpoint: lane.options.dsn!,
            consentGranted: true,
            privacy: lane.policy,
          ),
        );
        final client = sentry.SentryClient(options);
        addTearDown(client.close);
        return client;
      }

      final old = start();
      await old.captureEvent(_exception());
      await old.captureEvent(_exception()); // A pending client report.
      expect(transport.envelopes, hasLength(1));
      final queued = sentry.SentryEnvelope.fromEvent(
        _exception(),
        lane.options.sdk,
      );
      lane.adapter.withdrawConsent();
      await old.captureEnvelope(queued);
      await lane.adapter.close();
      final fresh = start();
      await old.captureEnvelope(queued);
      await fresh.captureEvent(_exception());
      expect(transport.envelopes, hasLength(2));
      expect(transport.envelopes.last.items.map((item) => item.header.type), [
        'event',
      ]);
      expect(transport.envelopes, isNot(contains(queued)));
    },
  );

  test('SDK emits only an aggregate discard report on a later event', () async {
    final lane = _RepeatHarness();
    final transport = _Transport();
    await lane.startSdk(transport);
    for (var i = 0; i < 3; i++) {
      await sentry.Sentry.captureEvent(_exception());
    }
    expect(transport.envelopes, hasLength(1));
    lane.elapsed = _hour;
    await pumpEventQueue();
    expect(transport.envelopes, hasLength(1));
    await sentry.Sentry.captureEvent(_exception(line: 43));
    final items = transport.envelopes.last.items;
    expect(items.map((item) => item.header.type), ['event', 'client_report']);
    final payload =
        jsonDecode(utf8.decode((await items.last.dataFactory()))) as Map;
    expect(payload.keys, unorderedEquals(['timestamp', 'discarded_events']));
    expect(payload['discarded_events'], [
      {'reason': 'before_send', 'category': 'error', 'quantity': 2},
    ]);
    expect(
      lane.logs.map((entry) => entry.message).join('\n'),
      isNot(contains('dropped_repeat_count')),
    );
  });

  test('repeat admission never schedules an autonomous flush', () async {
    final lane = _RepeatHarness();
    final transport = _Transport();
    await lane.startSdk(transport);

    final timers = <Duration>[];
    Never recordTimer(Duration duration) {
      timers.add(duration);
      throw StateError('repeat admission scheduled a timer');
    }

    await runZoned(
      () async {
        await sentry.Sentry.captureEvent(_exception());
        await sentry.Sentry.captureEvent(_exception());
        expect(
          timers,
          isEmpty,
          reason: 'repeat admission scheduled an autonomous flush',
        );
        expect(transport.envelopes, hasLength(1));
        lane.elapsed = _hour;
        await Future<void>.microtask(() {});
        expect(transport.envelopes, hasLength(1));
      },
      zoneSpecification: ZoneSpecification(
        createTimer: (_, _, _, duration, _) => recordTimer(duration),
        createPeriodicTimer: (_, _, _, duration, _) => recordTimer(duration),
      ),
    );
    await sentry.Sentry.captureEvent(_exception());
    expect((await _wireEvent(transport.envelopes.last))['extra'], {
      'dropped_repeat_count': 1,
    });
  });

  test('exception text cannot split an otherwise identical key', () async {
    final lane = _RepeatHarness();
    expect(await lane.send(_exception(value: 'first message')), isNotNull);
    expect(await lane.send(_exception(value: 'different message')), isNull);
  });
}

const _hour = Duration(hours: 1);
final _fixedId = sentry.SentryId.fromId('11111111111111111111111111111111');

sentry.SentryStackFrame _own({String path = 'worker.dart', int line = 42}) =>
    sentry.SentryStackFrame(
      absPath: 'package:unboundchat/$path',
      fileName: 'worker.dart',
      package: 'unboundchat',
      function: 'run',
      lineNo: line,
      colNo: 3,
    );

sentry.SentryEvent _exception({
  int line = 42,
  String type = 'StateError',
  String value = 'synthetic message',
  String mechanism = 'FlutterError',
  bool? handled,
  sentry.SentryLevel level = sentry.SentryLevel.error,
  String? context,
  bool snapshot = false,
  Object? throwable,
  List<sentry.SentryStackFrame>? frames,
}) => sentry.SentryEvent(
  eventId: _fixedId,
  timestamp: DateTime.utc(2026),
  level: level,
  throwable: throwable,
  tags: {'error_context': ?context},
  exceptions: [
    sentry.SentryException(
      type: type,
      value: value,
      mechanism: sentry.Mechanism(type: mechanism, handled: handled),
      stackTrace: sentry.SentryStackTrace(
        frames: frames ?? [_own(line: line)],
        snapshot: snapshot,
      ),
    ),
  ],
);

TypeError _typeError() {
  try {
    const Object value = 'fixture';
    value as int;
  } on TypeError catch (error) {
    return error;
  }
  throw StateError('fixture cast succeeded');
}

sentry.SentryEvent _fatalFlutterTypeError() => _exception(
  throwable: _typeError(),
  type: 'TypeError',
  handled: false,
  level: sentry.SentryLevel.fatal,
);

sentry.SentryTraceContext _fixtureTrace() => sentry.SentryTraceContext(
  traceId: _fixedId,
  spanId: sentry.SpanId.fromId('2222222222222222'),
  operation: 'fixture',
);

void _fixEventMetadata(sentry.SentryEvent event) {
  event.eventId = _fixedId;
  event.timestamp = DateTime.utc(2026);
  event.contexts.trace = _fixtureTrace();
}

Future<List<int>> _wireBytes(sentry.SentryEnvelope envelope) async => envelope
    .items
    .singleWhere((item) => item.header.type == 'event')
    .dataFactory();

Future<Map<String, dynamic>> _wireEvent(sentry.SentryEnvelope envelope) async =>
    jsonDecode(utf8.decode(await _wireBytes(envelope))) as Map<String, dynamic>;

FutureOr<List<int>> _eventBytes(sentry.SentryEvent event) =>
    sentry.SentryEnvelopeItem.fromEvent(event).dataFactory();

List<int> _bytesWithoutAdditionalData(sentry.SentryEvent event) =>
    utf8.encode(jsonEncode(event.toJson()..remove('extra')));

class _Coded {
  const _Coded(this.code);
  final String code;
}

class _RepeatHarness {
  _RepeatHarness({
    this.hostPolicy = true,
    int Function(Iterable<Object?>)? repeatHash,
  }) {
    adapter = PlayDiagnostics(
      repeatHash: repeatHash,
      repeatClock: () {
        clockReads++;
        return elapsed;
      },
    );
    configure();
  }

  final bool? hostPolicy;
  late final PlayDiagnostics adapter;
  final options = sentry.SentryFlutterOptions();
  Duration elapsed = Duration.zero;
  int clockReads = 0;
  bool enabled = true;
  bool reject = false;
  final logs =
      <
        ({
          sentry.SentryLevel level,
          String message,
          String? logger,
          Object? exception,
          StackTrace? stackTrace,
        })
      >[];

  late final policy = play.DiagnosticsPrivacyPolicy(
    isEnabled: () => enabled && hostPolicy == true,
    errorCode: (error) => error is _Coded ? error.code : null,
    suppressionReason: (_) => reject ? 'fixture' : null,
    redact: (value) => value,
    routeToken: (_) => 'route',
    scrubFailure: (_, error) => fail('Unexpected scrub failure: $error'),
    sanitizeToolFault: AgentToolFaultEvent.scrub,
    sanitizeTag: (_, value) => value,
    breadcrumbCategory: (_) => 'test',
    breadcrumbType: (_) => 'default',
  );

  void configure() {
    adapter.configureOptionsForTesting(
      options,
      play.DiagnosticsConfiguration(
        endpoint: 'https://fixture@example.invalid/1',
        consentGranted: true,
        privacy: hostPolicy == null ? null : policy,
      ),
    );
  }

  Future<sentry.SentryEvent?> send(
    sentry.SentryEvent event, [
    sentry.Hint? hint,
  ]) async => options.beforeSend!(event, hint ?? sentry.Hint());

  Future<sentry.SentryEvent?> master(sentry.SentryEvent event) async {
    final baseline = sentry.SentryFlutterOptions();
    PlayDiagnosticsPrivacy(policy).configurePrivacyOptions(baseline);
    return baseline.beforeSend!(event, sentry.Hint());
  }

  Future<void> startSdk(
    _Transport transport, {
    bool scrubOnly = false,
    void Function(sentry.SentryEvent)? normalizeEvent,
  }) => sentry.Sentry.init((sdk) {
    final admission = scrubOnly ? sentry.SentryFlutterOptions() : options;
    if (scrubOnly) {
      PlayDiagnosticsPrivacy(policy).configurePrivacyOptions(admission);
    }
    sdk.dsn = options.dsn;
    sdk.transport = transport;
    sdk.beforeSend = (event, hint) {
      normalizeEvent?.call(event);
      return admission.beforeSend!(event, hint);
    };
    sdk.sendDefaultPii = options.sendDefaultPii;
    sdk.attachStacktrace = options.attachStacktrace;
    sdk.attachThreads = options.attachThreads;
    sdk.sendClientReports = options.sendClientReports;
    sdk.enableDeduplication = false;
    sdk.debug = true;
    sdk.diagnosticLevel = sentry.SentryLevel.debug;
    // Capture the pinned SDK diagnostic logger as well as envelope bytes.
    // ignore: invalid_use_of_internal_member
    sdk.log = (level, message, {logger, exception, stackTrace}) => logs.add((
      level: level,
      message: message,
      logger: logger,
      exception: exception,
      stackTrace: stackTrace,
    ));
    // ignore: invalid_use_of_internal_member
    admission.log = sdk.log;
    for (final integration in sdk.integrations) {
      sdk.removeIntegration(integration);
    }
  });

  Future<String?> report({
    required String? stage,
    String? type = 'StateError',
    String outcome = 'failed',
    String? attempt = 'initial',
  }) => adapter.captureReport(
    play.DiagnosticReport(
      message: 'legacy_guest_migration_outcome',
      level: outcome == 'failed'
          ? play.DiagnosticLevel.error
          : play.DiagnosticLevel.info,
      fingerprint: ['legacy_guest_migration_outcome', outcome],
      tags: {
        'migration_outcome': outcome,
        'migration_stage': ?stage,
        'migration_attempt': ?attempt,
        'migration_error_type': ?type,
      },
    ),
  );
}

class _CaptureObservingHub implements sentry.Hub {
  _CaptureObservingHub(this._hub, this._onCapture);

  final sentry.Hub _hub;
  final void Function() _onCapture;

  @override
  Future<sentry.SentryId> captureEvent(
    sentry.SentryEvent event, {
    dynamic stackTrace,
    sentry.Hint? hint,
    sentry.ScopeCallback? withScope,
  }) {
    _onCapture();
    return _hub.captureEvent(
      event,
      stackTrace: stackTrace,
      hint: hint,
      withScope: withScope,
    );
  }

  @override
  FutureOr<void> configureScope(sentry.ScopeCallback callback) =>
      _hub.configureScope(callback);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RecordRequestProcessor extends sentry.EventProcessor {
  @override
  sentry.SentryEvent apply(sentry.SentryEvent event, sentry.Hint hint) =>
      event..request = sentry.SentryRequest(method: 'GET');
}

class _RecordingClient extends http.BaseClient {
  int posts = 0;
  bool _closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (_closed) throw http.ClientException('closed');
    posts++;
    await request.finalize().drain<void>();
    return http.StreamedResponse(Stream.value(utf8.encode('{}')), 200);
  }

  @override
  void close() => _closed = true;
}

class _Transport extends sentry.Transport {
  _Transport({this.onSend});

  final void Function()? onSend;
  final envelopes = <sentry.SentryEnvelope>[];
  @override
  Future<sentry.SentryId?> send(sentry.SentryEnvelope envelope) async {
    envelopes.add(envelope);
    onSend?.call();
    return envelope.header.eventId;
  }
}

class _ErrorHandler extends ErrorInterceptorHandler {
  @override
  void next(DioException error) {
    // This is a terminal test consumer, so there is no unobserved completer.
    expect(error.requestOptions, isA<RequestOptions>());
  }
}

class _Diagnostics implements play.CrashReportingPort {
  bool active = false;
  final records = <play.DiagnosticRecord>[];
  @override
  bool get supported => true;
  @override
  bool get isActive => active;
  @override
  Future<void> initialize(
    play.DiagnosticsConfiguration config,
    play.PlatformAppRunner run,
  ) async => await run();
  @override
  Future<void> addBreadcrumb(play.DiagnosticRecord record) async =>
      records.add(record);
  @override
  Future<void> capture(play.DiagnosticRecord record) async =>
      records.add(record);
  @override
  Future<void> close() async => active = false;
}

class _HeldProcessor extends sentry.EventProcessor {
  final entered = Completer<void>();
  final release = Completer<void>();
  @override
  Future<sentry.SentryEvent?> apply(
    sentry.SentryEvent event,
    sentry.Hint hint,
  ) async {
    if (!entered.isCompleted) entered.complete();
    await release.future;
    return event;
  }
}

class _RoutingProcessor extends sentry.EventProcessor {
  bool replace = true;
  int calls = 0;
  sentry.SentryEvent? original;
  Object? recordHint;

  @override
  sentry.SentryEvent apply(sentry.SentryEvent event, sentry.Hint hint) {
    calls++;
    original = event;
    recordHint = hint.get('platform_record');
    if (!replace) return event;
    // ignore: deprecated_member_use
    return event.copyWith(eventId: sentry.SentryId.newId());
  }
}

void _muteConsoleOutput() {
  final originalPresentError = FlutterError.presentError;
  final originalDebugPrint = debugPrint;
  FlutterError.presentError = (_) {};
  debugPrint = (_, {wrapWidth}) {};
  addTearDown(() {
    FlutterError.presentError = originalPresentError;
    debugPrint = originalDebugPrint;
  });
}

(AppLogger, File) _frameworkLogger({bool initialized = false}) {
  SharedPreferences.setMockInitialValues({});
  final directory = Directory.systemTemp.createTempSync();
  final file = File('${directory.path}/app.log');
  final logger = AppLogger.forTesting(
    logFile: file,
    initialized: initialized,
    trailClock: () => 0,
  );
  _muteConsoleOutput();
  AppLogger.instanceForTesting = logger;
  addTearDown(() async {
    AppLogger.instanceForTesting = null;
    await logger.waitForPendingWrites();
    await directory.delete(recursive: true);
  });
  return (logger, file);
}

String _normalizeLogLine(String line) => line
    .replaceFirst(RegExp(r'^\[[^\]]+\]'), '[timestamp]')
    .replaceFirst(RegExp(r' session=[a-z0-9]+'), ' session=<session>');

// The local record is the header, the error type and the stack; the
// exception's own text is not written.
const _masterLocal =
    '14d9a7b3f46356733d5aa099ec5effd48641e55691e8bea6939db075bbb40fc5';
const _masterRpc =
    'e5acd12142a34cfa477d6f7f9378da85a96635cee0d12f8fc782094b9787b0e7';

String _hash(String text) => sha256.convert(utf8.encode(text)).toString();

class _FrameworkCallCensus extends RecursiveAstVisitor<void> {
  int calls = 0;

  @override
  void visitPrefixedIdentifier(PrefixedIdentifier node) {
    // An argument names a call site. Catalog declarations and aliases do not.
    var argument = node.parent;
    while (argument is ParenthesizedExpression) {
      argument = argument.parent;
    }
    if ((argument is ArgumentList || argument is NamedExpression) &&
        node.prefix.name == 'LogEvents' &&
        node.identifier.name == 'uiFrameworkErrorFailed') {
      calls++;
    }
  }
}

void _frameworkDecisionTests() {
  const rows = {
    1: 'eviction order with two ordinary rows',
    2: 'eviction receipts with three ordinary rows',
    3: 'mixed pre-init bucket',
    4: 'mixed summary at pending capacity',
    5: 'oversized ordinary and terminal pair',
    6: '61-byte guard',
    7: 'first admission after an exactly full queue',
    8: 'oldest target coalesces before init',
    9: 'non-target capacity and explicit local detail',
    10: 'seeded capacity sweep',
    12: 'error and stack read order and counts',
    13: 'stateful stack and remote forwarding',
  };
  for (final MapEntry(key: row, value: name) in rows.entries) {
    // The 200-run sweep takes about 25 s alone; this limit only stops a hang.
    final sweepTimeout = row == 10 ? const Timeout(Duration(minutes: 2)) : null;
    test('T$row $name', timeout: sweepTimeout, () async {
      final random = row == 10 ? Random(0x2a3f) : null;
      final runs = switch (row) {
        9 => [9, -7],
        10 => Iterable<int>.generate(
          212,
        ).skip(10).where((run) => run != 11 && run != 13),
        12 || 13 => [13, 11],
        _ => [row],
      };
      final sweep = <List<Object?>>[];
      var privacy = true;
      for (final run in runs) {
        final (decisions, projected) = await _replayFrameworkRow(run, random);
        if (random != null) {
          sweep.add(decisions);
        } else {
          final (bytes, first, count, tail) = _frameworkMaster[run]!;
          expect(decisions, [
            bytes,
            for (var index = first; index < first + count; index++) index,
            ...tail,
          ]);
        }
        privacy &= projected;
      }
      if (random != null) {
        // The corrected header-only key shortens 31 seeded pre-init summaries.
        // A step error is charged without its text line, 60 bytes less each;
        // only the pending byte totals differ, never an admission decision.
        const digest =
            '2ba901a7aa1833c946463e06f07cb718af1a19bd8608fd34881908160d320075';
        expect(sweep.length, 200);
        expect(_hash(jsonEncode(sweep)) == digest, isTrue);
      }
      if (row != 9 && row != 12) expect(privacy, isTrue);
    });
  }

  test('framework error preserves framing for bracketed messages', () async {
    const event = LogEvents.uiFrameworkErrorFailed;
    final error = StateError('[bracket-like message]');
    final (reference, _) = _frameworkLogger();
    late String master;
    reference.installSessionSink((line) => master = line);
    reference.event(event, error: error, localErrorDetail: true);
    final (logger, file) = _frameworkLogger(initialized: true);
    final records = <String>[];
    logger.installSessionSink(records.add);
    _emitFramework(error);
    expect(queuedLogBytes(logger), utf8.encode('$master\n').length);
    await logger.waitForPendingWrites();
    final stored = utf8.decode(file.readAsBytesSync());
    final emitted = records.single;
    const timestampWidth = 29;
    const width = timestampWidth + '[] ERROR   [GENERAL] '.length;
    final prefix = emitted.substring(0, width);
    final masterPrefix = _normalizeLogLine(master.substring(0, width));
    expect(
      DateTime.tryParse(prefix.substring(1, 1 + timestampWidth)) != null &&
          _normalizeLogLine(prefix) == masterPrefix &&
          stored.startsWith(prefix),
      isTrue,
    );
    final code = stableDiagnosticErrorCode(error, event.category.name);
    final suffix = 'event=${event.id} errorCode=$code';
    expect(emitted == '$prefix$suffix' && stored == '$prefix$suffix\n', isTrue);
  });

  test('carried framework code survives the local projection', () async {
    final (logger, file) = _frameworkLogger(initialized: true);
    final records = <String>[];
    logger.installSessionSink(records.add);
    _emitFramework(const FailureDiagnostic(reason: 'fixture', errorCode: 'x+'));
    await logger.waitForPendingWrites();
    final record = records.single;
    expect(utf8.decode(file.readAsBytesSync()) == '$record\n', isTrue);
    expect(
      record.endsWith('event=ui.framework_error.failed errorCode=x_'),
      isTrue,
    );
  });
}

typedef _FrameworkReplay = (List<Object?>, bool);
Future<_FrameworkReplay> _replayFrameworkRow(int run, [Random? random]) async {
  final row = run.abs();
  final preInit = [3, 4, 8, 11, 13].contains(row) || (row > 13 && row.isEven);
  bool remoteDigestMatches = false;
  AnalyticsService? remote;
  if (row == 11) {
    _frameworkLogger();
    remote = AnalyticsService(
      emitRemotely: true,
      rpc: (_, map) async {
        if (map['p_event'] == 'ui.framework_error.failed') {
          remoteDigestMatches =
              map['p_stack_digest'] == '878d6274da1dba101bbb9fd086a6505b';
        }
        return 'recorded';
      },
    );
    await remote.setEnabled(true);
    await remote.initialize();
    addTearDown(remote.dispose);
  }
  final (logger, file) = _frameworkLogger(initialized: !preInit);
  if (row == 4) logger.updateSettings(const LogSettings(loggingEnabled: false));
  var pending = 0;
  final observed = LogEvents.performanceLoggerStorageObserved.id;
  debugPrint = (text, {wrapWidth}) {
    if (text?.contains(observed) == true) pending = queuedLogBytes(logger);
  };
  final records = <String>[];
  logger.installSessionSink((line) {
    if (_isFrameworkRecord(line)) records.add(line);
  });
  void framework(Object error, [StackTrace? stack]) {
    if (run >= 0) return _emitFramework(error, stack);
    logger.event(
      LogEvents.uiFrameworkErrorFailed,
      error: error,
      localErrorDetail: true,
    );
  }

  final countingError = _ShortFrameworkError();
  final countingStack = _FrameworkStack(() => _fillFrameworkQueue(logger, 63));
  _submitFrameworkInputs(logger, row, framework, countingError, random);
  if (row == 11 || row == 13) {
    if (remote != null) logger.installRemoteSink(remote);
    framework(countingError, countingStack);
  }
  if (remote != null) {
    await remote.flushForTesting();
    logger.clearRemoteSink();
  }
  if (preInit) await logger.init();
  if (!preInit) pending = queuedLogBytes(logger);
  await logger.waitForPendingWrites();
  final lines = LineSplitter.split(utf8.decode(file.readAsBytesSync()));
  int field(String line, String key) =>
      int.parse(RegExp(' $key=(\\d+)').firstMatch(line)?[1] ?? '0');

  final stable = lines.where((line) => !line.contains(observed));
  final frameworkSummary = [3, 4, 8].contains(row);
  final decision = [
    pending,
    for (final line in lines)
      if (line.contains(' index='))
        field(line, 'index')
      else if (line.contains(' coalesced=true'))
        [
          if (frameworkSummary && !_isFrameworkRecord(line)) false,
          field(line, 'count'),
          random == null
              ? _summaryStep(line)
              : _summaryStep(line) == _SummaryStep.logger,
          utf8.encode('$line\n').length,
        ]
      else if (line.contains(' phase=pending_overflow'))
        [field(line, 'entriesDropped'), field(line, 'terminalEntriesDropped')]
      else if (line.contains('] event=ui.framework_error.failed'))
        -1,
    if (run < 0)
      _hash(stable.map(_normalizeLogLine).join('\n')) == _trueDetailDigest,
    countingError.reads,
    countingStack.reads,
    if (remote != null) remoteDigestMatches,
  ];
  final stored = lines.join('\n').split(RegExp(r'\n(?=\[)'));
  final privacy =
      (row == 9 || random != null || records.isNotEmpty) &&
      records.every(_hasNoExceptionDetail) &&
      stored.where(_isFrameworkRecord).every(_hasNoExceptionDetail);
  if (row != 6) return (decision, privacy);
  if (records.length != 1) return (decision, false);
  const shortProjection =
      'event=ui.framework_error.failed errorCode=unknown_general';
  final record = records.single;
  final guard =
      utf8.encode(record).length <= 142 && record.endsWith(shortProjection);
  return (decision, privacy && guard);
}

void _submitFrameworkInputs(
  AppLogger logger,
  int row,
  void Function(Object, [StackTrace?]) framework,
  _ShortFrameworkError countingError,
  Random? random,
) {
  final stepError = StateError(_stepErrorText);
  void fill(int index, {int bytes = 70, bool terminal = false}) =>
      _fillFrameworkQueue(logger, index, bytes: bytes, terminal: terminal);

  switch (row) {
    case 1 || 2 || 3 || 4 || 7 || 8 || 9 || 11 || 13:
      if (row < 9 && row != 7) framework(stepError);
      if (row == 3 || row == 4) {
        logger.event(
          LogEvents.uiFrameworkErrorFailed,
          fields: {'step': LogValue.token('logger')},
        );
      }
      final (count, bytes, terminal) = switch (row) {
        3 || 8 => (64, 4480, false),
        11 || 13 => (63, 4410, false),
        4 => (64, 1048459, true),
        7 => (18, 1048576, true),
        _ => (18, 1048388, true),
      };
      for (var i = 0; i < count; i++) {
        fill(
          i,
          bytes: bytes ~/ count + (i < bytes % count ? 1 : 0),
          terminal: terminal,
        );
      }
      if (row == 7) framework(stepError);
      final ordinary = switch (row) {
        1 || 9 => 2,
        2 => 3,
        _ => 0,
      };
      for (var i = 0; i < ordinary; i++) {
        fill(18 + i, bytes: 70 - i * 10);
      }
    case 5:
      fill(0, bytes: 65560);
      framework(_ShortFrameworkError(padding: 65536));
    case 6:
      framework(countingError, StackTrace.fromString(_queryFrame));
    default:
      for (var i = 0; i < (row > 13 && row.isEven ? 67 : 20); i++) {
        final sweep = random!;
        if (sweep.nextInt(8) == 0) {
          framework(stepError);
        } else {
          final large = sweep.nextInt(3) != 0;
          fill(
            i,
            bytes: large ? 65536 + sweep.nextInt(9) - 4 : 70,
            terminal: sweep.nextBool(),
          );
        }
      }
  }
}

void _emitFramework(Object error, [StackTrace? stack]) => handleFlutterError(
  AnalyticsService(emitRemotely: false),
  FlutterErrorDetails(exception: error, stack: stack),
);

bool _isFrameworkRecord(String line) =>
    line.contains('] event=${LogEvents.uiFrameworkErrorFailed.id}');

const _stepErrorText = 'framework diagnostic step=logger sample';
bool _hasNoExceptionDetail(String record) =>
    !record.contains('\n  Error') && !record.contains(_stepErrorText);

enum _SummaryStep { none, logger, other }

_SummaryStep _summaryStep(String line) {
  if (line.contains(' step=logger ')) return _SummaryStep.logger;
  return line.contains(' step=') ? _SummaryStep.other : _SummaryStep.none;
}

const _terminalDrop = [1, 1];
const _oversizedDrops = [2, 1];
// The formatter reads the runtime type and never the error's text.
const _errorReadOrder = [1, 2, 1];
const _legacySummary = [3, _SummaryStep.none, 155];
const _plainSummary = [1, _SummaryStep.none, 105];
const _loggerSummary = [1, _SummaryStep.logger, 117];
const _trueDetailDigest =
    '289e58cbd93a0b83c846cbd0d697b3f020d21c589eac0f0cc9ef0f8e507a9e4e';

// Frozen master observations with the corrected pre-init summary contract in
// rows 3, 4, and 8. Each tuple holds charged bytes, first filler index,
// filler count, and the remaining ordered decisions.
final _frameworkMaster = <int, (int, int, int, List<Object>)>{
  1: (1048518, 0, 20, [_terminalDrop, [], 0]),
  2: (1048568, 0, 21, [_terminalDrop, [], 0]),
  3: (4702, 0, 64, [_plainSummary, _loggerSummary, [], 0]),
  4: (1032298, 1, 63, [_plainSummary, _loggerSummary, _terminalDrop, [], 0]),
  5: (0, 0, 0, [_oversizedDrops, [], 0]),
  6: (143, 0, 0, [-1, _errorReadOrder, 0]),
  7: (990449, 1, 17, [-1, _terminalDrop, [], 0]),
  8: (4585, 0, 64, [_plainSummary, [], 0]),
  9: (1048518, 0, 20, [[], 0]),
  11: (4918, 3, 60, [-1, 63, _legacySummary, _errorReadOrder, 2, true]),
  13: (4553, 0, 63, [-1, _errorReadOrder, 1]),
  -7: (990449, 1, 17, [-1, _terminalDrop, true, [], 0]),
};

void _fillFrameworkQueue(
  AppLogger logger,
  int index, {
  int bytes = 70,
  bool terminal = false,
}) {
  final message =
      '${terminal ? 'event=ui.platform_error.failed ' : ''}index=$index';
  // Legacy ERROR framing with its test type and newline costs 56 bytes.
  final padding = bytes - message.length - 56;
  if (padding < 0) {
    logger.info(message.padRight(bytes - 41, 'x'));
  } else {
    logger.error(message, _ShortFrameworkError(padding: padding, legacy: true));
  }
}

const _queryFrame = '?key=package:unboundchat/a:1';

class _SizedType implements Type {
  const _SizedType(this.padding);

  final int padding;

  @override
  String toString() => 'x' * padding;
}

class _ShortFrameworkError {
  _ShortFrameworkError({this.padding = 1, this.legacy = false});

  final int padding;
  final bool legacy;
  final reads = <int>[];

  @override
  Type get runtimeType {
    reads.add(1);
    return !legacy && reads.length == 1 ? TypeError : _SizedType(padding);
  }

  @override
  String toString() {
    reads.add(2);
    return '';
  }
}

class _FrameworkStack implements StackTrace {
  _FrameworkStack(this.onSecondRead);

  final void Function() onSecondRead;
  int reads = 0;

  @override
  String toString() {
    if (++reads == 2) onSecondRead();
    return _queryFrame;
  }
}

class _SdkPlatform extends sdk.Platform {
  const _SdkPlatform(this.operatingSystem);
  @override
  final sdk.OperatingSystem operatingSystem;
}
