// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_workspace_revisions_provider.dart';
import 'package:unboundchat/features/agent/presentation/widgets/workspace_run_revisions.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_artifacts_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_memory_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_history_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_schedule_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_schedule_job_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_schedule_repository.dart';
import 'package:unboundchat/features/agent/data/providers/agent_workspace_files_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_continuation_state.dart';
import 'package:unboundchat/features/agent/domain/agent_live_trace.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_detail_sheet.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_history_sheet.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_migration.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/pill_segmented.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_database.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../helpers/design_golden_harness.dart';

// Golden consumers are intentionally under disabled TickerMode, which pauses
// Riverpod stream delivery. Prime the exact current, already-settled empty page
// synchronously, just like the existing timeline/source/file golden fixtures.
const _emptyWorkspaceRevisionPage = AgentRunWorkspaceRevisionPage(
  items: [],
  total: 0,
  identity: LocalDataIdentity.guest(),
  generation: 0,
);

Override _settledWorkspaceRevisions(AgentRun run) =>
    agentRunWorkspaceRevisionsProvider((
      run.id,
      run.syncId ?? run.id.toString(),
      0,
    )).overrideWithValue(const AsyncData(_emptyWorkspaceRevisionPage));

void _expectSettledWorkspaceRevisions(WidgetTester tester, AgentRun run) {
  final container = ProviderScope.containerOf(
    tester.element(find.byType(MaterialApp).first),
  );
  final page = container.read(
    agentRunWorkspaceRevisionsProvider((
      run.id,
      run.syncId ?? run.id.toString(),
      0,
    )),
  );
  expect(page, isA<AsyncData<AgentRunWorkspaceRevisionPage>>());
  expect(page.requireValue.total, 0);
  expect(
    find.descendant(
      of: find.byType(WorkspaceRunRevisionsButton),
      matching: find.byType(CircularProgressIndicator),
    ),
    findsNothing,
  );
}

// Functional fixtures continue exercising actual stream delivery.
final _emptyWorkspaceRevisions = agentRunWorkspaceRevisionsProvider
    .overrideWith((_, _) => Stream.value(_emptyWorkspaceRevisionPage));

void main() {
  test('run source counts use English and Russian plurals', () {
    final en = lookupAppLocalizations(const Locale('en'));
    expect(en.agentRunSourcesCount(1), '1 source');
    expect(en.agentRunSourcesCount(2), '2 sources');
    final ru = lookupAppLocalizations(const Locale('ru'));
    expect(ru.agentRunSourcesCount(1), '1 источник');
    expect(ru.agentRunSourcesCount(2), '2 источника');
    expect(ru.agentRunSourcesCount(5), '5 источников');
    expect(ru.agentRunSourcesCount(21), '21 источник');
  });

  setUpAll(loadDesignGoldenFonts);
  setUp(() async {
    await initTestPreferences();
  });

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('legacy run detail ${brightness.name} ${formFactor.name}', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        final (:overrides, :db) = createTestOverrides();
        addTearDown(db.close);
        final run = _run(41, AgentRunStatus.completed);
        final detail = AgentRunDetailState(
          run: run,
          status: AgentRunFeatureStatus.completed,
          permissionState: AgentPermissionState.empty,
          querySummary: null,
          queryByteCount: 0,
          safeError: null,
          parentRunSyncId: null,
          continuationKind: null,
          continuationSummary: null,
          refinementSummary: null,
          continuationState: null,
          continuationTextByteCount: 0,
          copiedWorkspaceFileCount: 0,
          copiedSourceCount: 0,
        );
        final timeline = AgentRunTimelineState(
          syncId: 'run-41',
          status: AgentRunFeatureStatus.completed,
          run: run,
          steps: [
            for (final (index, title) in [
              'Plan the task',
              'Search sources',
              'Read the report',
            ].indexed)
              AgentRunStep(
                id: index + 1,
                runId: 41,
                stepIndex: index + 1,
                title: title,
                status: AgentRunStepStatus.completed,
                startedAt: DateTime(2026, 6, 8, 12, 0, index),
                completedAt: DateTime(2026, 6, 8, 12, 0, index + 1),
                createdAt: DateTime(2026, 6, 8, 12, 0, index),
                updatedAt: DateTime(2026, 6, 8, 12, 0, index + 1),
              ),
          ],
        );
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            _settledWorkspaceRevisions(run),
            // The golden represents settled resources; TickerMode pauses the
            // database stream, so pin this empty projection synchronously too.
            agentRunProjectFileRevisionsProvider(41).overrideWithValue(
              const AsyncData(<AgentRunProjectFileRevision>[]),
            ),
            ...overrides,
            agentRunDetailProvider(41).overrideWithValue(AsyncData(detail)),
            agentRunTimelineProvider(
              'run-41',
            ).overrideWithValue(AsyncData(timeline)),
            agentRunSourcesProvider(41).overrideWithValue(
              AsyncData([
                AgentRunSource(
                  id: 1,
                  runId: 41,
                  title: 'Trial report',
                  url: 'https://example.com/report',
                  sourceKind: AgentRunSourceKind.web,
                  createdAt: DateTime(2026, 6, 8),
                ),
              ]),
            ),
            agentRunWorkspaceFilesProvider(41).overrideWithValue(
              AsyncData([
                AgentWorkspaceFile(
                  id: 2,
                  runId: 41,
                  filePath: 'brief.md',
                  fileName: 'brief.md',
                  kind: AgentWorkspaceFileKind.artifact,
                  fileSize: 2048,
                  createdAt: DateTime(2026, 6, 8),
                  updatedAt: DateTime(2026, 6, 8),
                  localRevision: 0,
                  pendingSync: false,
                  isDeleted: false,
                ),
              ]),
            ),
          ],
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: formFactor.isDesktop ? 600 : 412,
                height: formFactor.isDesktop ? 700 : 780,
                child: RepaintBoundary(
                  key: const ValueKey('legacy-run-detail-golden'),
                  child: Builder(
                    builder: (context) => Material(
                      color: context.chroma.surface,
                      child: const AgentRunDetailSheet(runId: 41),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        _expectSettledWorkspaceRevisions(tester, run);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.text('Run 41'), findsWidgets);
        expect(
          find.descendant(
            of: find.byKey(const ValueKey(ScenarioKeys.agentRunStatusRow)),
            matching: find.text('Completed'),
          ),
          findsOneWidget,
        );
        await expectLater(
          find.byKey(const ValueKey('legacy-run-detail-golden')),
          matchesGoldenFile(
            'goldens/run_detail_legacy_${brightness.name}_${formFactor.name}.png',
          ),
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(Duration.zero);
      });
    }
  }

  testWidgets('renders empty history state', (tester) async {
    await tester.pumpWidget(
      _app(
        overrides: [
          _emptyWorkspaceRevisions,
          agentConversationRunHistoryProvider.overrideWith(
            (_, _) => Stream.value(const <AgentRunHistoryEntry>[]),
          ),
        ],
        child: const AgentRunHistorySheet(conversationId: 1),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentRunHistorySheet)),
      findsOneWidget,
    );
    expect(find.text('No agent runs yet'), findsOneWidget);
  });

  testWidgets('history scope uses the kit control and keeps scenario keys', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        overrides: [
          _emptyWorkspaceRevisions,
          agentConversationRunHistoryProvider.overrideWith(
            (_, _) => Stream.value(const <AgentRunHistoryEntry>[]),
          ),
          agentActiveRunsProvider.overrideWith(
            (_) => Stream.value(const <AgentRun>[]),
          ),
          agentRecentRunsProvider.overrideWith(
            (_) => Stream.value(const <AgentRun>[]),
          ),
        ],
        child: const AgentRunHistorySheet(conversationId: 1),
      ),
    );
    await tester.pumpAndSettle();

    final scope = tester.widget<PillSegmented>(
      find.byWidgetPredicate((widget) => widget is PillSegmented),
    );
    expect(scope.segments, hasLength(3));
    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentRunInboxThisChatTab)),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentRunInboxAllTab)),
      findsOneWidget,
    );
    expect(find.text('No agent runs yet'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.agentRunInboxAllTab)),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('No active runs right now.'), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.agentRunInboxThisChatTab)),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('No agent runs yet'), findsOneWidget);
  });

  testWidgets('scheduled tab controls v2 jobs, not legacy saved tasks', (
    tester,
  ) async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversation = await insertTestConversation(db);
    final jobs = AgentScheduleJobRepository(db);
    final jobChanges = StreamController<List<AgentScheduleJob>>.broadcast();
    addTearDown(jobChanges.close);
    await jobs.create(
      name: 'V2 morning brief',
      prompt: 'Summarize today',
      scheduleExpr: 'every day at 07:30',
      scheduleKind: 'dayTime',
      timeZone: 'Europe/Zagreb',
      nextDueAt: DateTime.utc(2026, 9, 30),
      conversationId: conversation.id,
    );
    final legacy = AgentScheduleRepository(
      preferences: await SharedPreferences.getInstance(),
      identity: const LocalDataIdentity.guest(),
    );
    await legacy.create(
      conversationId: 1,
      conversationSyncId: null,
      title: 'Stale legacy task',
      prompt: 'Old prompt',
      rule: const AgentScheduleRule.daily(time: '07:30'),
      timezone: 'Europe/Zagreb',
      now: DateTime.utc(2026, 9, 25),
    );
    await tester.pumpWidget(
      _app(
        overrides: [
          _emptyWorkspaceRevisions,
          databaseProvider.overrideWith((_) => db),
          agentConversationRunHistoryProvider.overrideWith(
            (_, _) => Stream.value(const <AgentRunHistoryEntry>[]),
          ),
          agentScheduleRepositoryProvider.overrideWith((_) async => legacy),
          agentScheduleJobRepositoryProvider.overrideWith((_) => jobs),
          agentScheduleJobsProvider.overrideWith((_) async* {
            yield await jobs.list();
            yield* jobChanges.stream;
          }),
          agentScheduleJobControlsProvider.overrideWith(
            (_) => AgentScheduleJobControls(
              jobs,
              () async => jobChanges.add(await jobs.list()),
            ),
          ),
        ],
        child: const AgentRunHistorySheet(conversationId: 1),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Scheduled'));
    await tester.pumpAndSettle();
    expect(find.text('V2 morning brief'), findsOneWidget);
    expect(find.text('Stale legacy task'), findsNothing);
    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();
    expect((await jobs.list()).single.paused, isTrue);
    expect((await legacy.list()).single.enabled, isTrue);
    await tester.tap(find.byTooltip('Delete'));
    await tester.pumpAndSettle();
    expect(await jobs.list(), isEmpty);
    expect((await legacy.list()).single.title, 'Stale legacy task');
    expect(find.text('No scheduled tasks yet.'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('German scheduled tab translates a legacy daily rule', (
    tester,
  ) async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversation = await insertTestConversation(db);
    final jobs = AgentScheduleJobRepository(db);
    final legacy = AgentScheduleRepository(
      preferences: await SharedPreferences.getInstance(),
      identity: const LocalDataIdentity.guest(),
    );
    await legacy.create(
      conversationId: conversation.id,
      conversationSyncId: null,
      title: 'Daily brief',
      prompt: 'Brief',
      rule: const AgentScheduleRule.daily(time: '09:00'),
      timezone: 'Europe/Berlin',
      now: DateTime.utc(2026, 9, 25),
    );
    await SchedulesToCronMigration(db, legacy, jobs).run();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          _emptyWorkspaceRevisions,
          agentConversationRunHistoryProvider.overrideWith(
            (_, _) => Stream.value(const <AgentRunHistoryEntry>[]),
          ),
          agentScheduleJobsProvider.overrideWith((_) async* {
            yield await jobs.list();
          }),
        ],
        child: const MaterialApp(
          locale: Locale('de'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: AgentRunHistorySheet(conversationId: 1)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Geplant'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Täglich'), findsWidgets);
    expect(find.textContaining('every day at 09:00'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('renders read-only history with open and cancel only', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        overrides: [
          _emptyWorkspaceRevisions,
          agentConversationRunHistoryProvider.overrideWith(
            (_, _) => Stream.value([
              _entry(1, AgentRunFeatureStatus.running),
              _entry(2, AgentRunFeatureStatus.completed),
              _entry(3, AgentRunFeatureStatus.failed, safeError: 'Safe error'),
            ]),
          ),
        ],
        child: const AgentRunHistorySheet(conversationId: 1),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Running'), findsOneWidget);
    expect(find.text('Completed'), findsOneWidget);
    expect(find.text('Failed'), findsOneWidget);
    expect(find.text('Safe error'), findsOneWidget);
    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentRunHistoryOpenButton)),
      findsNWidgets(3),
    );
    // Only the running run can be cancelled; continue/refine were removed.
    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentRunHistoryCancelButton)),
      findsOneWidget,
    );
    expect(find.byType(FilledButton), findsNothing);
  });

  testWidgets('a run stopped at the time limit reads Stopped, in amber', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        overrides: [
          _emptyWorkspaceRevisions,
          agentConversationRunHistoryProvider.overrideWith(
            (_, _) => Stream.value([
              _entry(
                31,
                AgentRunFeatureStatus.failed,
                metadata: '{"statusReason":"timeCapNoSummary"}',
              ),
              _entry(
                32,
                AgentRunFeatureStatus.completed,
                metadata: '{"statusReason":"timeCapSummary"}',
              ),
              _entry(
                33,
                AgentRunFeatureStatus.failed,
                metadata: '{"statusReason":"modelFailed"}',
              ),
            ]),
          ),
        ],
        child: const AgentRunHistorySheet(conversationId: 1),
      ),
    );
    await tester.pumpAndSettle();

    final chroma = tester.element(find.text('Stopped')).chroma;
    expect(find.text('Stopped'), findsOneWidget);
    expect(find.text('Completed'), findsOneWidget);
    expect(find.text('Failed'), findsOneWidget);
    expect(
      tester.widget<Text>(find.text('Stopped')).style?.color,
      chroma.warning,
    );
    final stoppedRow = find.byKey(
      const ValueKey('${ScenarioKeys.agentRunHistoryRowPrefix}.31'),
    );
    final icon = tester.widget<Icon>(
      find.descendant(of: stoppedRow, matching: find.byType(Icon)).first,
    );
    expect(icon.icon, AppIcons.schedule);
    expect(icon.color, chroma.warning);
    expect(
      tester.widget<Semantics>(stoppedRow).properties.label,
      startsWith('Run 31. Stopped. '),
    );
  });

  testWidgets('the all-runs row of a run stopped at the limit reads Stopped', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        overrides: [
          _emptyWorkspaceRevisions,
          agentConversationRunHistoryProvider.overrideWith(
            (_, _) => Stream.value(const <AgentRunHistoryEntry>[]),
          ),
          agentActiveRunsProvider.overrideWith(
            (_) => Stream.value(const <AgentRun>[]),
          ),
          agentRecentRunsProvider.overrideWith(
            (_) => Stream.value([
              _run(
                41,
                AgentRunStatus.failed,
                metadata: '{"statusReason":"watchdogSettled"}',
              ),
              _run(
                42,
                AgentRunStatus.failed,
                metadata: '{"statusReason":"modelFailed"}',
              ),
            ]),
          ),
        ],
        child: const AgentRunHistorySheet(conversationId: 1),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.agentRunInboxAllTab)),
    );
    await tester.pump();
    await tester.pump();

    final stopped = find.byKey(
      const ValueKey('${ScenarioKeys.agentRunInboxRowPrefix}.41'),
    );
    final failed = find.byKey(
      const ValueKey('${ScenarioKeys.agentRunInboxRowPrefix}.42'),
    );
    expect(
      find.descendant(of: stopped, matching: find.textContaining('Stopped · ')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: failed, matching: find.textContaining('Failed · ')),
      findsOneWidget,
    );
    final chroma = tester.element(stopped).chroma;
    final icon = tester.widget<Icon>(
      find.descendant(of: stopped, matching: find.byType(Icon)).first,
    );
    expect(icon.icon, AppIcons.schedule);
    expect(icon.color, chroma.warning);
  });

  testWidgets(
    'all runs renders active progress, excludes duplicates, and opens detail',
    (tester) async {
      final active = _run(
        11,
        AgentRunStatus.running,
        progressLabel: 'searching_web',
      );
      final interrupted = _run(
        13,
        AgentRunStatus.failed,
        metadata: '{"statusReason":"interrupted","recoverable":true}',
      );
      await tester.pumpWidget(
        _app(
          overrides: [
            _emptyWorkspaceRevisions,
            agentConversationRunHistoryProvider.overrideWith(
              (_, _) => Stream.value(const <AgentRunHistoryEntry>[]),
            ),
            agentActiveRunsProvider.overrideWith((_) => Stream.value([active])),
            agentRecentRunsProvider.overrideWith(
              (_) => Stream.value([
                active,
                _run(12, AgentRunStatus.completed),
                interrupted,
              ]),
            ),
            agentRunDetailProvider.overrideWith((_, _) => Stream.value(null)),
          ],
          child: const AgentRunHistorySheet(conversationId: 1),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey(ScenarioKeys.agentRunInboxAllTab)),
      );
      await tester.pump();
      await tester.pump();

      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunInboxActiveSection)),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunInboxRecentSection)),
        findsOneWidget,
      );
      expect(find.text('Run 11'), findsOneWidget);
      expect(find.text('Searching web'), findsOneWidget);
      expect(find.text('Run 12'), findsOneWidget);
      expect(find.text('Run 13'), findsOneWidget);
      // The recent row concatenates "<status> · <relative time>".
      expect(find.textContaining('Interrupted'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey('${ScenarioKeys.agentRunInboxRowPrefix}.13')),
      );
      // Bounded pumps: the elapsed ticker keeps scheduling frames while the
      // All-runs segment is visible, so pumpAndSettle would time out.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunDetailSheet)),
        findsOneWidget,
      );
    },
  );

  testWidgets('D15 lists only v2 runs that used a capability', (tester) async {
    AgentRunHistoryEntry v2(
      int id,
      AgentRunFeatureStatus status, {
      String runType = 'agent_v2',
      int toolCalls = 0,
    }) {
      final entry = _entry(id, status);
      return AgentRunHistoryEntry(
        run: _run(
          id,
          _runStatus(status),
          runType: runType,
          metadata: '{"agentRuntimeVersion":2,"v2ToolCallCount":$toolCalls}',
        ),
        status: entry.status,
        permissionState: entry.permissionState,
        querySummary: entry.querySummary,
        queryByteCount: entry.queryByteCount,
        safeError: null,
        parentRunSyncId: null,
        continuationKind: null,
        continuationSummary: null,
        refinementSummary: null,
        continuationState: null,
        continuationTextByteCount: null,
        copiedWorkspaceFileCount: null,
        copiedSourceCount: null,
      );
    }

    await tester.pumpWidget(
      _app(
        overrides: [
          _emptyWorkspaceRevisions,
          agentConversationRunHistoryProvider.overrideWith(
            (_, _) => Stream.value([
              _entry(20, AgentRunFeatureStatus.completed),
              v2(21, AgentRunFeatureStatus.completed),
              v2(22, AgentRunFeatureStatus.completed, toolCalls: 2),
              v2(23, AgentRunFeatureStatus.running),
              v2(24, AgentRunFeatureStatus.running),
              v2(
                25,
                AgentRunFeatureStatus.completed,
                runType: 'agent_v2_review',
                toolCalls: 3,
              ),
            ]),
          ),
          agentRunStepsProvider.overrideWith(
            (_, runId) => Stream.value(runId == 23 ? [_step(23)] : const []),
          ),
        ],
        child: const AgentRunHistorySheet(conversationId: 1),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Run 20'), findsOneWidget);
    expect(find.text('Run 21'), findsNothing);
    expect(find.text('Run 22'), findsOneWidget);
    expect(find.text('Run 23'), findsOneWidget);
    expect(find.text('Run 24'), findsNothing);
    expect(find.text('Run 25'), findsNothing);
  });

  testWidgets('all runs renders both section empty states', (tester) async {
    await tester.pumpWidget(
      _app(
        overrides: [
          _emptyWorkspaceRevisions,
          agentConversationRunHistoryProvider.overrideWith(
            (_, _) => Stream.value(const <AgentRunHistoryEntry>[]),
          ),
          agentActiveRunsProvider.overrideWith(
            (_) => Stream.value(const <AgentRun>[]),
          ),
          agentRecentRunsProvider.overrideWith(
            (_) => Stream.value(const <AgentRun>[]),
          ),
        ],
        child: const AgentRunHistorySheet(conversationId: 1),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.agentRunInboxAllTab)),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('No active runs right now.'), findsOneWidget);
    expect(find.text('Completed runs will appear here.'), findsOneWidget);
  });

  testWidgets(
    'legacy detail hides archived memory link and keeps resources read-only',
    (tester) async {
      final detail = AgentRunDetailState(
        run: _run(4, AgentRunStatus.completed),
        status: AgentRunFeatureStatus.completed,
        permissionState: AgentPermissionState.empty,
        querySummary: null,
        queryByteCount: 42,
        safeError: null,
        parentRunSyncId: 'parent-sync-value',
        continuationKind: 'refine',
        continuationSummary: null,
        refinementSummary: 'Focus on [local path]',
        continuationState: AgentContinuationState.sanitized(
          objective: 'Finish weekly report',
          lastState: 'status completed; last step writing_artifact',
          nextAction: 'Resume from the last safe state.',
          blockers: const ['pending permission: workspace_content_read'],
          decisions: const ['Use local summary: Keep summaries local.'],
          artifacts: const ['report.md'],
          files: const [r'C:\Users\example\secret.txt'],
          sources: const ['Example https://example.com/a?token=secret'],
        ),
        continuationTextByteCount: 90,
        copiedWorkspaceFileCount: 1,
        copiedSourceCount: 2,
      );
      final overrides = <Override>[
        _emptyWorkspaceRevisions,
        ...streamOverrides(),
        agentRunLiveTraceProvider.overrideWith(
          (_, syncId) => Stream.value(AgentRunLiveTraceSnapshot.empty(syncId)),
        ),
        agentRunDetailProvider.overrideWith((_, _) => Stream.value(detail)),
        agentMemoriesProvider.overrideWith(
          (_, filter) => Stream.value(
            filter.sourceAgentRunId == 4
                ? [_memory(sourceRunId: 4)]
                : const <AgentMemory>[],
          ),
        ),
        agentRunTimelineProvider.overrideWith(
          (_, _) => Stream.value(
            AgentRunTimelineState(
              syncId: 'run-4',
              status: AgentRunFeatureStatus.completed,
              run: detail.run,
              steps: const [],
            ),
          ),
        ),
        agentRunSourcesProvider.overrideWith(
          (_, _) => Stream.value(const <AgentRunSource>[]),
        ),
        agentRunWorkspaceFilesProvider.overrideWith(
          (_, _) => Stream.value([
            AgentWorkspaceFile(
              id: 1,
              runId: 4,
              filePath: r'C:\Users\example\secret.txt',
              fileName: r'C:\Users\example\secret.txt',
              kind: AgentWorkspaceFileKind.document,
              fileSize: 128,
              createdAt: DateTime(2026, 6, 8),
              updatedAt: DateTime(2026, 6, 8),
              localRevision: 0,
              pendingSync: false,
              isDeleted: false,
            ),
          ]),
        ),
        agentRunProjectFileRevisionsProvider.overrideWith(
          (_, _) => Stream.value(const <AgentRunProjectFileRevision>[]),
        ),
        agentWorkspaceFileEntriesProvider.overrideWith(
          (_, _) => Stream.value([
            AgentWorkspaceFileEntry(
              id: 1,
              fileName: 'secret.txt',
              kind: AgentWorkspaceFileKind.document,
              mimeType: 'text/plain',
              fileSize: 128,
              createdAt: DateTime(2026, 6, 8),
              extractionStatus: AgentWorkspaceExtractionStatus.extracted,
              hasPreview: false,
            ),
          ]),
        ),
        agentArtifactEntriesProvider.overrideWith(
          (_, _) => Stream.value(const <AgentArtifactEntry>[]),
        ),
      ];
      await tester.pumpWidget(
        _app(overrides: overrides, child: const AgentRunDetailSheet(runId: 4)),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunDetailSheet)),
        findsOneWidget,
      );
      expect(find.text('Run 4'), findsWidgets);
      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunTimelineRoot)),
        findsOneWidget,
      );
      // The technical metadata pills are gone from the minimal sheet.
      expect(find.text('Request 42 bytes'), findsNothing);
      expect(find.textContaining('Parent'), findsNothing);
      expect(find.text('Continuation state'), findsNothing);
      expect(find.textContaining(r'C:\Users'), findsNothing);
      expect(find.textContaining('token=secret'), findsNothing);
      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunMemoryButton)),
        findsNothing,
      );

      final filesButton = find.byKey(
        const ValueKey(ScenarioKeys.agentRunFilesButton),
      );
      await tester.scrollUntilVisible(filesButton, 120, maxScrolls: 8);
      await tester.pumpAndSettle();
      await tester.tap(filesButton);
      await tester.pumpAndSettle();

      expect(find.text('Workspace files'), findsOneWidget);
      expect(find.text('secret.txt'), findsOneWidget);
      expect(
        find.byKey(
          const ValueKey('${ScenarioKeys.agentWorkspaceFileDeletePrefix}.1'),
        ),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentWorkspaceFilesAddButton)),
        findsNothing,
      );
    },
  );
}

Widget _app({required List<Override> overrides, required Widget child}) {
  return createTestApp(
    overrides: overrides,
    child: Scaffold(body: child),
  );
}

AgentRunHistoryEntry _entry(
  int id,
  AgentRunFeatureStatus status, {
  String? safeError,
  String? metadata,
}) {
  return AgentRunHistoryEntry(
    run: _run(id, _runStatus(status), metadata: metadata),
    status: status,
    permissionState: AgentPermissionState.empty,
    querySummary: 'Agent request ($id bytes)',
    queryByteCount: id,
    safeError: safeError,
    parentRunSyncId: null,
    continuationKind: null,
    continuationSummary: null,
    refinementSummary: null,
    continuationState: null,
    continuationTextByteCount: null,
    copiedWorkspaceFileCount: null,
    copiedSourceCount: null,
  );
}

AgentRun _run(
  int id,
  AgentRunStatus status, {
  String? progressLabel,
  String? metadata,
  String runType = 'agent_orchestrator',
}) {
  final now = DateTime(2026, 6, 8, 12);
  return AgentRun(
    id: id,
    title: 'Run $id',
    query: 'Agent request ($id bytes)',
    runType: runType,
    status: status,
    progressLabel: progressLabel,
    metadata: metadata,
    createdAt: now,
    updatedAt: now,
    completedAt:
        status == AgentRunStatus.running || status == AgentRunStatus.queued
        ? null
        : now.add(const Duration(seconds: 5)),
    syncId: 'run-$id',
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}

AgentRunStep _step(int runId) {
  final now = DateTime(2026, 6, 8, 12);
  return AgentRunStep(
    id: runId * 10,
    runId: runId,
    stepIndex: 1,
    title: 'v2_web_extract_url',
    capability: 'v2_web_extract_url',
    status: AgentRunStepStatus.running,
    startedAt: now,
    createdAt: now,
    updatedAt: now,
  );
}

AgentMemory _memory({required int sourceRunId}) {
  final now = DateTime(2026, 6, 8, 12);
  return AgentMemory(
    id: 1,
    memoryUuid: 'memory-run-$sourceRunId',
    type: AgentMemoryType.decision,
    title: 'Keep summaries local',
    summary: 'Memory stays local.',
    detailsJson: '{"rawPayload":"secret"}',
    scope: AgentMemoryScope.global,
    sourceKind: AgentMemorySourceKind.agentRun,
    sourceLabel: 'Approved run summary',
    sourceAgentRunId: sourceRunId,
    provenanceJson: '{"hiddenPrompt":"secret"}',
    confidence: 1,
    isUserVisible: true,
    includeInHydration: true,
    status: AgentMemoryStatus.active,
    createdAt: now,
    updatedAt: now,
    createdBy: 'agent',
    updatedBy: 'agent',
    isDeleted: false,
    localRevision: 0,
    pendingSync: false,
  );
}

AgentRunStatus _runStatus(AgentRunFeatureStatus status) {
  return switch (status) {
    AgentRunFeatureStatus.queued => AgentRunStatus.queued,
    AgentRunFeatureStatus.running ||
    AgentRunFeatureStatus.retrying ||
    AgentRunFeatureStatus.cancelling ||
    AgentRunFeatureStatus.waitingForPermission ||
    AgentRunFeatureStatus.waitingForFeedback ||
    AgentRunFeatureStatus.browserRecoveryNeeded ||
    AgentRunFeatureStatus.confirmationNeeded => AgentRunStatus.running,
    AgentRunFeatureStatus.completed => AgentRunStatus.completed,
    AgentRunFeatureStatus.failed ||
    AgentRunFeatureStatus.interruptedRecoverable ||
    AgentRunFeatureStatus.missing => AgentRunStatus.failed,
    AgentRunFeatureStatus.cancelled => AgentRunStatus.cancelled,
  };
}
