// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/code/code_cell_scope.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/features/agent/domain/agent_orchestrator_progress.dart';
import 'package:unboundchat/services/tools/tool_models.dart';

import '../../../../../helpers/test_database.dart';
import '../../../../../helpers/test_models.dart';

class _Executor implements AgentCapabilityExecutor {
  int calls = 0;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'v2_test_write',
    description: 'Write a test record.',
    parameters: {'type': 'object'},
    requiredPermissionCategory: AgentPermissionCategory.workspaceArtifactWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    calls++;
    return AgentCapabilityResult.ok({'written': true});
  }
}

void main() {
  for (final outcome in ['expiry', 'cell_expiry', 'allow', 'deny', 'cancel']) {
    test('cell permission wait $outcome keeps writes gated', () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final runs = AgentRunRepository(db);
      var now = DateTime.utc(2026, 9, 20);
      final permissions = AgentPermissionService(runs, clock: () => now);
      final executor = _Executor();
      final kernel = AgentCapabilityKernel(
        [executor],
        runRepository: runs,
        permissionService: permissions,
      );
      final service = AgentOrchestratorService(
        runRepository: runs,
        permissionClock: () => now,
      );
      final run = await runs.createRun(
        query: 'Write',
        title: 'Bridge',
        runType: 'agent_v2',
        metadata: {
          agentPermissionsMetadataKey: AgentChatSettings(
            permissionModes: {
              AgentPermissionCategory.workspaceArtifactWrite:
                  AgentPermissionMode.askFirst,
            },
          ).toPermissionState().toJson(),
        },
      );
      await runs.updateRun(id: run.id, status: AgentRunStatus.running);
      final parent = AgentRunCancellationToken(
        runId: run.id,
        syncId: run.syncId!,
        initialMaxToolIterations: 10,
      );
      final token = CodeCellCancellationToken(parent);
      addTearDown(() async {
        token.cancel();
        await token.dispose();
      });

      final execution = service.runtimeV2Invoke(
        run: run,
        model: testModelGpt4o,
        kernel: kernel,
        scope: AgentCapabilityExecutionScope(
          runtimeTier: AgentCapabilityTier.agent,
          advertisedCapabilityNames: {'v2_test_write'},
        ),
        kernelToolCall: const ToolCall(
          id: 'call-1',
          name: 'v2_test_write',
          arguments: {},
        ).toJson(),
        token: token,
        trustedUrlFetchHosts: const {},
        pauseContinuation: () => {
          'version': 2,
          'pendingTools': [
            const ToolCall(
              id: 'call-1',
              name: 'v2_test_write',
              arguments: {},
            ).toJson(),
          ],
        },
      );
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (await runs.pauses.get(run.id) == null) {
        if (DateTime.now().isAfter(deadline)) {
          fail('Approval pause did not open');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(executor.calls, 0);

      if (outcome == 'cell_expiry') {
        await token.dispose();
      } else if (outcome == 'expiry') {
        now = now.add(const Duration(days: 2));
        await service.recheckPermissionWaits();
      } else if (outcome == 'allow') {
        final update = await permissions.allowOnceForRun(
          runId: run.id,
          category: AgentPermissionCategory.workspaceArtifactWrite,
        );
        expect(update.applied, isTrue);
      } else if (outcome == 'deny') {
        await permissions.denyForRun(
          runId: run.id,
          category: AgentPermissionCategory.workspaceArtifactWrite,
        );
      } else {
        token.cancel();
      }
      if (outcome == 'allow' || outcome == 'deny') {
        final result = await execution.timeout(const Duration(seconds: 2));
        expect(result.hasError, outcome == 'deny');
        expect(executor.calls, outcome == 'allow' ? 1 : 0);
      } else {
        await expectLater(
          execution.timeout(const Duration(seconds: 2)),
          throwsA(isA<AgentRunCancelledException>()),
        );
      }
      final stored = await runs.getRun(run.id);
      if (outcome == 'expiry') {
        expect(stored.status, AgentRunStatus.cancelled);
        expect(
          runs.decodeMetadata(stored.metadata)['statusReason'],
          AgentRunLifecycle.permissionWaitExpired,
        );
      }
      if (outcome == 'cell_expiry') {
        expect(parent.isCancelled, false);
        expect(stored.status, AgentRunStatus.running);
        expect(
          (await runs.getSteps(run.id))
              .where(
                (step) =>
                    step.title ==
                    AgentOrchestratorProgress.waitingForPermission,
              )
              .every((step) => step.status == AgentRunStepStatus.skipped),
          true,
        );
        expect(
          AgentPermissionState.fromRunMetadata(
            runs.decodeMetadata(stored.metadata),
          ).pendingRequests,
          isEmpty,
        );
        expect(
          stored.progressLabel,
          isNot(AgentOrchestratorProgress.waitingForPermission),
        );
        expect(await runs.pauses.get(run.id), isNull);
      }
      if (outcome == 'cancel' || outcome == 'expiry') {
        expect(parent.isCancelled, true);
      }
      expect(executor.calls, outcome == 'allow' ? 1 : 0);
    });
  }
}
