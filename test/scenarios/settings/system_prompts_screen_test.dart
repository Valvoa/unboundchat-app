// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/assistant_hub/presentation/screens/assistant_hub_screen.dart';
import 'package:unboundchat/features/agent/data/providers/agent_memory_provider.dart';

import '../_harness/scenario_harness.dart';

void main() {
  group('Assistant hub personas scenario', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets('renders without crash and has no missing-l10n markers', (
      tester,
    ) async {
      final (overrides: overrides, db: _) = createTestOverrides();
      await renderAndAssertHealthy(
        tester,
        child: const AssistantHubScreen(initialTab: AssistantHubTab.personas),
        overrides: [
          ...overrides,
          ...streamOverrides(),
          agentMemoriesProvider.overrideWith((_, _) => Stream.value(const [])),
        ],
        screenName: 'AssistantHubScreen personas',
      );
    });
  });
}
