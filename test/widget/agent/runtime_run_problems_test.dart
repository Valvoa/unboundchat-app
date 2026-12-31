// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:ui' as ui;
import 'package:unboundchat/l10n/app_localizations_en.dart';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_run_detail.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_run_problems.dart';
import 'package:unboundchat/services/agent/trace/agent_trace.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../unit/features/agent/presentation/runtime_v2/runtime_session_fixtures.dart';
import 'runtime_activity_test_support.dart';

void main() {
  setUp(initTestPreferences);
  test('new fault codes reuse existing localized labels', () {
    final l10n = AppLocalizationsEn();
    expect(
      runtimeFaultLabel(l10n, 'skill_catalog_mismatch'),
      l10n.runtimeFaultNotFound,
    );
    for (final code in [
      'tool_cause_missing',
      'tool_cause_unmapped',
      'transport_cause_missing',
      'tool_state_invalid',
      'tool_operation_unsupported',
      'tool_exception_untyped',
      'tool_runtime_error',
      'tool_thrown_value',
      'tool_trace_cause_missing',
    ]) {
      expect(runtimeFaultLabel(l10n, code), l10n.unknownError, reason: code);
    }
  });

  testWidgets('paused run detail cannot arm a timer after invalidation', (
    tester,
  ) async {
    await SettlementTimerProbe(tester.pump).run((clock) async {
      final pending = Completer<List<AgentTraceRecord>>();
      final reader = _Reader([])..pending = pending;
      final visible = ValueNotifier(true);
      addTearDown(visible.dispose);
      await tester.pumpWidget(
        createTestApp(
          overrides: [agentTraceReaderProvider.overrideWithValue(reader)],
          child: ValueListenableBuilder<bool>(
            valueListenable: visible,
            builder: (_, enabled, child) =>
                TickerMode(enabled: enabled, child: child!),
            child: const RuntimeRunProblems(runId: 'live', active: true),
          ),
        ),
      );
      final container = ProviderScope.containerOf(
        tester.element(find.byType(RuntimeRunProblems)),
        listen: false,
      );
      final provider = container
          .allProviders()
          .map((entry) => entry.provider)
          .whereType<FutureProvider<List<AgentTraceRecord>>>()
          .single;
      visible.value = false;
      await tester.pump();
      container.invalidate(provider);
      pending.complete([]);
      await tester.idle();
      expect(reader.requested, ['live']);
      expect(
        clock.pendingTimers.where(
          (timer) => timer.duration == const Duration(seconds: 2),
        ),
        isEmpty,
      );

      visible.value = true;
      await tester.pumpAndSettle();
      expect(reader.requested, hasLength(2));
      await clock.elapse(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(reader.requested, hasLength(3));
      await tester.pumpWidget(const SizedBox.shrink());
      await clock.elapse(const Duration(seconds: 3));
      expect(reader.requested, hasLength(3));
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('closing run detail during a read leaves no refresh timer', (
    tester,
  ) async {
    final pending = Completer<List<AgentTraceRecord>>();
    final reader = _Reader([])..pending = pending;
    await tester.pumpWidget(
      createTestApp(
        overrides: [agentTraceReaderProvider.overrideWithValue(reader)],
        child: const Scaffold(
          body: RuntimeRunProblems(runId: 'live', active: true),
        ),
      ),
    );
    expect(reader.requested, ['live']);
    await tester.pumpWidget(const SizedBox.shrink());
    pending.complete([]);
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    expect(reader.requested, ['live']);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'open run detail picks up a newly flushed failure and retires its timer',
    (tester) async {
      final records = <AgentTraceRecord>[];
      final reader = _Reader(records);
      await tester.pumpWidget(
        createTestApp(
          overrides: [agentTraceReaderProvider.overrideWithValue(reader)],
          child: const Scaffold(
            body: RuntimeRunProblems(runId: 'run-41', active: true),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Problems'), findsNothing);
      records.add(
        _record(1, AgentTraceKind.toolResult, 'web_extract', 'timeout', null),
      );
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(find.text('Problems'), findsOneWidget);
      final reads = reader.requested.length;
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 3));
      expect(reader.requested, hasLength(reads));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('the call cut at the work time limit shows no raw cause line', (
    tester,
  ) async {
    final reader = _Reader([
      _record(
        1,
        AgentTraceKind.modelResult,
        'example-model',
        'budget_exhausted',
        'Model attempt ended: budget_exhausted.',
        status: AgentTraceStatus.cancelled,
      ),
      _record(
        2,
        AgentTraceKind.modelResult,
        'example-model',
        'timeout',
        'The model did not respond.',
      ),
    ]);
    await tester.pumpWidget(
      createTestApp(
        overrides: [agentTraceReaderProvider.overrideWithValue(reader)],
        child: const Scaffold(body: RuntimeRunProblems(runId: 'run-41')),
      ),
    );
    await tester.pumpAndSettle();
    // The title already says it; the stored code stays in the trace only.
    expect(find.textContaining('Work time limit'), findsOneWidget);
    expect(find.textContaining('budget_exhausted'), findsNothing);
    expect(find.textContaining('Model attempt ended'), findsNothing);
    // Another fault in the same list keeps its cause line.
    expect(find.textContaining('The model did not respond.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Arabic Problems supports large text and keyboard expansion', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final reader = _Reader([
      _record(
        1,
        AgentTraceKind.toolResult,
        'browser_read_page',
        'http_403',
        'الموقع رفض الوصول إلى الصفحة. ' * 30,
      ),
    ]);
    final semantics = tester.ensureSemantics();
    try {
      await tester.pumpWidget(
        createTestApp(
          locale: const Locale('ar'),
          overrides: [agentTraceReaderProvider.overrideWithValue(reader)],
          child: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: const TextScaler.linear(2),
                disableAnimations: true,
              ),
              child: const Scaffold(
                body: SingleChildScrollView(
                  child: RuntimeRunProblems(runId: 'run-41'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final cause = find.textContaining('الموقع');
      expect(tester.widget<Text>(cause).maxLines, 1);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(cause).maxLines, isNull);
      expect(
        tester.getSemantics(cause).flagsCollection.isExpanded,
        ui.Tristate.isTrue,
      );
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      semantics.dispose();
    }
  });

  for (final dark in [false, true]) {
    for (final width in [320.0, 960.0]) {
      for (final empty in [false, true]) {
        testWidgets('run detail Problems empty=$empty dark=$dark width=$width', (
          tester,
        ) async {
          tester.view.physicalSize = Size(width, 1000);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          final (:overrides, :db) = createTestOverrides();
          addTearDown(db.close);
          final state = v2Timeline(
            AgentRunStatus.completed,
            reason: 'completed',
          );
          final reader = _Reader(
            empty
                ? []
                : [
                    _record(
                      1,
                      AgentTraceKind.toolResult,
                      'web_extract',
                      'http_403',
                      'Access was refused by the site. ${'Long cause. ' * 300}',
                    ),
                    _record(
                      2,
                      AgentTraceKind.modelResult,
                      'example-model',
                      'timeout',
                      'The model did not respond.',
                    ),
                    _record(
                      3,
                      AgentTraceKind.toolResult,
                      'read_file',
                      null,
                      null,
                      status: AgentTraceStatus.ok,
                    ),
                    _record(
                      4,
                      AgentTraceKind.toolResult,
                      'custom_tool',
                      'future_fault',
                      null,
                    ),
                  ],
          );
          await tester.pumpWidget(
            createTestApp(
              theme: AppTheme.fromSeed(
                AccentPresets.all[dark ? 5 : 7].color,
                dark ? Brightness.dark : Brightness.light,
              ),
              overrides: [
                ...overrides,
                ...runtimeActivityOverrides(
                  rows: const [],
                  traceReader: reader,
                ),
                agentRunTimelineProvider(
                  'run-41',
                ).overrideWithValue(AsyncData(state)),
              ],
              child: Builder(
                builder: (context) => MediaQuery(
                  data: MediaQuery.of(context).copyWith(
                    textScaler: const TextScaler.linear(2),
                    disableAnimations: true,
                  ),
                  child: const Scaffold(
                    body: SingleChildScrollView(
                      child: RuntimeRunDetailBody(runSyncId: 'run-41'),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.text('Problems'), empty ? findsNothing : findsOneWidget);
          if (!empty) {
            expect(reader.requested, ['run-41']);
            expect(find.textContaining('web_extract'), findsOneWidget);
            expect(
              find.textContaining('Access denied (HTTP 403)'),
              findsOneWidget,
            );
            expect(
              find.textContaining('Timed out — outcome unknown'),
              findsOneWidget,
            );
            expect(find.textContaining('future_fault'), findsOneWidget);
            expect(find.textContaining('read_file'), findsNothing);
            expect(find.textContaining('0:12'), findsWidgets);
            expect(find.textContaining('2s'), findsWidgets);
            final cause = find.textContaining('Access was refused');
            expect(tester.widget<Text>(cause).maxLines, 1);
            await tester.ensureVisible(cause);
            await tester.tap(cause);
            await tester.pumpAndSettle();
            expect(tester.widget<Text>(cause).maxLines, isNull);
            expect(
              tester.widget<Text>(cause).data!.length,
              lessThanOrEqualTo(2001),
            );
          }
          expect(tester.takeException(), isNull);
        });
      }
    }
  }
}

AgentTraceRecord _record(
  int seq,
  AgentTraceKind kind,
  String name,
  String? code,
  String? cause, {
  AgentTraceStatus status = AgentTraceStatus.error,
}) => AgentTraceRecord(
  runId: 'run-41',
  seq: seq,
  at: DateTime.utc(2026),
  elapsedMs: 12000,
  kind: kind,
  name: name,
  status: status,
  faultCode: code,
  errorMessage: cause,
  durationMs: 2500,
);

class _Reader implements AgentTraceReader {
  _Reader(this.records);
  Completer<List<AgentTraceRecord>>? pending;
  final List<AgentTraceRecord> records;
  final requested = <String>[];
  @override
  Future<List<AgentTraceRecord>> forRun(String id) async {
    requested.add(id);
    return pending?.future ?? records;
  }

  @override
  Future<List<AgentTraceRecord>> forConversation(String id) async => [];
}
