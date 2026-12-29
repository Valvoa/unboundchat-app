// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_memory_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_history_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/agent_live_trace.dart';
import 'package:unboundchat/features/chat/presentation/widgets/research_progress_section.dart';

import '../../helpers/test_app.dart';

void main() {
  setUp(() async {
    await initTestPreferences();
  });

  testWidgets('renders legacy researchLog messages without run detail action', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(
          body: ResearchProgressSection(
            researchLog: 'Legacy research log',
            stepCount: 2,
            sourceCount: 3,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    expect(find.text('Research'), findsOneWidget);
    expect(find.byTooltip('Open run'), findsNothing);

    await tester.tap(find.text('Research'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('Legacy research log'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('opens shared run detail sheet for linked research runs', (
    tester,
  ) async {
    final run = _run();

    await tester.pumpWidget(
      createTestApp(
        overrides: _overrides(run),
        child: Scaffold(
          body: ResearchProgressSection(
            researchLog: 'Research log',
            stepCount: 1,
            sourceCount: 1,
            agentRunSyncId: run.syncId,
            roundCount: 1,
            confidence: 75,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    await tester.tap(find.byTooltip('Open run'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    expect(find.text('Run detail'), findsOneWidget);
    expect(find.text('Agent research run'), findsAtLeastNWidgets(1));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('renders recipe-driven progress from agent run id only', (
    tester,
  ) async {
    final run = _run().copyWith(
      runType: 'agent_orchestrator',
      metadata: const Value('{"recipeBuiltInKey":"deep_research"}'),
    );

    await tester.pumpWidget(
      createTestApp(
        overrides: _overrides(run),
        child: Scaffold(
          body: ResearchProgressSection(agentRunSyncId: run.syncId),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    expect(find.text('Research'), findsOneWidget);
    expect(find.byTooltip('Open run'), findsOneWidget);

    await tester.tap(find.text('Research'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentRunTimelineRoot)),
      findsOneWidget,
    );
    expect(find.text('Legacy research log'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('run-linked research can refine without originalQuery metadata', (
    tester,
  ) async {
    final run = _run();
    String? refinementText;

    await tester.pumpWidget(
      createTestApp(
        overrides: _overrides(run),
        child: Scaffold(
          body: ResearchProgressSection(
            researchLog: 'Research log',
            stepCount: 1,
            sourceCount: 1,
            agentRunSyncId: run.syncId,
            roundCount: 1,
            confidence: 75,
            onRefineResearch: (refinement) => refinementText = refinement,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    await tester.tap(find.text('Research'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(find.text('Refine Research'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.enterText(find.byType(TextField), 'focus on newer sources');
    await tester.tap(find.widgetWithText(FilledButton, 'Refine'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    expect(refinementText, 'focus on newer sources');
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

List<Override> _overrides(AgentRun run) {
  return [
    agentRunLiveTraceProvider.overrideWith(
      (_, syncId) => Stream.value(AgentRunLiveTraceSnapshot.empty(syncId)),
    ),
    agentRunBySyncIdProvider.overrideWith((_, _) => Stream.value(run)),
    agentRunDetailProvider.overrideWith(
      (_, _) => Stream.value(
        AgentRunDetailState(
          run: run,
          status: AgentRunFeatureStatus.completed,
          permissionState: AgentPermissionState.empty,
          querySummary: null,
          queryByteCount: 24,
          safeError: null,
          parentRunSyncId: null,
          continuationKind: null,
          continuationSummary: null,
          refinementSummary: null,
          continuationState: null,
          continuationTextByteCount: null,
          copiedWorkspaceFileCount: null,
          copiedSourceCount: null,
        ),
      ),
    ),
    agentRunTimelineProvider.overrideWith(
      (_, _) => Stream.value(
        AgentRunTimelineState(
          syncId: run.syncId!,
          status: AgentRunFeatureStatus.completed,
          run: run,
          permissionState: AgentPermissionState.empty,
        ),
      ),
    ),
    agentRunSourcesProvider.overrideWith((_, _) => const Stream.empty()),
    agentRunWorkspaceFilesProvider.overrideWith((_, _) => const Stream.empty()),
    agentRunProjectFileRevisionsProvider.overrideWith(
      (_, _) => const Stream.empty(),
    ),
    agentMemoriesProvider.overrideWith(
      (_, _) => Stream.value(const <AgentMemory>[]),
    ),
  ];
}

AgentRun _run() {
  final now = DateTime(2026, 6, 8, 12);
  return AgentRun(
    id: 1,
    title: 'Agent research run',
    query: 'Agent research request (24 bytes)',
    runType: 'deep_research',
    status: AgentRunStatus.completed,
    createdAt: now,
    updatedAt: now,
    completedAt: now.add(const Duration(seconds: 4)),
    syncId: 'run-sync',
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}
