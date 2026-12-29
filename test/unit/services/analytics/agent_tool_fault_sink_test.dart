// SPDX-License-Identifier: MIT
import '../../../helpers/agent_tool_label_fixture.dart';
import '../../../helpers/diagnostics_sdk_test_bridge.dart';
import '../../../support/sentry_boundary_harness.dart';
import 'dart:convert';
import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/trace/agent_tool_fault.dart';
import 'package:unboundchat/services/agent/trace/agent_fault_classifier.dart';
import 'package:unboundchat/services/agent/trace/agent_trace.dart';
import 'package:unboundchat/services/analytics/agent_tool_fault_event.dart';
import 'package:unboundchat/services/analytics/agent_tool_fault_sink.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/telemetry_buffer_store.dart';
import 'package:unboundchat/services/analytics/telemetry_token_bucket.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

final fault = AgentToolFault(
  toolLabel: registeredToolLabel('read_file'),
  faultCode: AgentFaultCode.timeout,
  stage: AgentFaultStage.timeout,
  durationMs: 100,
  modelId: '~deepseek/deepseek-flash-latest',
  providerId: 'openrouter',
  recovered: true,
  unknownEffect: true,
  origin: 'tool.execute',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late DateTime now;
  late List<Map<String, dynamic>> calls;
  late AnalyticsService analytics;
  late _Sentry sentry;
  late AnalyticsAgentToolFaultSink sink;
  var result = 'recorded';

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    now = DateTime.utc(2026, 10, 19, 12);
    calls = [];
    result = 'recorded';
    analytics = AnalyticsService(
      emitRemotely: true,
      clock: () => now,
      rpc: (name, params) async {
        expect(name, 'record_app_log_v2');
        calls.add(jsonDecode(jsonEncode(params)) as Map<String, dynamic>);
        return result;
      },
    );
    await analytics.setEnabled(true);
    await analytics.initialize();
    await analytics.flushForTesting();
    calls.clear();
    sentry = _Sentry(analytics, SentryBoundaryHarness());
    await sentry.start();
    addTearDown(Sentry.close);
    sink = AnalyticsAgentToolFaultSink(
      analytics: analytics,
      sentry: sentry,
      clock: () => now,
    );
    addTearDown(() async {
      sink.dispose();
      await analytics.setEnabled(false);
      sentry.dispose();
    });
  });

  test(
    'producer diagnostics survive capture and transport without content',
    () async {
      for (final reason in ['memory_match_ambiguous', 'PRIVATE_CONTENT']) {
        final capture = AgentToolCapture(
          trace: const NoopAgentRunTrace(),
          callId: 'private-call',
          name: 'memory',
          toolLabel: registeredToolLabel('memory'),
          arguments: {'content': 'PRIVATE_CONTENT'},
          sink: () => sink,
        );
        capture.kernelReported(
          AgentFaultClassifier.result({
            'error': 'PRIVATE_CONTENT',
            'error_code': 'arguments_invalid',
            'failure_reason': reason,
            'retry_exhausted': true,
            'current_entries': ['PRIVATE_CONTENT'],
          })!,
          durationMs: 10,
        );
      }
      await sink.flush();
      final rows = analytics.pendingLogsForTesting;
      expect(
        rows.first['fields'],
        containsPair('producerCode', 'arguments_invalid'),
      );
      expect(
        rows.first['fields'],
        containsPair('failureReason', 'memory_match_ambiguous'),
      );
      expect(rows.first['fields'], containsPair('retryExhausted', 'true'));
      expect(rows, hasLength(2));
      expect(rows.last['fields'], isNot(contains('failureReason')));
      expect(jsonEncode(rows), isNot(contains('PRIVATE_CONTENT')));
      for (final row in rows) {
        expect((row['fields'] as Map).keys, isNot(contains('content')));
      }
      sink.report(
        AgentToolFault(
          toolLabel: registeredToolLabel('memory'),
          faultCode: 'arguments_invalid',
          stage: AgentFaultStage.execute,
          durationMs: 1,
          producerCode: 'PRIVATE_CONTENT',
          failureReason: 'PRIVATE_CONTENT',
        ),
      );
      await sink.flush();
      expect(
        jsonEncode(analytics.pendingLogsForTesting),
        isNot(contains('PRIVATE_CONTENT')),
      );
      now = now.add(const Duration(minutes: 11));
      await analytics.flushForTesting();
      expect(calls, isNotEmpty);
      expect(
        calls.first['p_fields'],
        containsPair('producerCode', 'arguments_invalid'),
      );
    },
  );

  test('worst reachable fault shapes fit the stored remote field cap', () async {
    for (final reason in [
      'memory_match_ambiguous',
      'memory_empty_store_refused',
    ]) {
      final capture = AgentToolCapture(
        trace: const NoopAgentRunTrace(),
        callId: 'synthetic-call',
        name: 'memory',
        toolLabel: registeredToolLabel('memory'),
        modelId: 'vendor/model:free',
        providerId: 'openrouter',
        arguments: const {},
        sink: () => sink,
      );
      capture.kernelReported(
        AgentFaultClassifier.result({
          'error': 'synthetic',
          'error_code': 'arguments_invalid',
          'failure_reason': reason,
          'retry_exhausted': true,
        })!,
        durationMs: 10,
      );
    }
    // The model forwarding path carries toolCount. Reserve its producer
    // diagnostic too, even though today's forwarding writer omits it.
    sink.report(
      const AgentToolFault(
        toolLabel: AgentToolLabel.model,
        faultCode: 'model_provider_error',
        stage: AgentFaultStage.model,
        toolCount: 20,
        durationMs: 10,
        modelId: 'vendor/model:free',
        providerId: 'openrouter',
        producerCode: 'provider_api_error',
      ),
    );
    await sink.flush();
    expect(
      analytics.pendingLogsForTesting,
      hasLength(3),
      reason: 'every worst-case shape must pass client validation',
    );
    now = now.add(const Duration(minutes: 11));
    await analytics.flushForTesting();
    final rows = calls
        .where((row) => row['p_event'] == 'agent.tool_fault.failed')
        .toList();
    expect(rows, hasLength(3), reason: 'every shape must reach the RPC');
    for (final row in rows) {
      final fields = row['p_fields'] as Map;
      expect(fields, containsPair('droppedByQuota', '0'));
      expect(
        fields.length,
        lessThanOrEqualTo(16),
        reason:
            'REMOTE ROW LOST: stored fields exceed the server cap: ${fields.keys}',
      );
      expect(
        fields.length,
        fields['stage'] == 'model' ? 15 : 16,
        reason: 'field budget changed; review every reachable fault shape',
      );
    }
    expect(rows.last['p_fields'], containsPair('toolCount', '20'));
    expect(rows.last['p_fields'], isNot(contains('failureReason')));
    expect(
      rows[0]['p_fields'],
      containsPair('failureReason', 'memory_match_ambiguous'),
    );
    expect(
      rows[1]['p_fields'],
      containsPair('failureReason', 'memory_empty_store_refused'),
    );
  });

  test(
    'off drops everything and does not spend the daily Sentry sample',
    () async {
      await analytics.setEnabled(false);
      sink.report(fault);
      await sink.flush();
      expect(calls, isEmpty);
      expect(sentry.events, isEmpty);
      expect(analytics.pendingLogsForTesting, isEmpty);
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getStringList(AnalyticsAgentToolFaultSink.sentPreferenceKey),
        isNull,
      );
    },
  );

  test('vision and web reason groups retain their distinct origins', () async {
    for (final tool in ['vision_analyze', 'web_extract']) {
      for (final origin in ['dispatcher.execute', 'dispatcher.result']) {
        sink.report(
          AgentToolFault(
            toolLabel: registeredToolLabel(tool),
            faultCode: 'parse_failed',
            stage: AgentFaultStage.execute,
            durationMs: 92,
            origin: origin,
          ),
        );
      }
    }
    await sink.flush();
    expect(analytics.pendingLogsForTesting, hasLength(4));
    expect(
      jsonEncode(analytics.pendingLogsForTesting),
      isNot(contains('PRIVATE')),
    );
  });

  test(
    'fault metadata refuses content-bearing origins and providers',
    () async {
      sink.report(
        AgentToolFault(
          toolLabel: registeredToolLabel('vision_analyze'),
          faultCode: 'not_found',
          stage: AgentFaultStage.execute,
          durationMs: 92,
          origin: 'https://PRIVATE.example/path',
          providerId: 'https://PRIVATE.example/provider',
        ),
      );
      await sink.flush();
      final row = analytics.pendingLogsForTesting.single;
      expect(jsonEncode(row), isNot(contains('PRIVATE')));
      expect(row['fields'], containsPair('reason', 'not_found'));
      expect(row['fields'], containsPair('origin', 'unknown'));
      expect(row['fields'], containsPair('provider', 'invalid_token'));
    },
  );

  test('a local reporting error cannot throw into the tool', () async {
    final broken = AnalyticsAgentToolFaultSink(
      analytics: analytics,
      sentry: sentry,
      clock: () => throw StateError('PRIVATE'),
    );
    addTearDown(broken.dispose);
    expect(() => broken.report(fault), returnsNormally);
    await broken.flush();
  });

  // Preservation check for consent withdrawal.
  test('withdrawal discards queued work even after opt-in again', () async {
    sink.report(fault);
    await analytics.setEnabled(false);
    await analytics.setEnabled(true);
    calls.clear();
    await sink.flush();
    expect(analytics.pendingLogsForTesting, isEmpty);
    expect(sentry.events, isEmpty);
    expect(calls, isEmpty);
  });

  test(
    'coalesces for ten minutes with exact counts then starts a new row',
    () async {
      sink.report(fault);
      await sink.flush();
      now = now.add(const Duration(minutes: 9));
      sink.report(fault);
      await sink.flush();
      expect(calls, isEmpty);
      expect(analytics.pendingLogsForTesting, hasLength(1));
      now = now.add(const Duration(minutes: 1));
      await analytics.flushForTesting();
      final row = calls.single;
      expect(row['p_event'], 'agent.tool_fault.failed');
      expect(row['p_error_code'], 'timeout');
      expect(row['p_fields'], containsPair('reason', 'timeout'));
      expect(row['p_fields'], containsPair('provider', 'openrouter'));
      expect(row['p_fields'], containsPair('count', '2'));
      expect(row['p_fields'], containsPair('recoveredCount', '2'));
      expect(row['p_fields'], containsPair('unknownEffectCount', '2'));
      expect(row['p_fields'], containsPair('durationMs', '200'));
      expect(row['p_fields'], containsPair('model', fault.modelId));
      expect(
        row['p_fields'],
        containsPair(
          'firstAt',
          '${DateTime.utc(2026, 10, 19, 12).millisecondsSinceEpoch}',
        ),
      );
      expect(
        row['p_fields'],
        containsPair(
          'lastAt',
          '${DateTime.utc(2026, 10, 19, 12, 9).millisecondsSinceEpoch}',
        ),
      );
      sink.report(fault);
      await sink.flush();
      expect(analytics.pendingLogsForTesting, hasLength(1));
      expect(sentry.events, hasLength(1));
      await _expectDirectFaultRejected(AgentToolFaultEvent.fromFault(fault));
    },
  );

  // Preservation checks for real Play capture and raw SDK rejection.
  test(
    'Sentry safe branch keeps only the template, tags and fingerprint',
    () async {
      sink.report(fault);
      await sink.flush();
      final item = await sentry.boundary.transport.singleEvent();
      final event = SentryEvent.fromJson(item);
      expect(event.message!.formatted, 'agent tool fault: read_file timeout');
      expect(event.message!.template, isNull);
      expect(event.level, SentryLevel.warning);
      expect(event.fingerprint, ['agent-tool-fault', 'read_file', 'timeout']);
      expect(event.tags, {
        'tool': 'read_file',
        'fault_code': 'timeout',
        'stage': 'timeout',
        'recovered': 'true',
        'unknown_effect': 'true',
        'origin': 'tool.execute',
      });
      expect(fault.modelId, '~deepseek/deepseek-flash-latest');
      expect(fault.providerId, 'openrouter');
      expect(jsonEncode(item), isNot(contains('PRIVATE')));
      await _expectDirectFaultRejected(AgentToolFaultEvent.fromFault(fault));
      expect(event.throwable, isNull);
      expect(event.request, isNull);
      expect(event.user, isNull);
      expect(event.breadcrumbs, isNull);
    },
  );

  test('Play rebuilds all parts of an untrusted tool label', () async {
    const name = 'send_email_to_ivan_about_divorce';
    final report = DiagnosticReport(
      message: 'agent tool fault: $name timeout',
      tags: {'tool': name, 'fault_code': 'timeout'},
      fingerprint: ['agent-tool-fault', name, 'timeout'],
    );
    await sentry.captureReport(report);

    final item = await sentry.boundary.transport.singleEvent();
    final event = SentryEvent.fromJson(item);
    expect(event.message!.formatted, 'agent tool fault: unknown_tool timeout');
    expect(event.tags, containsPair('tool', 'unknown_tool'));
    expect(event.fingerprint, ['agent-tool-fault', 'unknown_tool', 'timeout']);
    expect(jsonEncode(item), isNot(contains(name)));
    await _expectDirectFaultRejected(report);
  });

  test('unknown argument keys have a fixed origin', () {
    final fault = AgentFaultClassifier.arguments([
      r'$: unknown field: private_key',
    ]);
    expect(fault.origin, 'kernel.arguments.unknown_field');
  });

  test('SDK scrubs generic tool tags and breadcrumbs at send time', () async {
    final options = SentryFlutterOptions();
    sentry.configurePrivacyOptionsForTesting(options);
    final clean = await options.beforeSend!(
      SentryEvent(
        message: SentryMessage('synthetic_failure'),
        tags: {'tool': 'private_tool'},
        breadcrumbs: [
          Breadcrumb(
            message: 'agent.tool_fault.failed',
            data: {
              'tool': 'private_tool',
              'origin': 'kernel.arguments.private_key',
            },
          ),
        ],
      ),
      Hint(),
    );
    expect(clean!.tags, isNot(containsPair('tool', 'private_tool')));
    expect(clean.breadcrumbs!.single.data, {
      'tool': 'unknown_tool',
      'origin': 'kernel.arguments',
    });
  });

  test('beforeBreadcrumb drops undeclared tool fields', () {
    _silenceDebugPrint();
    final options = SentryFlutterOptions();
    sentry.configurePrivacyOptionsForTesting(options);
    final result = options.beforeBreadcrumb!(_toolBreadcrumb(), Hint());
    _expectToolBreadcrumbFields(result!);
  });

  test('beforeSend drops undeclared embedded tool fields', () async {
    _silenceDebugPrint();
    final options = SentryFlutterOptions();
    sentry.configurePrivacyOptionsForTesting(options);
    final result = await options.beforeSend!(
      SentryEvent(
        message: SentryMessage('synthetic_failure'),
        breadcrumbs: [_toolBreadcrumb()],
      ),
      Hint(),
    );
    _expectToolBreadcrumbFields(result!.breadcrumbs!.single);
  });

  test('beforeSend drops undeclared raw SDK tags', () async {
    _silenceDebugPrint();
    final options = SentryFlutterOptions();
    sentry.configurePrivacyOptionsForTesting(options);
    const declared = {'tool': 'read_file', 'session_id': 'm1a1b2c3'};
    final result = await options.beforeSend!(
      SentryEvent(
        message: SentryMessage('synthetic_failure'),
        tags: {...declared, 'tool_name': 'additional_tool'},
      ),
      Hint(),
    );
    final tags = result!.tags!;
    expect(tags.containsKey('tool_name'), isFalse);
    for (final entry in declared.entries) {
      expect(tags[entry.key] == entry.value, isTrue, reason: entry.key);
    }
  });

  test('Play ingress drops undeclared tool breadcrumb fields', () async {
    _silenceDebugPrint();
    final boundary = sentry.boundary;
    final crumb = _toolBreadcrumb();
    const declaredFaultCode = AgentFaultCode.timeout;
    await boundary.adapter.recordBreadcrumb(
      DiagnosticBreadcrumb(
        message: crumb.message!,
        category: 'app',
        type: 'default',
        timestamp: crumb.timestamp,
        data: {...crumb.data!, 'faultCode': declaredFaultCode},
      ),
    );

    final incoming = boundary.ingress.single;
    expect(incoming.data!['faultCode'] == declaredFaultCode, isTrue);
    _expectToolBreadcrumbFields(incoming);
  });

  test('beforeBreadcrumb drops undeclared capability execution fields', () {
    _silenceDebugPrint();
    final options = SentryFlutterOptions();
    sentry.configurePrivacyOptionsForTesting(options);
    final crumb = options.beforeBreadcrumb!(_capabilityBreadcrumb(), Hint());
    _expectCapabilityHookFields(crumb!);
  });

  test('beforeSend drops undeclared attached capability fields', () async {
    _silenceDebugPrint();
    final options = SentryFlutterOptions();
    sentry.configurePrivacyOptionsForTesting(options);
    final event = await options.beforeSend!(
      SentryEvent(
        message: SentryMessage('synthetic_failure'),
        breadcrumbs: [_capabilityBreadcrumb()],
      ),
      Hint(),
    );
    _expectCapabilityHookFields(event!.breadcrumbs!.single);
  });

  test('Play ingress drops undeclared capability execution fields', () async {
    _silenceDebugPrint();
    final boundary = sentry.boundary;
    final crumb = _capabilityBreadcrumb();
    await boundary.adapter.recordBreadcrumb(
      DiagnosticBreadcrumb(
        message: crumb.message!,
        category: 'app',
        type: 'default',
        timestamp: crumb.timestamp,
        data: crumb.data,
      ),
    );

    final incoming = boundary.ingress.single.data!;
    expect(incoming.containsKey('tool_name'), isFalse);
    expect(incoming.containsKey('arbitrary'), isFalse);
    expect(
      incoming.keys,
      unorderedEquals([..._legacyCapabilityFields.keys, 'elapsedMs']),
    );
    for (final entry in _legacyCapabilityFields.entries) {
      expect(incoming[entry.key] == entry.value, isTrue, reason: entry.key);
    }
    expect(incoming['elapsedMs'] == 2, isTrue, reason: 'elapsedMs');
  });

  test('Play projects SSH timeout fields before tool filtering', () async {
    _silenceDebugPrint();
    final boundary = sentry.boundary;
    const declared = {
      'name': 'agent_ssh_exec',
      'entityKind': 'ssh_control_service',
      'boundedEvent': 'agent_ssh_execution_timed_out',
      'reason': 'deadline_exceeded',
      'errorCode': 'operation_timed_out',
      'errorRuntimeType': 'TimeoutException',
      'elapsedMs': 2,
      'timedOut': true,
      'serverCode': '42P01',
      'accepted': false,
    };
    await boundary.adapter.recordBreadcrumb(
      DiagnosticBreadcrumb(
        message: 'agent.ssh_execution.timed_out',
        category: 'tools',
        type: 'default',
        timestamp: DateTime.utc(2026),
        data: declared,
      ),
    );

    final data = await _storedBreadcrumbData();
    expect(data.keys, unorderedEquals(declared.keys));
    for (final entry in declared.entries) {
      expect(data[entry.key] == entry.value, isTrue, reason: entry.key);
    }
  });

  test('stored capability start excludes indexed argument keys', () async {
    _silenceDebugPrint();
    final boundary = sentry.boundary;
    await boundary.adapter.recordBreadcrumb(
      DiagnosticBreadcrumb(
        message: 'agent.capability_execution.started',
        category: 'app',
        type: 'default',
        timestamp: DateTime.utc(2026),
        data: const {'name': 'read_file', 'argKey0': 'other'},
      ),
    );

    final data = await _storedBreadcrumbData();
    expect(data.keys.any((key) => key.startsWith('argKey')), isFalse);
    expect(data['name'] == 'read_file', isTrue, reason: 'name');
  });

  test('Play breadcrumb ingress drops indexed argument keys', () async {
    _silenceDebugPrint();
    final boundary = sentry.boundary;
    for (final fields in const [
      {'name': 'read_file', 'argKey0': 'other'},
      {'phase': 'schedule_script', 'argKey0': 'other'},
    ]) {
      await boundary.adapter.recordBreadcrumb(
        DiagnosticBreadcrumb(
          message: 'agent.capability_execution.started',
          category: 'app',
          type: 'default',
          timestamp: DateTime.utc(2026),
          data: fields,
        ),
      );
    }

    expect(boundary.ingress, hasLength(2));
    final [unprojected, projected] = [
      for (final crumb in boundary.ingress) crumb.data ?? const {},
    ];
    expect(unprojected.keys.where(_isArgKey), isEmpty, reason: 'unprojected');
    expect(unprojected['name'] == 'read_file', isTrue, reason: 'name');
    expect(projected.keys.where(_isArgKey), isEmpty, reason: 'projected');
    expect(projected['phase'] == 'schedule_script', isTrue, reason: 'phase');
  });

  test('Play scope ingress drops indexed argument tags', () async {
    _silenceDebugPrint();
    const declared = {'plan': 'pro', 'tool_name': 'additional_tool'};
    await sentry.boundary.adapter.updateContext(
      DiagnosticContext(tags: {...declared, 'argKey0': 'other'}),
    );

    late Map<String, String> tags;
    await Sentry.configureScope((scope) {
      tags = Map.of(scope.tags);
    });
    expect(tags.keys.where(_isArgKey), isEmpty);
    for (final entry in declared.entries) {
      expect(tags[entry.key] == entry.value, isTrue, reason: entry.key);
    }
  });

  test(
    'Play report and exception ingress drop indexed argument tags',
    () async {
      _silenceDebugPrint();
      final processor = _IngressTagProcessor();
      await Sentry.configureScope(
        (scope) => scope.addEventProcessor(processor),
      );
      await sentry.boundary.adapter.captureReport(
        DiagnosticReport(
          message: 'synthetic_failure',
          tags: const {'tool_name': 'additional_tool', 'argKey0': 'other'},
        ),
      );
      await sentry.boundary.adapter.captureException(
        throwable: StateError('synthetic_failure'),
        context: DiagnosticContext(
          tags: const {'tool_name': 'additional_tool', 'argKey1': 'other'},
        ),
      );

      expect(processor.received, hasLength(2));
      final [report, exception] = processor.received;
      expect(
        [report.keys.where(_isArgKey), exception.keys.where(_isArgKey)],
        [isEmpty, isEmpty],
        reason: 'report, exception',
      );
      expect(report['tool_name'] == 'additional_tool', isTrue);
      expect(exception['tool_name'] == 'additional_tool', isTrue);
    },
  );

  test('Play scope writes raw tags and the event hook filters them', () async {
    _silenceDebugPrint();
    const declared = {'plan': 'pro', 'session_id': 'm1a1b2c3'};
    final boundary = sentry.boundary;
    await boundary.adapter.updateContext(
      DiagnosticContext(tags: {...declared, 'tool_name': 'additional_tool'}),
    );

    late Map<String, String> tags;
    await Sentry.configureScope((scope) {
      tags = Map.of(scope.tags);
    });

    expect(tags.containsKey('tool_name'), isTrue);
    for (final entry in declared.entries) {
      expect(tags[entry.key] == entry.value, isTrue, reason: entry.key);
    }
    final event = await boundary.options.beforeSend!(
      SentryEvent(message: SentryMessage('synthetic_failure'), tags: tags),
      Hint(),
    );
    expect(event!.tags!.containsKey('tool_name'), isFalse);
  });

  test('Play report submits raw tags to the event hook', () async {
    _silenceDebugPrint();
    const declared = {'plan': 'pro', 'session_id': 'm1a1b2c3'};
    final processor = _IngressTagProcessor();
    await Sentry.configureScope((scope) => scope.addEventProcessor(processor));
    await sentry.boundary.adapter.captureReport(
      DiagnosticReport(
        message: 'synthetic_failure',
        tags: {...declared, 'tool_name': 'additional_tool'},
      ),
    );

    final tags = processor.received.single;
    expect(tags.containsKey('tool_name'), isTrue);
    for (final entry in declared.entries) {
      expect(tags[entry.key] == entry.value, isTrue, reason: entry.key);
    }
    final wire = await sentry.boundary.transport.singleEvent();
    expect((wire['tags'] as Map).containsKey('tool_name'), isFalse);
  });

  test('Play exception submits raw tags to the event hook', () async {
    _silenceDebugPrint();
    const declared = {'error_context': 'zone_error', 'session_id': 'm1a1b2c3'};
    final processor = _IngressTagProcessor();
    await Sentry.configureScope((scope) => scope.addEventProcessor(processor));
    await sentry.boundary.adapter.captureException(
      throwable: StateError('synthetic_failure'),
      context: DiagnosticContext(
        tags: {...declared, 'tool_name': 'additional_tool'},
      ),
    );

    final tags = processor.received.single;
    expect(tags.containsKey('tool_name'), isTrue);
    for (final entry in declared.entries) {
      expect(tags[entry.key] == entry.value, isTrue, reason: entry.key);
    }
    final wire = await sentry.boundary.transport.singleEvent();
    expect((wire['tags'] as Map).containsKey('tool_name'), isFalse);
  });

  for (final row in const [
    (
      event: 'started',
      crossKey: 'status',
      fields: <String, Object?>{
        'name': 'read_file',
        'blockingCategory': 'read',
        'decision': 'allowed',
        'operationId': 1,
        'jobId': 1,
        'elapsedMs': 1,
        'outputLimitBytes': 1,
        'retentionDays': 1,
        'count': 1,
        'phase': 'prepare',
      },
      hookKeys: {'name', 'decision', 'count', 'phase'},
    ),
    (
      event: 'ok',
      crossKey: 'decision',
      fields: <String, Object?>{
        'name': 'read_file',
        'durationMs': 1,
        'operationId': 1,
        'elapsedMs': 1,
        'accepted': true,
        'expectedRevision': 1,
        'revision': 1,
        'jobId': 1,
        'outputLimitBytes': 1,
        'retentionDays': 1,
        'exitCode': 1,
        'sessionId': 1,
        'outputBytes': 1,
        'truncated': false,
        'count': 1,
        'phase': 'result',
        'status': 'completed',
        'stdoutChars': 1,
      },
      hookKeys: {
        'name',
        'accepted',
        'revision',
        'truncated',
        'count',
        'phase',
        'status',
      },
    ),
    (
      event: 'blocked',
      crossKey: 'decision',
      fields: <String, Object?>{
        'name': 'read_file',
        'reason': 'grant_unavailable',
        'errorCode': 'operation_timed_out',
        'errorRuntimeType': 'StateError',
        'phase': 'permission',
        'origin': 'kernel_result',
        'durationMs': 1,
        'attempt': 1,
        'failureType': 'StateError',
        'jobId': 1,
        'status': 'blocked',
        'stdoutChars': 1,
      },
      hookKeys: {'name', 'reason', 'phase', 'origin', 'attempt', 'status'},
    ),
  ]) {
    test('capability row ${row.event} rejects a different row key', () async {
      _silenceDebugPrint();
      final message = 'agent.capability_execution.${row.event}';
      final raw = {...row.fields, row.crossKey: 'allowed'};
      final logger = AppLogger.instance;
      Map<String, Object?>? forwarded;
      logger.installBreadcrumbSink((event, {category, type, data}) {
        if (event == message) forwarded = data;
      });
      addTearDown(logger.clearBreadcrumbSink);
      logger.addBreadcrumb(message, category: 'app', data: raw);

      final dataAtSink = forwarded!;
      for (final field in row.fields.entries) {
        expect(dataAtSink[field.key] == field.value, isTrue, reason: field.key);
      }
      expect(
        dataAtSink.containsKey(row.crossKey),
        isFalse,
        reason: 'logger sink',
      );
      expect(dataAtSink.keys, unorderedEquals(row.fields.keys));

      final options = sentry.boundary.options;
      Breadcrumb input() =>
          Breadcrumb(message: message, category: 'app', data: raw);
      final crumb = options.beforeBreadcrumb!(input(), Hint());
      final event = await options.beforeSend!(
        SentryEvent(
          message: SentryMessage('synthetic_failure'),
          breadcrumbs: [input()],
        ),
        Hint(),
      );
      for (final output in [crumb, event!.breadcrumbs!.single]) {
        final data = output!.data!;
        expect(data.containsKey(row.crossKey), isFalse, reason: 'SDK hook');
        expect(data.keys, unorderedEquals(row.hookKeys));
        for (final key in row.hookKeys) {
          expect(data[key] == row.fields[key], isTrue, reason: key);
        }
      }
    });
  }

  test('SSH carried stage and name survive the sink and both hooks', () async {
    _silenceDebugPrint();
    final logger = AppLogger.instance;
    final crumbs = <Breadcrumb>[];
    logger.installBreadcrumbSink((message, {category, type, data}) {
      if (message.startsWith('agent.capability_execution.')) {
        crumbs.add(
          Breadcrumb(message: message, category: category, data: data),
        );
      }
    });
    addTearDown(logger.clearBreadcrumbSink);
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final workspace = AgentWorkspaceRepository(db);
    final now = DateTime.utc(2026);
    final run = AgentRun(
      id: 1,
      conversationId: 2,
      title: 'synthetic title',
      query: 'synthetic query',
      runType: 'chat',
      status: AgentRunStatus.running,
      createdAt: now,
      updatedAt: now,
      localRevision: 0,
      pendingSync: false,
      isDeleted: false,
    );
    for (final entry in const {
      'failed': AppErrorCode.agentSshActionFailed,
      'timed_out': AppErrorCode.operationTimedOut,
      'cancelled': AppErrorCode.agentRunCancelled,
    }.entries) {
      final capability = AgentSshCapability(
        SshCapabilityAction.exec,
        () => throw _CarriedSshFailure(entry.value),
        () => throw StateError('transport must not be reached'),
        workspace,
      );
      final result = await capability.execute(
        AgentCapabilityCall(
          run: run,
          name: capability.definition.name,
          arguments: const {
            'target_id': 'test-target',
            'command': 'test-command',
          },
          executionScope: null,
        ),
      );
      expect(result.hasError, isTrue);
      expect(crumbs.length, 1);
      final crumb = crumbs.removeLast();
      expect(
        crumb.message == 'agent.capability_execution.${entry.key}',
        isTrue,
        reason: 'terminal event',
      );
      _expectCarriedSshFields(crumb, 'logger sink');

      final options = sentry.boundary.options;
      final stored = options.beforeBreadcrumb!(crumb, Hint());
      _expectCarriedSshFields(stored!, 'beforeBreadcrumb');
      final event = await options.beforeSend!(
        SentryEvent(
          message: SentryMessage('synthetic_failure'),
          breadcrumbs: [crumb],
        ),
        Hint(),
      );
      _expectCarriedSshFields(event!.breadcrumbs!.single, 'beforeSend');
    }
  });

  test('Play replaces an invalid session_id before the event hook', () async {
    _silenceDebugPrint();
    const deviceId = '00000000-0000-4000-8000-000000000001';
    const valid = 'synthetic-session';
    const invalid = 'synthetic session';
    final boundary = sentry.boundary;
    await boundary.adapter.updateContext(
      DiagnosticContext(deviceId: deviceId, tags: const {'session_id': valid}),
    );

    Future<SentryEvent> scopeEvent() async {
      late SentryEvent event;
      await Sentry.configureScope((scope) {
        event = SentryEvent(
          message: SentryMessage('synthetic_failure'),
          tags: Map.of(scope.tags),
          user: scope.user,
        );
      });
      return event;
    }

    final before = await scopeEvent();
    expect(
      before.tags?['session_id'] == valid,
      isTrue,
      reason: 'initial scope',
    );
    final cleanBefore = await boundary.options.beforeSend!(before, Hint());
    expect(
      cleanBefore?.tags?['session_id'] == valid,
      isTrue,
      reason: 'initial event',
    );
    expect(
      cleanBefore?.user?.id == deviceId,
      isTrue,
      reason: 'initial user.id',
    );

    await boundary.adapter.updateContext(
      DiagnosticContext(tags: const {'session_id': invalid}),
    );
    final after = await scopeEvent();
    expect(
      after.tags?['session_id'] == invalid,
      isTrue,
      reason: 'scope replace',
    );
    expect(after.user?.id == deviceId, isTrue, reason: 'scope user.id');
    final cleanAfter = await boundary.options.beforeSend!(after, Hint());
    expect(cleanAfter!.tags!.containsKey('session_id'), isFalse);
    expect(cleanAfter.user?.id == deviceId, isTrue, reason: 'event user.id');
  });

  test('Play closes fault-code and origin tags on a raw fault', () async {
    final report = DiagnosticReport(
      message: 'agent tool fault: read_file private_fault',
      tags: {
        'tool': 'read_file',
        'fault_code': 'private_fault',
        'origin': 'kernel.arguments.private_key',
      },
      fingerprint: ['agent-tool-fault', 'read_file', 'private_fault'],
    );
    await sentry.captureReport(report);
    final clean = SentryEvent.fromJson(
      await sentry.boundary.transport.singleEvent(),
    );
    expect(
      clean.tags,
      allOf(
        containsPair('fault_code', 'unknown'),
        containsPair('origin', 'kernel.arguments'),
      ),
    );
    expect(clean.fingerprint, ['agent-tool-fault', 'read_file', 'unknown']);
    await _expectDirectFaultRejected(report);
  });

  test('sampling maps a legacy tool key before deduplicating', () async {
    const name = 'memory';
    final prefs = await SharedPreferences.getInstance();
    final prefix = '2026-10-19|${analytics.appVersion}|';
    await prefs.setStringList(AnalyticsAgentToolFaultSink.sentPreferenceKey, [
      '$prefix$name|timeout',
    ]);
    final capture = AgentToolCapture(
      trace: const NoopAgentRunTrace(),
      callId: 'call',
      name: name,
      arguments: const {},
      sink: () => sink,
    );
    capture.kernelReported(
      const AgentFault(
        AgentFaultCode.timeout,
        AgentFaultStage.timeout,
        'test.kernel',
        'timeout',
      ),
      durationMs: 1,
    );
    await sink.flush();
    expect(prefs.getStringList(AnalyticsAgentToolFaultSink.sentPreferenceKey), [
      '2|${prefix}unknown_tool|timeout',
    ]);
    expect(sentry.events, isEmpty);
    expect(
      analytics.pendingLogsForTesting.single['fields'],
      containsPair('tool', 'unknown_tool'),
    );
  });

  test('daily Sentry sample survives restart, resets next UTC day', () async {
    sink.report(fault);
    await sink.flush();
    sink.dispose();
    sink = AnalyticsAgentToolFaultSink(
      analytics: analytics,
      sentry: sentry,
      clock: () => now,
    );
    sink.report(fault);
    await sink.flush();
    expect(sentry.events, hasLength(1));
    now = now.add(const Duration(days: 1));
    sink.report(fault);
    await sink.flush();
    expect(sentry.events, hasLength(2));
    await _expectDirectFaultRejected(AgentToolFaultEvent.fromFault(fault));
  });

  test(
    'a stalled Sentry capture cannot hold the counted fault queue',
    () async {
      final gate = Completer<void>();
      sentry.gate = gate.future;
      sink.report(fault);
      for (var i = 0; i < 50 && !sentry.captureStarted; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      sink.report(fault);
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      final count = analytics.pendingLogsForTesting.single['fields']['count'];
      gate.complete();
      await sink.flush();
      expect(sentry.captureStarted, isTrue);
      expect(count, '2');
    },
  );

  test('a late fault cannot mutate a row already being sent', () async {
    final reply = Completer<String>();
    final sent = <Map<String, dynamic>>[];
    final local = AnalyticsService(
      emitRemotely: true,
      clock: () => now,
      rpc: (_, params) async {
        sent.add(jsonDecode(jsonEncode(params)) as Map<String, dynamic>);
        return reply.future;
      },
    );
    await local.initialize();
    await local.recordAgentToolFault(fault);
    now = now.add(const Duration(minutes: 10));
    final drain = local.flushForTesting();
    for (var i = 0; i < 50 && sent.isEmpty; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    await local.recordAgentToolFault(
      fault,
      occurredAt: now.subtract(const Duration(minutes: 5)),
    );
    reply.complete('recorded');
    await drain;
    expect(sent.single['p_fields'], containsPair('count', '1'));
    final pending = local.pendingLogsForTesting;
    await local.setEnabled(false);
    expect(pending, hasLength(1));
    expect(pending.single['fields'], containsPair('count', '1'));
  });

  test(
    'preservation check: six enqueued fault groups keep their row IDs',
    () async {
      const providerA = 'foreign_provider_a';
      const providerB = 'foreign_provider_b';
      Future<void> enqueue({
        String provider = providerA,
        String model = 'catalog/model',
        AgentFaultStage stage = AgentFaultStage.timeout,
        String code = AgentFaultCode.timeout,
      }) => analytics.recordAgentToolFault(
        AgentToolFault(
          toolLabel: fault.toolLabel,
          faultCode: code,
          stage: stage,
          durationMs: 1,
          providerId: provider,
          modelId: model,
        ),
      );

      await enqueue();
      await enqueue();
      await enqueue(provider: providerB);
      await enqueue(provider: 'unknown');
      await enqueue(model: 'catalog/other');
      await enqueue(stage: AgentFaultStage.execute);
      await enqueue(code: AgentFaultCode.notFound);
      final queued = analytics.pendingLogsForTesting;
      expect(queued.length, 6);
      expect(calls, isEmpty);

      await analytics.persistBufferForTesting();
      final store = SharedPreferencesTelemetryBufferStore(
        await SharedPreferences.getInstance(),
      );
      final saved = jsonDecode((await store.read())!) as Map<String, dynamic>;
      expect(jsonEncode(saved['rows']) == jsonEncode(queued), isTrue);

      now = now.add(const Duration(minutes: 11));
      await analytics.flushForTesting();
      expect(calls.length, 6);
      expect(
        listEquals(
          calls.map((row) => row['p_client_row_id']).toList(),
          queued.map((row) => row['client_row_id']).toList(),
        ),
        isTrue,
      );
      expect(calls.map((row) => (row['p_fields'] as Map)['count']), [
        '2',
        '1',
        '1',
        '1',
        '1',
        '1',
      ]);
    },
  );

  // Preservation check for grouping across fault dimensions.
  test('stage, model and code remain separate fault groups', () async {
    sink.report(fault);
    sink.report(
      AgentToolFault(
        toolLabel: registeredToolLabel('read_file'),
        faultCode: AgentFaultCode.timeout,
        stage: AgentFaultStage.execute,
        durationMs: 5,
        modelId: '~deepseek/deepseek-flash-latest',
      ),
    );
    sink.report(
      AgentToolFault(
        toolLabel: registeredToolLabel('read_file'),
        faultCode: AgentFaultCode.timeout,
        stage: AgentFaultStage.timeout,
        durationMs: 5,
        modelId: 'other/model',
      ),
    );
    sink.report(
      AgentToolFault(
        toolLabel: registeredToolLabel('read_file'),
        faultCode: AgentFaultCode.notFound,
        stage: AgentFaultStage.timeout,
        durationMs: 5,
        modelId: '~deepseek/deepseek-flash-latest',
      ),
    );
    await sink.flush();
    expect(analytics.pendingLogsForTesting, hasLength(4));
    expect(sentry.events, hasLength(2));
    await _expectDirectFaultRejected(AgentToolFaultEvent.fromFault(fault));
  });

  test(
    'the saved ten-minute group coalesces after a service restart',
    () async {
      sink.report(fault);
      await sink.flush();
      await analytics.persistBufferForTesting();
      final restarted = AnalyticsService(
        emitRemotely: true,
        clock: () => now,
        rpc: (_, params) async {
          calls.add(params);
          return 'recorded';
        },
      );
      await restarted.initialize();
      now = now.add(const Duration(minutes: 5));
      await restarted.recordAgentToolFault(fault);
      final rows = restarted.pendingLogsForTesting;
      expect(rows, hasLength(1));
      expect(rows.single['fields']['count'], '2');
      await restarted.setEnabled(false);
    },
  );

  test(
    'server quota drops count faults, carry into next accepted row',
    () async {
      result = 'quota_exceeded';
      sink.report(fault);
      sink.report(fault);
      await sink.flush();
      now = now.add(const Duration(minutes: 10));
      await analytics.flushForTesting();
      expect(analytics.pendingLogsForTesting, isEmpty);
      result = 'recorded';
      sink.report(fault);
      await sink.flush();
      now = now.add(const Duration(minutes: 10));
      await analytics.flushForTesting();
      expect(calls.last['p_fields'], containsPair('droppedByQuota', '2'));
      sink.report(fault);
      await sink.flush();
      now = now.add(const Duration(minutes: 10));
      await analytics.flushForTesting();
      expect(calls.last['p_fields'], containsPair('droppedByQuota', '0'));
    },
  );

  test('device quota keeps saved faults until refill after restart', () async {
    final prefs = await SharedPreferences.getInstance();
    final store = SharedPreferencesTelemetryBufferStore(prefs);
    final local = AnalyticsService(
      emitRemotely: true,
      clock: () => now,
      bufferStore: store,
      tokenBucket: TelemetryTokenBucket(
        preferences: prefs,
        clock: () => now,
        capacity: 0,
      ),
      rpc: (_, params) async {
        calls.add(params);
        return 'recorded';
      },
    );
    await local.initialize();
    await local.recordAgentToolFault(fault);
    now = now.add(const Duration(minutes: 10));
    await local.flushForTesting();
    await local.persistBufferForTesting();
    expect(calls, isEmpty);
    final restarted = AnalyticsService(
      emitRemotely: true,
      clock: () => now,
      bufferStore: store,
      tokenBucket: TelemetryTokenBucket(preferences: prefs, clock: () => now),
      rpc: (_, params) async {
        calls.add(params);
        return 'recorded';
      },
    );
    // A refill admits both the saved fault and the new group.
    now = now.add(const Duration(hours: 1));
    await restarted.initialize();
    await restarted.recordAgentToolFault(fault);
    now = now.add(const Duration(minutes: 10));
    await restarted.flushForTesting();
    expect(calls, hasLength(2));
    for (final call in calls) {
      expect(call['p_fields'], containsPair('droppedByQuota', '0'));
    }
    expect(restarted.pendingLogsForTesting, isEmpty);
    local.dispose();
    restarted.dispose();
  });
}

const _toolBreadcrumbFields = {
  'tool': 'read_file',
  'origin': 'kernel.arguments',
  'reason': AgentFaultCode.timeout,
};

Future<Map<String, Object?>> _storedBreadcrumbData() async {
  List<Breadcrumb>? stored;
  await Sentry.configureScope((scope) => stored = scope.breadcrumbs);
  expect(stored?.length, 1);
  return stored!.single.data ?? const {};
}

const _legacyCapabilityFields = {
  'name': 'read_file',
  'decision': 'allowed',
  'phase': 'prepare',
  'count': 1,
};

Breadcrumb _capabilityBreadcrumb() => Breadcrumb(
  message: 'agent.capability_execution.started',
  category: 'app',
  data: {
    ..._legacyCapabilityFields,
    'elapsedMs': 2,
    'tool_name': 'additional_tool',
    'arbitrary': true,
  },
);

void _expectCapabilityHookFields(Breadcrumb crumb) {
  final data = crumb.data!;
  expect(data.containsKey('tool_name'), isFalse);
  expect(data.containsKey('arbitrary'), isFalse);
  expect(data.keys, unorderedEquals(_legacyCapabilityFields.keys));
  for (final entry in _legacyCapabilityFields.entries) {
    expect(data[entry.key] == entry.value, isTrue, reason: entry.key);
  }
}

Breadcrumb _toolBreadcrumb() => Breadcrumb(
  message: 'agent.tool_fault.failed',
  data: {
    ..._toolBreadcrumbFields,
    'arbitrary': true,
    'tool_name': 'additional_tool',
  },
);

void _expectToolBreadcrumbFields(Breadcrumb result) {
  final data = result.data!;
  expect(data.containsKey('arbitrary'), isFalse);
  expect(data.containsKey('tool_name'), isFalse);
  for (final entry in _toolBreadcrumbFields.entries) {
    expect(data[entry.key] == entry.value, isTrue, reason: entry.key);
  }
}

final class _IngressTagProcessor extends EventProcessor {
  final received = <Map<String, String>>[];

  @override
  SentryEvent apply(SentryEvent event, Hint hint) {
    received.add(Map.of(event.tags!));
    return event;
  }
}

Future<void> _expectDirectFaultRejected(DiagnosticReport report) async {
  expect(
    await Sentry.captureEvent(
      SentryEvent(
        message: SentryMessage(report.message),
        tags: Map.of(report.tags),
        fingerprint: report.fingerprint,
      ),
    ),
    const SentryId.empty(),
  );
}

class _Sentry extends SdkTestSentryService {
  _Sentry(AnalyticsService analytics, this.boundary)
    : super(analytics: analytics);

  final SentryBoundaryHarness boundary;
  List<SentryEnvelope> get events => boundary.transport.envelopes;
  Future<void>? gate;
  bool captureStarted = false;

  Future<void> start() =>
      boundary.startSdk(privacyPolicy, processor: _ContentProcessor());

  @override
  bool get isActive => isEnabled;

  @override
  Future<String?> captureReport(DiagnosticReport report) async {
    captureStarted = true;
    if (gate != null) await gate;
    return boundary.adapter.captureReport(report);
  }
}

final class _ContentProcessor extends EventProcessor {
  @override
  SentryEvent apply(SentryEvent event, Hint hint) {
    event.request = SentryRequest(url: 'https://PRIVATE.test');
    event.user = SentryUser(email: 'PRIVATE@test.invalid');
    event.breadcrumbs = [Breadcrumb(message: 'PRIVATE')];
    event.tags!['private'] = 'PRIVATE';
    final dynamic mutable = event;
    mutable.extra = {'body': 'PRIVATE'};
    return event;
  }
}

const _carriedSshName = 'read_file';
const _carriedSshStage = 'dispatch';

final class _CarriedSshFailure with LoggableError implements Exception {
  const _CarriedSshFailure(this.errorCode);

  @override
  final String errorCode;

  @override
  Map<String, LogValue> get fields => {
    'name': LogValue.token(_carriedSshName),
    'stage': LogValue.token(_carriedSshStage),
  };
}

void _expectCarriedSshFields(Breadcrumb crumb, String boundary) {
  expect(
    crumb.data?['name'] == _carriedSshName,
    isTrue,
    reason: '$boundary name',
  );
  expect(
    crumb.data?['stage'] == _carriedSshStage,
    isTrue,
    reason: '$boundary stage',
  );
}

bool _isArgKey(String key) => key.startsWith('argKey');

void _silenceDebugPrint() {
  final previous = debugPrint;
  debugPrint = (String? message, {int? wrapWidth}) {};
  addTearDown(() => debugPrint = previous);
}
