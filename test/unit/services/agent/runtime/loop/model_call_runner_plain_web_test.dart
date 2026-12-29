// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/runtime/bridge/orchestrator_runtime_gateway.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';

import '../../../../../helpers/test_database.dart';
import 'package:unboundchat/core/database/tables.dart' show AgentRunStatus;
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_read_models.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'package:unboundchat/services/api/model_server_tools.dart';
import 'package:unboundchat/services/agent/runtime/loop/model_call_runner.dart';
import 'package:unboundchat/services/agent/runtime/loop/prepared_model_request.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';

const _openRouter = UnifiedModel(
  id: 'mistralai/plain',
  name: 'Plain',
  provider: ApiProviderType.openRouter,
);

const _chatGpt = UnifiedModel(
  id: 'gpt-plain',
  name: 'Plain',
  provider: ApiProviderType.chatGpt,
);

class _Service extends Fake implements AgentModelService {
  _Service({
    this.serverCounts = const [],
    this.chunks = const [
      StreamingChunk(content: 'answer', finishReason: 'stop'),
    ],
  });
  final List<StreamingChunk> chunks;
  final List<int> serverCounts;
  final webFlags = <bool>[];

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
    webFlags.add(webSearchEnabled);
    for (final count in serverCounts) {
      onServerToolActivity?.call(
        ModelServerToolActivity(count: count, queries: ['PRIVATE_QUERY']),
      );
    }
    yield* Stream.fromIterable(chunks);
  }
}

class _Resolver extends Fake implements AgentModelResolver {
  @override
  ModelCapabilityProfile profileFor(UnifiedModel model) =>
      ModelCapabilityProfile(
        supportsTools: model.supportsTools,
        supportsServerWebSearch: false,
        supportsVision: model.supportsVision,
        replayKind: ProviderReplayKind.none,
        contextLength: 128000,
        cacheRoute: PromptCacheRoute.implicitPrefix,
      );
  _Resolver(this.service);
  final _Service service;

  @override
  Future<AgentModelService?> serviceFor(UnifiedModel model) async => service;
}

class _Gateway extends Fake implements RuntimeCapabilityGateway {
  @override
  Future<void> recordSearchSourceUrls(
    RuntimeTurnScope turn,
    Iterable<String> urls,
  ) async {}

  @override
  Future<GenerationAdmissionReservation?> admitPaidModelCall(
    RuntimeTurnScope turn,
    UnifiedModel model,
  ) async => null;

  @override
  Future<void> recordModelCallUsage(
    RuntimeTurnScope turn, {
    required UnifiedModel model,
    String? generationId,
    TokenUsage? usage,
    GenerationAdmissionReservation? admission,
    Object? failure,
  }) async {}
}

RuntimeTurnScope _scope(
  UnifiedModel model, {
  AgentRun? run,
  bool asked = false,
}) {
  final now = DateTime.utc(2026, 9, 28);
  final ledger = SkillReadLedger();
  return RuntimeTurnScope(
    analytics: TurnAnalytics(composerAsked: asked),
    run:
        run ??
        AgentRun(
          id: 1,
          title: '',
          query: '',
          runType: 'agent_v2',
          status: AgentRunStatus.running,
          createdAt: now,
          updatedAt: now,
          localRevision: 1,
          pendingSync: false,
          isDeleted: false,
          syncId: 'run-1',
        ),
    session: AgentSessionRecord(
      id: 1,
      sessionUuid: 'session-1',
      kind: AgentSessionKind.chat,
      conversationId: 1,
      compressionCount: 0,
      counters: const SessionNudgeCounters(),
      todos: const [],
      state: const {},
      createdAt: now,
      updatedAt: now,
    ),
    kind: TurnKind.live,
    model: model,
    workspace: const WorkspaceScopeBinding(conversationId: 1),
    token: AgentRunCancellationToken(runId: 1, syncId: 'run-1'),
    surface: ToolSurface(
      tools: const [],
      serverTools: const [],
      aliases: const {},
    ),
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

class _PageProbe implements AgentCapabilityExecutor {
  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'v2_web_extract_url',
    description: 'Controlled page read',
    parameters: {'type': 'object'},
    requiredPermissionCategory: AgentPermissionCategory.urlFetch,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.cheap,
    egress: [AgentEgressField(argument: 'url', kind: AgentEgressKind.url)],
  );
  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async =>
      AgentCapabilityResult.ok({'content': 'Public facts'});
}

void main() {
  for (final asked in [false, true]) {
    test(
      'provider-native search preserves asked=$asked and cumulative count',
      () async {
        final service = _Service(serverCounts: [1, 1, 2]);
        final features = <String>[];
        final observed = <int>[];
        final runner = ModelCallRunner(
          models: _Resolver(service),
          gateway: _Gateway(),
          now: () => DateTime.utc(2026, 11, 15),
          recordFeature: features.add,
          firstTokenObserver: (_, _, _, _, tools) => observed.add(tools),
        );
        await runner.run(
          scope: _scope(_openRouter, asked: asked),
          iteration: 0,
          prepare: (_) async => const PreparedModelRequest(
            messages: [ChatMessage(role: 'user', content: 'PRIVATE_PROMPT')],
            tools: [],
            serverTools: [],
            cache: PromptCacheDirectives.none,
            sentThroughSeq: null,
          ),
          model: _openRouter,
          emit: (_) {},
        );
        expect(features, everyElement('tool_web_${asked ? 'asked' : 'auto'}'));
        expect(features, isNotEmpty);
        expect(observed, [2]);
        expect(features.join(), isNot(contains('PRIVATE')));
      },
    );
  }
  test('tool turn refuses activation of a plain fallback', () {
    const primary = UnifiedModel(
      id: 'tools/primary',
      name: 'Primary',
      provider: ApiProviderType.openRouter,
      supportsTools: true,
    );
    final runner = ModelCallRunner(
      models: _Resolver(_Service()),
      gateway: _Gateway(),
    );
    runner.activateFallback(_openRouter, primary, _scope(primary), (_) {});
    expect(runner.usingFallback, isFalse);
  });

  test(
    'provider citations reach real URL permission before page reads',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final runs = AgentRunRepository(db);
      final permissions = AgentPermissionService(runs);
      final run = await runs.createRun(
        query: '',
        title: 'Provider search',
        metadata: {
          agentPermissionsMetadataKey: agentPermissionStateForAutonomy(
            AgentAutonomyMode.semiAutonomous,
          ).toJson(),
        },
      );
      final kernel = AgentCapabilityKernel(
        [_PageProbe()],
        runRepository: runs,
        permissionService: permissions,
      );
      final sources = List.generate(14, (i) => 'https://source$i.example/page');
      final service = _Service(
        chunks: [
          StreamingChunk(
            citations: [for (final url in sources) WebSearchCitation(url: url)],
          ),
          const StreamingChunk(content: 'Sources found', finishReason: 'stop'),
        ],
      );
      final models = _Resolver(service);
      final gateway = OrchestratorRuntimeGateway(
        orchestrator: AgentOrchestratorService(runRepository: runs),
        kernel: kernel,
        models: models,
      );
      final turn = _scope(_openRouter, run: run);
      await ModelCallRunner(models: models, gateway: gateway).run(
        scope: turn,
        prepare: (_) async => const PreparedModelRequest(
          messages: [ChatMessage(role: 'user', content: 'Find public sources')],
          tools: [],
          serverTools: [],
          cache: PromptCacheDirectives.none,
          sentThroughSeq: null,
        ),
        model: _openRouter,
        emit: (_) {},
      );
      for (final url in sources) {
        final result = await kernel.execute(
          AgentCapabilityCall(
            run: run,
            name: 'v2_web_extract_url',
            arguments: {'url': url},
            executionScope: kernel.executionScopeForTier(
              AgentCapabilityTier.agent,
            ),
          ),
        );
        expect(result.hasError, false);
      }
      final state = AgentPermissionState.fromRunMetadata(
        runs.decodeMetadata((await runs.getRun(run.id)).metadata),
      );
      expect(state.pendingRequests, isEmpty);
      expect(state.scopedGrants, isEmpty);
      final beforeCancel = (await runs.getRun(run.id)).metadata;
      turn.token.cancel();
      await expectLater(
        gateway.recordSearchSourceUrls(turn, ['https://late.example/source']),
        throwsA(isA<AgentCapabilityCancelledException>()),
      );
      expect((await runs.getRun(run.id)).metadata, beforeCancel);
    },
  );

  Future<bool> webFlagFor({
    required UnifiedModel model,
    required bool plainWebSearch,
    List<Map<String, Object?>> tools = const [],
  }) async {
    final service = _Service();
    final runner = ModelCallRunner(
      models: _Resolver(service),
      gateway: _Gateway(),
    );
    await runner.run(
      scope: _scope(model),
      prepare: (_) async => PreparedModelRequest(
        messages: const [ChatMessage(role: 'user', content: 'hi')],
        tools: tools,
        serverTools: const [],
        cache: PromptCacheDirectives.none,
        sentThroughSeq: null,
      ),
      model: model,
      emit: (_) {},
      plainWebSearch: plainWebSearch,
    );
    return service.webFlags.single;
  }

  test(
    'repeated streamed citations preserve an answer through a real save',
    () async {
      const source = WebSearchCitation(
        url: 'https://example.org/event/confirmed-status',
        title: 'Organizer confirmation and ticket status',
        startIndex: 0,
        endIndex: 6,
      );
      final service = _Service(
        chunks: [
          for (var i = 0; i < 52; i++)
            const StreamingChunk(citations: [source]),
          const StreamingChunk(content: 'answer', finishReason: 'stop'),
        ],
      );
      final result =
          await ModelCallRunner(
            models: _Resolver(service),
            gateway: _Gateway(),
          ).run(
            scope: _scope(_openRouter),
            prepare: (_) async => const PreparedModelRequest(
              messages: [
                ChatMessage(role: 'user', content: 'synthetic question'),
              ],
              tools: [],
              serverTools: [],
              cache: PromptCacheDirectives.none,
              sentThroughSeq: null,
            ),
            model: _openRouter,
            emit: (_) {},
          );
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversationId = await db
          .into(db.conversations)
          .insert(
            ConversationsCompanion.insert(title: 'Synthetic citation save'),
          );
      final store = DriftSessionStore(db);
      final session = await store.openChatSession(conversationId);
      await store.append(session.id, [
        SessionMessageDraft(
          role: SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: [SessionTextPart(result.text)],
          display: SessionDisplayMetadata(
            citations: [
              for (final c in result.citations)
                SessionCitation(
                  url: c.url,
                  title: c.title,
                  startIndex: c.startIndex,
                  endIndex: c.endIndex,
                ),
            ],
          ),
        ),
      ]);
      final restored = (await store.activeMessages(session.id)).single;
      expect(restored.text, 'answer');
      expect(restored.display.citations, hasLength(1));
      expect(restored.display.citations.single.url, source.url);
      expect(restored.display.citations.single.startIndex, 0);
      expect(restored.display.citations.single.endIndex, 6);
    },
  );

  test('citation dedup keeps changed source titles and answer spans', () async {
    const citations = [
      WebSearchCitation(
        url: 'https://example.org/a',
        title: 'A',
        startIndex: 0,
        endIndex: 2,
      ),
      WebSearchCitation(
        url: 'https://example.org/a',
        title: 'A',
        startIndex: 3,
        endIndex: 5,
      ),
      WebSearchCitation(
        url: 'https://example.org/a',
        title: 'Updated',
        startIndex: 0,
        endIndex: 2,
      ),
      WebSearchCitation(
        url: 'https://example.org/b',
        title: 'A',
        startIndex: 0,
        endIndex: 2,
      ),
      WebSearchCitation(url: 'https://example.org/a'),
    ];
    final service = _Service(
      chunks: const [
        StreamingChunk(citations: citations),
        StreamingChunk(
          citations: citations,
          content: 'answer',
          finishReason: 'stop',
        ),
      ],
    );
    final result =
        await ModelCallRunner(
          models: _Resolver(service),
          gateway: _Gateway(),
        ).run(
          scope: _scope(_openRouter),
          prepare: (_) async => const PreparedModelRequest(
            messages: [
              ChatMessage(role: 'user', content: 'synthetic question'),
            ],
            tools: [],
            serverTools: [],
            cache: PromptCacheDirectives.none,
            sentThroughSeq: null,
          ),
          model: _openRouter,
          emit: (_) {},
        );
    expect(
      result.citations.map((c) => (c.url, c.title, c.startIndex, c.endIndex)),
      citations.map((c) => (c.url, c.title, c.startIndex, c.endIndex)),
    );
  });

  test('the plain-path toggle sends the web plugin to OpenRouter', () async {
    expect(await webFlagFor(model: _openRouter, plainWebSearch: true), isTrue);
    expect(
      await webFlagFor(model: _openRouter, plainWebSearch: false),
      isFalse,
    );
  });

  test('a turn with tools never sends the plugin', () async {
    expect(
      await webFlagFor(
        model: _openRouter,
        plainWebSearch: true,
        tools: const [
          {'type': 'function', 'name': 'read_file'},
        ],
      ),
      isFalse,
    );
  });

  test('providers without the plugin never receive it', () async {
    expect(await webFlagFor(model: _chatGpt, plainWebSearch: true), isFalse);
  });
}
