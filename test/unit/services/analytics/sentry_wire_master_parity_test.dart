// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sentry_flutter/sentry_flutter.dart' as sentry;
import 'package:sentry_flutter/src/integrations/flutter_error_integration.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unbound_platform/src/diagnostics.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/services/agent/trace/agent_tool_fault.dart';
import 'package:unboundchat/services/analytics/agent_tool_fault_event.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'explicit, automatic, breadcrumb, and tool-fault wire matches master',
    () async {
      final wire = await _captureWire();
      // Captured by running this harness on master at 6a279933026258c4.
      final master =
          jsonDecode(
                File(
                  'test/fixtures/sentry_wire_master_dump.json',
                ).readAsStringSync(),
              )
              as List<dynamic>;
      expect(master, hasLength(4));
      final event = master[2]['event'] as Map<String, dynamic>;
      final breadcrumbs = (event['breadcrumbs'] as List<dynamic>)
          .cast<Map<String, dynamic>>();
      expect(breadcrumbs.length, 4);

      // Master already drops operationId, errorCode, and elapsedMs by case.
      final data = breadcrumbs.map((crumb) => crumb['data'] as Map).toList();
      expect(
        data.every((fields) => !fields.containsKey('operationId')),
        isTrue,
      );
      expect(data[1].containsKey('elapsedMs'), isFalse);
      expect(data[2].containsKey('errorCode'), isFalse);
      expect(data[3].containsKey('elapsedMs'), isFalse);
      expect(data[3]['accepted'] == true, isTrue);
      data[1]['elapsedMs'] = 17;
      data[2]['errorCode'] = 'agent_cron_native_cleanup_unproved';
      data[3]['elapsedMs'] = 19;

      final toolTags = master[3]['event']['tags'] as Map;
      expect(toolTags.remove('model') != null, isTrue);
      expect(toolTags.remove('provider') != null, isTrue);
      _expectSameWire(wire, master, 'envelopes');
    },
  );
}

Future<List<Map<String, Object?>>> _captureWire() async {
  SharedPreferences.setMockInitialValues({});
  final analytics = AnalyticsService(emitRemotely: false);
  await analytics.setEnabled(true);
  final adapter = PlayDiagnostics();
  final host = SentryService(analytics: analytics, diagnostics: adapter);
  addTearDown(analytics.dispose);
  addTearDown(host.dispose);

  final options = sentry.SentryFlutterOptions();
  final transport = _WireTransport();
  await sentry.Sentry.init(
    (sdk) {
      adapter.configureOptionsForTesting(
        options,
        DiagnosticsConfiguration(
          endpoint: 'https://fixture@example.invalid/1',
          consentGranted: true,
          environment: 'verification',
          privacy: host.privacyPolicy,
        ),
      );
      sdk.release = 'com.example.fixture@1.2.3';
      sdk.dist = '7';
      sdk.transport = transport;
      sdk.sendClientReports = false;
      sdk.enableDeduplication = false;
      for (final integration in sdk.integrations) {
        sdk.removeIntegration(integration);
      }
    },
    // Pass the same options to the real SDK and Flutter integration.
    // ignore: invalid_use_of_internal_member
    options: options,
  );
  addTearDown(sentry.Sentry.close);

  final oldOnError = FlutterError.onError;
  FlutterError.onError = (_) {};
  final flutterHook = FlutterErrorIntegration();
  addTearDown(() {
    flutterHook.close();
    FlutterError.onError = oldOnError;
  });
  // ignore: invalid_use_of_internal_member
  flutterHook(sentry.Sentry.currentHub, options);

  final traceId = sentry.SentryId.fromId('11111111111111111111111111111111');
  await sentry.Sentry.configureScope((scope) async {
    // ignore: invalid_use_of_internal_member
    scope.propagationContext.traceId = traceId;
    await scope.setContexts(
      'trace',
      sentry.SentryTraceContext(
        traceId: traceId,
        spanId: sentry.SpanId.fromId('2222222222222222'),
        operation: 'fixture',
      ),
    );
  });
  await adapter.updateContext(DiagnosticContext(tags: {'plan': 'pro'}));

  Future<void> explicit(String name, int line) async {
    final id = await adapter.captureException(
      throwable: StateError(name),
      stackTrace: _fixtureStack(line),
      context: DiagnosticContext(tags: {'error_context': 'application_error'}),
    );
    expect(id, isNotNull);
    expect(id == const sentry.SentryId.empty().toString(), isFalse);
  }

  await explicit('explicit fixture', 10);
  final automatic = transport.nextEnvelope;
  FlutterError.onError!(
    FlutterErrorDetails(
      exception: StateError('automatic fixture'),
      stack: _fixtureStack(20),
    ),
  );
  await automatic.timeout(const Duration(seconds: 5));

  await adapter.recordBreadcrumb(
    DiagnosticBreadcrumb(
      message: 'agent.runtime_cron_fire.cancelled',
      category: 'app',
      type: 'default',
      timestamp: DateTime.utc(2026),
      data: {'phase': 'schedule_claim', 'reason': 'overlap', 'operationId': 41},
    ),
  );
  await adapter.recordBreadcrumb(
    DiagnosticBreadcrumb(
      message: 'agent.capability_execution.ok',
      category: 'app',
      type: 'default',
      timestamp: DateTime.utc(2026),
      data: {'name': 'ssh_authority_read', 'operationId': 43, 'elapsedMs': 17},
    ),
  );
  await adapter.recordBreadcrumb(
    DiagnosticBreadcrumb(
      message: 'agent.runtime_cron_fire.failed',
      category: 'app',
      type: 'default',
      timestamp: DateTime.utc(2026),
      data: {
        'phase': 'owner_cleanup',
        'errorCode': 'agent_cron_native_cleanup_unproved',
      },
    ),
  );
  await adapter.recordBreadcrumb(
    DiagnosticBreadcrumb(
      message: 'agent.capability_execution.ok',
      category: 'app',
      type: 'default',
      timestamp: DateTime.utc(2026),
      data: {
        'name': 'ssh_authority_write',
        'operationId': 44,
        'elapsedMs': 19,
        'accepted': true,
      },
    ),
  );
  await explicit('breadcrumb fixture', 30);

  final toolId = await adapter.captureReport(
    AgentToolFaultEvent.fromFault(
      const AgentToolFault(
        toolLabel: AgentToolLabel.unknown,
        faultCode: AgentFaultCode.timeout,
        stage: AgentFaultStage.execute,
        durationMs: 10,
        modelId: 'fixture/model',
        providerId: 'openrouter',
      ),
    ),
  );
  expect(toolId, isNotNull);
  expect(toolId == const sentry.SentryId.empty().toString(), isFalse);
  expect(transport.envelopes, hasLength(4));
  return [
    for (final envelope in transport.envelopes)
      await _readEnvelope(envelope, options),
  ];
}

StackTrace _fixtureStack(int line) => StackTrace.fromString(
  '#0      fixture (package:unboundchat/fixture.dart:$line:3)',
);

Future<Map<String, Object?>> _readEnvelope(
  sentry.SentryEnvelope envelope,
  sentry.SentryOptions options,
) async {
  final bytes = await envelope
      .envelopeStream(options)
      .expand((b) => b)
      .toList();
  final lines = utf8.decode(bytes).split('\n');
  expect(lines.length, 3);
  final header = _jsonObject(lines[0]);
  final item = _jsonObject(lines[1]);
  final event = _jsonObject(lines[2]);

  // The item length is derived from the original UTF-8 payload, including the
  // permitted breadcrumb difference. Verify it before comparing wire fields.
  expect(item.remove('length'), utf8.encode(lines[2]).length);
  expect(item['type'], 'event');
  expect(header['event_id'] == event['event_id'], isTrue);

  // Normalize only envelope and event event_id, envelope sent_at, event and
  // breadcrumb timestamps, and sdk.version and sdk.packages[*].version in
  // the envelope and event. Trace and span IDs are fixed at fixture ingress.
  _normalize(header, 'event_id', 'fixture-event-id');
  _normalize(event, 'event_id', 'fixture-event-id');
  _normalize(header, 'sent_at', 'fixture-envelope-time');
  _normalize(event, 'timestamp', 'fixture-event-time');
  final breadcrumbs = event['breadcrumbs'] as List<dynamic>? ?? const [];
  for (final breadcrumb in breadcrumbs.cast<Map<String, dynamic>>()) {
    _normalize(breadcrumb, 'timestamp', 'fixture-breadcrumb-time');
  }
  // This test guards our projection, not the SDK's version string.
  for (final json in [header, event]) {
    final sdk = json['sdk'] as Map<String, dynamic>?;
    if (sdk == null) continue;
    _normalize(sdk, 'version', 'fixture-sdk-version');
    final packages = sdk['packages'] as List<dynamic>? ?? const [];
    for (final package in packages.cast<Map<String, dynamic>>()) {
      _normalize(package, 'version', 'fixture-sdk-package-version');
    }
  }
  return {'header': header, 'item': item, 'event': event};
}

Map<String, dynamic> _jsonObject(String value) =>
    jsonDecode(value) as Map<String, dynamic>;

void _normalize(Map<String, dynamic> json, String key, String placeholder) {
  if (json.containsKey(key)) {
    expect(json[key] is String, isTrue, reason: 'wire type at $key');
    json[key] = placeholder;
  }
}

final class _WireTransport extends sentry.Transport {
  final envelopes = <sentry.SentryEnvelope>[];
  Completer<void>? _next;

  Future<void> get nextEnvelope => (_next = Completer<void>()).future;

  @override
  Future<sentry.SentryId?> send(sentry.SentryEnvelope envelope) async {
    envelopes.add(envelope);
    _next?.complete();
    _next = null;
    return envelope.header.eventId;
  }
}

void _expectSameWire(Object? actual, Object? expected, String path) {
  if (actual is Map && expected is Map) {
    expect(
      actual.length == expected.length &&
          actual.keys.every(expected.containsKey),
      isTrue,
      reason: 'wire keys at $path',
    );
    for (final key in actual.keys) {
      _expectSameWire(actual[key], expected[key], '$path.$key');
    }
  } else if (actual is List && expected is List) {
    expect(actual.length, expected.length, reason: 'wire length at $path');
    for (var i = 0; i < actual.length; i++) {
      _expectSameWire(actual[i], expected[i], '$path[$i]');
    }
  } else {
    expect(
      actual.runtimeType == expected.runtimeType && actual == expected,
      isTrue,
      reason: 'wire field at $path',
    );
  }
}
