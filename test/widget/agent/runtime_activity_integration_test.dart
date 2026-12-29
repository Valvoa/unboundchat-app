// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart'
    show AsyncData, ProviderScope;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_workspace_revisions_provider.dart';
import 'package:unboundchat/features/agent/presentation/widgets/workspace_run_revisions.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/database/database.dart' show AgentRun;
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_history_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_external_action_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_run_usage.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_detail_sheet.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_timeline.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_activity_keys.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_agent_run_card.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../helpers/design_golden_harness.dart';
import '../../unit/features/agent/presentation/runtime_v2/runtime_session_fixtures.dart';
import 'runtime_activity_test_support.dart';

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
  setUpAll(loadDesignGoldenFonts);
  setUp(() async => initTestPreferences());

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('runtime run detail ${brightness.name} ${formFactor.name}', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        final (:overrides, :db) = createTestOverrides();
        addTearDown(db.close);
        final repository = AgentRunRepository(db);
        final state = v2Timeline(
          AgentRunStatus.completed,
          reason: 'completed',
          resultMarkdown: 'Four-day weeks cut burnout.',
        );
        final detail = AgentRunDetailState.fromRun(repository, state.run!);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            _settledWorkspaceRevisions(state.run!),
            ...overrides,
            ...runtimeActivityOverrides(
              rows: [
                assistantRow(
                  1,
                  '',
                  calls: [
                    call('c1', 'read_file', {'path': '/chat/a.md'}),
                  ],
                ),
                toolRow(2, 'c1', 'read_file', '# A', secondsAfter: 1),
              ],
            ),
            agentRunDetailProvider(41).overrideWithValue(AsyncData(detail)),
            agentRunTimelineProvider(
              'run-41',
            ).overrideWithValue(AsyncData(state)),
          ],
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: formFactor.isDesktop ? 600 : 412,
                height: formFactor.isDesktop ? 700 : 780,
                child: RepaintBoundary(
                  key: const ValueKey('runtime-run-detail-golden'),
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
        _expectSettledWorkspaceRevisions(tester, state.run!);
        expect(
          find.byKey(const ValueKey(RuntimeActivityKeys.detail)),
          findsOneWidget,
        );
        await expectLater(
          find.byKey(const ValueKey('runtime-run-detail-golden')),
          matchesGoldenFile(
            'goldens/run_detail_runtime_${brightness.name}_${formFactor.name}.png',
          ),
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(Duration.zero);
      });
    }
  }

  testWidgets('the chat run card renders a v2 turn as chat activity', (
    tester,
  ) async {
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final state = v2Timeline(AgentRunStatus.running);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          _emptyWorkspaceRevisions,
          ...overrides,
          ...runtimeActivityOverrides(
            rows: [
              assistantRow(
                1,
                '',
                calls: [
                  call('c1', 'terminal', {'command': 'ls'}),
                ],
              ),
            ],
          ),
          agentRunTimelineProvider(
            'run-41',
          ).overrideWith((_) => Stream.value(state)),
        ],
        child: const Scaffold(body: ChatAgentRunCard(runSyncId: 'run-41')),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(
      find.byKey(const ValueKey(RuntimeActivityKeys.section)),
      findsOneWidget,
    );
    // No workbench card, no legacy "extend +10 steps" or steps budget.
    expect(
      find.byKey(const ValueKey(ScenarioKeys.chatAgentRunCard)),
      findsNothing,
    );
    expect(find.text('Running a command'), findsWidgets);
  });

  testWidgets('the run detail sheet shows v2 vitals and every row', (
    tester,
  ) async {
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final repository = AgentRunRepository(db);
    final state = v2Timeline(
      AgentRunStatus.completed,
      reason: 'completed',
      resultMarkdown: 'Four-day weeks cut burnout.',
    );
    final withUsage = AgentRunTimelineState.fromRun(
      syncId: 'run-41',
      run: state.run!,
      steps: const [],
      permissionState: state.permissionState,
      metadata: {
        'agentRuntimeVersion': 2,
        'statusReason': 'completed',
        agentRunUsageMetadataKey: {
          'promptTokens': 1200,
          'completionTokens': 300,
          'cost': 0.0042,
        },
      },
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          _emptyWorkspaceRevisions,
          ...overrides,
          ...runtimeActivityOverrides(
            rows: [
              assistantRow(
                1,
                '',
                calls: [
                  call('c1', 'read_file', {'path': '/chat/a.md'}),
                ],
              ),
              toolRow(2, 'c1', 'read_file', '# A', secondsAfter: 1),
            ],
          ),
          agentRunDetailProvider(41).overrideWith(
            (_) => Stream.value(
              AgentRunDetailState.fromRun(repository, withUsage.run!),
            ),
          ),
          agentRunTimelineProvider(
            'run-41',
          ).overrideWith((_) => Stream.value(withUsage)),
        ],
        child: const Scaffold(body: AgentRunDetailSheet(runId: 41)),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(
      find.byKey(const ValueKey(RuntimeActivityKeys.detail)),
      findsOneWidget,
    );
    expect(find.byType(AgentRunTimeline), findsNothing);
    expect(find.textContaining('1500 TOKENS'), findsOneWidget);
    expect(find.textContaining(r'$0.0042'), findsOneWidget);
    expect(find.text('Read a.md'), findsOneWidget);
    expect(find.text('Four-day weeks cut burnout.'), findsOneWidget);
    // Drift closes its memory-link query on a zero timer; flush it before
    // the database is torn down.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(Duration.zero);
  });

  testWidgets('an instruction-file draft says what is at stake', (
    tester,
  ) async {
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final draft = AgentExternalActionDraft.create(
      id: 'draft-1',
      confirmationToken: 'token-1',
      provider: 'workspace',
      actionType: AgentExternalActionType.instructionFileWrite,
      targetSummary: '/project/AGENTS.md',
      riskLevel: AgentExternalActionRiskLevel.critical,
      sanitizedPayloadSummary: 'Write an agent instruction file.',
      createdAt: DateTime.utc(2026, 9, 27, 10),
      expiresAt: DateTime.utc(2026, 9, 27, 10, 10),
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: overrides,
        child: Scaffold(
          body: SingleChildScrollView(
            child: AgentExternalActionDraftRow(runId: 41, draft: draft),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text("Change the agent's instructions?"), findsOneWidget);
    expect(
      find.textContaining('The agent wants to edit /project/AGENTS.md.'),
      findsOneWidget,
    );
    expect(
      find.textContaining('Write an agent instruction file.'),
      findsNothing,
    );
    expect(
      find.byKey(
        const ValueKey(
          '${ScenarioKeys.agentExternalActionConfirmButtonPrefix}.draft-1',
        ),
      ),
      findsOneWidget,
    );
  });
}
