// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/delegation/delegation_runner.dart';
import 'package:unboundchat/services/agent/runtime/delegation/delegation_tool.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_registry_impl.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_schema_catalog_adapter.dart';

const _model = UnifiedModel(
  id: 'test',
  name: 'Test',
  provider: ApiProviderType.openRouter,
);
const _profile = ModelCapabilityProfile(
  supportsTools: true,
  supportsServerWebSearch: false,
  supportsVision: false,
  replayKind: ProviderReplayKind.none,
  contextLength: 8000,
  cacheRoute: PromptCacheRoute.none,
);

class _Scope extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;
}

class _Runner extends Fake implements DelegationRunner {
  List<DelegationTask>? seen;
  @override
  Future<List<DelegationChildResult>> run({
    required RuntimeTurnScope parent,
    required String delegateCallId,
    required List<DelegationTask> tasks,
  }) async {
    seen = tasks;
    return const [
      DelegationChildResult(
        index: 0,
        status: 'completed',
        summary: 'Done',
        iterations: 1,
        childRunSyncId: 'child',
      ),
    ];
  }
}

ToolSurfaceRequest _request(
  TurnKind kind, {
  FrozenToolSurfaceManifest? parent,
}) => ToolSurfaceRequest(
  kind: kind,
  conversationId: 1,
  projectId: null,
  model: _model,
  modelProfile: _profile,
  privateChat: false,
  memoryEnabled: true,
  userProfileEnabled: true,
  grantedSshTargets: const [],
  mcpServers: const [],
  connectorAccountsLinked: false,
  platform: TargetPlatform.android,
  parentManifest: parent,
);

void main() {
  test('decoder accepts Hermes tasks and legacy goal', () {
    final tasks = DelegationTask.decode({
      'tasks': [
        {
          'goal': 'Find',
          'context': 'In /chat',
          'images': ['/chat/a.png'],
        },
        {'goal': 'Check'},
      ],
    });
    expect(tasks.map((task) => task.goal), ['Find', 'Check']);
    expect(tasks.first.images, ['/chat/a.png']);
    expect(DelegationTask.decode({'goal': 'Legacy'}).single.goal, 'Legacy');
    expect(() => DelegationTask.decode({'tasks': []}), throwsFormatException);
    for (final image in [
      'relative.png',
      '/home/private.png',
      'data:image/png;base64,AA',
    ]) {
      expect(
        () => DelegationTask.decode({
          'goal': 'See',
          'images': [image],
        }),
        throwsFormatException,
      );
    }
  });

  test('non-array tasks name the type and show a valid repair', () {
    // The diagnostic export omits arguments. These are synthetic bad shapes,
    // not a claimed reconstruction of GLM's missing payload.
    for (final value in [
      {'goal': 'Research'},
      '[{"goal":"Research"}]',
    ]) {
      expect(
        () => DelegationTask.decode({'tasks': value}),
        throwsA(
          isA<FormatException>()
              .having((error) => error.message, 'field', contains('tasks'))
              .having(
                (error) => error.message,
                'received type',
                contains(value is String ? 'a string' : 'an object'),
              )
              .having(
                (error) => error.message,
                'repair',
                contains('{"tasks":[{"goal":"Research question"}]}'),
              ),
        ),
      );
    }
  });

  test(
    'batch runs at most three children and queues the rest in order',
    () async {
      final gates = List.generate(5, (_) => Completer<void>());
      final started = <int>[];
      var active = 0;
      var peak = 0;
      final future = runDelegationQueue<int>(
        count: 5,
        child: (index) async {
          started.add(index);
          active++;
          if (active > peak) peak = active;
          await gates[index].future;
          active--;
          return index;
        },
        cancelled: () => false,
        cancelledResult: (index) => -index,
      );
      await Future<void>.delayed(Duration.zero);
      expect(started, [0, 1, 2]);
      gates[1].complete();
      await Future<void>.delayed(Duration.zero);
      expect(started, [0, 1, 2, 3]);
      gates[0].complete();
      await Future<void>.delayed(Duration.zero);
      expect(started, [0, 1, 2, 3, 4]);
      for (final gate in gates) {
        if (!gate.isCompleted) gate.complete();
      }
      expect(await future, [0, 1, 2, 3, 4]);
      expect(peak, 3);
    },
  );

  test('cancel prevents queued children and reaches running child', () async {
    final parent = AgentRunCancellationToken(runId: 1, syncId: 'parent');
    final child = AgentRunCancellationToken(runId: 2, syncId: 'child');
    linkDelegationCancellation(parent, child);
    final gate = Completer<void>();
    final started = <int>[];
    final future = runDelegationQueue<int>(
      count: 4,
      child: (index) async {
        started.add(index);
        await gate.future;
        return index;
      },
      cancelled: () => parent.isCancelled,
      cancelledResult: (index) => -1,
    );
    await Future<void>.delayed(Duration.zero);
    parent.cancel();
    await Future<void>.delayed(Duration.zero);
    expect(child.isCancelled, isTrue);
    gate.complete();
    expect(await future, [0, 1, 2, -1]);
    expect(started, [0, 1, 2]);
  });

  test('child tool surface blocks delegation and user-facing tools', () async {
    final registry = RuntimeToolRegistry(
      schemas: const HermesToolSchemaCatalog(),
      families: const [DelegationRuntimeToolFamily()],
    );
    final live = await registry.build(_request(TurnKind.live));
    expect(live.resolve('delegate_task'), isNotNull);
    final child = await registry.build(
      _request(TurnKind.child, parent: live.toManifest()),
    );
    expect(child.resolve('delegate_task'), isNull);
    expect(child.modelVisibleToolNames, isNot(contains('clarify')));
    expect(child.modelVisibleToolNames, isNot(contains('memory')));
  });

  test('child cap is fifty model steps plus one summary call', () {
    expect(TurnPolicy.child.maxIterations, 50);
    expect(TurnPolicy.child.graceCallAtCap, isTrue);
  });

  test('result uses Hermes names and schema verdict only when supplied', () {
    const plain = DelegationChildResult(
      index: 2,
      status: 'completed',
      summary: 'Done',
      iterations: 4,
      childRunSyncId: 'run-2',
    );
    expect(plain.toJson(), {
      'task_index': 2,
      'status': 'completed',
      'summary': 'Done',
      'api_calls': 4,
      'child_run_sync_id': 'run-2',
    });
    const invalid = DelegationChildResult(
      index: 0,
      status: 'completed',
      summary: '{}',
      iterations: 2,
      childRunSyncId: 'run-0',
      schemaValid: false,
      schemaErrors: [r'$.name is required'],
    );
    expect(invalid.toJson()['schema_valid'], false);
    expect(invalid.toJson()['schema_errors'], [r'$.name is required']);
  });

  test(
    'invalid child goal gives the model a precise repair without dispatch',
    () async {
      final now = DateTime.utc(2026);
      final run = AgentRun(
        id: 3,
        title: 'Parent',
        query: 'Parent',
        runType: 'agent_v2',
        status: AgentRunStatus.running,
        createdAt: now,
        updatedAt: now,
        localRevision: 0,
        pendingSync: false,
        isDeleted: false,
      );
      final contexts = InMemoryRuntimeRunContextRegistry()
        ..bind(run.id, _Scope());
      var loads = 0;
      for (final incorrectField in ['task', 'prompt']) {
        final result =
            await RuntimeDelegateTaskExecutor(contexts, () async {
              loads++;
              return _Runner();
            }).execute(
              AgentCapabilityCall(
                run: run,
                name: 'v2_delegate_task',
                arguments: {
                  'tasks': [
                    {'goal': 'Valid'},
                    {incorrectField: 'Research'},
                  ],
                },
                executionScope: null,
              ),
            );
        expect(result.hasError, isTrue);
        expect(result.data['error'], contains('tasks[1].goal'));
        expect(result.data['error'], contains('non-empty string'));
      }
      expect(loads, 0);
    },
  );

  test('kernel executor returns the ordered results row', () async {
    final now = DateTime.utc(2026);
    final run = AgentRun(
      id: 3,
      title: 'Parent',
      query: 'Parent',
      runType: 'agent_v2',
      status: AgentRunStatus.running,
      createdAt: now,
      updatedAt: now,
      localRevision: 0,
      pendingSync: false,
      isDeleted: false,
    );
    final contexts = InMemoryRuntimeRunContextRegistry()
      ..bind(run.id, _Scope());
    final runner = _Runner();
    final result =
        await RuntimeDelegateTaskExecutor(contexts, () async => runner).execute(
          AgentCapabilityCall(
            run: run,
            name: 'v2_delegate_task',
            arguments: {
              'tasks': [
                {'goal': 'Find'},
              ],
            },
            executionScope: AgentCapabilityExecutionScope(
              runtimeTier: AgentCapabilityTier.agent,
              advertisedCapabilityNames: const {'v2_delegate_task'},
            ),
          ),
        );
    expect(runner.seen?.single.goal, 'Find');
    expect(result.data['results'], [
      {
        'task_index': 0,
        'status': 'completed',
        'summary': 'Done',
        'api_calls': 1,
        'child_run_sync_id': 'child',
      },
    ]);
  });
}
