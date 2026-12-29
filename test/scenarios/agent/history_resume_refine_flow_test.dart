// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_history_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_history_sheet.dart';

import '../_harness/scenario_harness.dart';
import 'agent_scenario_helpers.dart';

void main() {
  group('Agent history read-only scenario', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets('history is a read-only list without continue or refine', (
      tester,
    ) async {
      await pumpScreen(
        tester,
        child: const Scaffold(body: AgentRunHistorySheet(conversationId: 1)),
        overrides: [
          agentConversationRunHistoryProvider.overrideWith(
            (_, _) => Stream.value([
              scenarioHistoryEntry(2, AgentRunFeatureStatus.completed),
            ]),
          ),
        ],
      );
      expectScreenRendered(tester, screenName: 'Agent history');
      expectKey(ScenarioKeys.agentRunHistorySheet);
      expectKey(ScenarioKeys.agentRunHistoryOpenButton);

      // Continue-in-new-run and refine were removed: the only actions left
      // on a completed run are opening the detail sheet.
      expect(find.byType(FilledButton), findsNothing);
      expect(
        find.byKey(const ValueKey(ScenarioKeys.agentRunHistoryCancelButton)),
        findsNothing,
      );
      await drainAnimations(tester);
    });
  });
}
