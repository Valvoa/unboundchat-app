// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_workspace_revisions_provider.dart';
import 'package:unboundchat/features/agent/presentation/widgets/workspace_run_revisions.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_history_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_failure_taxonomy.dart';
import 'package:unboundchat/features/agent/domain/agent_live_trace.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_agent_run_card.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_models.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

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

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      for (final state in _WorkbenchGoldenState.values) {
        testWidgets(
          '${brightness.name} ${formFactor.name} ${state.name} workbench golden',
          (tester) async {
            prepareDesignGoldenViewport(tester, formFactor);
            await initTestPreferences();
            final timeline = _timelineFor(state);

            await pumpDesignGolden(
              tester,
              brightness: brightness,
              formFactor: formFactor,
              overrides: _overridesFor(timeline, state),
              home: Scaffold(
                body: Align(
                  alignment: Alignment.topCenter,
                  child: SingleChildScrollView(
                    padding: EdgeInsets.symmetric(
                      horizontal: formFactor.isDesktop ? 32 : 12,
                      vertical: 24,
                    ),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 760),
                      child: ChatAgentRunCard(
                        runSyncId: 'run-golden',
                        onResume: (_, _) async {},
                      ),
                    ),
                  ),
                ),
              ),
            );
            for (var i = 0; i < 4; i++) {
              await tester.pump(const Duration(milliseconds: 10));
            }

            final card = find.byKey(
              const ValueKey(ScenarioKeys.chatAgentRunCard),
            );
            expect(card, findsOneWidget);
            _expectSettledWorkspaceRevisions(tester, timeline.run!);
            expect(find.text('Loading...'), findsNothing);
            expect(
              find.byKey(
                ValueKey(
                  state == _WorkbenchGoldenState.live
                      ? 'agent-workbench-live'
                      : state == _WorkbenchGoldenState.attention
                      ? 'agent-workbench-attention'
                      : 'agent-workbench-terminal',
                ),
              ),
              findsOneWidget,
            );

            await expectLater(
              card,
              matchesGoldenFile(
                'goldens/agent_workbench_${state.name}_${brightness.name}_${formFactor.name}.png',
              ),
            );
          },
        );
      }
    }
  }
}

enum _WorkbenchGoldenState { live, attention, terminal }

List<Override> _overridesFor(
  AgentRunTimelineState state,
  _WorkbenchGoldenState goldenState,
) {
  final now = DateTime(2026, 7, 13, 12, 4);
  return [
    _settledWorkspaceRevisions(state.run!),
    agentRunPresentationNowProvider.overrideWithValue(now),
    agentRunBySyncIdProvider(
      'run-golden',
    ).overrideWithValue(AsyncData(state.run)),
    agentRunTimelineProvider('run-golden').overrideWithValue(AsyncData(state)),
    agentRunSourcesProvider(state.run!.id).overrideWithValue(
      AsyncData(
        goldenState == _WorkbenchGoldenState.live
            ? _sources
            : const <AgentRunSource>[],
      ),
    ),
    agentRunWorkspaceFilesProvider(state.run!.id).overrideWithValue(
      AsyncData(
        goldenState == _WorkbenchGoldenState.live
            ? [_artifact]
            : const <AgentWorkspaceFile>[],
      ),
    ),
    agentRunProjectFileRevisionsProvider(
      state.run!.id,
    ).overrideWithValue(const AsyncData(<AgentRunProjectFileRevision>[])),
    agentRunLiveTraceProvider('run-golden').overrideWithValue(
      AsyncData(
        goldenState == _WorkbenchGoldenState.live
            ? AgentRunLiveTraceSnapshot(
                runSyncId: 'run-golden',
                updatedAt: now,
                entries: [
                  AgentRunLiveTraceEntry(
                    id: 'trace-search',
                    action: AgentOrchestratorProgress.searchingWeb,
                    capability: 'agent_web_search',
                    status: AgentLiveTraceStatus.running,
                    startedAt: now.subtract(const Duration(seconds: 8)),
                    parameters: const {
                      'query': 'four day workweek measured outcomes',
                    },
                  ),
                ],
              )
            : AgentRunLiveTraceSnapshot.empty('run-golden'),
      ),
    ),
  ];
}

AgentRunTimelineState _timelineFor(_WorkbenchGoldenState goldenState) {
  final status = switch (goldenState) {
    _WorkbenchGoldenState.live => AgentRunFeatureStatus.running,
    _WorkbenchGoldenState.attention =>
      AgentRunFeatureStatus.waitingForPermission,
    _WorkbenchGoldenState.terminal => AgentRunFeatureStatus.failed,
  };
  final run = _runFor(status);
  return AgentRunTimelineState(
    syncId: 'run-golden',
    status: status,
    run: run,
    steps: switch (goldenState) {
      _WorkbenchGoldenState.live => [
        _step(
          id: 1,
          title: 'Build research plan',
          capability: 'agent_plan',
          status: AgentRunStepStatus.completed,
        ),
        _step(
          id: 2,
          title: AgentOrchestratorProgress.searchingWeb,
          capability: 'agent_web_search',
          status: AgentRunStepStatus.running,
        ),
        _step(
          id: 3,
          title: 'Write the evidence brief',
          capability: 'agent_workspace_write_markdown_artifact',
          status: AgentRunStepStatus.queued,
        ),
      ],
      _WorkbenchGoldenState.attention => [
        _step(
          id: 1,
          title: 'Inspect public sources',
          capability: 'agent_web_search',
          status: AgentRunStepStatus.completed,
        ),
      ],
      _WorkbenchGoldenState.terminal => [
        _step(
          id: 1,
          title: 'Search OWASP guidance',
          capability: 'agent_web_search',
          status: AgentRunStepStatus.completed,
        ),
        _step(
          id: 2,
          title: 'Fetch source page',
          capability: 'agent_fetch_url',
          status: AgentRunStepStatus.failed,
        ),
      ],
    },
    permissionState: goldenState == _WorkbenchGoldenState.attention
        ? AgentPermissionState(
            pendingRequests: [
              AgentPermissionRequest(
                category: AgentPermissionCategory.urlFetch,
                capabilityName: 'agent_fetch_url',
                requestedAt: DateTime(2026, 7, 13, 12, 3),
              ),
            ],
          )
        : AgentPermissionState.empty,
    failureCategory: goldenState == _WorkbenchGoldenState.terminal
        ? AgentFailureCategory.network
        : null,
    safeMessage: goldenState == _WorkbenchGoldenState.terminal
        ? 'The source could not be reached.'
        : null,
  );
}

AgentRun _runFor(AgentRunFeatureStatus status) {
  final createdAt = DateTime(2026, 7, 13, 12);
  final terminal = status == AgentRunFeatureStatus.failed;
  final metadata = {
    'toolIterationsUsed': terminal ? 6 : 8,
    'maxToolIterations': 20,
    if (!terminal)
      'agentPlan': {
        'goal': 'Produce a balanced, cited recommendation',
        'steps': [
          {
            'title': 'Map the evidence',
            'successCriteria': 'Major studies and limitations are represented',
            'status': 'done',
          },
          {
            'title': 'Compare outcomes',
            'successCriteria': 'Measured results are separated from opinion',
            'status': 'pending',
          },
          {
            'title': 'Draft recommendation',
            'successCriteria': 'The decision is practical for a 50-person team',
            'status': 'pending',
          },
        ],
      },
    if (terminal) 'failureCategory': 'network',
  };
  return AgentRun(
    id: 41,
    title: terminal
        ? 'OWASP security checklist'
        : 'Four-day workweek evidence brief',
    query: 'Research and produce a cited brief.',
    runType: 'agent_orchestrator',
    status: terminal ? AgentRunStatus.failed : AgentRunStatus.running,
    errorMessage: terminal ? 'The source could not be reached.' : null,
    metadata: jsonEncode(metadata),
    progressLabel: status == AgentRunFeatureStatus.waitingForPermission
        ? 'Waiting for permission to read a source'
        : 'Comparing measured outcomes across six sources',
    createdAt: createdAt,
    updatedAt: DateTime(2026, 7, 13, 12, 4),
    completedAt: terminal ? DateTime(2026, 7, 13, 12, 4) : null,
    syncId: 'run-golden',
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}

AgentRunStep _step({
  required int id,
  required String title,
  required String capability,
  required AgentRunStepStatus status,
}) {
  final startedAt = DateTime(2026, 7, 13, 12, id);
  return AgentRunStep(
    id: id,
    runId: 41,
    stepIndex: id,
    title: title,
    capability: capability,
    status: status,
    outputJson: status == AgentRunStepStatus.failed
        ? '{"failureCategory":"network","safeResultFields":{"host":"owasp.org"}}'
        : '{"permissionDecision":"notRequired","resultKeys":["ok"]}',
    startedAt: status == AgentRunStepStatus.queued ? null : startedAt,
    completedAt: status == AgentRunStepStatus.completed
        ? startedAt.add(const Duration(seconds: 18))
        : null,
    createdAt: startedAt,
    updatedAt: startedAt,
  );
}

final _sources = [
  AgentRunSource(
    id: 1,
    runId: 41,
    url: 'https://example.com/research/four-day-week',
    title: 'Measured outcomes from a four-day workweek trial',
    snippet: 'A bounded source summary.',
    sourceKind: AgentRunSourceKind.web,
    createdAt: _goldenDate,
  ),
  AgentRunSource(
    id: 2,
    runId: 41,
    url: 'https://example.org/workplace/evidence',
    title: 'Workplace evidence review',
    sourceKind: AgentRunSourceKind.web,
    createdAt: _goldenDate,
  ),
];

final _artifact = AgentWorkspaceFile(
  id: 7,
  runId: 41,
  filePath: '/tmp/four_day_week_brief.md',
  fileName: 'four_day_week_brief.md',
  kind: AgentWorkspaceFileKind.artifact,
  fileSize: 16384,
  mimeType: 'text/markdown',
  extractedText: '# Four-day workweek brief',
  createdAt: _goldenDate,
  updatedAt: _goldenDate,
  localRevision: 0,
  pendingSync: false,
  isDeleted: false,
);

final _goldenDate = DateTime(2026, 7, 13, 12);
