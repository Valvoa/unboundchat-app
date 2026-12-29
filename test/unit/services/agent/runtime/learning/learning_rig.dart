// SPDX-License-Identifier: MIT
// Shared real-stack rig for the R5b learning tests: an in-memory database,
// the real session store, turn loop, tool round, dispatcher, skill and memory
// repositories and their kernel executors. Only the model and the kernel
// gateway are fakes; the gateway calls the real executors directly.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_learning_job_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_store_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_skill_store_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_model.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_read_models.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/compression/context_compressor.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/facade/turn_loop_context.dart';
import 'package:unboundchat/services/agent/runtime/learning/learning_coordinator_impl.dart';
import 'package:unboundchat/services/agent/runtime/learning/review_fork_runner.dart';
import 'package:unboundchat/services/agent/runtime/learning/skill_curator.dart';
import 'package:unboundchat/services/agent/runtime/loop/steering_queue.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_dispatcher.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_round_executor.dart';
import 'package:unboundchat/services/agent/runtime/loop/turn_loop.dart';
import 'package:unboundchat/services/agent/runtime/memory/memory_tool.dart';
import 'package:unboundchat/services/agent/runtime/prompt/hermes_prompt_texts_adapter.dart';
import 'package:unboundchat/services/agent/runtime/prompt/prompt_assembler.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/agent/runtime/skills/skill_tools.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_registry_impl.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_schema_catalog_adapter.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';

import '../../../../../helpers/test_database.dart';

const rigModel = UnifiedModel(
  id: 'anthropic/claude-test',
  name: 'Claude test',
  provider: ApiProviderType.openRouter,
  supportsTools: true,
);

/// One model request as the provider saw it.
class RecordedRequest {
  RecordedRequest(
    this.modelId,
    this.messages,
    this.tools,
    this.cache,
    this.cancellation,
  );
  final String modelId;
  final List<ChatMessage> messages;
  final List<Map<String, dynamic>>? tools;
  final PromptCacheDirectives? cache;
  final CancelToken? cancellation;

  String get system => messages.first.content;
  String get lastUser =>
      messages.lastWhere((message) => message.role == 'user').content;
  bool get isReview => lastUser.contains('You can only call');
}

typedef Responder = FutureOr<StreamingChunk> Function(RecordedRequest request);

var _callCounter = 0;

StreamingChunk toolCall(
  String name,
  Map<String, Object?> args, {
  String? id,
  int promptTokens = 0,
}) => StreamingChunk(
  finishReason: 'tool_calls',
  usage: _usage(promptTokens),
  toolCalls: [
    {
      'id': id ?? 'call_${name}_${++_callCounter}',
      'type': 'function',
      'function': {'name': name, 'arguments': jsonEncode(args)},
    },
  ],
);

TokenUsage? _usage(int promptTokens) => promptTokens == 0
    ? null
    : TokenUsage(
        promptTokens: promptTokens,
        completionTokens: 1,
        totalTokens: promptTokens + 1,
      );

StreamingChunk text(String content, {int promptTokens = 0}) => StreamingChunk(
  content: content,
  finishReason: 'stop',
  usage: _usage(promptTokens),
);

class ScriptedModel extends Fake implements AgentModelService {
  final requests = <RecordedRequest>[];
  final List<Responder> live = [];
  final List<Responder> review = [];
  Responder? reviewFallback;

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
    final request = RecordedRequest(
      modelId,
      messages,
      tools,
      promptCache as PromptCacheDirectives?,
      cancelToken as CancelToken?,
    );
    requests.add(request);
    final queue = request.isReview ? review : live;
    final responder = queue.isNotEmpty
        ? queue.removeAt(0)
        : request.isReview
        ? reviewFallback ?? (_) => text('Nothing to save.')
        : (_) => text('ok');
    yield await responder(request);
  }

  List<RecordedRequest> get reviewRequests =>
      requests.where((request) => request.isReview).toList();
  List<RecordedRequest> get liveRequests =>
      requests.where((request) => !request.isReview).toList();
}

class RigResolver implements AgentModelResolver {
  RigResolver(this.service);
  final ScriptedModel service;
  int contextLength = 200000;
  @override
  Future<AgentModelService?> serviceFor(UnifiedModel model) async => service;
  @override
  ModelCapabilityProfile profileFor(UnifiedModel model) =>
      ModelCapabilityProfile(
        supportsTools: true,
        supportsServerWebSearch: false,
        supportsVision: false,
        replayKind: ProviderReplayKind.none,
        contextLength: contextLength,
        cacheRoute: PromptCacheRoute.none,
      );
  @override
  Future<UnifiedModel?> fallbackFor(UnifiedModel model) async => null;
}

/// Routes kernel calls straight to the real v2 executors.
class KernelGateway implements RuntimeCapabilityGateway {
  KernelGateway(this.executors);
  final Map<String, AgentCapabilityExecutor> executors;
  final invoked = <String>[];
  final registered = <int>[];
  int promptTokens = 0;

  @override
  AgentCapabilityDefinition? definition(String kernelName) =>
      executors[kernelName]?.definition;

  @override
  AgentPermissionDecision preview(
    RuntimeTurnScope turn,
    String kernelName,
    Map<String, Object?> arguments,
  ) => AgentPermissionDecision.allow;

  @override
  Future<KernelInvocationResult> invoke(KernelInvocationRequest request) async {
    invoked.add(request.kernelName);
    final executor = executors[request.kernelName]!;
    final result = await executor.execute(
      AgentCapabilityCall(
        run: request.turn.run,
        name: request.kernelName,
        arguments: Map<String, dynamic>.from(request.arguments),
        executionScope: null,
      ),
    );
    return KernelInvocationResult(
      kernelName: request.kernelName,
      result: result,
      purity: executor.definition.purity,
      dispatched: true,
    );
  }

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
  }) async {
    promptTokens += usage?.promptTokens ?? 0;
  }

  @override
  Future<void> recordSearchSourceUrls(
    RuntimeTurnScope turn,
    Iterable<String> urls,
  ) async {}

  @override
  Future<void> registerTurn(
    RuntimeTurnScope turn,
    Future<void> completion,
  ) async {
    registered.add(turn.run.id);
  }

  @override
  Future<void> cancelTurn(String runSyncId) async {}

  @override
  void setParkedPauseResumer(
    RuntimeV2PauseResumer resumer, {
    required PrivacyPolicySource privacyPolicy,
  }) {}
}

class _FileExecutor implements AgentCapabilityExecutor {
  _FileExecutor(this.name);
  final String name;
  @override
  AgentCapabilityDefinition get definition => AgentCapabilityDefinition(
    name: name,
    description: name,
    parameters: const {'type': 'object'},
    requiredPermissionCategory: AgentPermissionCategory.workspaceContentRead,
    purity: name == 'v2_read_file'
        ? AgentCapabilityPurity.pureRead
        : AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
  );
  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async =>
      AgentCapabilityResult.ok({'content': 'file body'});
}

/// Stand-in for the files family: `read_file` (whitelisted for reviews) and
/// `write_file` (never whitelisted), with their real Hermes schemas.
class FilesFamily implements RuntimeToolFamily {
  const FilesFamily();
  @override
  String get familyId => 'files';
  @override
  Map<String, ToolAdapter> get adapters => const {};
  @override
  Future<List<RuntimeToolSpec>> tools(
    ToolSurfaceRequest request,
    ToolSchemaCatalog schemas,
  ) async => [
    for (final name in const ['read_file', 'write_file'])
      RuntimeToolSpec(
        name: name,
        functionSchema: schemas.functionSchema(name),
        binding: KernelDirectBinding('v2_$name'),
        parallelClass: ToolParallelClass.barrier,
        effectClass: name == 'read_file'
            ? ToolEffectClass.readOnly
            : ToolEffectClass.localWrite,
        kernelNames: {'v2_$name'},
        familyId: familyId,
      ),
  ];
}

class _Files extends Fake implements WorkspaceFileStore {}

class MemorySchedule implements CuratorScheduleStore {
  DateTime? last;
  @override
  Future<DateTime?> lastRunAt() async => last;
  @override
  Future<void> setLastRunAt(DateTime at) async => last = at;
}

/// A finished parent turn, ready to hand to the coordinator.
class ParentTurn {
  ParentTurn(this.scope, this.prompt, this.outcome);
  final RuntimeTurnScope scope;
  final FrozenPrompt prompt;
  final TurnOutcome outcome;

  TurnOutcome withTriggers({bool memory = false, bool skills = false}) =>
      TurnOutcome(
        reason: outcome.reason,
        finalText: outcome.finalText,
        iterationsUsed: outcome.iterationsUsed,
        toolCallCount: outcome.toolCallCount,
        reviewMemory: memory,
        reviewSkills: skills,
        finalAssistantMessageId: outcome.finalAssistantMessageId,
      );
}

class LearningRig {
  LearningRig._(this.db);

  static Future<LearningRig> create({AppDatabase? db}) async {
    final rig = LearningRig._(db ?? createTestDatabase());
    if (db == null) addTearDown(rig.db.close);
    await rig._init();
    return rig;
  }

  final AppDatabase db;
  late final DriftSessionStore sessions = DriftSessionStore(db);
  late final AgentRunRepository runs = AgentRunRepository(db);
  late final DriftSkillRepository skills = DriftSkillRepository(db);
  late final DriftMemoryRepository memory = DriftMemoryRepository(db);
  late final AgentLearningJobRepository jobs = AgentLearningJobRepository(db);
  final contexts = InMemoryRuntimeRunContextRegistry();
  final model = ScriptedModel();
  late final RigResolver resolver = RigResolver(model);
  final texts = const HermesPromptTextsAdapter();
  late final KernelGateway gateway;
  late final RuntimeToolRegistry registry;
  late final LearningCoordinatorImpl coordinator;
  final schedule = MemorySchedule();
  var settings = const AgentRuntimeSettings();
  LearningRunAuthority? authority = const LearningRunAuthority();
  late int conversationId;
  final files = _Files();

  Future<void> _init() async {
    conversationId =
        (await db
                .into(db.conversations)
                .insertReturning(ConversationsCompanion.insert(title: 'Chat')))
            .id;
    gateway = KernelGateway({
      for (final name in const [
        'v2_skills_list',
        'v2_skill_view',
        'v2_skill_manage',
      ])
        name: RuntimeSkillCapability(name, skills, contexts),
      'v2_memory': RuntimeMemoryCapability(memory, contexts),
      'v2_read_file': _FileExecutor('v2_read_file'),
      'v2_write_file': _FileExecutor('v2_write_file'),
    });
    registry = RuntimeToolRegistry(
      schemas: const HermesToolSchemaCatalog(),
      families: const [
        RuntimeSkillToolFamily(),
        RuntimeMemoryToolFamily(),
        FilesFamily(),
      ],
      files: () => files,
    );
    coordinator = buildCoordinator();
  }

  TurnLoop loop(RuntimeCapabilityGateway through) => TurnLoopImpl(
    store: sessions,
    models: resolver,
    gateway: through,
    rounds: ToolRoundExecutor(
      store: sessions,
      dispatcher: RuntimeToolDispatcherImpl(
        recordFeature: recordedFeatures.add,
        registry: registry,
        gateway: through,
        store: sessions,
        files: files,
      ),
    ),
    context: FacadeTurnLoopContext(
      store: sessions,
      files: files,
      compressor: ContextCompressor(texts: texts),
      models: resolver,
      gateway: through,
    ),
    texts: texts,
  );

  final recordedFeatures = <String>[];

  LearningCoordinatorImpl buildCoordinator({
    Future<void> Function()? startupSettled,
    LearningAuthoritySource? authoritySource,
    LearningStartRegistration? registerStartOwner,
    Duration forkDeadline = const Duration(minutes: 30),
  }) => LearningCoordinatorImpl(
    jobs: jobs,
    sessions: sessions,
    runs: runs,
    models: resolver,
    skills: skills,
    memory: memory,
    forks: LearningForkRunner(
      jobs: jobs,
      sessions: sessions,
      runs: runs,
      registry: registry,
      contexts: contexts,
      gateway: gateway,
      loopFactory: loop,
      promptAssembler: PromptAssembler(texts),
    ),
    texts: texts,
    settings: () => settings,
    authority: authoritySource ?? () async => authority,
    registerStartOwner: registerStartOwner,
    curatorSchedule: schedule,
    forkDeadline: forkDeadline,
    cancelAckTimeout: const Duration(milliseconds: 200),
    startupSettled: startupSettled,
  );

  /// Seeds an agent-created skill as the curator would see it.
  Future<void> seedSkill(
    String name, {
    String body = 'Cite sources at the end of the answer.',
    SkillProvenance provenance = SkillProvenance.agent,
  }) async {
    await skills.importPackage(
      SkillPackage.fromSkillMd(
        '---\nname: $name\ndescription: How to research the web.\n---\n\n'
        '# $name\n\n$body\n',
        provenance: provenance,
      ),
      provenance: provenance,
    );
  }

  /// Runs one real live turn: freezes a prompt over the live surface, then
  /// drives the turn loop with the scripted parent replies.
  Future<ParentTurn> liveTurn(
    String userText, {
    bool privateChat = false,
    int? inConversation,
  }) async {
    final conversationId = inConversation ?? this.conversationId;
    final session = await sessions.openChatSession(conversationId);
    final surface = await registry.build(
      ToolSurfaceRequest(
        kind: TurnKind.live,
        conversationId: conversationId,
        projectId: null,
        model: rigModel,
        modelProfile: resolver.profileFor(rigModel),
        privateChat: privateChat,
        memoryEnabled: settings.memoryEnabled,
        userProfileEnabled: settings.userProfileEnabled,
        grantedSshTargets: const [],
        mcpServers: const [],
        connectorAccountsLinked: false,
        platform: TargetPlatform.android,
      ),
    );
    final existing = session.frozenPrompt;
    final prompt =
        existing ??
        FrozenPrompt(
          systemPrompt:
              'You are the UnboundChat agent.\n\nParent prompt bytes: ${'x' * 64}',
          stableChars: 20,
          toolSchemas: surface.functionSchemas,
          surface: surface.toManifest(),
          inputsFingerprint: 'fixture',
          modelKey: rigModel.uniqueKey,
          frozenAt: DateTime.utc(2026, 9, 28),
        );
    if (existing == null) await sessions.freezePrompt(session.id, prompt);
    final run = await runs.createRun(
      query: 'turn',
      title: 'Chat',
      conversationId: conversationId,
      runType: 'agent_v2',
      metadata: {
        'agentRuntimeVersion': 2,
        'sessionUuid': session.sessionUuid,
        'modelProvider': rigModel.provider.name,
        'modelId': rigModel.id,
        'modelSupportsTools': true,
        'privateChat': privateChat,
      },
    );
    final ledger = SkillReadLedger();
    final scope = RuntimeTurnScope(
      run: run,
      session: (await sessions.getSession(session.id))!,
      kind: TurnKind.live,
      model: rigModel,
      workspace: WorkspaceScopeBinding(conversationId: conversationId),
      token: AgentRunCancellationToken(runId: run.id, syncId: run.syncId!),
      surface: registry.restore(prompt.surface),
      skillLedger: ledger,
      skillViews: SkillReadSession(ledger),
      memoryApplier: MemoryBatchApplier(),
      trustedUrlFetchHosts: const {},
      attended: true,
      skillActor: SkillActor.foregroundAgent,
      userRequestedSkillEdit: false,
      privateChat: privateChat,
      projectId: null,
      settings: settings,
    );
    contexts.bind(run.id, scope);
    final outcome =
        await TurnLoopImpl(
              store: sessions,
              models: resolver,
              gateway: gateway,
              rounds: ToolRoundExecutor(
                store: sessions,
                dispatcher: RuntimeToolDispatcherImpl(
                  registry: registry,
                  gateway: gateway,
                  store: sessions,
                  files: files,
                ),
              ),
              context: FacadeTurnLoopContext(
                store: sessions,
                files: files,
                compressor: ContextCompressor(texts: texts),
                models: resolver,
                gateway: gateway,
              ),
              texts: texts,
            )
            .start(
              TurnRequest(
                scope: scope,
                prompt: prompt,
                newInput: [
                  SessionMessageDraft(
                    role: SessionRole.user,
                    kind: SessionMessageKind.normal,
                    content: [SessionTextPart(userText)],
                    turnRunId: run.id,
                  ),
                ],
                policy: TurnPolicy.live,
                steering: SteeringQueueImpl(),
              ),
            )
            .outcome;
    contexts.unbind(run.id);
    return ParentTurn(scope, prompt, outcome);
  }

  Future<int> newConversation(String title) async =>
      (await db
              .into(db.conversations)
              .insertReturning(ConversationsCompanion.insert(title: title)))
          .id;

  Future<AgentLearningJob> onlyJob() async {
    final rows = await db.select(db.agentLearningJobs).get();
    expect(rows, hasLength(1));
    return rows.single;
  }

  Future<List<AgentLearningJob>> allJobs() =>
      db.select(db.agentLearningJobs).get();
}
