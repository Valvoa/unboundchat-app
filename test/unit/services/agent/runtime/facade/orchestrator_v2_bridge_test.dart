// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart'
    show AgentRun, AppDatabase;
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/tools/tool_models.dart';

import '../../../../../helpers/test_database.dart';
import '../../../../../helpers/test_models.dart';

class _Executor implements AgentCapabilityExecutor {
  _Executor(this.definition, {this.result});
  final AgentCapabilityResult? result;

  @override
  final AgentCapabilityDefinition definition;
  final calls = <AgentCapabilityCall>[];
  void Function()? beforeExecute;

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    beforeExecute?.call();
    calls.add(call);
    return result ?? AgentCapabilityResult.ok({'written': true});
  }
}

/// Lets a test act at the moment the pending browser recovery is visible.
class _RecoveryProbeRuns extends AgentRunRepository {
  _RecoveryProbeRuns(super.db);

  Future<void> Function()? onRecoveryPublished;

  @override
  Future<AgentRunMetadataMutationResult> updateActiveRunMetadata({
    required int id,
    required Map<String, dynamic>? Function(Map<String, dynamic> metadata)
    update,
  }) async {
    var published = false;
    final result = await super.updateActiveRunMetadata(
      id: id,
      update: (metadata) {
        final next = update(metadata);
        published =
            next?[AgentRunLifecycle.statusReason] ==
            AgentRunLifecycle.browserRecoveryPending;
        return next;
      },
    );
    if (published) await onRecoveryPublished?.call();
    return result;
  }
}

void main() {
  const toolName = 'v2_test_write';
  const category = AgentPermissionCategory.workspaceArtifactWrite;
  const definition = AgentCapabilityDefinition(
    name: toolName,
    description: 'Write a test record.',
    parameters: {'type': 'object'},
    requiredPermissionCategory: category,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
  );

  late AppDatabase db;
  late AgentRunRepository runs;
  late AgentPermissionService permissions;
  late AgentCapabilityKernel kernel;
  late AgentOrchestratorService orchestrator;
  late _Executor executor;
  late List<Timer> permissionTimers;

  setUp(() {
    db = createTestDatabase();
    addTearDown(db.close);
    runs = AgentRunRepository(db);
    permissions = AgentPermissionService(runs);
    executor = _Executor(definition);
    permissionTimers = [];
    addTearDown(() {
      for (final timer in permissionTimers) {
        timer.cancel();
      }
    });
    kernel = AgentCapabilityKernel(
      [executor],
      runRepository: runs,
      permissionService: permissions,
    );
    orchestrator = AgentOrchestratorService(
      runRepository: runs,
      permissionWaitTimeout: const Duration(seconds: 5),
      permissionTimer: (duration, callback) {
        final timer = Timer(duration, callback);
        permissionTimers.add(timer);
        return timer;
      },
    );
  });

  Future<({AgentRun run, AgentRunCancellationToken token})> waitingRun() async {
    final run = await runs.createRun(
      query: 'Write',
      title: 'Bridge',
      runType: 'agent_v2',
      metadata: {
        agentPermissionsMetadataKey: AgentChatSettings(
          permissionModes: {category: AgentPermissionMode.askFirst},
        ).toPermissionState().toJson(),
      },
    );
    await runs.updateRun(id: run.id, status: AgentRunStatus.running);
    return (
      run: run,
      token: AgentRunCancellationToken(
        runId: run.id,
        syncId: run.syncId!,
        initialMaxToolIterations: 10,
      ),
    );
  }

  Future<void> awaitPause(int runId) async {
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (await runs.pauses.get(runId) == null) {
      if (DateTime.now().isAfter(deadline)) fail('Approval pause did not open');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Future<AgentCapabilityResult> invoke(
    AgentRun run,
    AgentRunCancellationToken token, {
    void Function(bool)? permissionWaitObserver,
    Map<String, Object?> Function()? continuation,
  }) => orchestrator.runtimeV2Invoke(
    run: run,
    model: testModelGpt4o,
    kernel: kernel,
    scope: AgentCapabilityExecutionScope(
      runtimeTier: AgentCapabilityTier.agent,
      advertisedCapabilityNames: {toolName},
    ),
    kernelToolCall: const ToolCall(
      id: 'call-1',
      name: toolName,
      arguments: {},
    ).toJson(),
    token: token,
    trustedUrlFetchHosts: const {},
    permissionWaitObserver: permissionWaitObserver,
    pauseContinuation:
        continuation ??
        () => {
          'version': 2,
          'pendingTools': [
            const ToolCall(
              id: 'call-1',
              name: toolName,
              arguments: {},
            ).toJson(),
          ],
        },
  );

  test(
    'v2 bridge waits for approval and invokes its frozen kernel call once',
    () async {
      final (:run, :token) = await waitingRun();
      final waits = <bool>[];
      executor.beforeExecute = () => expect(waits, [true, false]);
      final execution = invoke(run, token, permissionWaitObserver: waits.add);
      await awaitPause(run.id);
      expect(waits, [true]);
      expect(executor.calls, isEmpty);

      final grant = await permissions.allowOnceForRun(
        runId: run.id,
        category: category,
      );
      expect(grant.applied, isTrue);
      expect((await execution).hasError, isFalse);
      expect(executor.calls, hasLength(1));
    },
  );

  test(
    'scoped URL approval delivers a fetch failure without waiting again',
    () async {
      const name = 'v2_web_extract_url';
      const urlCategory = AgentPermissionCategory.urlFetch;
      const failedFetch = AgentCapabilityResult(
        data: {'error_type': 'connection_failed'},
        error: 'Connection failed.',
      );
      final fetch = _Executor(
        const AgentCapabilityDefinition(
          name: name,
          description: 'Fetch a public URL.',
          parameters: {'type': 'object'},
          requiredPermissionCategory: urlCategory,
          purity: AgentCapabilityPurity.pureRead,
          costClass: AgentCapabilityCostClass.moderate,
          egress: [
            AgentEgressField(argument: 'url', kind: AgentEgressKind.url),
          ],
        ),
        result: failedFetch,
      );
      final fetchKernel = AgentCapabilityKernel(
        [fetch],
        runRepository: runs,
        permissionService: permissions,
      );
      final run = await runs.createRun(
        query: 'Research',
        title: 'Scoped fetch',
        runType: 'agent_v2',
        metadata: {
          agentPermissionsMetadataKey: AgentChatSettings(
            autonomy: AgentAutonomyMode.askEveryTime,
          ).toPermissionState().toJson(),
        },
      );
      await runs.updateRun(id: run.id, status: AgentRunStatus.running);
      final token = AgentRunCancellationToken(
        runId: run.id,
        syncId: run.syncId!,
        initialMaxToolIterations: 10,
      );
      const call = ToolCall(
        id: 'fetch-1',
        name: name,
        arguments: {'url': 'https://example.com/research'},
      );
      final waits = <bool>[];
      final execution = orchestrator.runtimeV2Invoke(
        run: run,
        model: testModelGpt4o,
        kernel: fetchKernel,
        scope: AgentCapabilityExecutionScope(
          runtimeTier: AgentCapabilityTier.agent,
          advertisedCapabilityNames: {name},
        ),
        kernelToolCall: call.toJson(),
        token: token,
        trustedUrlFetchHosts: const {},
        permissionWaitObserver: waits.add,
        pauseContinuation: () => {
          'version': 2,
          'pendingTools': [call.toJson()],
        },
      );
      await awaitPause(run.id);
      final pending = AgentPermissionState.fromRunMetadata(
        runs.decodeMetadata((await runs.getRun(run.id)).metadata),
      ).pendingFor(urlCategory);
      expect(pending?.scope, isNotNull);
      final grant = await permissions.allowOnceForRun(
        runId: run.id,
        category: urlCategory,
        scope: pending!.scope,
      );
      expect(grant.applied, isTrue);
      final completed = await Future.any([
        execution.then((_) => true),
        Future<bool>.delayed(const Duration(seconds: 1), () => false),
      ]);
      if (!completed) {
        token.cancel();
        await expectLater(
          execution,
          throwsA(isA<AgentRunCancelledException>()),
        );
      }
      expect(
        completed,
        isTrue,
        reason: 'Approved fetch errors must reach the model',
      );
      expect((await execution).data['error_type'], 'connection_failed');
      expect(fetch.calls, hasLength(1));
      expect(waits, [true, false]);
      expect(await runs.pauses.get(run.id), isNull);
    },
  );

  test('a v2 read executes directly in its advertised scope', () async {
    const readName = 'v2_test_read';
    final read = _Executor(
      const AgentCapabilityDefinition(
        name: readName,
        description: 'Read a test record.',
        parameters: {'type': 'object'},
        requiredPermissionCategory:
            AgentPermissionCategory.workspaceMetadataList,
        purity: AgentCapabilityPurity.pureRead,
        costClass: AgentCapabilityCostClass.cheap,
      ),
    );
    final readKernel = AgentCapabilityKernel(
      [read],
      runRepository: runs,
      permissionService: permissions,
    );
    final run = await runs.createRun(
      query: 'Read',
      title: 'Bridge',
      runType: 'agent_v2',
    );
    final result = await orchestrator.runtimeV2Invoke(
      run: run,
      model: testModelGpt4o,
      kernel: readKernel,
      scope: AgentCapabilityExecutionScope(
        runtimeTier: AgentCapabilityTier.agent,
        advertisedCapabilityNames: {readName},
      ),
      kernelToolCall: const ToolCall(
        id: 'read-1',
        name: readName,
        arguments: {},
      ).toJson(),
      token: AgentRunCancellationToken(
        runId: run.id,
        syncId: run.syncId!,
        initialMaxToolIterations: 10,
      ),
      trustedUrlFetchHosts: const {},
      pauseContinuation: () => const {'version': 2},
    );
    expect(result.hasError, isFalse);
    expect(read.calls, hasLength(1));
  });

  test(
    'a public browser timeout returns to the model without asking for input',
    () async {
      const name = 'agent_browser_navigate';
      final read = _Executor(
        const AgentCapabilityDefinition(
          name: name,
          description: 'Navigate',
          parameters: {'type': 'object'},
          requiredPermissionCategory:
              AgentPermissionCategory.workspaceMetadataList,
          purity: AgentCapabilityPurity.pureRead,
          costClass: AgentCapabilityCostClass.cheap,
        ),
        result: const AgentCapabilityResult(
          data: {
            'status': 'failed',
            'error_type': 'timeout',
            'timed_out': true,
            'url': 'https://example.com/catalog',
          },
          error: 'Browser timed out.',
        ),
      );
      final readKernel = AgentCapabilityKernel(
        [read],
        runRepository: runs,
        permissionService: permissions,
      );
      final run = await runs.createRun(
        query: 'Research',
        title: 'Browser',
        runType: 'agent_v2',
      );
      final token = AgentRunCancellationToken(
        runId: run.id,
        syncId: run.syncId!,
        initialMaxToolIterations: 10,
      );
      final execution = orchestrator.runtimeV2Invoke(
        run: run,
        model: testModelGpt4o,
        kernel: readKernel,
        scope: AgentCapabilityExecutionScope(
          runtimeTier: AgentCapabilityTier.agent,
          advertisedCapabilityNames: {name},
        ),
        kernelToolCall: const ToolCall(
          id: 'navigate',
          name: name,
          arguments: {},
        ).toJson(),
        token: token,
        trustedUrlFetchHosts: const {},
        pauseContinuation: () => const {'version': 2},
      );
      final completed = await Future.any([
        execution.then((_) => true),
        Future<bool>.delayed(const Duration(seconds: 1), () => false),
      ]);
      if (!completed) {
        token.cancel();
        await expectLater(
          execution,
          throwsA(isA<AgentRunCancelledException>()),
        );
      }
      expect(
        completed,
        isTrue,
        reason:
            'A network timeout needs model recovery, not a blank user-input pause',
      );
      final result = await execution;
      expect(result.hasError, isTrue);
      expect(result.data['fallback_url'], 'https://example.com/catalog');
      expect(
        (await runs.getRun(run.id)).metadata,
        isNot(contains('browserRecoveryPending')),
      );
    },
  );

  test('cancelling a v2 approval wait never executes the call', () async {
    final (:run, :token) = await waitingRun();
    final waits = <bool>[];
    final execution = invoke(run, token, permissionWaitObserver: waits.add);
    await awaitPause(run.id);
    expect(waits, [true]);
    token.cancel();

    await expectLater(execution, throwsA(isA<AgentRunCancelledException>()));
    expect(executor.calls, isEmpty);
    expect(waits, [true, false]);
  });

  test('denial leaves the actual approval wait before returning', () async {
    final (:run, :token) = await waitingRun();
    final waits = <bool>[];
    final execution = invoke(run, token, permissionWaitObserver: waits.add);
    await awaitPause(run.id);
    await permissions.denyForRun(runId: run.id, category: category);
    expect((await execution).hasError, isTrue);
    expect(waits, [true, false]);
    expect(executor.calls, isEmpty);
  });

  test('approval setup failure balances the actual wait observer', () async {
    final (:run, :token) = await waitingRun();
    final waits = <bool>[];
    await expectLater(
      invoke(
        run,
        token,
        permissionWaitObserver: waits.add,
        continuation: () => throw StateError('synthetic setup failure'),
      ),
      throwsStateError,
    );
    expect(waits, [true, false]);
    expect(executor.calls, isEmpty);
  });
  test(
    'throwing wait-entry observer cannot start a hidden approval future',
    () async {
      final (:run, :token) = await waitingRun();
      final waits = <bool>[];
      await expectLater(
        invoke(
          run,
          token,
          permissionWaitObserver: (waiting) {
            waits.add(waiting);
            if (waiting) throw StateError('synthetic entry observer failure');
          },
        ),
        throwsStateError,
      );
      expect(waits, [true, false]);
      expect(permissionTimers, isEmpty);
      expect(await runs.pauses.get(run.id), isNull);
      expect(executor.calls, isEmpty);
    },
  );

  test(
    'throwing wait-exit observer runs after actual permission timers and cleanup join',
    () async {
      final (:run, :token) = await waitingRun();
      final waits = <bool>[];
      final execution = invoke(
        run,
        token,
        permissionWaitObserver: (waiting) {
          waits.add(waiting);
          if (!waiting) throw StateError('synthetic exit observer failure');
        },
      );
      final checked = expectLater(execution, throwsStateError);
      await awaitPause(run.id);
      expect(waits, [true]);
      await permissions.denyForRun(runId: run.id, category: category);
      await checked;
      expect(waits, [true, false]);
      expect(permissionTimers, isNotEmpty);
      expect(permissionTimers.every((timer) => !timer.isActive), isTrue);
      expect(executor.calls, isEmpty);
      final steps = await runs.getSteps(run.id);
      expect(
        steps.any((step) => step.status == AgentRunStepStatus.running),
        isFalse,
      );
    },
  );

  group('browser recovery pause', () {
    const browserName = 'agent_browser_navigate';
    late _RecoveryProbeRuns probeRuns;
    late AgentRunLifecycleRegistry registry;
    late AgentCapabilityKernel browserKernel;
    late AgentOrchestratorService browserOrchestrator;

    setUp(() {
      probeRuns = _RecoveryProbeRuns(db);
      registry = AgentRunLifecycleRegistry();
      browserKernel = AgentCapabilityKernel(
        [
          _Executor(
            const AgentCapabilityDefinition(
              name: browserName,
              description: 'Navigate',
              parameters: {'type': 'object'},
              requiredPermissionCategory:
                  AgentPermissionCategory.workspaceMetadataList,
              purity: AgentCapabilityPurity.pureRead,
              costClass: AgentCapabilityCostClass.cheap,
            ),
            result: const AgentCapabilityResult(
              data: {'status': 'failed', 'error_type': 'login_required'},
              error: 'Sign-in required.',
            ),
          ),
        ],
        runRepository: probeRuns,
        permissionService: AgentPermissionService(probeRuns),
      );
      browserOrchestrator = AgentOrchestratorService(
        runRepository: probeRuns,
        lifecycleRegistry: registry,
      );
    });

    Future<({AgentRun run, AgentRunCancellationToken token})> startRun() async {
      final run = await probeRuns.createRun(
        query: 'Order status',
        title: 'Browser',
        runType: 'agent_v2',
      );
      await probeRuns.updateRun(id: run.id, status: AgentRunStatus.running);
      final token = AgentRunCancellationToken(
        runId: run.id,
        syncId: run.syncId!,
        initialMaxToolIterations: 10,
      );
      registry.register(
        runId: run.id,
        syncId: run.syncId!,
        token: token,
        completion: Completer<void>().future,
      );
      return (run: run, token: token);
    }

    Future<AgentCapabilityResult> invokeBrowser(
      AgentRun run,
      AgentRunCancellationToken token,
    ) => browserOrchestrator.runtimeV2Invoke(
      run: run,
      model: testModelGpt4o,
      kernel: browserKernel,
      scope: AgentCapabilityExecutionScope(
        runtimeTier: AgentCapabilityTier.agent,
        advertisedCapabilityNames: {browserName},
      ),
      kernelToolCall: const ToolCall(
        id: 'navigate',
        name: browserName,
        arguments: {},
      ).toJson(),
      token: token,
      trustedUrlFetchHosts: const {},
      pauseContinuation: () => const {'version': 2},
    );

    test(
      'Continue is accepted as soon as the pending recovery is visible',
      () async {
        final (:run, :token) = await startRun();
        final submissions = <AgentFeedbackSubmission>[];
        probeRuns.onRecoveryPublished = () async {
          submissions.add(
            await browserOrchestrator.submitFeedback(run.syncId!, ''),
          );
        };

        final execution = invokeBrowser(run, token);
        final completed = await Future.any([
          execution.then((_) => true),
          Future<bool>.delayed(const Duration(seconds: 2), () => false),
        ]);
        if (!completed) {
          token.cancel();
          await expectLater(execution, throwsA(anything));
        }

        expect(submissions, [AgentFeedbackSubmission.accepted]);
        expect(completed, isTrue, reason: 'the accepted Continue resumes');
        expect((await execution).data['status'], 'browser_recovery_resolved');
        expect(
          await browserOrchestrator.submitFeedback(run.syncId!, ''),
          AgentFeedbackSubmission.alreadySubmitted,
        );
      },
    );

    test(
      'a failed recovery setup is not reported as a feedback pause',
      () async {
        final (:run, :token) = await startRun();
        probeRuns.onRecoveryPublished = () async =>
            throw const AgentRunCancelledException();

        await expectLater(
          invokeBrowser(run, token),
          throwsA(isA<AgentRunCancelledException>()),
        );
        expect(token.isFeedbackPauseRequested, isFalse);
      },
    );
  });
}
