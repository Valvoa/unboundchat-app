// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_workspace_files_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_workspace_files_sheet.dart';

import '../_harness/scenario_harness.dart';
import 'agent_scenario_helpers.dart';

void main() {
  group('Agent workspace file scenario', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets('uploads lists and previews a workspace file', (tester) async {
      final upload = scenarioWorkspaceEntry(id: 7, fileName: 'brief.txt');
      final fake = ScenarioWorkspaceActions(
        const [],
        uploadEntry: upload,
        previews: const {
          7: AgentWorkspaceFilePreview(
            fileName: 'brief.txt',
            status: AgentWorkspaceExtractionStatus.extracted,
            text: 'Safe workspace preview',
            isTruncated: false,
          ),
        },
      );
      addTearDown(fake.dispose);

      await pumpScreen(
        tester,
        child: Scaffold(body: AgentWorkspaceFilesSheet(run: scenarioRun())),
        overrides: [
          agentWorkspaceFileEntriesProvider.overrideWith((_, _) {
            return fake.watch();
          }),
          agentWorkspaceFilesControllerProvider.overrideWithValue(fake),
        ],
      );
      expectScreenRendered(tester, screenName: 'Agent workspace files');
      expectKey(ScenarioKeys.agentWorkspaceFilesSheet);

      await tapByKey(tester, ScenarioKeys.agentWorkspaceFilesAddButton);
      expect(find.text('brief.txt'), findsOneWidget);
      expectKey('${ScenarioKeys.agentWorkspaceFilePreviewPrefix}.7');

      await tapByKey(
        tester,
        '${ScenarioKeys.agentWorkspaceFilePreviewPrefix}.7',
      );
      expectKey(ScenarioKeys.agentWorkspaceFilePreviewSheet);
      expect(find.textContaining('Safe workspace preview'), findsOneWidget);
      expect(find.textContaining(r'C:\Users'), findsNothing);
      await drainAnimations(tester);
    });
  });
}
