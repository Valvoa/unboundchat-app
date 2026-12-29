// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart'
    show AsyncData, ProviderScope;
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
import 'package:unboundchat/features/agent/domain/agent_browser_recovery.dart';
import 'package:unboundchat/features/agent/domain/agent_live_trace.dart';
import 'package:unboundchat/features/agent/presentation/widgets/browser_live/agent_browser_live_panel.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_agent_run_card.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart'
    show AgentRunProjectFileRevision;

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import 'agent_browser_test_fakes.dart';

enum _PanelState { driving, takeover, recovery }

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
      final suffix = '${brightness.name}_${formFactor.name}';

      testWidgets('$suffix live browser tile golden', (tester) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await initTestPreferences();
        final thumbnail = samplePageThumbnail();
        final controls = FakeAgentBrowserControls(
          initial: sampleLiveState(thumbnail: thumbnail, loading: true),
        );
        final state = _timeline(AgentRunFeatureStatus.running);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [..._runOverrides(state), ...controls.staticOverrides(41)],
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
                  child: const ChatAgentRunCard(runSyncId: 'run-golden'),
                ),
              ),
            ),
          ),
        );
        await _precache(tester, thumbnail);
        expect(
          find.byKey(const ValueKey(ScenarioKeys.agentBrowserLiveTile)),
          findsOneWidget,
        );
        _expectSettledWorkspaceRevisions(tester, state.run!);
        final card = find.byKey(const ValueKey(ScenarioKeys.chatAgentRunCard));
        await expectLater(
          card,
          matchesGoldenFile('goldens/agent_browser_tile_$suffix.png'),
        );
      });

      for (final panelState in _PanelState.values) {
        testWidgets('$suffix live browser panel ${panelState.name} golden', (
          tester,
        ) async {
          prepareDesignGoldenViewport(tester, formFactor);
          await initTestPreferences();
          final controls = FakeAgentBrowserControls(
            initial: sampleLiveState(
              inTakeover: panelState != _PanelState.driving,
              loading: panelState == _PanelState.driving,
              url: panelState == _PanelState.recovery
                  ? 'https://www.northwind-outfitters.com/sign-in'
                  : 'https://www.northwind-outfitters.com/account/orders',
            ),
            view: const FakeLivePage(),
            pageSize: formFactor.isDesktop
                ? const Size(1280, 900)
                : const Size(412, 915),
          );
          final state = _timeline(
            panelState == _PanelState.recovery
                ? AgentRunFeatureStatus.browserRecoveryNeeded
                : AgentRunFeatureStatus.running,
            recovery: panelState == _PanelState.recovery
                ? AgentBrowserRecovery.pending(
                    id: 'login-1',
                    reason: AgentBrowserBlockedReason.loginRequired,
                    action: AgentBrowserRecoveryAction.openBrowser,
                    sessionId: 'browser-session-1',
                    host: 'www.northwind-outfitters.com',
                    createdAt: DateTime.utc(2026, 9, 27, 10),
                  )
                : null,
          );
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            overrides: [
              ..._runOverrides(state),
              ...controls.staticOverrides(41),
            ],
            home: Scaffold(
              body: Builder(
                builder: (context) => Center(
                  child: TextButton(
                    onPressed: () => showAgentBrowserLivePanel(
                      context: context,
                      runSyncId: 'run-golden',
                      runId: 41,
                    ),
                    child: const Text('open'),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('open'));
          for (var i = 0; i < 4; i++) {
            await tester.pump(const Duration(milliseconds: 10));
          }
          expect(
            find.byKey(const ValueKey(ScenarioKeys.agentBrowserLivePanel)),
            findsOneWidget,
          );
          await expectLater(
            find.byType(MaterialApp),
            matchesGoldenFile(
              'goldens/agent_browser_panel_${panelState.name}_$suffix.png',
            ),
          );
        });
      }
    }
  }
}

Future<void> _precache(WidgetTester tester, List<int> bytes) async {
  final context = tester.element(find.byType(ChatAgentRunCard));
  await tester.runAsync(() async {
    for (final image in find.byType(Image).evaluate()) {
      final provider = (image.widget as Image).image;
      await precacheImage(provider, context);
    }
  });
  for (var i = 0; i < 3; i++) {
    await tester.pump(const Duration(milliseconds: 10));
  }
}

List<Override> _runOverrides(AgentRunTimelineState state) {
  final now = DateTime(2026, 9, 27, 10, 3);
  return [
    _settledWorkspaceRevisions(state.run!),
    agentRunPresentationNowProvider.overrideWithValue(now),
    agentRunBySyncIdProvider(
      'run-golden',
    ).overrideWithValue(AsyncData(state.run)),
    agentRunTimelineProvider('run-golden').overrideWithValue(AsyncData(state)),
    agentRunSourcesProvider(
      41,
    ).overrideWithValue(const AsyncData(<AgentRunSource>[])),
    agentRunWorkspaceFilesProvider(
      41,
    ).overrideWithValue(const AsyncData(<AgentWorkspaceFile>[])),
    agentRunProjectFileRevisionsProvider(
      41,
    ).overrideWithValue(const AsyncData(<AgentRunProjectFileRevision>[])),
    agentRunLiveTraceProvider('run-golden').overrideWithValue(
      AsyncData(
        state.status == AgentRunFeatureStatus.running
            ? AgentRunLiveTraceSnapshot(
                runSyncId: 'run-golden',
                updatedAt: now,
                entries: [
                  AgentRunLiveTraceEntry(
                    id: 'trace-browse',
                    action: 'agent_browser_click',
                    capability: 'agent_browser_click',
                    status: AgentLiveTraceStatus.running,
                    startedAt: now.subtract(const Duration(seconds: 4)),
                    parameters: const {},
                  ),
                ],
              )
            : AgentRunLiveTraceSnapshot.empty('run-golden'),
      ),
    ),
  ];
}

AgentRunTimelineState _timeline(
  AgentRunFeatureStatus status, {
  AgentBrowserRecovery? recovery,
}) {
  final createdAt = DateTime(2026, 9, 27, 10);
  return AgentRunTimelineState(
    syncId: 'run-golden',
    status: status,
    run: AgentRun(
      id: 41,
      title: 'Find my last order and its delivery date',
      query: 'Agent request',
      runType: 'agent_orchestrator',
      status: AgentRunStatus.running,
      metadata: jsonEncode({'toolIterationsUsed': 4, 'maxToolIterations': 20}),
      progressLabel: 'Opening the order history',
      createdAt: createdAt,
      updatedAt: createdAt,
      syncId: 'run-golden',
      localRevision: 0,
      pendingSync: false,
      isDeleted: false,
    ),
    steps: [
      for (final (index, capability, status) in const [
        (1, 'agent_browser_open', AgentRunStepStatus.completed),
        (2, 'agent_browser_snapshot', AgentRunStepStatus.completed),
        (3, 'agent_browser_click', AgentRunStepStatus.running),
      ])
        AgentRunStep(
          id: index,
          runId: 41,
          stepIndex: index,
          title: capability,
          capability: capability,
          status: status,
          outputJson:
              '{"permissionDecision":"notRequired","resultKeys":["ok"]}',
          startedAt: createdAt.add(Duration(seconds: index * 8)),
          completedAt: status == AgentRunStepStatus.completed
              ? createdAt.add(Duration(seconds: index * 8 + 5))
              : null,
          createdAt: createdAt,
          updatedAt: createdAt,
        ),
    ],
    browserRecovery: recovery,
  );
}
