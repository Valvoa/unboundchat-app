// SPDX-License-Identifier: MIT
part of 'turn_loop_test.dart';

const _cacheSpec = RuntimeToolSpec(
  name: 'cache_probe',
  functionSchema: {},
  binding: KernelAdapterBinding('cache_probe'),
  parallelClass: ToolParallelClass.parallelSafe,
  effectClass: ToolEffectClass.readOnly,
  kernelNames: {},
  familyId: 'files',
);

void dispatcherCacheTests() {
  test(
    'dispatcher preserves sparse invocation ordinals across restart',
    () async {
      final rig = _Rig([], specs: [_cacheSpec]);
      await rig.store.append(1, [
        const SessionMessageDraft(
          role: SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: [],
          toolCalls: [
            SessionToolCall(
              id: 'sparse',
              name: 'cache_probe',
              argumentsJson: '{}',
            ),
          ],
        ),
      ]);
      final histories = <List<Map<String, Object?>>>[];
      final indices = <int>[];
      rig.gateway.invokeCell = (request) async {
        indices.add(request.invocationIndex);
        final continuation = request.pauseContinuation();
        final history = (continuation['earlierInvocationResults'] as List)
            .map((entry) => Map<String, Object?>.from(entry as Map))
            .toList();
        histories.add(history);
        expect(jsonEncode(history).length, lessThanOrEqualTo(16000));
        return KernelInvocationResult(
          kernelName: request.kernelName,
          result: AgentCapabilityResult.ok({
            'value': request.invocationIndex == 0
                ? 'x' * 16000
                : request.invocationIndex,
          }),
          purity: AgentCapabilityPurity.sideEffecting,
          dispatched: true,
        );
      };
      final dispatcher = RuntimeToolDispatcherImpl(
        registry: _CacheRegistry(_SnapshotAdapter()),
        gateway: rig.gateway,
        store: rig.store,
        files: _Files(),
      );
      final turn = rig.request().scope;
      await dispatcher.dispatchRaw(
        turn,
        toolCallId: 'sparse',
        toolName: 'cache_probe',
        arguments: const {'count': 3},
      );
      expect(indices, [0, 1, 2]);
      expect(histories.last, hasLength(1));
      expect(histories.last.single['invocationIndex'], 1);
      final earlier = histories.last;
      await dispatcher.completeAfterRestart(
        turn,
        toolCallId: 'sparse',
        toolName: 'cache_probe',
        arguments: const {'count': 2},
        pausedInvocationIndex: 2,
        pausedResult: KernelInvocationResult(
          kernelName: 'probe',
          result: AgentCapabilityResult.ok({'value': 2}),
          purity: AgentCapabilityPurity.sideEffecting,
          dispatched: true,
        ),
        earlierInvocationResults: earlier,
      );
      expect(indices, [0, 1, 2, 3, 4]);
      expect(histories.last.map((entry) => entry['invocationIndex']), [
        1,
        2,
        3,
      ]);
    },
  );

  test(
    'dispatcher retries a failed durable state load with diagnostics',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final rig = _Rig([], specs: [_cacheSpec]);
      final store = _CacheStore()..failNextRead = true;
      rig.store.session = store.create(1);
      final turn = rig.request().scope;
      final adapter = _CacheAdapter();
      final dispatcher = RuntimeToolDispatcherImpl(
        registry: _CacheRegistry(adapter),
        gateway: rig.gateway,
        store: store,
        files: _Files(),
      );
      Future<ToolExecutionOutcome> dispatch(String id) =>
          dispatcher.dispatchRaw(
            turn,
            toolCallId: id,
            toolName: 'cache_probe',
            arguments: const {'value': 5},
          );
      expect((await dispatch('failed')).outcome, SessionToolOutcome.error);
      expect(adapter.states, isEmpty);
      expect(logs.join(), contains('event=agent.orchestrator_run.degraded'));
      expect(logs.join(), contains('errorCode=agent_session_persist_failed'));
      expect(logs.join(), isNot(contains('private state load sentinel')));
      expect((await dispatch('retry')).outcome, SessionToolOutcome.ok);
      expect(store.values[1]!['adapter.files.value'], 5);
    },
  );

  test(
    'dispatcher bounds 1000 historical scheduled session snapshots',
    () async {
      final rig = _Rig([], specs: [_cacheSpec]);
      final store = _CacheStore();
      final adapter = _CacheAdapter();
      final dispatcher = RuntimeToolDispatcherImpl(
        registry: _CacheRegistry(adapter),
        gateway: rig.gateway,
        store: store,
        files: _Files(),
      );
      RuntimeTurnScope scope(int id) {
        rig.store.session = store.create(id);
        return rig.request().scope;
      }

      Future<ToolExecutionOutcome> dispatch(RuntimeTurnScope turn, int value) =>
          dispatcher.dispatchRaw(
            turn,
            toolCallId: 'cache-${turn.session.id}-$value',
            toolName: 'cache_probe',
            arguments: {'value': value},
          );

      final live = scope(1);
      await dispatch(live, 1);
      final liveState = adapter.states.last;
      final paused = Completer<void>();
      adapter.wait = paused.future;
      final pending = dispatch(live, 2);
      await adapter.started.future;
      adapter.wait = null;
      // Keep every historical scope reachable: bounding must not depend on GC.
      final history = <RuntimeTurnScope>[];
      for (var id = 2; id <= 1001; id++) {
        final turn = scope(id);
        history.add(turn);
        dispatcher.preview(turn, _cacheSpec, 'preview-$id', const {});
        await dispatch(turn, id);
        expect(dispatcher.cachedAdapterStateCount, lessThanOrEqualTo(64));
      }
      expect(history, hasLength(1000));
      expect(store.values[1001]!['adapter.files.value'], 1001);

      // Re-enter the live session after eviction while its earlier call waits.
      await dispatch(live, 3);
      expect(adapter.states.last.read('value'), 3);
      expect(liveState.read('value'), 3);
      paused.complete();
      await pending;
      expect(liveState.read('value'), 2);
      expect(store.values[1]!['adapter.files.value'], 2);

      // A resumed/new owner must use durable state, not its frozen snapshot.
      final resumed = scope(2);
      await dispatch(resumed, 2002);
      expect(adapter.before.last, 2);
      expect(store.values[2]!['adapter.files.value'], 2002);

      final restarted = scope(3);
      await dispatcher.completeAfterRestart(
        restarted,
        toolCallId: 'restart',
        toolName: 'cache_probe',
        arguments: const {'value': 3003},
        pausedInvocationIndex: 0,
        pausedResult: KernelInvocationResult(
          kernelName: 'cache_probe',
          result: AgentCapabilityResult.ok({}),
          purity: AgentCapabilityPurity.pureRead,
          dispatched: false,
        ),
        earlierInvocationResults: const [],
      );
      expect(adapter.before.last, 3);
      expect(store.values[3]!['adapter.files.value'], 3003);
      expect(dispatcher.cachedAdapterStateCount, lessThanOrEqualTo(64));
    },
  );
}

class _CacheStore extends Fake implements SessionStore {
  bool failNextRead = false;
  final values = <int, Map<String, Object?>>{};
  AgentSessionRecord create(int id) {
    values.putIfAbsent(id, () => {});
    return AgentSessionRecord(
      id: id,
      sessionUuid: 'session-$id',
      kind: AgentSessionKind.scheduled,
      compressionCount: 0,
      counters: const SessionNudgeCounters(),
      todos: const [],
      // Intentionally stale: a scope is frozen before adapter writes.
      state: const {},
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    );
  }

  @override
  Future<AgentSessionRecord?> getSession(int id) async {
    if (failNextRead) {
      failNextRead = false;
      throw const SessionPersistenceException('private state load sentinel');
    }
    final initial = create(id);
    return AgentSessionRecord(
      id: id,
      sessionUuid: initial.sessionUuid,
      kind: initial.kind,
      compressionCount: 0,
      counters: initial.counters,
      todos: const [],
      state: Map.of(values[id]!),
      createdAt: initial.createdAt,
      updatedAt: initial.updatedAt,
    );
  }

  @override
  Future<void> patchSession(int id, AgentSessionStatePatch patch) async {
    values[id]!.addAll(patch.stateUpdates);
  }
}

class _CacheRegistry extends Fake implements ToolRegistry {
  _CacheRegistry(this.probe);
  final ToolAdapter probe;
  @override
  ToolAdapter? adapter(String id) => probe;
}

class _CacheAdapter extends Fake implements ToolAdapter {
  final states = <ToolAdapterState>[];
  final before = <Object?>[];
  final started = Completer<void>();
  Future<void>? wait;

  @override
  List<PlannedKernelInvocation>? preview(ToolInvocationContext ctx) => const [];

  @override
  Future<ToolExecutionOutcome> execute(ToolInvocationContext ctx) async {
    states.add(ctx.state);
    before.add(ctx.state.read('value'));
    final pending = wait;
    if (pending != null) {
      if (!started.isCompleted) started.complete();
      await pending;
    }
    await ctx.state.write('value', ctx.arguments['value']);
    return const ToolExecutionOutcome(
      content: '{}',
      outcome: SessionToolOutcome.ok,
      effect: SessionEffect.none,
    );
  }

  @override
  Future<ToolExecutionOutcome> completeAfterRestart(
    ToolInvocationContext ctx, {
    required int pausedInvocationIndex,
    required KernelInvocationResult pausedResult,
    required List<Map<String, Object?>> earlierInvocationResults,
  }) => execute(ctx);
}

class _SnapshotAdapter extends Fake implements ToolAdapter {
  @override
  Future<ToolExecutionOutcome> execute(ToolInvocationContext ctx) async {
    for (var i = 0; i < (ctx.arguments['count'] as int); i++) {
      await ctx.kernel.call('probe', {});
    }
    return const ToolExecutionOutcome(
      content: '{}',
      outcome: SessionToolOutcome.ok,
      effect: SessionEffect.executed,
    );
  }

  @override
  Future<ToolExecutionOutcome> completeAfterRestart(
    ToolInvocationContext ctx, {
    required int pausedInvocationIndex,
    required KernelInvocationResult pausedResult,
    required List<Map<String, Object?>> earlierInvocationResults,
  }) => execute(ctx);
}
