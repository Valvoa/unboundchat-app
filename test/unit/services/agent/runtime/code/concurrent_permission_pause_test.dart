// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:unboundchat/core/database/database.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_pause_repository.dart';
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
import '../../../../../helpers/service_failure_logs.dart';
import '../../../../../helpers/test_models.dart';

class _GatedRuns extends AgentRunRepository {
  _GatedRuns(super.db);
  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  Future<AgentRunStep> createNextStep({
    required int runId,
    required String title,
    String? detail,
    String? capability,
    AgentRunStepStatus status = AgentRunStepStatus.queued,
    Map<String, dynamic>? input,
    Map<String, dynamic>? output,
    String? errorMessage,
    bool markStarted = false,
    bool markCompleted = false,
  }) async {
    if (title == AgentOrchestratorProgress.waitingForPermission &&
        !entered.isCompleted) {
      entered.complete();
      await release.future;
    }
    return super.createNextStep(
      runId: runId,
      title: title,
      detail: detail,
      capability: capability,
      status: status,
      input: input,
      output: output,
      errorMessage: errorMessage,
      markStarted: markStarted,
      markCompleted: markCompleted,
    );
  }
}

class _Executor implements AgentCapabilityExecutor {
  _Executor(this.name, this.category, {this.gated = false});
  final String name;
  final AgentPermissionCategory category;
  final bool gated;
  final entered = Completer<void>();
  final release = Completer<void>();
  @override
  AgentCapabilityDefinition get definition => AgentCapabilityDefinition(
    name: name,
    description: 'Test',
    parameters: const {'type': 'object'},
    requiredPermissionCategory: category,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
  );
  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    if (!entered.isCompleted) entered.complete();
    if (gated) await release.future;
    return AgentCapabilityResult.ok({'done': true});
  }
}

void main() {
  for (final mode in [
    'before',
    'overlap',
    'two_waits',
    'cancel_queued',
    'conflict',
  ]) {
    final siblingFinishesFirst = mode == 'before';
    final queued = mode == 'two_waits' || mode == 'cancel_queued';
    test('overlapping RPC keeps its own pause, sibling finishes first: '
        '$mode', () async {
      final logs = captureServiceFailureLogs();
      final db = createTestDatabase();
      addTearDown(db.close);
      final runs = _GatedRuns(db);
      final permissions = AgentPermissionService(runs);
      final writer = _Executor(
        'v2_test_write',
        AgentPermissionCategory.workspaceArtifactWrite,
        gated: mode == 'two_waits',
      );
      final reader = _Executor(
        'v2_test_read',
        queued
            ? AgentPermissionCategory.projectVaultWrite
            : AgentPermissionCategory.workspaceMetadataList,
        gated: true,
      );
      final kernel = AgentCapabilityKernel(
        [writer, reader],
        runRepository: runs,
        permissionService: permissions,
      );
      final service = AgentOrchestratorService(runRepository: runs);
      final run = await runs.createRun(
        query: 'Test',
        title: 'Test',
        runType: 'agent_v2',
        metadata: {
          agentPermissionsMetadataKey: AgentChatSettings(
            permissionModes: {
              AgentPermissionCategory.workspaceArtifactWrite:
                  AgentPermissionMode.askFirst,
              AgentPermissionCategory.workspaceMetadataList: queued
                  ? AgentPermissionMode.askFirst
                  : AgentPermissionMode.automatic,
            },
          ).toPermissionState().toJson(),
        },
      );
      final tokens = List.generate(
        2,
        (_) => AgentRunCancellationToken(
          runId: run.id,
          syncId: run.syncId!,
          initialMaxToolIterations: 10,
        ),
      );
      final pending = <Future<void>>[];
      final waiting = List.generate(2, (_) => Completer<void>());
      addTearDown(() async {
        if (!runs.release.isCompleted) runs.release.complete();
        if (!reader.release.isCompleted) reader.release.complete();
        if (!writer.release.isCompleted) writer.release.complete();
        for (final token in tokens) {
          token.cancel();
        }
        await Future.wait(pending);
        for (final token in tokens) {
          await token.dispose();
        }
      });
      Future<AgentCapabilityResult> invoke(int index, String name) {
        final call = ToolCall(
          id: 'rpc-$index',
          name: name,
          arguments: const {},
        );
        final future = service.runtimeV2Invoke(
          run: run,
          model: testModelGpt4o,
          kernel: kernel,
          scope: AgentCapabilityExecutionScope(
            runtimeTier: AgentCapabilityTier.agent,
            advertisedCapabilityNames: {'v2_test_write', 'v2_test_read'},
          ),
          kernelToolCall: call.toJson(),
          token: tokens[index],
          trustedUrlFetchHosts: const {},
          permissionWaitObserver: (active) {
            if (active && !waiting[index].isCompleted) {
              waiting[index].complete();
            }
          },
          pauseContinuation: () => {
            'version': 2,
            'pendingTools': [call.toJson()],
          },
        );
        pending.add(
          future.then<void>(
            (_) {},
            onError: (Object error) {
              expect(error, isA<AgentRunCancelledException>());
            },
          ),
        );
        return future;
      }

      unawaited(invoke(0, 'v2_test_write'));
      await runs.entered.future;
      final sibling = invoke(1, 'v2_test_read');
      if (queued) {
        await waiting[1].future.timeout(const Duration(seconds: 3));
      } else {
        await reader.entered.future.timeout(const Duration(seconds: 3));
      }
      if (siblingFinishesFirst) {
        reader.release.complete();
        await sibling;
      }
      if (mode == 'conflict') {
        reader.release.complete();
        await sibling;
        final digest = AgentPauseRepository.digestArguments({});
        await runs.pauses.save(
          AgentPauseRecord(
            runId: run.id,
            accountNamespace: 'guest',
            capability: 'v2_test_write',
            arguments: const {},
            argumentsDigest: digest,
            payloadDigest: digest,
            permissionCategory: 'workspace_artifact_write',
            permissionScope: null,
            deadline: DateTime.now().add(const Duration(days: 1)),
            stepId: 99,
            toolCallId: 'different-owner',
            continuation: const {'version': 2},
          ),
        );
        runs.release.complete();
        await pending[0];
        expectServiceFailureLog(
          logs,
          event: 'agent.runtime_observation.degraded',
          source: 'permission_wait_deadline',
        );
        expect(
          logs.join('\n'),
          contains('name=save_permission_pause_owner_changed'),
        );
        expect((await runs.pauses.get(run.id))?.toolCallId, 'different-owner');
        return;
      }
      runs.release.complete();
      AgentPauseRecord? pause;
      for (var i = 0; i < 100; i++) {
        pause = await runs.pauses.get(run.id);
        if (pause != null) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(pause, isNotNull);
      expect(pause!.toolCallId, 'rpc-0');
      expect(pause.isStructurallyValid, isTrue);
      if (!siblingFinishesFirst && !queued) {
        reader.release.complete();
        await sibling;
        expect((await runs.pauses.get(run.id))?.toolCallId, 'rpc-0');
      }
      if (mode == 'cancel_queued') {
        tokens[1].cancel();
        await pending[1];
        expect((await runs.pauses.get(run.id))?.toolCallId, 'rpc-0');
      }
      await permissions.allowOnceForRun(
        runId: run.id,
        category: AgentPermissionCategory.workspaceArtifactWrite,
      );
      if (mode == 'two_waits') {
        await writer.entered.future.timeout(const Duration(seconds: 3));
        for (var i = 0; i < 100; i++) {
          pause = await runs.pauses.get(run.id);
          if (pause?.toolCallId == 'rpc-1') break;
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(pause?.toolCallId, 'rpc-1');
        expect(pause?.isStructurallyValid, isTrue);
        writer.release.complete();
        await pending[0];
        // Finishing the earlier approved effect cannot delete the later wait.
        expect((await runs.pauses.get(run.id))?.toolCallId, 'rpc-1');
        await permissions.allowOnceForRun(
          runId: run.id,
          category: AgentPermissionCategory.projectVaultWrite,
        );
        reader.release.complete();
      }
      await Future.wait(pending);
      expect(await runs.pauses.get(run.id), isNull);
    });
  }
}
