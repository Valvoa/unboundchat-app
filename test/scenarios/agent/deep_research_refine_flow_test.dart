// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/chat/presentation/widgets/research_progress_section.dart';

import '../_harness/scenario_harness.dart';
import 'agent_scenario_helpers.dart';

void main() {
  group('Deep Research refine scenario', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets('opens the refine entry point for a linked research run', (
      tester,
    ) async {
      final run = scenarioRun(
        id: 1,
        syncId: 'research-run',
        title: 'Agent research run',
        runType: 'agent_orchestrator',
        status: AgentRunStatus.completed,
      );
      String? refinement;

      await pumpScreen(
        tester,
        child: Scaffold(
          body: ResearchProgressSection(
            agentRunSyncId: run.syncId,
            onRefineResearch: (value) => refinement = value,
          ),
        ),
        overrides: [
          agentRunBySyncIdProvider.overrideWith((_, _) => Stream.value(run)),
          ...scenarioTimelineOverrides(
            AgentRunTimelineState(
              syncId: run.syncId!,
              run: run,
              status: AgentRunFeatureStatus.completed,
            ),
          ),
        ],
      );
      expectScreenRendered(tester, screenName: 'Deep Research refine');

      await tester.tap(find.text('Research'));
      await tester.pump(const Duration(seconds: 1));
      final refineButton = find.byKey(
        const ValueKey(ScenarioKeys.deepResearchRefineButton),
      );
      await tester.ensureVisible(refineButton);
      await tester.pump(const Duration(milliseconds: 50));
      tester.widget<OutlinedButton>(refineButton).onPressed!();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.enterText(find.byType(TextField), 'focus on fresh sources');
      await tester.tap(find.widgetWithText(FilledButton, 'Refine'));
      await tester.pump(const Duration(milliseconds: 100));

      expect(refinement, 'focus on fresh sources');
      await drainAnimations(tester);
    });
  });
}
