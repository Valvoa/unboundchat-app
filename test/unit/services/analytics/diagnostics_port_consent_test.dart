// SPDX-License-Identifier: MIT
import '../../../helpers/agent_tool_label_fixture.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart' hide DiagnosticLevel;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/services/agent/trace/agent_tool_fault.dart';
import 'package:unboundchat/services/analytics/agent_tool_fault_sink.dart';
import 'package:unboundchat/services/analytics/analytics_providers.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/engagement_analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_service.dart';

import '../../../helpers/deployment_fixtures.dart';
// The graphs share a package name; this test also exercises the other facade.
// ignore: avoid_relative_lib_imports
import '../../../../packages/platform_foss/lib/unbound_platform.dart' as foss;

final _fault = AgentToolFault(
  toolLabel: registeredToolLabel('read_file'),
  faultCode: AgentFaultCode.timeout,
  stage: AgentFaultStage.timeout,
  durationMs: 10,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    await AnalyticsService(emitRemotely: false).setEnabled(true);
    SharedPreferences.setMockInitialValues({});
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);

  group('Android crash queue', () {
    late Directory cache;
    late File marker;
    late AnalyticsService analytics;
    late _Port port;
    late SentryService service;
    var rejectWrites = false;

    setUp(() async {
      cache = await Directory.systemTemp.createTemp('android-crash-');
      addTearDown(() => cache.delete(recursive: true));
      marker = File('${cache.path}/sentry/outbox/old.envelope');
      await marker.create(recursive: true);
      rejectWrites = false;
      port = _Port();
    });

    Future<void> readChoice(Map<String, Object> values) async {
      SharedPreferences.setMockInitialValues(values);
      analytics = AnalyticsService(
        androidCrashCache: cache,
        emitRemotely: false,
        authBootstrap: () async => null,
        preferencesLoader: () async {
          if (rejectWrites) throw StateError('preferences unavailable');
          return SharedPreferences.getInstance();
        },
      );
      addTearDown(analytics.dispose);
      await analytics.bootstrapAuth();
      service = SentryService(analytics: analytics, diagnostics: port);
      addTearDown(service.dispose);
    }

    const no = {AnalyticsService.enabledPreferenceKey: false};
    const yes = {
      AnalyticsService.enabledPreferenceKey: true,
      'analytics_enabled_explicit': true,
    };

    test(
      'withdrawal requests close without waiting for scope cleanup',
      () async {
        await readChoice(yes);
        await service.initialize(() {});
        expect(port.active, isTrue);
        port.clearGate = Completer<void>();
        final withdrawal = service.setTelemetryEnabled(false);
        try {
          expect(port.closes, 1);
        } finally {
          port.clearGate!.complete();
          await withdrawal;
        }
      },
    );

    test('a stalled purge cannot delay opening with a saved no', () async {
      await readChoice(no);
      var opened = false;
      var openedAtLookup = false;
      final gate = Completer<void>();
      final startup = IOOverrides.runZoned(
        () => service.initialize(() => opened = true),
        fseGetType: (_, _) async => FileSystemEntityType.directory,
        createDirectory: (path) {
          openedAtLookup = opened;
          return _HeldDirectory(path, gate.future);
        },
      );
      try {
        await startup.timeout(const Duration(seconds: 1));
        await pumpEventQueue();
        expect(openedAtLookup, isTrue);
        expect(port.initializations, 0);
      } finally {
        gate.complete();
        await startup;
        await service.setEnabled(false);
      }
    });

    test(
      'a stalled purge refuses a fresh yes within the storage budget',
      () async {
        await readChoice(no);
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final gate = Completer<void>();
        final startup = IOOverrides.runZoned(
          () => service.initialize(() {}),
          fseGetType: (_, _) async => FileSystemEntityType.directory,
          createDirectory: (path) => _HeldDirectory(path, gate.future),
        );
        await pumpEventQueue();
        final attempt = service.saveTelemetryChoice(true);
        var finished = false;
        final result = expectLater(
          attempt.completion.whenComplete(() => finished = true),
          throwsA(isA<TimeoutException>()),
        );
        try {
          await expectLater(
            attempt.acknowledged,
            throwsA(isA<TimeoutException>()),
          );
          await pumpEventQueue();
          expect(finished, isTrue);
          expect(analytics.isEnabled, isFalse);
          expect(port.initializations, 0);
          expect(lines.join(), contains('phase=telemetry_enable'));
        } finally {
          gate.complete();
          await startup;
          await result;
          await service.setEnabled(false);
        }
        await service.setTelemetryEnabled(true);
        expect(port.initializations, 1);
        expect(await marker.exists(), isFalse);
      },
    );

    for (final unreadable in [true, false]) {
      test(
        'keeps the queue with an ${unreadable ? 'unreadable' : 'unanswered'} choice',
        () async {
          await readChoice({
            if (unreadable) AnalyticsService.enabledPreferenceKey: 'invalid',
          });
          await service.initialize(() {});
          await service.setEnabled(false);
          expect(port.initializations, 0);
          expect(await marker.exists(), isTrue);
          SharedPreferences.setMockInitialValues({});
          await service.setTelemetryEnabled(true);
          expect(await marker.exists(), isFalse);
        },
      );
    }

    test('a failed refusal write suspends sends without deleting', () async {
      await readChoice(yes);
      await service.initialize(() {});
      expect(await marker.exists(), isTrue);
      rejectWrites = true;
      await expectLater(
        service.setTelemetryEnabled(false),
        throwsA(isA<TelemetryConsentPersistenceException>()),
      );
      expect(port.active, isFalse);
      expect(await marker.exists(), isTrue);
    });

    test(
      'an undeletable queue blocks opt-in and reports the failure',
      () async {
        await readChoice(no);
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await IOOverrides.runZoned(
          () async {
            await service.initialize(() {});
            await expectLater(
              service.setTelemetryEnabled(true),
              throwsA(isA<TelemetryConsentPersistenceException>()),
            );
          },
          createDirectory: (path) => _HeldDirectory(
            path,
            Future<void>.error(const FileSystemException('blocked')),
          ),
        );
        expect(lines.join(), contains('phase=crash_queue_cleanup'));
        expect(port.initializations, 0);
        expect(analytics.isEnabled, isFalse);
        expect(await marker.exists(), isTrue);
        await service.setTelemetryEnabled(true);
        expect(port.initializations, 1);
        expect(await marker.exists(), isFalse);
      },
    );

    test('metadata lookup failure cannot hide an outbox at startup', () async {
      await readChoice(no);
      await IOOverrides.runZoned(() async {
        await service.initialize(() {});
        await pumpEventQueue();
        await service.setEnabled(false);
      }, fseGetType: (_, _) async => FileSystemEntityType.notFound);
      expect(await marker.exists(), isFalse);
    });

    test('metadata lookup failure cannot hide an outbox at opt-in', () async {
      await IOOverrides.runZoned(
        () => discardAndroidCrashQueue(cache),
        fseGetType: (_, _) async => FileSystemEntityType.notFound,
      );
      expect(await marker.exists(), isFalse);
    });
  });

  test('withdrawal and a stored no remove the Android crash queue', () async {
    final cache = await Directory.systemTemp.createTemp('crash-cache-');
    addTearDown(() => cache.delete(recursive: true));
    final queue = Directory('${cache.path}/sentry');
    final marker = File('${queue.path}/outbox/old.envelope');
    final unrelated = await File('${cache.path}/other').create();
    Future<void> seed() async {
      await marker.parent.create(recursive: true);
      await marker.writeAsString('old');
    }

    Future<SentryService> start(_Port port) async {
      final analytics = AnalyticsService(
        androidCrashCache: cache,
        emitRemotely: false,
        authBootstrap: () async => null,
      );
      addTearDown(analytics.dispose);
      await analytics.bootstrapAuth();
      final service = SentryService(analytics: analytics, diagnostics: port);
      addTearDown(service.dispose);
      await service.initialize(() {});
      return service;
    }

    final port = _Port();
    final first = await start(port);
    await first.setTelemetryEnabled(true);
    await seed();
    port.closeGate = Completer<void>();
    final refusing = first.setTelemetryEnabled(false);
    await pumpEventQueue();
    expect(await marker.exists(), isTrue);
    port.closeGate!.complete();
    await refusing;
    expect(await queue.exists(), isFalse);
    first.dispose();

    // A kill after saving the answer can interrupt cleanup.
    await seed();
    final restarted = _Port();
    final second = await start(restarted);
    expect(restarted.initializations, 0);
    await pumpEventQueue();
    await second.setEnabled(false);
    expect(await queue.exists(), isFalse);
    await second.setTelemetryEnabled(true);
    expect(restarted.initializations, 1);
    expect(await marker.exists(), isFalse);
    expect(await unrelated.exists(), isTrue);
  });

  test(
    'FOSS starts off before preference reads; every telemetry sink is off',
    () async {
      var calls = 0;
      final analytics = AnalyticsService(
        defaultEnabled: foss.platformDistribution != 'foss',
        emitRemotely: true,
        authBootstrap: () async => null,
        rpc: (_, _) async {
          calls++;
          return 'recorded';
        },
      );
      final container = ProviderContainer(
        overrides: [analyticsServiceProvider.overrideWithValue(analytics)],
      );
      addTearDown(container.dispose);
      expect(container.read(analyticsEnabledProvider), isFalse);
      final port = _Port();
      final sentry = SentryService(analytics: analytics, diagnostics: port);
      final faults = AnalyticsAgentToolFaultSink(
        analytics: analytics,
        sentry: sentry,
      );
      final engagement = EngagementAnalyticsService(
        analytics: analytics,
        emitRemotely: true,
        authIdentity: () => null,
        rpc: (_, _) async {
          calls++;
          return 'recorded';
        },
      );
      expect(analytics.isEnabled, isFalse);
      sentry.captureException(StateError('private error'));
      await analytics.logEvent('app_started');
      faults.report(_fault);
      await analytics.initialize();
      await sentry.initialize(() {});
      await engagement.initialize();
      await engagement.recordInstall();
      await engagement.incrementMessages();
      await engagement.recordFeature('voice_input');
      await analytics.replayAfterStartup();
      await faults.flush();
      expect(analytics.isEnabled, isFalse);
      expect(calls, 0);
      expect(port.initializations, 0);
      expect(port.exceptions, isEmpty);
      expect(sentry.pendingCaptureCountForTesting, 0);
      engagement.dispose();
      faults.dispose();
      sentry.dispose();
      await sentry.setEnabled(false);
    },
  );

  test(
    'Play and FOSS start off without an answer; explicit consent is saved',
    () async {
      expect(AnalyticsService().isEnabled, isFalse);
      final analytics = AnalyticsService(
        defaultEnabled: false,
        emitRemotely: true,
        authBootstrap: () async => null,
        rpc: (_, _) async => 'recorded',
      );
      await analytics.initialize();
      expect(analytics.isEnabled, isFalse);
      await analytics.setEnabled(true);
      expect(analytics.isEnabled, isTrue);
      final restored = AnalyticsService(
        defaultEnabled: false,
        emitRemotely: false,
        authBootstrap: () async => null,
      );
      expect(restored.isEnabled, isFalse);
      await restored.bootstrapAuth();
      expect(restored.isEnabled, isTrue);
    },
  );

  test(
    'host sends errors, breadcrumbs, migration and sync state through fake port',
    () async {
      final analytics = AnalyticsService(
        defaultEnabled: true,
        emitRemotely: false,
      );
      final port = _Port();
      final service = SentryService(analytics: analytics, diagnostics: port);
      await service.initialize(() {});
      service.captureException(
        StateError('private exception'),
        null,
        'zone_error',
      );
      service.addBreadcrumb('app.test.observed', category: 'app');
      service.setTag('lifecycle_state', 'paused');
      service.setTag('window_visible', 'false');
      final sync = SyncStateMachine(service);
      sync.setStatus(SyncStatus(state: SyncState.syncing));
      service.captureLegacyGuestMigrationOutcome(
        outcome: LegacyGuestMigrationOutcome.success,
        stage: 'persistingCompletion',
        sanitizedErrorType: null,
        schemaFrom: 1,
        schemaTo: 2,
        itemCount: 3,
        elapsedMs: 4,
        attempt: LegacyGuestMigrationAttempt.initial,
      );
      await service.captureAgentToolFault(_fault);
      await Future<void>.delayed(Duration.zero);
      expect(port.exceptions, hasLength(1));
      expect(
        port.contexts
            .expand((c) => c.tags.entries)
            .map((e) => '${e.key}=${e.value}'),
        containsAll([
          'lifecycle_state=paused',
          'window_visible=false',
          'sync_state=syncing',
        ]),
      );
      expect(port.breadcrumbs.single.message, 'app.test.observed');
      expect(
        port.reports.map((r) => r.message),
        containsAll([
          'legacy_guest_migration_outcome',
          'agent tool fault: read_file timeout',
        ]),
      );
      sync.dispose();
      service.dispose();
      await service.setEnabled(false);
    },
  );

  test('facade drops undeclared tool breadcrumb fields at the port', () async {
    final previous = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {};
    addTearDown(() => debugPrint = previous);
    final port = _Port();
    final service = SentryService(
      analytics: AnalyticsService(defaultEnabled: true, emitRemotely: false),
      diagnostics: port,
    );
    addTearDown(service.dispose);
    await service.initialize(() {});
    const declared = {
      'tool': 'read_file',
      'origin': 'kernel.arguments',
      'faultCode': AgentFaultCode.timeout,
      'reason': AgentFaultCode.timeout,
    };
    service.addBreadcrumb(
      'agent.tool_fault.failed',
      data: {...declared, 'tool_name': 'additional_tool', 'arbitrary': true},
    );

    final data = port.breadcrumbs.single.data!;
    expect(data.containsKey('tool_name'), isFalse);
    expect(data.containsKey('arbitrary'), isFalse);
    for (final entry in declared.entries) {
      expect(data[entry.key] == entry.value, isTrue, reason: entry.key);
    }
  });

  test('facade drops undeclared capability execution fields', () async {
    final previous = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {};
    addTearDown(() => debugPrint = previous);
    final port = _Port();
    final service = SentryService(
      analytics: AnalyticsService(defaultEnabled: true, emitRemotely: false),
      diagnostics: port,
    );
    addTearDown(service.dispose);
    await service.initialize(() {});
    const declared = {'name': 'read_file', 'attempt': 1, 'durationMs': 2};
    service.addBreadcrumb(
      'agent.capability_execution.blocked',
      category: 'app',
      data: {...declared, 'arbitrary': true},
    );

    final data = port.breadcrumbs.single.data!;
    expect(data.containsKey('arbitrary'), isFalse);
    expect(data.keys, unorderedEquals(declared.keys));
    for (final entry in declared.entries) {
      expect(data[entry.key] == entry.value, isTrue, reason: entry.key);
    }
  });

  test('facade drops undeclared tags at the port', () async {
    final previous = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {};
    addTearDown(() => debugPrint = previous);
    final port = _Port();
    final service = SentryService(
      analytics: AnalyticsService(defaultEnabled: true, emitRemotely: false),
      diagnostics: port,
    );
    addTearDown(service.dispose);
    await service.initialize(() {});
    port.contexts.clear();
    const declared = {
      'session_id': 'm1a1b2c3',
      'crash_probe': 'true',
      'app_version': '1.2.3',
      'build_number': '42',
      'platform': 'linux',
      'migration_outcome': 'success',
      'migration_stage': 'validatingSource',
      'migration_error_type': 'FormatException',
      'migration_schema_from': '1',
      'migration_schema_to': '2',
      'migration_item_count': '3',
      'migration_elapsed_ms': '4',
      'migration_attempt': 'initial',
      'error_context': 'zone_error',
      'error_code': AgentFaultCode.timeout,
      'capture_delayed_ms': '12',
      'error_coded': 'true',
      'plan': 'pro',
      'sync_state': 'syncing',
      'lifecycle_state': 'paused',
      'window_visible': 'false',
      'tool': 'read_file',
      'fault_code': AgentFaultCode.timeout,
      'stage': 'execute',
      'recovered': 'true',
      'unknown_effect': 'false',
      'origin': 'kernel.arguments',
      'platform_record': 'true',
    };
    for (final entry in declared.entries) {
      service.setTag(entry.key, entry.value);
    }
    service.setTag('tool_name', 'additional_tool');

    final sent = Map.fromEntries(
      port.contexts.expand((context) => context.tags.entries),
    );
    expect(sent.containsKey('tool_name'), isFalse);
    expect(sent.length, declared.length);
    for (final entry in declared.entries) {
      expect(sent[entry.key] == entry.value, isTrue, reason: entry.key);
    }
  });

  test(
    'withdrawal denies a queued capture before slow cleanup can finish',
    () async {
      final analytics = AnalyticsService(
        defaultEnabled: true,
        emitRemotely: false,
      );
      final port = _Port()
        ..captureGate = Completer<void>()
        ..closeGate = Completer<void>();
      final service = SentryService(analytics: analytics, diagnostics: port);
      await service.initialize(() {});
      service.captureException(StateError('queued private exception'));
      final closing = service.setTelemetryEnabled(false);
      expect(port.active, isFalse);
      expect(service.isEnabled, isFalse);
      port.captureGate!.complete();
      await Future<void>.delayed(Duration.zero);
      expect(port.exceptions, isEmpty);
      port.closeGate!.complete();
      await closing;
      expect(port.closes, 1);
      service.dispose();
      await service.setEnabled(false);
    },
  );

  test(
    'FOSS omits the vendor observer and stays inactive after opt-in',
    () async {
      final service = SentryService(
        analytics: AnalyticsService(defaultEnabled: true),
        diagnostics: foss.platformDiagnostics,
      );
      var starts = 0;
      await service.initialize(() => starts++);
      service.captureException(StateError('private'));
      service.setTag('lifecycle_state', 'resumed');
      await service.captureAgentToolFault(_fault);
      expect(starts, 1);
      expect(service.isActive, isFalse);
      expect(foss.platformDiagnostics.createNavigationObserver(), isNull);
      final observer = _Port().createNavigationObserver();
      expect(observer, isA<NavigatorObserver>());
      service.dispose();
      await service.setEnabled(false);
    },
  );

  for (final account in [null, 'account']) {
    test(
      'an old yes sends no early reports for ${account ?? 'Guest'}',
      () async {
        final graph = _OrdinaryGraph(
          account: account,
          initial: {
            AnalyticsService.enabledPreferenceKey: true,
            'analytics_agent_funnel_pending': <String>['hermes_paired'],
          },
        );
        addTearDown(graph.dispose);
        await graph.analytics.bootstrapAuth();
        await graph.analytics.initialize();
        await graph.sentry.initialize(() {});
        graph.sentry.captureException(StateError('before choice'));
        await graph.engagement.recordFeature('voice_input');
        expect(graph.port.initializations, 0);
        expect(graph.analyticsRows, isEmpty);
        expect(graph.engagementCalls, isEmpty);
        await graph.sentry.setTelemetryEnabled(true);
        await graph.engagement.initialize();
        await graph.analytics.flushForTesting();
        expect(graph.port.exceptions, isEmpty);
        expect(graph.engagementCalls, isEmpty);
        expect(graph.analyticsRows.map((row) => row['p_event']), [
          'analytics.analytics_enabled.emitted',
        ]);
      },
    );
  }

  for (final engagementFirst in [true, false]) {
    test('an unanswered launch sends nothing with engagement '
        '${engagementFirst ? 'before' : 'after'} Sentry starts', () async {
      final graph = _OrdinaryGraph();
      addTearDown(graph.dispose);
      final analytics = graph.analytics;
      expect(analytics.telemetryChoice, TelemetryChoiceState.pending);
      // A crash and a log line before the choice has been read.
      graph.sentry.captureException(StateError('early private error'));
      await analytics.logEvent('app_started');
      await analytics.bootstrapAuth();
      if (engagementFirst) await graph.engagementStartup();
      await graph.sentry.initialize(() {});
      graph.sentry.captureException(StateError('later private error'));
      if (!engagementFirst) await graph.engagementStartup();
      await analytics.replayAfterStartup();
      await graph.engagement.recordFeature('voice_input');
      await analytics.flushForTesting();
      expect(analytics.isEnabled, isFalse);
      expect(analytics.telemetryChoice, TelemetryChoiceState.unanswered);
      expect(graph.analyticsRows, isEmpty);
      expect(graph.engagementCalls, isEmpty);
      expect(graph.port.initializations, 0);
      expect(graph.port.exceptions, isEmpty);
      expect(graph.sentry.pendingCaptureCountForTesting, 0);
      expect(analytics.pendingLogsForTesting, isEmpty);
    });
  }

  test(
    'Settings yes after an unanswered launch sends only its own reports',
    () async {
      final graph = _OrdinaryGraph();
      addTearDown(graph.dispose);
      final analytics = graph.analytics;
      await analytics.bootstrapAuth();
      await graph.engagementStartup();
      graph.sentry.captureException(StateError('pre-consent private error'));
      await graph.sentry.initialize(() {});
      await analytics.replayAfterStartup();
      expect(analytics.telemetryChoice, TelemetryChoiceState.unanswered);

      await graph.sentry.setTelemetryEnabled(true);
      expect(analytics.isEnabled, isTrue);
      expect(graph.sentry.isActive, isTrue);
      expect(analytics.telemetryChoice, TelemetryChoiceState.answered);
      await analytics.flushForTesting();
      expect(graph.port.initializations, 1);
      expect(graph.analyticsRows.map((row) => row['p_event']), [
        'analytics.analytics_enabled.emitted',
      ]);
      expect(graph.engagementCalls, isEmpty);
      expect(graph.port.exceptions, isEmpty);

      final restartedYes = AnalyticsService(
        emitRemotely: false,
        authBootstrap: () async => null,
      );
      await restartedYes.bootstrapAuth();
      expect(restartedYes.isEnabled, isTrue);
      expect(restartedYes.telemetryChoice, TelemetryChoiceState.answered);

      graph.analyticsRows.clear();
      final withdrawal = graph.sentry.setTelemetryEnabled(false);
      expect(analytics.isEnabled, isFalse);
      expect(graph.port.active, isFalse);
      await analytics.logEvent('app_started');
      graph.sentry.captureException(StateError('withdrawn private error'));
      await graph.engagement.onSessionStart();
      await withdrawal;
      await analytics.flushForTesting();
      expect(graph.analyticsRows, isEmpty);
      expect(graph.engagementCalls, isEmpty);
      expect(graph.port.exceptions, isEmpty);

      final restartedNo = AnalyticsService(
        emitRemotely: false,
        authBootstrap: () async => null,
      );
      await restartedNo.bootstrapAuth();
      expect(restartedNo.isEnabled, isFalse);
      expect(restartedNo.telemetryChoice, TelemetryChoiceState.answered);
    },
  );
}

/// The ordinary Play graph with the actual default, empty preferences and
/// recording transports.
class _OrdinaryGraph {
  _OrdinaryGraph({String? account, Map<String, Object> initial = const {}}) {
    SharedPreferences.setMockInitialValues(initial);
    analytics = AnalyticsService(
      emitRemotely: true,
      authBootstrap: () async => null,
      rpc: (_, parameters) async {
        analyticsRows.add(Map<String, dynamic>.from(parameters));
        return 'recorded';
      },
    );
    sentry = SentryService(analytics: analytics, diagnostics: port);
    engagement = EngagementAnalyticsService(
      analytics: analytics,
      emitRemotely: true,
      authIdentity: () => account,
      rpc: (name, _) async {
        engagementCalls.add(name);
        return 'recorded';
      },
    );
  }

  final analyticsRows = <Map<String, dynamic>>[];
  final engagementCalls = <String>[];
  final port = _Port();
  late final AnalyticsService analytics;
  late final SentryService sentry;
  late final EngagementAnalyticsService engagement;

  /// The post-frame engagement step from main.dart.
  Future<void> engagementStartup() async {
    await analytics.initialize();
    await engagement.initialize();
    await Future.wait([
      engagement.recordInstall(),
      engagement.onSessionStart(),
    ]);
  }

  Future<void> dispose() async {
    engagement.dispose();
    sentry.dispose();
    await sentry.setEnabled(false);
    analytics.dispose();
  }
}

class _Port implements DiagnosticsSessionPort {
  bool active = false;
  int revision = 0;
  int initializations = 0;
  int closes = 0;
  Completer<void>? captureGate;
  Completer<void>? closeGate;
  Completer<void>? clearGate;
  final exceptions = <Object>[];
  final contexts = <DiagnosticContext>[];
  final reports = <DiagnosticReport>[];
  final breadcrumbs = <DiagnosticBreadcrumb>[];
  @override
  bool get supported => true;
  @override
  bool get isActive => active;
  @override
  Object createNavigationObserver() => NavigatorObserver();
  @override
  Future<void> initialize(
    DiagnosticsConfiguration config,
    PlatformAppRunner run,
  ) async {
    initializations++;
    active = config.consentGranted;
    await run();
  }

  @override
  void withdrawConsent() {
    active = false;
    revision++;
  }

  @override
  Future<void> close() async {
    closes++;
    await closeGate?.future;
    active = false;
  }

  @override
  Future<void> updateContext(DiagnosticContext context) async {
    contexts.add(context);
    if (context.clearIdentity) await clearGate?.future;
  }

  @override
  Future<String?> captureException({
    required Object throwable,
    StackTrace? stackTrace,
    required DiagnosticContext context,
  }) async {
    final admitted = revision;
    await captureGate?.future;
    if (active && revision == admitted) exceptions.add(throwable);
    return null;
  }

  @override
  Future<String?> captureReport(DiagnosticReport report) async {
    reports.add(report);
    return null;
  }

  @override
  Future<void> recordBreadcrumb(DiagnosticBreadcrumb breadcrumb) async =>
      breadcrumbs.add(breadcrumb);
  @override
  Future<void> capture(DiagnosticRecord record) async {}
  @override
  Future<void> addBreadcrumb(DiagnosticRecord record) async {}
}

class _HeldDirectory extends Fake implements Directory {
  _HeldDirectory(this.path, this.gate);
  @override
  final String path;
  final Future<void> gate;

  @override
  Future<Directory> delete({bool recursive = false}) async {
    await gate;
    return this;
  }
}
