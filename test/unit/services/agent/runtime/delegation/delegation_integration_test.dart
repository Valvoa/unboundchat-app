// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/database/tables.dart' show AgentRunStatus;
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/agent_private_context.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_read_models.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart'
    show BudgetExceededException;
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/browser_run_cleanup.dart';
import 'package:unboundchat/services/agent/runtime/research/research_completion.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/delegation/delegation_runner.dart';
import 'package:unboundchat/services/agent/runtime/loop/steering_queue.dart';
import 'package:unboundchat/services/agent/runtime/prompt/hermes_prompt_texts_adapter.dart';
import 'package:unboundchat/services/agent/runtime/prompt/prompt_assembler.dart';
import 'package:unboundchat/services/agent/runtime/prompt/prompt_inputs_resolver.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';

import '../../../../../helpers/test_database.dart';
import '../learning/learning_rig.dart' as learning;
import '../../../../../helpers/runtime_privacy_fixture.dart';

const _model = UnifiedModel(
  id: 'test',
  name: 'Test',
  provider: ApiProviderType.openRouter,
  supportsTools: true,
  supportsVision: true,
);

class _Models extends Fake implements AgentModelResolver {
  @override
  ModelCapabilityProfile profileFor(UnifiedModel model) =>
      const ModelCapabilityProfile(
        supportsTools: true,
        supportsServerWebSearch: false,
        supportsVision: true,
        replayKind: ProviderReplayKind.none,
        contextLength: 8192,
        cacheRoute: PromptCacheRoute.none,
      );
}

class _Registry extends Fake implements ToolRegistry {
  ToolSurfaceRequest? request;
  @override
  Future<ToolSurface> build(ToolSurfaceRequest request) async {
    this.request = request;
    return ToolSurface.empty;
  }
}

class _Inputs extends Fake implements PromptInputsResolver {
  _Inputs({this.beforeResolve});
  final Future<void> Function()? beforeResolve;
  bool? privateChat;
  @override
  Future<PromptBuildInputs> resolve({
    required AgentSessionRecord session,
    required int? projectId,
    required UnifiedModel model,
    required ToolSurface surface,
    required bool privateChat,
    required AgentRuntimeSettings settings,
    SkillIndexSource? skillSource,
  }) async {
    await beforeResolve?.call();
    this.privateChat = privateChat;
    return PromptBuildInputs(
      model: model,
      toolNames: const {},
      identity: 'Parent identity',
      skillsIndex: const {},
      env: const RuntimeEnvironmentFacts(
        platform: 'test',
        osVersion: 'test',
        appVersion: 'test',
        locale: 'en',
        timeZoneName: 'UTC',
        sshTargetLabels: [],
        permissionModeName: 'ask_every_time',
        mounts: ['/home', '/chat'],
      ),
      now: DateTime.utc(2026),
    );
  }
}

class _Gateway extends Fake implements RuntimeCapabilityGateway {
  @override
  Future<void> recordSearchSourceUrls(
    RuntimeTurnScope turn,
    Iterable<String> urls,
  ) async {}

  final registered = <RuntimeTurnScope>[];
  @override
  Future<void> registerTurn(
    RuntimeTurnScope turn,
    Future<void> completion,
  ) async {
    registered.add(turn);
  }
}

class _Handle implements TurnHandle {
  _Handle(this.runId, this.outcome);
  @override
  final int runId;
  @override
  String get runSyncId => 'child';
  @override
  Stream<TurnEvent> get events => const Stream.empty();
  @override
  final Future<TurnOutcome> outcome;
  @override
  void cancel() {}
}

class _BrowserEngine extends Fake implements BrowserSessionEngine {
  final held = <String>{};
  Completer<void>? closeGate;
  bool failClose = false;

  @override
  Future<BrowserNavigationResult> openUrl({
    required String sessionId,
    required int runId,
    required Uri url,
  }) async {
    held.add(sessionId);
    return BrowserNavigationResult.completed(
      session: BrowserSession.create(
        id: sessionId,
        runId: runId,
        currentUrl: url,
        now: DateTime.utc(2026),
      ),
    );
  }

  @override
  Future<void> closeSession(String sessionId) async {
    if (failClose) throw StateError('Synthetic native close failure');
    await closeGate?.future;
    held.remove(sessionId);
  }
}

class _BrowserLoop extends Fake implements TurnLoop {
  _BrowserLoop(this.reply);
  final Future<TurnOutcome> Function(TurnRequest) reply;

  @override
  TurnHandle start(TurnRequest request) =>
      _Handle(request.scope.run.id, Future.sync(() => reply(request)));
}

class _CleanupProbe implements BrowserRunCleanup {
  _CleanupProbe(this.browser);
  final BrowserRunCleanup browser;
  final firstClose = Completer<void>();
  Completer<void>? _nextClose;
  Future<void> get nextClose => (_nextClose ??= Completer<void>()).future;

  @override
  Future<void> closeRunSessionsBounded(
    int runId, {
    bool preserveTakeover = true,
  }) async {
    await browser.closeRunSessionsBounded(
      runId,
      preserveTakeover: preserveTakeover,
    );
    if (!firstClose.isCompleted) firstClose.complete();
    final next = _nextClose;
    _nextClose = null;
    next?.complete();
  }
}

class _ThrowingCleanup implements BrowserRunCleanup {
  const _ThrowingCleanup({this.timedOut = false});
  final bool timedOut;
  @override
  Future<void> closeRunSessionsBounded(
    int runId, {
    bool preserveTakeover = true,
  }) async => throw timedOut
      ? TimeoutException('Synthetic cleanup authority timeout')
      : StateError('Synthetic cleanup authority failure');
}

TurnOutcome _browserOutcome(TurnStopReason reason) => TurnOutcome(
  reason: reason,
  finalText: 'Synthetic child answer',
  iterationsUsed: 1,
  toolCallCount: 1,
  reviewMemory: false,
  reviewSkills: false,
);

ResearchCompletion _beginResearch(
  RuntimeTurnScope parent, {
  Duration work = const Duration(seconds: 5),
}) {
  final prompt = FrozenPrompt(
    systemPrompt: 'Synthetic research',
    stableChars: 18,
    toolSchemas: const [],
    surface: ToolSurface.empty.toManifest(),
    inputsFingerprint: 'synthetic',
    modelKey: _model.uniqueKey,
    frozenAt: DateTime.utc(2026),
  );
  return ResearchCompletion.begin(
    TurnRequest(
      scope: parent,
      prompt: prompt,
      newInput: const [],
      policy: TurnPolicy.live,
      steering: SteeringQueueImpl(),
      ephemeralPrefix: [
        SessionMessage(
          id: -1,
          sessionId: parent.session.id,
          seq: -1,
          role: SessionRole.user,
          kind: SessionMessageKind.normal,
          content: const [
            SessionTextPart('Use the deep-research skill for this request.'),
          ],
          active: true,
          createdAt: DateTime.utc(2026),
        ),
      ],
    ),
    ResearchLimits(work: work),
  )!;
}

class _Loop extends Fake implements TurnLoop {
  final requests = <TurnRequest>[];
  final replies = <String>[];
  @override
  TurnHandle start(TurnRequest request) {
    requests.add(request);
    final reply = replies.removeAt(0);
    return _Handle(
      request.scope.run.id,
      Future.value(
        TurnOutcome(
          reason: TurnStopReason.completed,
          finalText: reply,
          iterationsUsed: 1,
          toolCallCount: 0,
          reviewMemory: true,
          reviewSkills: true,
        ),
      ),
    );
  }
}

/// The actual model-call runner must ask this paid boundary for every child
/// generation. Child cardinality never substitutes for these reservations.
class _ChildPaidGateway extends learning.KernelGateway {
  _ChildPaidGateway(
    super.executors, {
    required this.allowance,
    required this.identity,
  });
  final LocalDataIdentity identity;
  final int allowance;
  final admissions = <int>[];
  final firstCohortAdmitted = Completer<void>();
  final dispatches = <int>[];
  final settlements = <int>[];

  @override
  Future<GenerationAdmissionReservation?> admitPaidModelCall(
    RuntimeTurnScope turn,
    UnifiedModel model,
  ) async {
    admissions.add(turn.run.id);
    if (admissions.toSet().length == 3 && !firstCohortAdmitted.isCompleted) {
      firstCohortAdmitted.complete();
    }
    if (admissions.length > allowance) {
      throw const BudgetExceededException('Synthetic child budget refusal');
    }
    final admission = GenerationAdmissionReservation(
      identity: identity,
      reservationId: 'synthetic-child-${admissions.length}',
      release: () {},
      dispatch: () async {
        dispatches.add(turn.run.id);
      },
    );
    await admission.dispatch();
    return admission;
  }

  @override
  Future<void> recordModelCallUsage(
    RuntimeTurnScope turn, {
    required UnifiedModel model,
    String? generationId,
    TokenUsage? usage,
    GenerationAdmissionReservation? admission,
    Object? failure,
  }) async {
    expect(admission?.isDispatched, isTrue);
    settlements.add(turn.run.id);
    expect(admission!.transfer(), isTrue);
  }
}

Future<RuntimeTurnScope> _cardinalityParent(AppDatabase db) async {
  final conversation = await db
      .into(db.conversations)
      .insertReturning(
        ConversationsCompanion.insert(title: 'Synthetic parent'),
      );
  final session = await DriftSessionStore(db).openChatSession(conversation.id);
  final run = await AgentRunRepository(db).createRun(
    query: 'Synthetic parent',
    title: 'Synthetic parent',
    conversationId: conversation.id,
    runType: 'agent_v2',
  );
  final ledger = SkillReadLedger();
  return RuntimeTurnScope(
    run: run,
    session: session,
    kind: TurnKind.live,
    model: _model,
    workspace: WorkspaceScopeBinding(conversationId: conversation.id),
    token: AgentRunCancellationToken(
      runId: run.id,
      syncId: run.syncId!,
      localDataIdentity: db.localDataIdentity,
      privacyPolicy: await RuntimePrivacyFixture(
        db.localDataIdentity,
      ).read(db.localDataIdentity),
    ),
    surface: ToolSurface.empty,
    skillLedger: ledger,
    skillViews: SkillReadSession(ledger),
    memoryApplier: MemoryBatchApplier(),
    trustedUrlFetchHosts: const {},
    attended: true,
    skillActor: SkillActor.foregroundAgent,
    userRequestedSkillEdit: false,
    privateChat: false,
    projectId: null,
    settings: const AgentRuntimeSettings(),
  );
}

void main() {
  for (final exit in [
    'completed',
    'failed',
    'thrown',
    'cancelled',
    'parent_cancelled',
    'timed_out',
    'failed_close',
    'hung_close',
    'research_hung_close',
    'throwing_cleanup',
    'throwing_timeout',
    'takeover',
  ]) {
    test('child browser cleanup at end: $exit', () async {
      final db = createTestDatabase();
      final parent = await _cardinalityParent(db);
      final runs = AgentRunRepository(db);
      final engine = _BrowserEngine();
      final browser = AgentBrowserSessionService(
        engine: engine,
        runIsTerminal: (id) => browserRunIsTerminal(runs, id),
        cleanupTimeout: exit == 'research_hung_close'
            ? const Duration(seconds: 3)
            : const Duration(milliseconds: 100),
      );
      final lateReply = Completer<TurnOutcome>();
      final cleanup = _CleanupProbe(browser);
      ResearchCompletion? research;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(() async {
        research?.close(parent);
        // A deadline does not join the original body. Let its final close
        // settle before releasing the test's browser and database owners.
        final lateClose = exit == 'timed_out' ? cleanup.nextClose : null;
        if (!lateReply.isCompleted) {
          lateReply.complete(_browserOutcome(TurnStopReason.completed));
        }
        await lateClose;
        engine.failClose = false;
        if (engine.closeGate case final gate?) {
          if (!gate.isCompleted) gate.complete();
        }
        await browser.dispose();
        await parent.token.dispose();
        await db.close();
        AppLogger.instance.clearSessionSink();
      });
      final parentView = await browser.openUrl(
        runId: parent.run.id,
        url: 'https://example.com/parent',
      );
      var childRunId = 0;
      var childViewId = '';
      final loop = _BrowserLoop((request) async {
        childRunId = request.scope.run.id;
        final opened = await browser.openUrl(
          runId: childRunId,
          url: 'https://example.com/child',
        );
        expect(opened.isSuccess, isTrue);
        childViewId = opened.sessionId;
        if (exit == 'takeover') {
          await browser.requestTakeover(childViewId, 'login');
        }
        if (exit == 'failed_close') engine.failClose = true;
        if (exit == 'hung_close' || exit == 'research_hung_close') {
          engine.closeGate = Completer<void>();
        }
        if (exit == 'parent_cancelled') parent.token.cancel();
        if (exit == 'cancelled') request.scope.token.cancel();
        if (exit == 'cancelled' || exit == 'parent_cancelled') {
          await request.scope.token.cancelled;
          return _browserOutcome(TurnStopReason.cancelled);
        }
        if (exit == 'thrown') throw StateError('Synthetic child failure');
        if (exit == 'timed_out') return lateReply.future;
        return _browserOutcome(
          exit == 'failed'
              ? TurnStopReason.modelFailed
              : TurnStopReason.completed,
        );
      });
      final contexts = InMemoryRuntimeRunContextRegistry();
      final gateway = _Gateway();
      final runner = RuntimeDelegationRunner(
        sessions: DriftSessionStore(db),
        runs: runs,
        registry: _Registry(),
        contexts: contexts,
        loop: loop,
        models: _Models(),
        inputs: _Inputs(),
        assembler: const PromptAssembler(HermesPromptTextsAdapter()),
        gateway: gateway,
        browserCleanup: exit.startsWith('throwing_')
            ? _ThrowingCleanup(timedOut: exit == 'throwing_timeout')
            : cleanup,
      );
      research = switch (exit) {
        'timed_out' => _beginResearch(parent),
        'research_hung_close' => _beginResearch(
          parent,
          work: const Duration(seconds: 2),
        ),
        _ => null,
      };
      final results = await runner.run(
        parent: parent,
        delegateCallId: 'synthetic-browser-child',
        tasks: const [DelegationTask(goal: 'Synthetic browsing task')],
      );
      final expected = switch (exit) {
        'failed' || 'thrown' => 'failed',
        'cancelled' || 'parent_cancelled' => 'cancelled',
        'timed_out' => 'timed_out',
        _ => 'completed',
      };
      expect(results.single.status, expected);
      if (expected == 'completed') {
        expect(results.single.summary, 'Synthetic child answer');
      }
      expect(childRunId, isNot(0));
      expect(browser.sessionsForRun(parent.run.id), hasLength(1));
      expect(engine.held, contains(parentView.sessionId));
      if (exit.startsWith('throwing_')) {
        expect(
          logs.join(),
          contains(
            exit == 'throwing_timeout'
                ? 'agent.browser_session_cleanup.timed_out'
                : 'agent.browser_session_cleanup.degraded',
          ),
        );
      } else {
        final sessionsAtEnd = browser.sessionsForRun(childRunId);
        if (exit == 'completed') {
          // The terminal-row probe was already a lazy backstop. Record the
          // end state before a new open can hide the missing immediate hook.
          await browser.openUrl(
            runId: parent.run.id,
            url: 'https://example.com',
          );
          expect(browser.sessionsForRun(childRunId), isEmpty);
        }
        expect(sessionsAtEnd, isEmpty);
        if (exit == 'failed_close' ||
            exit == 'hung_close' ||
            exit == 'research_hung_close') {
          expect(engine.held, contains(childViewId));
          expect(
            browser.ownsCloseSession(runId: childRunId, sessionId: childViewId),
            isTrue,
          );
          expect(
            logs.join(),
            contains(exit == 'failed_close' ? 'degraded' : 'timed_out'),
          );
          engine.failClose = false;
          engine.closeGate?.complete();
          // A new open must still join/retry the unknown native close.
          await browser.openUrl(
            runId: parent.run.id,
            url: 'https://example.com',
          );
          expect(engine.held, isNot(contains(childViewId)));
        } else {
          expect(engine.held, isNot(contains(childViewId)));
        }
      }
    });
  }

  test('ending one child keeps its parent and running sibling open', () async {
    final db = createTestDatabase();
    final parent = await _cardinalityParent(db);
    final engine = _BrowserEngine();
    final browser = AgentBrowserSessionService(engine: engine);
    final opened = List.generate(2, (_) => Completer<void>());
    final replies = List.generate(2, (_) => Completer<TurnOutcome>());
    final childIds = List.filled(2, 0);
    final cleanup = _CleanupProbe(browser);
    Future<List<DelegationChildResult>>? running;
    addTearDown(() async {
      for (final reply in replies) {
        if (!reply.isCompleted) {
          reply.complete(_browserOutcome(TurnStopReason.completed));
        }
      }
      await running;
      await browser.dispose();
      await parent.token.dispose();
      await db.close();
    });
    await browser.openUrl(runId: parent.run.id, url: 'https://example.com');
    var index = 0;
    final runner = RuntimeDelegationRunner(
      sessions: DriftSessionStore(db),
      runs: AgentRunRepository(db),
      registry: _Registry(),
      contexts: InMemoryRuntimeRunContextRegistry(),
      loop: _BrowserLoop((request) async {
        final child = index++;
        childIds[child] = request.scope.run.id;
        await browser.openUrl(
          runId: childIds[child],
          url: 'https://example.com',
        );
        opened[child].complete();
        return replies[child].future;
      }),
      models: _Models(),
      inputs: _Inputs(),
      assembler: const PromptAssembler(HermesPromptTextsAdapter()),
      gateway: _Gateway(),
      browserCleanup: cleanup,
    );
    final outcome = runner.run(
      parent: parent,
      delegateCallId: 'synthetic-siblings',
      tasks: const [
        DelegationTask(goal: 'One'),
        DelegationTask(goal: 'Two'),
      ],
    );
    running = outcome;
    await Future.wait(opened.map((gate) => gate.future));
    replies[0].complete(_browserOutcome(TurnStopReason.completed));
    await cleanup.firstClose.future;
    expect(browser.sessionsForRun(childIds[0]), isEmpty);
    expect(browser.sessionsForRun(childIds[1]), hasLength(1));
    expect(browser.sessionsForRun(parent.run.id), hasLength(1));
    replies[1].complete(_browserOutcome(TurnStopReason.completed));
    expect(
      (await outcome).every((result) => result.status == 'completed'),
      isTrue,
    );
    expect(browser.sessionsForRun(childIds[1]), isEmpty);
    expect(engine.held, hasLength(1));
  });

  for (final blocked in [false, true]) {
    test(
      'real child model generations ${blocked ? 'refuse the next paid dispatch' : 'each cross paid admission and settlement'}',
      () async {
        final rig = await learning.LearningRig.create();
        rig.model.live.add((_) => learning.text('Synthetic parent'));
        final parent = await rig.liveTurn('Synthetic parent request');
        final paid = _ChildPaidGateway(
          rig.gateway.executors,
          allowance: blocked ? 2 : 6,
          identity: rig.db.localDataIdentity,
        );
        // Three children start concurrently. Every first response asks for a
        // permitted file read through the kernel fixture; only a newly admitted
        // second generation can finish.
        var providerCalls = 0;
        for (var i = 0; i < (blocked ? 2 : 6); i++) {
          rig.model.live.add((request) async {
            providerCalls++;
            if (request.messages.any((message) => message.role == 'tool')) {
              return learning.text('Synthetic child result');
            }
            // Hold the real first model replies until all three first-child
            // admissions were attempted. A fast child cannot use the next
            // child's initial allowance before that child reaches admission.
            await paid.firstCohortAdmitted.future;
            return learning.toolCall('read_file', {
              'path': '/chat/synthetic.txt',
            });
          });
        }
        final runner = RuntimeDelegationRunner(
          sessions: rig.sessions,
          runs: rig.runs,
          registry: rig.registry,
          contexts: rig.contexts,
          loop: rig.loop(paid),
          models: rig.resolver,
          inputs: _Inputs(),
          assembler: PromptAssembler(rig.texts),
          gateway: paid,
        );
        final results = await runner.run(
          parent: parent.scope,
          delegateCallId: 'synthetic-paid-children',
          tasks: const [
            DelegationTask(goal: 'Synthetic child one'),
            DelegationTask(goal: 'Synthetic child two'),
            DelegationTask(goal: 'Synthetic child three'),
          ],
        );
        expect(results, hasLength(3));
        expect(providerCalls, blocked ? 2 : 6);
        expect(paid.dispatches, hasLength(providerCalls));
        expect(paid.settlements, hasLength(providerCalls));
        expect(paid.invoked, List.filled(blocked ? 2 : 3, 'v2_read_file'));
        expect(paid.admissions.length, blocked ? 5 : 6);
        for (final result in results) {
          final run = await rig.runs.getRunBySyncId(result.childRunSyncId);
          expect(run, isNotNull);
          expect(
            run!.status,
            blocked ? AgentRunStatus.failed : AgentRunStatus.completed,
          );
          expect(result.status, blocked ? 'failed' : 'completed');
          expect(rig.contexts.lookup(run.id), isNull);
        }
        if (!blocked) {
          expect(paid.admissions.toSet(), hasLength(3));
          for (final runId in paid.admissions.toSet()) {
            expect(paid.admissions.where((id) => id == runId), hasLength(2));
          }
        } else {
          expect(paid.admissions.length, greaterThan(paid.dispatches.length));
        }
      },
    );
  }

  for (final concurrent in [false, true]) {
    test(
      'real delegation runner enforces actual cumulative children ${concurrent ? 'across concurrent batches' : 'before spawning oversized batch'}',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final parent = await _cardinalityParent(db);
        final loop = _Loop()
          ..replies.addAll(List.filled(50, 'Synthetic child answer'));
        final gateway = _Gateway();
        final runner = RuntimeDelegationRunner(
          sessions: DriftSessionStore(db),
          runs: AgentRunRepository(db),
          registry: _Registry(),
          contexts: InMemoryRuntimeRunContextRegistry(),
          loop: loop,
          models: _Models(),
          inputs: _Inputs(),
          assembler: const PromptAssembler(HermesPromptTextsAdapter()),
          gateway: gateway,
        );
        List<DelegationTask> tasks(int count) => [
          for (var i = 0; i < count; i++)
            DelegationTask(goal: 'Synthetic task $i'),
        ];
        if (concurrent) {
          final outcomes = await Future.wait([
            runner.run(
              parent: parent,
              delegateCallId: 'batch-a',
              tasks: tasks(26),
            ),
            runner.run(
              parent: parent,
              delegateCallId: 'batch-b',
              tasks: tasks(25),
            ),
          ]);
          expect(
            outcomes[0].every((result) => result.status != 'refused'),
            isTrue,
          );
          expect(
            outcomes[1].every((result) => result.status == 'refused'),
            isTrue,
          );
          expect(loop.requests, hasLength(26));
          expect(parent.token.delegatedChildrenAdmitted, 26);
        } else {
          final refused = await runner.run(
            parent: parent,
            delegateCallId: 'oversized',
            tasks: tasks(51),
          );
          expect(refused, hasLength(51));
          expect(refused.every((result) => result.status == 'refused'), isTrue);
          expect(loop.requests, isEmpty);
          expect(await db.select(db.agentRuns).get(), hasLength(1));
          await runner.run(
            parent: parent,
            delegateCallId: 'within-limit',
            tasks: tasks(50),
          );
          final excess = await runner.run(
            parent: parent,
            delegateCallId: 'over-total',
            tasks: tasks(1),
          );
          expect(excess.single.status, 'refused');
          expect(loop.requests, hasLength(50));
          expect(parent.token.delegatedChildrenAdmitted, 50);
        }
        expect(gateway.registered.length, loop.requests.length);
      },
    );
  }

  test(
    'child copies authority, shares /chat and gets one schema correction',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversation = await db
          .into(db.conversations)
          .insertReturning(
            ConversationsCompanion.insert(title: 'Delegation test'),
          );
      final sessions = DriftSessionStore(db);
      final parentSession = await sessions.openChatSession(conversation.id);
      await sessions.append(parentSession.id, [
        SessionMessageDraft(
          role: SessionRole.user,
          kind: SessionMessageKind.normal,
          content: [
            const SessionTextPart('See attached image'),
            SessionImagePart(
              file: WorkspaceFileRef(
                fileUuid: 'attached-1',
                path: WorkspacePath.parse('/chat/attached.png'),
              ),
              mimeType: 'image/png',
            ),
          ],
        ),
      ]);
      final runs = AgentRunRepository(db);
      final permission = {'version': 4, 'mode': 'ask_every_time'};
      final taint = {
        'version': 1,
        'sources': ['history'],
      };
      final parentRun = await runs.createRun(
        query: 'Parent',
        title: 'Parent',
        conversationId: conversation.id,
        runType: 'agent_v2',
        metadata: {
          agentPermissionsMetadataKey: permission,
          agentChatSettingsMetadataKey: {'version': 1},
          agentPrivateContextMetadataKey: taint,
        },
      );
      final token = AgentRunCancellationToken(
        runId: parentRun.id,
        syncId: parentRun.syncId!,
        localDataIdentity: db.localDataIdentity,
        privacyPolicy: await RuntimePrivacyFixture(
          db.localDataIdentity,
          enabled: true,
        ).read(db.localDataIdentity),
      );
      final ledger = SkillReadLedger();
      final parent = RuntimeTurnScope(
        run: parentRun,
        session: parentSession,
        kind: TurnKind.live,
        model: _model,
        workspace: WorkspaceScopeBinding(conversationId: conversation.id),
        token: token,
        surface: ToolSurface.empty,
        skillLedger: ledger,
        skillViews: SkillReadSession(ledger),
        memoryApplier: MemoryBatchApplier(),
        trustedUrlFetchHosts: const {},
        attended: true,
        skillActor: SkillActor.foregroundAgent,
        userRequestedSkillEdit: false,
        privateChat: false,
        projectId: null,
        settings: const AgentRuntimeSettings(),
      );
      final registry = _Registry();
      final inputs = _Inputs();
      final gateway = _Gateway();
      final loop = _Loop()..replies.addAll(['{"count":1}', '{"name":"ok"}']);
      final runner = RuntimeDelegationRunner(
        sessions: sessions,
        runs: runs,
        registry: registry,
        contexts: InMemoryRuntimeRunContextRegistry(),
        loop: loop,
        models: _Models(),
        inputs: inputs,
        assembler: const PromptAssembler(HermesPromptTextsAdapter()),
        gateway: gateway,
      );
      final results = await runner.run(
        parent: parent,
        delegateCallId: 'delegate-1',
        tasks: const [
          DelegationTask(
            goal: 'Find the name',
            context: 'Use /chat',
            images: ['/chat/attached.png', '/chat/secret.png'],
            outputSchema: {
              'type': 'object',
              'required': ['name'],
              'properties': {
                'name': {'type': 'string'},
              },
            },
          ),
        ],
      );
      final child = results.single;
      expect(child.status, 'completed');
      expect(child.summary, '{"name":"ok"}');
      expect(child.schemaValid, isTrue);
      expect(child.iterations, 2);
      expect(loop.requests, hasLength(2));
      expect(loop.requests.first.policy.maxIterations, 50);
      expect(loop.requests.last.policy.maxIterations, 1);
      expect(
        loop.requests.first.scope.workspace.conversationId,
        conversation.id,
      );
      expect(
        loop.requests.first.scope.session.parentSessionId,
        parentSession.id,
      );
      expect(loop.requests.first.scope.session.kind, AgentSessionKind.child);
      expect(
        loop.requests.first.newInput.single.content
            .whereType<SessionImagePart>()
            .map((part) => part.file.path.display),
        ['/chat/attached.png'],
      );
      expect(inputs.privateChat, isTrue);
      expect(
        loop.requests.first.prompt.systemPrompt,
        contains('You are a focused subagent'),
      );
      expect(
        loop.requests.first.prompt.systemPrompt,
        isNot(contains('Parent identity')),
      );
      expect(registry.request?.parentManifest, isNotNull);
      expect(gateway.registered, hasLength(1));
      expect(
        identical(
          gateway.registered.single.token.privacyPolicy,
          token.privacyPolicy,
        ),
        isTrue,
      );
      expect(gateway.registered.single.token.zdrEnabled, isTrue);
      final stored = await runs.getRunBySyncId(child.childRunSyncId);
      expect(stored?.parentRunId, parentRun.id);
      expect(stored?.runType, 'agent_v2_child');
      final childMetadata = runs.decodeMetadata(stored?.metadata);
      expect(childMetadata['zdrEnabled'], isTrue);
      expect(childMetadata['modelSupportsZdr'], isFalse);
      expect(childMetadata[agentPermissionsMetadataKey], permission);
      expect(
        (childMetadata[agentPrivateContextMetadataKey] as Map)['sources'],
        contains('history'),
      );
      // The fake loop requests both reviews; child completion must ignore them.
      expect(await db.select(db.agentLearningJobs).get(), isEmpty);
    },
  );
  test(
    'a policy edit during child preparation refuses dispatch and settles its run',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final fixture = RuntimePrivacyFixture(db.localDataIdentity);
      final conversation = await db
          .into(db.conversations)
          .insertReturning(
            ConversationsCompanion.insert(title: 'Synthetic inherited owner'),
          );
      final sessions = DriftSessionStore(db);
      final session = await sessions.openChatSession(conversation.id);
      final runs = AgentRunRepository(db);
      final parentRun = await runs.createRun(
        query: 'Synthetic parent',
        title: 'Parent',
        conversationId: conversation.id,
        runType: 'agent_v2',
      );
      final token = AgentRunCancellationToken(
        runId: parentRun.id,
        syncId: parentRun.syncId!,
        localDataIdentity: db.localDataIdentity,
        admissionBarrier: fixture.barrier,
        privacyPolicy: await fixture.read(db.localDataIdentity),
      );
      addTearDown(token.dispose);
      final ledger = SkillReadLedger();
      final parent = RuntimeTurnScope(
        run: parentRun,
        session: session,
        kind: TurnKind.live,
        model: _model,
        workspace: WorkspaceScopeBinding(conversationId: conversation.id),
        token: token,
        surface: ToolSurface.empty,
        skillLedger: ledger,
        skillViews: SkillReadSession(ledger),
        memoryApplier: MemoryBatchApplier(),
        trustedUrlFetchHosts: const {},
        attended: true,
        skillActor: SkillActor.foregroundAgent,
        userRequestedSkillEdit: false,
        privateChat: false,
        projectId: null,
        settings: const AgentRuntimeSettings(),
      );
      final loop = _Loop()..replies.add('must not dispatch');
      final gateway = _Gateway();
      final contexts = InMemoryRuntimeRunContextRegistry();
      final runner = RuntimeDelegationRunner(
        sessions: sessions,
        runs: runs,
        registry: _Registry(),
        contexts: contexts,
        loop: loop,
        models: _Models(),
        inputs: _Inputs(beforeResolve: () => fixture.setEnabled(true)),
        assembler: const PromptAssembler(HermesPromptTextsAdapter()),
        gateway: gateway,
      );
      final results = await runner.run(
        parent: parent,
        delegateCallId: 'synthetic-policy-edit',
        tasks: const [DelegationTask(goal: 'Synthetic task')],
      );
      final result = results.single;
      expect(result.status, 'failed');
      expect(loop.requests, isEmpty);
      expect(gateway.registered, isEmpty);
      final stored = (await runs.getRunBySyncId(result.childRunSyncId))!;
      expect(stored.status, AgentRunStatus.failed);
      expect(contexts.lookup(stored.id), isNull);
      expect(token.requestIsCurrent, isFalse);
      await fixture.barrier.closeAndWait();
    },
  );
}
