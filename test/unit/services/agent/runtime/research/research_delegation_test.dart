// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:unboundchat/services/agent/trace/agent_trace.dart';
import 'budget_clock.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/research/turn_work_budget.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/agent/runtime/compression/context_compressor.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/delegation/delegation_runner.dart';
import 'package:unboundchat/services/agent/runtime/delegation/delegation_tool.dart';
import 'package:unboundchat/services/agent/runtime/facade/turn_loop_context.dart';
import 'package:unboundchat/services/agent/runtime/loop/steering_queue.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_dispatcher.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_round_executor.dart';
import 'package:unboundchat/services/agent/runtime/loop/turn_loop.dart';
import 'package:unboundchat/services/agent/runtime/prompt/prompt_assembler.dart';
import 'package:unboundchat/services/agent/runtime/prompt/prompt_inputs_resolver.dart';
import 'package:unboundchat/services/agent/runtime/research/research_completion.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_registry_impl.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_schema_catalog_adapter.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';

import '../learning/learning_rig.dart' as fixture;

void main() {
  test('failed child closes parent trace span', () async {
    final rig = await fixture.LearningRig.create();
    final prepared = await rig.liveTurn('Parent');
    final trace = _ChildTrace();
    final parent = _scope(prepared.scope, prepared.scope.surface, trace: trace);
    final runner = RuntimeDelegationRunner(
      sessions: rig.sessions,
      runs: rig.runs,
      registry: RuntimeToolRegistry(
        schemas: const HermesToolSchemaCatalog(),
        families: const [fixture.FilesFamily()],
      ),
      contexts: rig.contexts,
      loop: _ThrowingLoop(),
      models: rig.resolver,
      inputs: _Inputs(),
      assembler: PromptAssembler(rig.texts),
      gateway: rig.gateway,
    );
    final result = await runner.run(
      parent: parent,
      delegateCallId: 'failure',
      tasks: const [DelegationTask(goal: 'Find evidence')],
    );
    expect(result.single.status, 'failed');
    expect(trace.phases, ['start', 'end']);
  });

  for (final traceFails in [false, true]) {
    for (final cappedByParent in [false, true]) {
      test(
        'ordinary child returns unknown partial result at ${cappedByParent ? 'parent' : 'child'} deadline (traceFails=$traceFails)',
        () async {
          final rig = await fixture.LearningRig.create();
          final prepared = await rig.liveTurn('Parent');
          final parent = prepared.scope;
          final clock = BudgetClock();
          final parentPolicy = cappedByParent
              ? const TurnPolicy(
                  maxIterations: 500,
                  activeWorkBudget: Duration(minutes: 1),
                )
              : TurnPolicy.live;
          final budget = TurnWorkBudget.begin(
            parent,
            parentPolicy,
            now: () => clock.now,
            timer: clock.timer,
          );
          final never = _NeverLoop();
          final ownedGateway = _OwnedGateway();
          final traceWriter = _HeldTraceWriter();
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final runner = RuntimeDelegationRunner(
            traceWriter: traceWriter,
            sessions: rig.sessions,
            runs: rig.runs,
            registry: RuntimeToolRegistry(
              schemas: const HermesToolSchemaCatalog(),
              families: const [fixture.FilesFamily()],
            ),
            contexts: rig.contexts,
            loop: never,
            models: rig.resolver,
            inputs: _Inputs(),
            assembler: PromptAssembler(rig.texts),
            gateway: ownedGateway,
          );
          final result = runner.run(
            parent: parent,
            delegateCallId: 'deadline',
            tasks: const [DelegationTask(goal: 'Find evidence')],
          );
          await never.started.future;
          // A parent's join ends at its own fence (45 s of a 1 min limit),
          // otherwise at the child's limit plus 5 s of slack.
          clock.advance(
            cappedByParent
                ? const Duration(seconds: 45)
                : const Duration(minutes: 3, seconds: 5),
          );
          await Future<void>.delayed(Duration.zero);
          List<DelegationChildResult>? partial;
          unawaited(
            result.then((value) {
              partial = value;
            }),
          );
          await Future<void>.delayed(Duration.zero);
          expect(partial, isNotNull);
          final children = await result;
          expect(children.single.status, 'timed_out');
          expect(children.single.summary, isNotEmpty);
          expect(children.single.toJson()['unknown_effect'], isTrue);
          expect(never.token!.isCancelled, isTrue);
          var released = false;
          unawaited(ownedGateway.completion.then((_) => released = true));
          await pumpEventQueue();
          final releasedAtTimeout = released;
          final ownersAtTimeout = ownedGateway.lifecycle.activeEntries.length;
          never.finished.complete(
            const TurnOutcome(
              reason: TurnStopReason.cancelled,
              iterationsUsed: 1,
              toolCallCount: 0,
              reviewMemory: false,
              reviewSkills: false,
            ),
          );
          await traceWriter.closing.future;
          await pumpEventQueue();
          final ownedDuringTraceFlush =
              ownedGateway.lifecycle.activeEntries.length;
          if (traceFails) {
            traceWriter.release.completeError(
              StateError('Synthetic trace flush refusal'),
            );
          } else {
            traceWriter.release.complete();
          }
          await ownedGateway.completion;
          await pumpEventQueue();
          expect(released, isTrue);
          if (traceFails) {
            expect(
              logs.join('\n'),
              contains('agent.runtime_bookkeeping.degraded'),
            );
            expect(logs.join('\n'), contains('phase=child_trace_cleanup'));
            expect(
              logs.join('\n'),
              contains('errorCode=operation_invalid_state'),
            );
            expect(
              logs.join('\n'),
              isNot(contains('Synthetic trace flush refusal')),
            );
          }
          budget.end(TurnStopReason.budgetExhausted);
          expect(ownersAtTimeout, 1);
          expect(ownedDuringTraceFlush, 1);
          expect(ownedGateway.lifecycle.activeEntries, isEmpty);
          expect(
            releasedAtTimeout,
            isFalse,
            reason: 'timeout must retain outstanding child ownership',
          );
        },
      );
    }
  }

  test(
    'a child whose closing answer uses its whole limit still returns it',
    () async {
      final rig = await fixture.LearningRig.create();
      final prepared = await rig.liveTurn('Parent');
      final clock = BudgetClock();
      final budget = TurnWorkBudget.begin(
        prepared.scope,
        TurnPolicy.live,
        now: () => clock.now,
        timer: clock.timer,
      );
      addTearDown(() => budget.end(TurnStopReason.completed));
      final never = _NeverLoop();
      final runner = RuntimeDelegationRunner(
        traceWriter: _HeldTraceWriter()..release.complete(),
        sessions: rig.sessions,
        runs: rig.runs,
        registry: RuntimeToolRegistry(
          schemas: const HermesToolSchemaCatalog(),
          families: const [fixture.FilesFamily()],
        ),
        contexts: rig.contexts,
        loop: never,
        models: rig.resolver,
        inputs: _Inputs(),
        assembler: PromptAssembler(rig.texts),
        gateway: _OwnedGateway(),
      );
      final result = runner.run(
        parent: prepared.scope,
        delegateCallId: 'full-window',
        tasks: const [DelegationTask(goal: 'Find evidence')],
      );
      await never.started.future;
      // Setup before the child's clock, then its whole 3:00 limit, closing
      // window included, then the final row write.
      clock.advance(const Duration(minutes: 3, seconds: 4));
      never.finished.complete(
        const TurnOutcome(
          reason: TurnStopReason.budgetExhausted,
          finalText: 'Child answer at the limit.',
          iterationsUsed: 3,
          toolCallCount: 2,
          reviewMemory: false,
          reviewSkills: false,
        ),
      );
      final children = await result;
      // The child's own answer arrives; the join did not cut it off.
      expect(children.single.summary, contains('Child answer at the limit.'));
      expect(
        children.single.summary,
        isNot(researchLocalizations().hermesProblemTimedOut),
      );
      expect(children.single.childRunSyncId, isNotEmpty);
    },
  );

  for (final degraded in [true, false]) {
    test(
      degraded
          ? 'failed and stalled children end in a cited partial report'
          : 'three successful children keep the normal report',
      () async {
        final rig = await fixture.LearningRig.create();
        final prepared = await rig.liveTurn('Prepare research fixture');
        final registry = RuntimeToolRegistry(
          schemas: const HermesToolSchemaCatalog(),
          families: const [
            fixture.FilesFamily(),
            DelegationRuntimeToolFamily(),
          ],
        );
        final surface = await registry.build(
          ToolSurfaceRequest(
            kind: TurnKind.live,
            conversationId: rig.conversationId,
            projectId: null,
            model: fixture.rigModel,
            modelProfile: rig.resolver.profileFor(fixture.rigModel),
            privateChat: false,
            memoryEnabled: false,
            userProfileEnabled: false,
            grantedSshTargets: const [],
            mcpServers: const [],
            connectorAccountsLinked: false,
            platform: TargetPlatform.android,
          ),
        );
        final parent = _scope(prepared.scope, surface);
        rig.contexts.bind(parent.run.id, parent);
        final gateway = _Gateway(degraded: degraded);
        final loop = TurnLoopImpl(
          store: rig.sessions,
          models: rig.resolver,
          gateway: gateway,
          rounds: ToolRoundExecutor(
            store: rig.sessions,
            dispatcher: RuntimeToolDispatcherImpl(
              registry: registry,
              gateway: gateway,
              store: rig.sessions,
              files: rig.files,
            ),
          ),
          context: FacadeTurnLoopContext(
            store: rig.sessions,
            files: rig.files,
            compressor: ContextCompressor(texts: rig.texts),
            models: rig.resolver,
            gateway: gateway,
          ),
          texts: rig.texts,
          // Leave time for real SQLite and cold serializer setup before the
          // never-completing provider exercises its separate deadline.
          researchLimits: const ResearchLimits(
            work: Duration(seconds: 20),
            childWork: Duration(seconds: 10),
            synthesis: Duration(seconds: 1),
            childSteps: 8,
          ),
        );
        final runner = RuntimeDelegationRunner(
          sessions: rig.sessions,
          runs: rig.runs,
          registry: registry,
          contexts: rig.contexts,
          loop: loop,
          models: rig.resolver,
          inputs: _Inputs(),
          assembler: PromptAssembler(rig.texts),
          gateway: gateway,
        );
        gateway.executors['v2_delegate_task'] = RuntimeDelegateTaskExecutor(
          rig.contexts,
          () async => runner,
        );
        final stalled = Completer<StreamingChunk>();
        FutureOr<StreamingChunk> respond(fixture.RecordedRequest request) {
          final child = request.system.contains('focused subagent');
          final goal = request.messages
              .where((message) => message.role == 'user')
              .first
              .content;
          if (!child) {
            if (request.tools?.isEmpty == true ||
                (!degraded &&
                    request.messages.any(
                      (message) => message.role == 'tool',
                    ))) {
              expect(
                request.messages.map((m) => m.content).join(),
                contains('https://example.org/wind'),
              );
              if (degraded) {
                expect(
                  request.messages.map((m) => m.content).join(),
                  contains('https://example.org/grid'),
                );
              }
              return fixture.text(
                degraded
                    ? 'Wind [source](https://example.org/wind). Partial grid notes [source](https://example.org/grid).'
                    : 'Wind findings [source](https://example.org/wind).',
              );
            }
            return fixture.toolCall('delegate_task', {
              'tasks': [
                {'goal': 'offshore-wind'},
                {'goal': 'grid-failure'},
                {'goal': 'stalled-angle'},
              ],
            });
          }
          if (degraded && goal.contains('stalled-angle')) {
            if (!request.messages.any((message) => message.role == 'tool')) {
              return fixture.toolCall('read_file', {
                'path': '/chat/notes/stalled.md',
              });
            }
            return stalled.future;
          }
          if (request.tools?.isEmpty == true) {
            return fixture.text('No reliable grid evidence was obtained.');
          }
          if (!request.messages.any((message) => message.role == 'tool') ||
              (degraded && goal.contains('grid-failure'))) {
            return fixture.toolCall('read_file', {
              'path': goal.contains('grid-failure')
                  ? '/chat/notes/grid.md'
                  : '/chat/notes/wind.md',
            });
          }
          return fixture.text('Wind evidence https://example.org/wind');
        }

        rig.model.live.addAll(List.filled(100, respond));
        final now = DateTime.utc(2026);
        final prompt = FrozenPrompt(
          systemPrompt: 'Research lead',
          stableChars: 13,
          toolSchemas: surface.functionSchemas,
          surface: surface.toManifest(),
          inputsFingerprint: 'research-fixture',
          modelKey: fixture.rigModel.uniqueKey,
          frozenAt: now,
        );
        await rig.sessions.freezePrompt(parent.session.id, prompt);
        final handle = loop.start(
          TurnRequest(
            scope: parent,
            prompt: prompt,
            newInput: const [
              SessionMessageDraft(
                role: SessionRole.user,
                kind: SessionMessageKind.normal,
                content: [SessionTextPart('Compare wind and grid')],
              ),
            ],
            policy: TurnPolicy(maxIterations: degraded ? 1 : 2),
            steering: SteeringQueueImpl(),
            ephemeralPrefix: [
              SessionMessage(
                id: -1,
                sessionId: parent.session.id,
                seq: -1,
                role: SessionRole.user,
                kind: SessionMessageKind.normal,
                content: const [
                  SessionTextPart(
                    'Use the deep-research skill for this request.',
                  ),
                ],
                active: true,
                createdAt: now,
              ),
            ],
          ),
        );
        final events = <TurnEvent>[];
        final subscription = handle.events.listen(events.add);
        late TurnOutcome outcome;
        try {
          outcome = await handle.outcome.timeout(const Duration(seconds: 25));
        } finally {
          if (!stalled.isCompleted) {
            stalled.complete(fixture.text('late result'));
          }
          handle.cancel();
          await handle.outcome;
          await subscription.cancel();
        }
        expect(events.whereType<TurnFinished>(), hasLength(1));
        final children = (await rig.db.select(rig.db.agentRuns).get()).where(
          (run) => run.parentRunId == parent.run.id,
        );
        expect(children, isNotEmpty);
        expect(children.every((run) => run.completedAt != null), isTrue);
        if (degraded) {
          expect(outcome.finalText, contains('grid-failure'));
          expect(outcome.finalText, contains('stalled-angle'));
          // Child notes are evidence for the model, never quoted to the
          // person: file reads give no links.
          expect(outcome.finalText, isNot(contains('Wind evidence')));
          expect(outcome.finalText, isNot(contains('Partial grid evidence')));
          expect(outcome.finalText, contains('unknown'));
          expect(gateway.failedReads, 5);
          expect(events.whereType<GraceCallStarted>(), isNotEmpty);
        } else {
          expect(
            outcome.finalText,
            'Wind findings [source](https://example.org/wind).',
          );
          expect(children, hasLength(3));
          expect(
            children.every((run) => run.status == AgentRunStatus.completed),
            isTrue,
          );
        }
      },
    );
  }
}

RuntimeTurnScope _scope(
  RuntimeTurnScope base,
  ToolSurface surface, {
  AgentRunTrace? trace,
}) => RuntimeTurnScope(
  run: base.run,
  trace: trace ?? base.trace,
  session: base.session,
  kind: base.kind,
  model: base.model,
  workspace: base.workspace,
  token: base.token,
  surface: surface,
  skillLedger: base.skillLedger,
  skillViews: base.skillViews,
  memoryApplier: base.memoryApplier,
  trustedUrlFetchHosts: base.trustedUrlFetchHosts,
  attended: base.attended,
  skillActor: base.skillActor,
  userRequestedSkillEdit: base.userRequestedSkillEdit,
  privateChat: base.privateChat,
  projectId: base.projectId,
  settings: base.settings,
);

class _Gateway extends fixture.KernelGateway {
  _Gateway({required this.degraded}) : super({});
  final bool degraded;
  int failedReads = 0;
  @override
  Future<KernelInvocationResult> invoke(KernelInvocationRequest request) async {
    if (request.kernelName != 'v2_read_file') return super.invoke(request);
    final fail = degraded && request.arguments['path'] == '/chat/notes/grid.md';
    if (fail) failedReads++;
    return KernelInvocationResult(
      kernelName: request.kernelName,
      result: fail
          ? AgentCapabilityResult.failure('Synthetic repeated source failure')
          : AgentCapabilityResult.ok({
              'content': request.arguments['path'] == '/chat/notes/stalled.md'
                  ? 'Partial grid evidence https://example.org/grid'
                  : 'Wind evidence https://example.org/wind',
            }),
      purity: AgentCapabilityPurity.pureRead,
      dispatched: true,
    );
  }
}

class _Inputs extends Fake implements PromptInputsResolver {
  @override
  Future<PromptBuildInputs> resolve({
    required AgentSessionRecord session,
    required int? projectId,
    required UnifiedModel model,
    required ToolSurface surface,
    required bool privateChat,
    required AgentRuntimeSettings settings,
    SkillIndexSource? skillSource,
  }) async => PromptBuildInputs(
    model: model,
    toolNames: surface.modelVisibleToolNames,
    identity: 'Research child',
    skillsIndex: const {},
    env: const RuntimeEnvironmentFacts(
      platform: 'test',
      osVersion: 'test',
      appVersion: 'test',
      locale: 'en',
      timeZoneName: 'UTC',
      sshTargetLabels: [],
      permissionModeName: 'fully_autonomous',
      mounts: ['/chat'],
    ),
    now: DateTime.utc(2026),
  );
}

class _NeverLoop implements TurnLoop {
  final started = Completer<void>();
  AgentRunCancellationToken? token;
  final finished = Completer<TurnOutcome>();
  @override
  TurnHandle start(TurnRequest request) {
    token = request.scope.token;
    started.complete();
    return _NeverHandle(finished.future);
  }
}

class _NeverHandle extends Fake implements TurnHandle {
  _NeverHandle(this.outcome);
  @override
  final Future<TurnOutcome> outcome;
}

class _ThrowingLoop implements TurnLoop {
  @override
  TurnHandle start(TurnRequest request) =>
      throw StateError('Synthetic child failure');
}

class _ChildTrace extends NoopAgentRunTrace {
  final phases = <String>[];
  @override
  void record(
    AgentTraceKind kind, {
    AgentTraceStatus? status,
    String? name,
    String? callId,
    String? parentCallId,
    int? attempt,
    int? durationMs,
    String? faultCode,
    String? errorMessage,
    String? errorOrigin,
    Map<String, Object?> data = const {},
  }) {
    if (kind == AgentTraceKind.childRun) phases.add(data['phase'] as String);
  }
}

class _OwnedGateway extends fixture.KernelGateway {
  _OwnedGateway() : super({});
  late Future<void> completion;
  final lifecycle = AgentRunLifecycleRegistry();
  @override
  Future<void> registerTurn(
    RuntimeTurnScope turn,
    Future<void> completion,
  ) async {
    this.completion = completion;
    final entry = lifecycle.register(
      runId: turn.run.id,
      syncId: turn.token.syncId,
      token: turn.token,
      completion: completion,
    );
    unawaited(completion.then((_) => lifecycle.unregister(entry)));
    await super.registerTurn(turn, completion);
  }
}

class _HeldTraceWriter extends NoopAgentTraceWriter {
  final closing = Completer<void>();
  final release = Completer<void>();
  @override
  Future<void> close(String runId) {
    closing.complete();
    return release.future;
  }
}
