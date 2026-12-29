// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_timeline.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';

import '../_harness/scenario_harness.dart';
import 'agent_scenario_helpers.dart';

void main() {
  group('Agent permission prompt scenario', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets('allows and denies pending permissions by stable keys', (
      tester,
    ) async {
      final (overrides: overrides, db: db) = createTestOverrides();
      final permissionActions = ScenarioPermissionActions(
        AgentPermissionService(AgentRunRepository(db)),
      );
      final state = scenarioTimelineState(
        AgentRunFeatureStatus.waitingForPermission,
        permissionState: AgentPermissionState(
          pendingRequests: [
            AgentPermissionRequest(
              category: AgentPermissionCategory.workspaceContentRead,
              capabilityName: 'agent_workspace_read_file',
              requestedAt: DateTime(2026, 6, 8, 12),
            ),
            AgentPermissionRequest(
              category: AgentPermissionCategory.urlFetch,
              capabilityName: 'agent_url_fetch',
              requestedAt: DateTime(2026, 6, 8, 12),
              scope: 'docs.example',
            ),
          ],
        ),
      );

      try {
        await pumpScreen(
          tester,
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
          overrides: [
            ...overrides,
            ...scenarioTimelineOverrides(state),
            agentRunPermissionActionsProvider.overrideWithValue(
              permissionActions,
            ),
          ],
        );
        expectScreenRendered(tester, screenName: 'Agent permission prompt');
        expect(find.text('docs.example'), findsOneWidget);
        expect(find.text('Allow this request for this task'), findsNWidgets(2));
        expect(find.text('Permissions…'), findsNWidgets(2));

        await tapByKey(
          tester,
          '${ScenarioKeys.agentPermissionAllowButtonPrefix}.'
          '${AgentPermissionCategory.workspaceContentRead.jsonName}',
        );
        final denyKey = ValueKey(
          '${ScenarioKeys.agentPermissionDenyButtonPrefix}.'
          '${AgentPermissionCategory.urlFetch.jsonName}',
        );
        await tester.ensureVisible(find.byKey(denyKey));
        await tester.pumpAndSettle();
        await tapByKey(tester, denyKey.value);

        expect(
          permissionActions.allowed,
          contains(
            '1:${AgentPermissionCategory.workspaceContentRead.jsonName}',
          ),
        );
        expect(
          permissionActions.denied,
          contains(
            '1:${AgentPermissionCategory.urlFetch.jsonName}:docs.example',
          ),
        );
        await drainAnimations(tester);
      } finally {
        await db.close();
      }
    });

    testWidgets('attached project writes still require ask-first approval', (
      tester,
    ) async {
      final (overrides: overrides, db: db) = createTestOverrides();
      final repository = AgentRunRepository(db);
      final permissionService = AgentPermissionService(repository);
      final permissionActions = ScenarioPermissionActions(permissionService);
      const capability = AgentCapabilityDefinition(
        name: 'agent_project_write_file',
        description: 'Write a file to the attached project.',
        parameters: {'type': 'object'},
        requiredPermissionCategory: AgentPermissionCategory.projectVaultWrite,
        purity: AgentCapabilityPurity.sideEffecting,
        costClass: AgentCapabilityCostClass.moderate,
      );

      try {
        final run = await repository.createRun(
          query: 'Update the project file',
          title: 'Project write approval',
          metadata: {
            'attachedProjectId': 42,
            agentPermissionsMetadataKey: const AgentPermissionState(
              askFirst: {AgentPermissionCategory.projectVaultWrite},
            ).toJson(),
          },
        );
        final check = permissionService.check(run: run, capability: capability);
        expect(check.decision, AgentPermissionDecision.needsConfirmation);
        final updated = await permissionService.requestConfirmation(
          run: run,
          capability: capability,
          category: check.category,
        );
        final permissionState = AgentPermissionState.fromRunMetadata(
          repository.decodeMetadata(updated.metadata),
        );
        final state = scenarioTimelineState(
          AgentRunFeatureStatus.waitingForPermission,
          permissionState: permissionState,
        );

        await pumpScreen(
          tester,
          child: const Scaffold(body: AgentRunTimeline(runSyncId: 'run-1')),
          overrides: [
            ...overrides,
            ...scenarioTimelineOverrides(state),
            agentRunPermissionActionsProvider.overrideWithValue(
              permissionActions,
            ),
          ],
        );
        expectScreenRendered(
          tester,
          screenName: 'Attached project write permission prompt',
        );

        await tapByKey(
          tester,
          '${ScenarioKeys.agentPermissionAllowButtonPrefix}.'
          '${AgentPermissionCategory.projectVaultWrite.jsonName}',
        );
        expect(
          permissionActions.allowed,
          contains(
            '${run.id}:'
            '${AgentPermissionCategory.projectVaultWrite.jsonName}',
          ),
        );
        await drainAnimations(tester);
      } finally {
        await db.close();
      }
    });
  });
}
