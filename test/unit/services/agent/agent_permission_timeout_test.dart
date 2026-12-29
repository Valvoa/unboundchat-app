// SPDX-License-Identifier: MIT
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/background/background_streaming_service.dart';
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
import 'package:unboundchat/services/agent/runtime/code/code_cell_scope.dart';
import 'package:unboundchat/services/tools/tool_models.dart';

import '../../../helpers/test_database.dart';
import '../../../helpers/test_models.dart';

class _Lease extends Mock implements BackgroundStreamingLease {}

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
  for (final outcome in ['expiry', 'allow', 'deny', 'cancel']) {
    for (final mode in ['ordinary', 'code_cell', 'notice_failure']) {
      final codeCell = mode == 'code_cell';
      test(
        'v2 permission wait $outcome keeps writes gated mode=$mode',
        () async {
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
          final registry = AgentRunLifecycleRegistry();
          final service = AgentOrchestratorService(
            runRepository: runs,
            lifecycleRegistry: registry,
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
          final lease = _Lease();
          final waiting = <bool>[];
          var leaseReleases = 0;
          when(() => lease.setWaitingForApproval(any())).thenAnswer((
            call,
          ) async {
            final value = call.positionalArguments.single as bool;
            waiting.add(value);
            if (mode == 'notice_failure' && value) {
              throw StateError('notification unavailable');
            }
          });
          when(
            () => lease.release(showCompletionNotification: false),
          ).thenAnswer((_) async {
            leaseReleases++;
          });
          final rootToken = AgentRunCancellationToken(
            backgroundLease: lease,
            runId: run.id,
            syncId: run.syncId!,
            initialMaxToolIterations: 10,
          );
          if (codeCell) {
            registry.register(
              runId: run.id,
              syncId: run.syncId!,
              token: rootToken,
              completion: Future<void>.value(),
            );
          }
          final token = codeCell
              ? CodeCellCancellationToken(rootToken)
              : rootToken;
          addTearDown(() async {
            token.cancel();
            await token.dispose();
            if (codeCell) await rootToken.dispose();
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
          // Pause persistence precedes the background notification update.
          final protectionDeadline = DateTime.now().add(
            const Duration(seconds: 3),
          );
          while (waiting.isEmpty && leaseReleases == 0) {
            if (DateTime.now().isAfter(protectionDeadline)) {
              fail('Approval background state did not settle');
            }
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          expect(waiting, [true]);
          expect(leaseReleases, 0);
          expect(rootToken.backgroundLease, same(lease));
          expect(executor.calls, 0);

          if (outcome == 'expiry') {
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
          expect(waiting, [true, false]);
          final stored = await runs.getRun(run.id);
          if (outcome == 'expiry') {
            expect(stored.status, AgentRunStatus.cancelled);
            expect(
              runs.decodeMetadata(stored.metadata)['statusReason'],
              AgentRunLifecycle.permissionWaitExpired,
            );
          }
          expect(executor.calls, outcome == 'allow' ? 1 : 0);
        },
      );
    }
  }
}
