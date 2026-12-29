// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_artifacts_provider.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_artifact_browser_sheet.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';

import '../_harness/scenario_harness.dart';
import 'agent_scenario_helpers.dart';

void main() {
  group('Agent artifact browser scenario', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets('opens previews and exports an artifact', (tester) async {
      final artifact = scenarioArtifactEntry(
        id: 9,
        fileName: 'summary.md',
        isGenerated: true,
      );
      final fake = ScenarioArtifactActions(
        [artifact],
        previews: {9: scenarioArtifactPreview(artifact, text: '# Summary')},
      );
      addTearDown(fake.dispose);

      await pumpScreen(
        tester,
        child: Scaffold(body: AgentArtifactBrowserSheet(run: scenarioRun())),
        overrides: [
          agentArtifactEntriesProvider.overrideWith((_, _) => fake.watch()),
          agentArtifactsControllerProvider.overrideWithValue(fake),
        ],
      );
      expectScreenRendered(tester, screenName: 'Agent artifact browser');
      expectKey(ScenarioKeys.agentArtifactBrowserSheet);
      expect(find.text('summary.md'), findsOneWidget);

      await tapByKey(tester, '${ScenarioKeys.agentArtifactExportPrefix}.9');
      await tapByKey(tester, ScenarioKeys.agentArtifactExportConfirmButton);
      expect(fake.exportedIds, contains(9));

      await tapByKey(tester, '${ScenarioKeys.agentArtifactOpenPrefix}.9');
      expectKey(ScenarioKeys.agentArtifactPreviewSheet);
      // Rendered markdown is the default: the heading renders without the
      // leading '#'. The raw view still shows the markdown source.
      expectKey(ScenarioKeys.agentArtifactPreviewRenderToggle);
      expect(find.textContaining('# Summary'), findsNothing);
      expect(find.textContaining('Summary'), findsWidgets);
      await tapByKey(tester, ScenarioKeys.agentArtifactPreviewRenderToggle);
      expect(find.textContaining('# Summary'), findsOneWidget);
      await tapByKey(tester, ScenarioKeys.agentArtifactPreviewRenderToggle);

      await tapByKey(tester, ScenarioKeys.agentArtifactCopyButton);
      await tapByKey(tester, ScenarioKeys.agentArtifactPreviewExportButton);
      await tapByKey(tester, ScenarioKeys.agentArtifactExportConfirmButton);
      expect(fake.exportedIds.where((id) => id == 9), hasLength(2));
      final container = ProviderScope.containerOf(
        tester.element(find.byType(AgentArtifactBrowserSheet)),
      );
      await tapByKey(tester, ScenarioKeys.agentArtifactPreviewQuoteButton);
      expect(
        container.read(composerInsertProvider),
        '> # Summary\n> — summary.md',
      );
      await drainAnimations(tester);
    });
  });
}
