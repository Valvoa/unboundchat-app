// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_read_models.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/loop/steering_queue.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_dispatcher.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_round_executor.dart';
import 'package:unboundchat/services/agent/runtime/loop/turn_loop.dart';
import 'package:unboundchat/services/agent/runtime/code/execute_code_tool.dart';
import 'package:unboundchat/services/agent/runtime/code/code_rpc_bridge.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/research/research_completion.dart';
import 'package:unboundchat/services/agent/runtime/research/turn_work_budget.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart'
    show BudgetExceededException;
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';

import 'budget_clock.dart';

const model = UnifiedModel(
  id: 'test',
  name: 'Test',
  provider: ApiProviderType.openRouter,
  supportsTools: true,
);
const readSpec = RuntimeToolSpec(
  name: 'read_file',
  functionSchema: {'type': 'function'},
  binding: KernelDirectBinding('read_file'),
  parallelClass: ToolParallelClass.pathScopedReader,
  effectClass: ToolEffectClass.readOnly,
  kernelNames: {'read_file'},
  familyId: 'files',
);

void main() {
  test(
    'an empty research summary ends with gaps, never quoted file text',
    () async {
      final rig = _Rig([
        const StreamingChunk(
          finishReason: 'tool_calls',
          citations: [
            WebSearchCitation(
              url: 'https://example.org/earlier-step',
              startIndex: 0,
              endIndex: 4,
            ),
          ],
          toolCalls: [
            {
              'id': 'read',
              'function': {
                'name': 'read_file',
                'arguments': '{"path":"/chat/notes.md"}',
              },
            },
          ],
        ),
        const StreamingChunk(),
        const StreamingChunk(),
      ]);
      rig.gateway.resultData = {
        'text': 'Grid upgrades are needed. https://example.org/grid',
      };
      final handle = rig.start();
      final events = <TurnEvent>[];
      final subscription = handle.events.listen(events.add);
      final outcome = await handle.outcome;
      await subscription.cancel();
      // A file read is evidence for the model, never text for the person.
      expect(outcome.finalText, isNot(contains('Grid upgrades are needed.')));
      expect(outcome.finalText, isNot(contains('https://example.org/grid')));
      expect(outcome.finalText, contains('No sources'));
      expect(outcome.finalText, contains('Gaps'));
      expect(outcome.citations, isEmpty);
      expect(rig.store.rows.last.display.citations, isEmpty);
      expect(rig.store.rows.last.role, SessionRole.assistant);
      expect(events.whereType<TurnFinished>(), hasLength(1));
    },
  );
  for (final summary in ['report', 'failure', 'timeout', 'raw']) {
    test('step cap with $summary summary never exposes ledger JSON', () async {
      final stalled = Completer<StreamingChunk>();
      final clock = BudgetClock();
      final rig = _Rig([
        const StreamingChunk(
          finishReason: 'tool_calls',
          toolCalls: [
            {
              'id': 'ledger',
              'function': {
                'name': 'read_file',
                'arguments': '{"path":"/chat/research/wind/ledger.json"}',
              },
            },
          ],
        ),
        if (summary == 'report')
          const StreamingChunk(content: 'Partial comparison: grid needs work.')
        else if (summary == 'failure')
          StateError('Synthetic summary failure')
        else if (summary == 'raw')
          const StreamingChunk(content: '{"version":1,"sources":[]}')
        else
          stalled.future,
      ]);
      // The stalled report outlasts the 60 s closing window of a 4 min
      // research limit.
      rig.service.onCall = (call) {
        if (call == 2 && summary == 'timeout') {
          scheduleMicrotask(() => clock.advance(const Duration(seconds: 60)));
        }
      };
      rig.gateway.resultData = {
        'path': '/chat/research/wind/ledger.json',
        'content':
            '1|{\n2|  "version": 1,\n3|  "sources": [\n'
            '4|    {"title":"Grid study","url":"https://example.org/grid",'
            '"notes":"Grid upgrades are needed."}\n5|  ]\n6|}',
        'revision': 1,
      };
      late TurnOutcome outcome;
      try {
        outcome = await rig.start(clock: clock).outcome;
      } finally {
        if (!stalled.isCompleted) stalled.complete(const StreamingChunk());
      }
      expect(outcome.reason, TurnStopReason.iterationCapSummary);
      expect(rig.service.calls, 2);
      expect(rig.service.toolsByCall.last, isNull);
      expect(outcome.finalText, isNot(contains('"sources"')));
      expect(outcome.finalText, isNot(contains('"content"')));
      expect(outcome.finalText, isNot(contains('1|{')));
      if (summary == 'report') {
        expect(outcome.finalText, contains('Partial comparison'));
      } else {
        // The fallback lists no file text, only the gaps.
        expect(outcome.finalText, isNot(contains('Grid study')));
        expect(outcome.finalText, isNot(contains('Grid upgrades are needed.')));
        expect(outcome.finalText, contains('No sources'));
        expect(outcome.finalText, contains('Gaps'));
      }
      expect(rig.store.rows.last.text, outcome.finalText);
    });
  }

  test('empty ledger is no sources, not a source excerpt', () {
    final research = ResearchCompletion(const ResearchLimits());
    research.observeTool(
      'read_file',
      ToolExecutionOutcome(
        content: jsonEncode({
          'path': '/chat/research/wind/ledger.json',
          'content': '1|{\n2|  "version": 1,\n3|  "sources": []\n4|}',
        }),
        outcome: SessionToolOutcome.ok,
        effect: SessionEffect.none,
      ),
    );
    final report = research.fallback(researchLocalizations());
    expect(report, contains('No sources'));
    expect(report, isNot(contains('"sources"')));
    expect(report, isNot(contains('ledger.json')));
  });

  test('a search hit that was never opened is not a fallback source', () {
    final research = ResearchCompletion(const ResearchLimits());
    research.observeTool(
      'web_search',
      ToolExecutionOutcome(
        content: jsonEncode({
          'results': [
            {
              'title': 'Grid plan',
              'url': 'https://example.org/plan',
              'snippet': 'Connections need study.',
            },
          ],
        }),
        outcome: SessionToolOutcome.ok,
        effect: SessionEffect.none,
      ),
    );
    final report = research.fallback(researchLocalizations());
    expect(report, contains('No sources'));
    expect(report, isNot(contains('Grid plan')));
    expect(report, isNot(contains('https://example.org/plan')));
    expect(report, isNot(contains('Connections need study.')));
    expect(report, isNot(contains('"results"')));
  });

  test('the research fallback links pages read and never quotes them', () {
    const sentinel = 'RAW_PAGE_SENTINEL_7f3a';
    final research = ResearchCompletion(const ResearchLimits());
    research.observeTool(
      'web_extract',
      ToolExecutionOutcome(
        content: jsonEncode({
          'results': [
            {
              'url': 'https://example.org/wind?token=SECRET#part',
              'final_url': 'https://example.org/wind?token=SECRET#part',
              'status': 'ok',
              'title': '',
              'content': '---\nname: skill\n---\n$sentinel page text',
            },
          ],
        }),
        outcome: SessionToolOutcome.ok,
        effect: SessionEffect.none,
      ),
    );
    research.observeTool(
      'web_extract',
      const ToolExecutionOutcome(
        content: '{"results":[]}',
        outcome: SessionToolOutcome.error,
        effect: SessionEffect.none,
      ),
    );
    final l10n = researchLocalizations();
    final report = research.fallback(l10n);
    expect(
      report,
      '${l10n.agentRuntimeTurnPartiallyFailed}\n\n'
      '## ${l10n.sources}\n\n'
      '- [example.org/wind](https://example.org/wind)\n\n'
      '## ${l10n.researchProgressGapsLabel}\n'
      '${l10n.agentRuntimeTurnPartiallyFailed}\n'
      '- web_extract: ${l10n.deepResearchProgressFailed}',
    );
    expect(report, isNot(contains(sentinel)));
    expect(report, isNot(contains('SECRET')));
    expect(report, isNot(contains('# ${l10n.report}')));
    expect(report, isNot(contains('name:')));
  });

  test('reports beginning with a citation keep their prose', () {
    final research = ResearchCompletion(const ResearchLimits());
    const report = '[1] Grid upgrades are needed. [Grid](https://example.org)';
    expect(research.decorate(report, researchLocalizations()), report);
  });

  test('all-success research keeps the supplied final report', () async {
    final rig = _Rig([
      const StreamingChunk(
        content: 'Final report [Grid](https://example.org/grid)',
      ),
    ]);
    final outcome = await rig.start().outcome;
    expect(outcome.reason, TurnStopReason.completed);
    expect(outcome.finalText, 'Final report [Grid](https://example.org/grid)');
    expect(rig.service.calls, 1);
  });

  test('a spend limit still ends with a visible research answer', () async {
    final rig = _Rig([]);
    rig.gateway.admissionError = const BudgetExceededException('Synthetic cap');
    final outcome = await rig.start().outcome;
    expect(outcome.reason, TurnStopReason.budgetBlocked);
    expect(outcome.finalText, isNotEmpty);
    expect(outcome.finalText, contains('No sources'));
    expect(rig.store.rows.last.role, SessionRole.assistant);
    expect(rig.service.calls, 0);
  });

  test(
    'work exhausted before model admission still adds the gap note',
    () async {
      final rig = _Rig([
        const StreamingChunk(content: 'Partial report'),
      ], limits: const ResearchLimits(work: Duration.zero));
      final outcome = await rig.start(clock: BudgetClock()).outcome;
      expect(outcome.reason, TurnStopReason.timeCapSummary);
      expect(outcome.finalText, contains('Partial report'));
      expect(
        outcome.finalText,
        contains(researchLocalizations().hermesProblemTimedOut),
      );
      expect(rig.store.rows.last.text, outcome.finalText);
      expect(rig.service.calls, 1);
      expect(rig.service.toolsByCall.single, isNull);
    },
  );

  test('provider timeout before work expiry still adds the gap note', () async {
    final rig = _Rig([
      TimeoutException('Synthetic provider timeout'),
      TimeoutException('Synthetic provider timeout'),
      const StreamingChunk(content: 'Partial report'),
    ]);
    final outcome = await rig.start(clock: BudgetClock()).outcome;
    expect(outcome.reason, TurnStopReason.timeCapSummary);
    expect(outcome.finalText, contains('Partial report'));
    expect(
      outcome.finalText,
      contains(researchLocalizations().hermesProblemTimedOut),
    );
    expect(rig.service.calls, 3);
    expect(rig.service.toolsByCall.last, isNull);
  });

  for (final setupTime in [Duration.zero, const Duration(milliseconds: 1)]) {
    test(
      setupTime == Duration.zero
          ? 'coincident deadlines still reach the reserved research report call'
          : 'a stalled parent model still reaches the reserved report call',
      () async {
        final clock = BudgetClock();
        final stalled = Completer<StreamingChunk>();
        final started = Completer<void>();
        final rig = _Rig(
          [
            stalled.future,
            const StreamingChunk(
              content: 'Partial report; source lookup timed out.',
            ),
          ],
          limits: const ResearchLimits(
            work: Duration(milliseconds: 250),
            synthesis: Duration(milliseconds: 250),
          ),
          beforeResolve: () {
            if (!started.isCompleted) clock.advance(setupTime);
          },
        );
        rig.service.onCall = (call) {
          if (call == 1) started.complete();
        };
        final handle = rig.start(clock: clock);
        await started.future;
        // Setup can move the research alarm past the watchdog deadline. Pin
        // both orders instead of relying on how warm the model code is.
        clock.advance(const Duration(milliseconds: 250) - setupTime);
        late TurnOutcome outcome;
        try {
          outcome = await handle.outcome.timeout(const Duration(seconds: 2));
        } finally {
          stalled.complete(const StreamingChunk(content: 'Late reply'));
          handle.cancel();
          await handle.outcome;
        }
        expect(outcome.finalText, contains('Partial report'));
        expect(outcome.finalText, contains('unknown'));
        expect(outcome.reason, TurnStopReason.timeCapSummary);
        expect(rig.store.rows.last.text, outcome.finalText);
        expect(rig.service.calls, 2);
        expect(rig.service.toolsByCall.last, isNull);
      },
    );
  }

  test('code-only rounds consume the research step budget', () async {
    const code = StreamingChunk(
      finishReason: 'tool_calls',
      toolCalls: [
        {
          'id': 'code',
          'function': {'name': 'execute_code', 'arguments': '{}'},
        },
      ],
    );
    const spec = RuntimeToolSpec(
      name: 'execute_code',
      functionSchema: {'type': 'function'},
      binding: KernelDirectBinding('execute_code'),
      parallelClass: ToolParallelClass.barrier,
      effectClass: ToolEffectClass.localWrite,
      kernelNames: {'execute_code'},
      familyId: 'code',
    );
    final rig = _Rig(
      [code, code, const StreamingChunk(content: 'Final report')],
      specs: [spec],
      limits: const ResearchLimits(steps: 2),
    );
    final handle = rig.start();
    final streamed = StringBuffer();
    final subscription = handle.events.listen((event) {
      if (event is AssistantTextDelta) streamed.write(event.delta);
    });
    final outcome = await handle.outcome;
    await subscription.cancel();
    expect(streamed.toString(), 'Final report');
    expect(outcome.reason, TurnStopReason.iterationCapSummary);
    expect(outcome.finalText, 'Final report');
    expect(rig.gateway.invocations, 2);
    expect(rig.service.toolsByCall.last, isNull);
  });
  for (final fromCallSignal in [true, false]) {
    test(
      'research code ${fromCallSignal ? 'call signal' : 'internal stop'} keeps parent alive',
      () async {
        final model = Completer<StreamingChunk>();
        final rig = _Rig([model.future]);
        final handle = rig.start();
        final scope = rig.lastScope!;
        final contexts = InMemoryRuntimeRunContextRegistry()
          ..bind(scope.run.id, scope);
        final bridge = _Bridge();
        final cancelled = Completer<void>();
        final execution = RuntimeExecuteCodeExecutor(contexts, bridge).execute(
          AgentCapabilityCall(
            run: scope.run,
            name: 'v2_execute_code',
            arguments: {'code': 'print(1)'},
            executionScope: null,
            cancellationSignal: cancelled.future,
          ),
        );
        await bridge.started.future;
        if (fromCallSignal) {
          cancelled.complete();
        } else {
          bridge.scope!.token.cancel();
        }
        try {
          await execution.timeout(const Duration(seconds: 2));
          expect(bridge.scope!.token.isCancelled, isTrue);
          expect(scope.token.isCancelled, isFalse);
        } finally {
          if (!cancelled.isCompleted) cancelled.complete();
          handle.cancel();
          model.complete(const StreamingChunk(content: 'Late answer'));
          await execution;
          expect((await handle.outcome).reason, TurnStopReason.cancelled);
        }
      },
    );
  }
}

class _Rig {
  _Rig(
    List<Object> chunks, {
    this.specs = const [readSpec],
    ResearchLimits limits = const ResearchLimits(),
    void Function()? beforeResolve,
  }) : service = _ModelService(chunks) {
    final resolver = _Resolver(service, beforeResolve);
    final dispatcher = RuntimeToolDispatcherImpl(
      registry: _Registry(),
      gateway: gateway,
      store: store,
      files: _Files(),
    );
    loop = TurnLoopImpl(
      store: store,
      models: resolver,
      gateway: gateway,
      rounds: ToolRoundExecutor(store: store, dispatcher: dispatcher),
      context: _Context(),
      texts: _Texts(),
      researchLimits: limits,
      retryDelay: (_) async {},
    );
  }
  final store = _Store(const SessionNudgeCounters());
  final gateway = _Gateway();
  final List<RuntimeToolSpec> specs;
  final _ModelService service;
  late final TurnLoopImpl loop;
  RuntimeTurnScope? lastScope;
  TurnHandle start({BudgetClock? clock}) {
    final now = DateTime.utc(2026);
    final ledger = SkillReadLedger();
    final surface = ToolSurface(
      tools: specs,
      serverTools: const [],
      aliases: const {},
    );
    final run = AgentRun(
      id: 1,
      title: '',
      query: '',
      runType: 'agent_v2',
      status: AgentRunStatus.running,
      createdAt: now,
      updatedAt: now,
      localRevision: 0,
      pendingSync: false,
      isDeleted: false,
    );
    final scope = RuntimeTurnScope(
      run: run,
      session: store.session,
      kind: TurnKind.live,
      model: model,
      workspace: const WorkspaceScopeBinding(conversationId: 1),
      token: AgentRunCancellationToken(runId: 1, syncId: 'test'),
      surface: surface,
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
    lastScope = scope;
    if (clock != null) {
      TurnWorkBudget.begin(
        scope,
        const TurnPolicy(maxIterations: 1),
        now: () => clock.now,
        timer: clock.timer,
      );
    }
    return loop.start(
      TurnRequest(
        scope: scope,
        prompt: FrozenPrompt(
          systemPrompt: 'system',
          stableChars: 6,
          toolSchemas: surface.functionSchemas,
          surface: surface.toManifest(),
          inputsFingerprint: 'i',
          modelKey: model.id,
          frozenAt: now,
        ),
        newInput: const [
          SessionMessageDraft(
            role: SessionRole.user,
            kind: SessionMessageKind.normal,
            content: [SessionTextPart('Compare wind and grid.')],
          ),
        ],
        policy: const TurnPolicy(maxIterations: 1),
        steering: SteeringQueueImpl(),
        ephemeralPrefix: [
          SessionMessage(
            id: -1,
            sessionId: 1,
            seq: -1,
            role: SessionRole.user,
            kind: SessionMessageKind.normal,
            content: const [
              SessionTextPart('Use the deep-research skill for this request.'),
            ],
            active: true,
            createdAt: now,
          ),
        ],
      ),
    );
  }
}

class _Registry extends Fake implements ToolRegistry {}

class _Files extends Fake implements WorkspaceFileStore {}

class _Store extends Fake implements SessionStore {
  _Store(SessionNudgeCounters counters) : session = _session(counters);
  AgentSessionRecord session;
  final rows = <SessionMessage>[];
  bool failAssistantToolAppend = false;
  Future<void> Function()? beforeClearActive;
  void setFrozen(FrozenPrompt prompt) {
    session = AgentSessionRecord(
      id: session.id,
      sessionUuid: session.sessionUuid,
      kind: session.kind,
      conversationId: session.conversationId,
      frozenPrompt: prompt,
      compressionCount: session.compressionCount,
      counters: session.counters,
      todos: session.todos,
      state: session.state,
      activeTurnRunId: session.activeTurnRunId,
      createdAt: session.createdAt,
      updatedAt: session.updatedAt,
    );
  }

  @override
  Future<AgentSessionRecord?> getSession(int id) async => session;
  @override
  Future<List<SessionMessage>> append(
    int id,
    List<SessionMessageDraft> drafts, {
    AgentSessionStatePatch Function(List<SessionMessage>)? statePatch,
  }) async {
    if (failAssistantToolAppend && drafts.any((d) => d.toolCalls.isNotEmpty)) {
      throw StateError('disk full');
    }
    final result = <SessionMessage>[];
    for (final draft in drafts) {
      final row = SessionMessage(
        id: rows.length + 1,
        sessionId: id,
        seq: rows.length + 1,
        role: draft.role,
        kind: draft.kind,
        content: draft.content,
        toolCalls: draft.toolCalls,
        toolCallId: draft.toolCallId,
        toolName: draft.toolName,
        reasoningText: draft.reasoningText,
        providerReplay: draft.providerReplay,
        active: true,
        turnRunId: draft.turnRunId,
        chatMessageId: draft.chatMessageId,
        effect: draft.effect,
        display: draft.display,
        createdAt: DateTime.now(),
      );
      rows.add(row);
      result.add(row);
    }
    if (statePatch != null) await patchSession(id, statePatch(result));
    return result;
  }

  @override
  Future<List<SessionMessage>> activeMessages(int id) async => rows;
  @override
  Future<SessionMessage?> lastActive(int id) async =>
      rows.isEmpty ? null : rows.last;
  @override
  Future<void> patchSession(int id, AgentSessionStatePatch patch) async {
    if (patch.clearActiveTurn) await beforeClearActive?.call();
    session = AgentSessionRecord(
      id: session.id,
      sessionUuid: session.sessionUuid,
      kind: session.kind,
      conversationId: session.conversationId,
      compressionCount: session.compressionCount,
      counters: patch.counters ?? session.counters,
      todos: session.todos,
      state: {...session.state, ...patch.stateUpdates},
      frozenPrompt: session.frozenPrompt,
      lastModelCallAt: patch.lastModelCallAt ?? session.lastModelCallAt,
      lastPromptTokens: patch.lastPromptTokens ?? session.lastPromptTokens,
      activeTurnRunId: patch.clearActiveTurn
          ? null
          : patch.activeTurnRunId ?? session.activeTurnRunId,
      createdAt: session.createdAt,
      updatedAt: DateTime.now(),
    );
  }

  static AgentSessionRecord _session(SessionNudgeCounters counters) =>
      AgentSessionRecord(
        id: 1,
        sessionUuid: 'session-1',
        kind: AgentSessionKind.chat,
        conversationId: 1,
        compressionCount: 0,
        counters: counters,
        todos: const [],
        state: const {},
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );
}

class _Gateway extends Fake implements RuntimeCapabilityGateway {
  @override
  Future<void> recordSearchSourceUrls(
    RuntimeTurnScope turn,
    Iterable<String> urls,
  ) async {}

  Future<KernelInvocationResult> Function(KernelInvocationRequest)? invokeCell;
  Object? usageError;
  Object? admissionError;
  final modelFailures = <Object?>[];
  final usageModels = <String>[];
  int invocations = 0;
  int active = 0;
  int maxActive = 0;
  Duration delay = Duration.zero;
  Future<void>? wait;
  Object? throwOnInvoke;
  Map<String, dynamic>? resultData;
  Map<String, Object?>? lastContinuation;
  final started = Completer<void>();
  @override
  AgentCapabilityDefinition? definition(String name) =>
      AgentCapabilityDefinition(
        name: name,
        description: '',
        parameters: const {},
        requiredPermissionCategory:
            AgentPermissionCategory.workspaceContentRead,
        purity: name == 'read_file'
            ? AgentCapabilityPurity.pureRead
            : AgentCapabilityPurity.sideEffecting,
        costClass: AgentCapabilityCostClass.cheap,
      );
  @override
  AgentPermissionDecision preview(
    RuntimeTurnScope turn,
    String name,
    Map<String, Object?> args,
  ) => AgentPermissionDecision.allow;
  @override
  Future<KernelInvocationResult> invoke(KernelInvocationRequest request) async {
    if (invokeCell != null) return invokeCell!(request);
    invocations++;
    lastContinuation = request.pauseContinuation();
    if (throwOnInvoke case final error?) throw error;
    active++;
    if (active > maxActive) maxActive = active;
    if (!started.isCompleted) started.complete();
    await wait;
    if (delay != Duration.zero) await Future<void>.delayed(delay);
    active--;
    return KernelInvocationResult(
      kernelName: request.kernelName,
      result: AgentCapabilityResult.ok(resultData ?? {'value': 'ok'}),
      purity: AgentCapabilityPurity.pureRead,
      dispatched: true,
    );
  }

  @override
  Future<GenerationAdmissionReservation?> admitPaidModelCall(
    RuntimeTurnScope turn,
    UnifiedModel model,
  ) async {
    if (admissionError case final error?) throw error;
    return null;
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
    modelFailures.add(failure);
    usageModels.add(model.uniqueKey);
    if (usageError case final error?) throw error;
  }
}

class _Resolver extends Fake implements AgentModelResolver {
  _Resolver(this.service, this.beforeResolve);
  final _ModelService service;
  final void Function()? beforeResolve;
  @override
  Future<AgentModelService?> serviceFor(UnifiedModel model) async {
    beforeResolve?.call();
    return service;
  }

  @override
  ModelCapabilityProfile profileFor(UnifiedModel model) =>
      ModelCapabilityProfile(
        supportsTools: model.supportsTools,
        supportsServerWebSearch: false,
        supportsVision: model.supportsVision,
        replayKind: ProviderReplayKind.none,
        contextLength: 128000,
        cacheRoute: model.provider == ApiProviderType.chatGpt
            ? PromptCacheRoute.codexKey
            : PromptCacheRoute.implicitPrefix,
      );
}

class _ModelService extends Fake implements AgentModelService {
  _ModelService(this.chunks);
  final List<Object> chunks;
  var calls = 0;
  final modelIds = <String>[];
  final seen = <List<ChatMessage>>[];
  final toolsByCall = <List<Map<String, dynamic>>?>[];
  final cacheByCall = <PromptCacheDirectives>[];
  void Function(int)? onCall;
  @override
  Stream<StreamingChunk> streamMessage({
    required String modelId,
    required List<ChatMessage> messages,
    dynamic transferPurpose,
    dynamic transferOperation,
    bool Function()? requestIsCurrent,
    String? freeTierPurpose,
    double? temperature,
    int? maxTokens,
    String? reasoningEffort,
    double? topP,
    int? topK,
    double? minP,
    double? topA,
    double? frequencyPenalty,
    double? presencePenalty,
    double? repetitionPenalty,
    int? seed,
    List<String>? stopSequences,
    bool supportsImageGeneration = false,
    bool zdrEnabled = false,
    bool webSearchEnabled = false,
    dynamic webSearchSettings,
    List<Map<String, dynamic>>? tools,
    dynamic serverTools,
    dynamic onServerToolActivity,
    dynamic promptCache,
    bool captureProviderReplay = false,
    dynamic cancelToken,
  }) async* {
    modelIds.add(modelId);
    seen.add(List<ChatMessage>.of(messages));
    toolsByCall.add(tools);
    cacheByCall.add(promptCache as PromptCacheDirectives);
    onCall?.call(calls + 1);
    final next = chunks[calls++];
    if (next is Exception || next is Error) throw next;
    if (next is Future<StreamingChunk>) {
      yield await next;
    } else {
      yield next as StreamingChunk;
    }
  }
}

class _Context extends Fake implements TurnLoopContext {
  final serializedModels = <String>[];
  final compressionModels = <String>[];
  bool allowForced = false;
  int forcedCalls = 0;
  void Function()? onCompress;
  @override
  Future<List<ChatMessage>> serialize(
    TurnRequest request,
    List<SessionMessage> active,
    UnifiedModel model,
  ) async {
    serializedModels.add(model.uniqueKey);
    return [
      const ChatMessage(role: 'system', content: 'system'),
      ...active
          .where((m) => m.isSentToModel)
          .map(
            (m) => ChatMessage(
              role: m.role.name,
              content: m.text,
              toolCallId: m.toolCallId,
              toolCalls: m.toolCalls
                  .map(
                    (c) => {
                      'id': c.id,
                      'function': {
                        'name': c.name,
                        'arguments': c.argumentsJson,
                      },
                    },
                  )
                  .toList(),
            ),
          ),
    ];
  }

  @override
  Future<bool> maybeCompress(
    TurnRequest request, {
    required bool forced,
    required UnifiedModel model,
  }) async {
    compressionModels.add(model.uniqueKey);
    if (!forced) onCompress?.call();
    if (forced) forcedCalls++;
    return forced && allowForced;
  }
}

class _Texts extends Fake implements HermesPromptTexts {
  @override
  String visualAnswersGuidance(VisualsLevel level) => '';

  @override
  String formatSteerMarker(String text) => '[steer] $text';
}

class _Bridge extends Fake implements CodeRpcBridge {
  final started = Completer<void>();
  RuntimeTurnScope? scope;
  @override
  Future<CodeRpcRunResult> run({
    required RuntimeTurnScope turn,
    required String executeCodeCallId,
    required String code,
    Duration wallClock = const Duration(seconds: 30),
    int maxToolCalls = 50,
    int maxStdoutBytes = 50000,
  }) async {
    scope = turn;
    started.complete();
    await turn.token.cancelled;
    return const CodeRpcRunResult(
      stdout: '',
      stdoutTruncated: false,
      toolCallsMade: 0,
      timedOut: false,
      cancelled: true,
    );
  }
}
