// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_timeline.dart';

import '../_harness/scenario_harness.dart';
import 'agent_scenario_helpers.dart';

void main() {
  group('Agent cancel scenario', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets('cancels a running agent run from the timeline', (
      tester,
    ) async {
      String? cancelledRun;

      await pumpScreen(
        tester,
        child: Scaffold(
          body: AgentRunTimeline(
            runSyncId: 'run-1',
            onCancelRequested: (syncId) async => cancelledRun = syncId,
          ),
        ),
        overrides: scenarioTimelineOverrides(
          scenarioTimelineState(AgentRunFeatureStatus.running),
        ),
      );
      expectScreenRendered(tester, screenName: 'Agent cancel');
      expectKey(ScenarioKeys.agentRunTimelineRoot);

      await tapByKey(tester, ScenarioKeys.agentRunCancelButton);
      // Stop is confirmation-gated since P107.
      expectKey(ScenarioKeys.agentRunStopConfirmDialog);
      await tester.tap(find.byType(FilledButton).last);
      await tester.pump();
      await tester.pump();
      expect(cancelledRun, 'run-1');
      await drainAnimations(tester);
    });
  });
}
