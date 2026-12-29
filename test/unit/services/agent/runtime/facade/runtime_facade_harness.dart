// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'package:unboundchat/services/agent/runtime/loop/turn_resume.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import '../../../../../helpers/runtime_privacy_fixture.dart';
// Shared fakes for facade tests that run the real turn loop, tool round
// executor and Drift session store against an in-memory database. Only the
// model stream, the capability gateway and prompt assembly are scripted.
import 'dart:async';
import 'package:unboundchat/services/agent/trace/agent_trace.dart';

import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_store_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_read_models.dart';
import 'package:unboundchat/features/chat/data/repositories/attachment_repository.dart';
import 'package:unboundchat/features/chat/domain/repositories/conversation_repository.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/learning.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/facade/agent_runtime_facade_impl.dart';
import 'package:unboundchat/services/agent/runtime/facade/turn_bootstrap.dart';
import 'package:unboundchat/services/agent/runtime/prompt/prompt_inputs_resolver.dart';
import 'package:unboundchat/services/agent/runtime/prompt/prompt_assembler.dart';
import 'package:unboundchat/services/agent/runtime/prompt/hermes_prompt_texts_adapter.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_dispatcher.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_round_executor.dart';
import 'package:unboundchat/services/agent/runtime/loop/turn_loop.dart';
import 'package:unboundchat/services/agent/runtime/memory/memory_tool.dart';
import 'package:unboundchat/services/agent/runtime/tools/core/core_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/tools/files/file_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_registry_impl.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_schema_catalog_adapter.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/api/model_server_tools.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';

/// The model every harness turn runs on.
const harnessModel = UnifiedModel(
  id: 'harness-model',
  name: 'harness-model',
  provider: ApiProviderType.openRouter,
  supportsTools: true,
);

/// One scripted model reply.
typedef ScriptedReply = Stream<StreamingChunk> Function();

/// A reply that asks for one `todo_list` view.
ScriptedReply toolCallReply(String id) =>
    () => Stream.value(
      StreamingChunk(
        finishReason: 'tool_calls',
        toolCalls: [
          {
            'id': id,
            'function': {'name': 'todo_list', 'arguments': '{"action":"view"}'},
          },
        ],
      ),
    );

/// A reply that answers with [text].
ScriptedReply textReply(String text) =>
    () => Stream.value(StreamingChunk(content: text));

/// A non-retryable provider 400, optionally after streaming [partial].
ScriptedReply badRequestReply({String? partial}) => () async* {
  if (partial != null) yield StreamingChunk(content: partial);
  throw OpenRouterException('Provider rejected the request', statusCode: 400);
};

class _Files extends Fake implements WorkspaceFileStore {}

/// Replays [replies] in order and records what each call was sent.
class ScriptedModel extends Fake implements AgentModelService {
  ScriptedModel(this.replies, {this.serverActivity});
  final ModelServerToolActivity? serverActivity;
  final webSearchRequests = <bool>[];
  final List<ScriptedReply> replies;
  final seen = <List<ChatMessage>>[];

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
  }) {
    webSearchRequests.add(webSearchEnabled);
    if (serverActivity != null) onServerToolActivity?.call(serverActivity);
    final index = seen.length;
    seen.add(messages);
    if (index >= replies.length) {
      throw StateError('No scripted reply for model call ${index + 1}');
    }
    return replies[index]();
  }
}

class _Models extends Fake implements AgentModelResolver {
  _Models(this.service, this.fallbackLookup);
  final ScriptedModel service;
  final Future<UnifiedModel?> Function(UnifiedModel)? fallbackLookup;
  @override
  Future<AgentModelService?> serviceFor(UnifiedModel model) async => service;
  @override
  ModelCapabilityProfile profileFor(UnifiedModel model) =>
      ModelCapabilityProfile(
        supportsTools: model.supportsTools,
        supportsServerWebSearch: false,
        supportsVision: false,
        replayKind: ProviderReplayKind.none,
        contextLength: 8192,
        cacheRoute: PromptCacheRoute.none,
      );
  @override
  Future<UnifiedModel?> fallbackFor(UnifiedModel model) async =>
      fallbackLookup == null ? null : await fallbackLookup!(model);
}

/// Executes every capability as a successful pure read and counts calls.
class CountingGateway extends Fake implements RuntimeCapabilityGateway {
  @override
  Future<void> recordSearchSourceUrls(
    RuntimeTurnScope turn,
    Iterable<String> urls,
  ) async {}

  final invoked = <String>[];

  /// What every tool call returns.
  Map<String, dynamic> resultData = const {'value': 'result'};

  @override
  Future<KernelInvocationResult> invoke(KernelInvocationRequest request) async {
    invoked.add(request.kernelName);
    return KernelInvocationResult(
      kernelName: request.kernelName,
      result: AgentCapabilityResult.ok(resultData),
      purity: AgentCapabilityPurity.pureRead,
      dispatched: true,
    );
  }

  @override
  AgentPermissionDecision preview(
    RuntimeTurnScope turn,
    String name,
    Map<String, Object?> args,
  ) => AgentPermissionDecision.allow;

  @override
  AgentCapabilityDefinition? definition(String name) =>
      AgentCapabilityDefinition(
        name: name,
        description: '',
        parameters: const {},
        requiredPermissionCategory:
            AgentPermissionCategory.workspaceContentRead,
        purity: AgentCapabilityPurity.pureRead,
        costClass: AgentCapabilityCostClass.cheap,
      );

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

  @override
  Future<void> registerTurn(
    RuntimeTurnScope turn,
    Future<void> completion,
  ) async {}

  @override
  Future<void> cancelTurn(String runSyncId) async {}

  @override
  void setParkedPauseResumer(
    RuntimeV2PauseResumer resumer, {
    required PrivacyPolicySource privacyPolicy,
  }) {}
}

class _Context extends Fake implements TurnLoopContext {
  @override
  Future<List<ChatMessage>> serialize(
    TurnRequest request,
    List<SessionMessage> active,
    UnifiedModel model,
  ) async => [
    const ChatMessage(role: 'system', content: 'system'),
    for (final row in active.where((row) => row.isSentToModel))
      ChatMessage(
        role: row.role.name,
        content: row.text,
        toolCallId: row.toolCallId,
        toolCalls: [
          for (final call in row.toolCalls)
            {
              'id': call.id,
              'function': {'name': call.name, 'arguments': call.argumentsJson},
            },
        ],
      ),
  ];

  @override
  Future<bool> maybeCompress(
    TurnRequest request, {
    required bool forced,
    required UnifiedModel model,
  }) async => false;
}

class _Texts extends Fake implements HermesPromptTexts {
  @override
  String visualAnswersGuidance(VisualsLevel level) => '';

  @override
  String formatSteerMarker(String text) => text;
}

/// Freezes a fixed prompt and records runs with the metadata the real
/// bootstrap writes, so the facade's resume path can rebuild the model.
class _Bootstrap extends Fake implements TurnBootstrap {
  @override
  AgentTraceWriter get traceWriter => const NoopAgentTraceWriter();
  @override
  PromptAssembler get promptAssembler =>
      const PromptAssembler(HermesPromptTextsAdapter());
  _Bootstrap(
    this.sessions,
    this.runs,
    this.registry,
    this.contexts,
    this.models,
  );
  @override
  final SessionStore sessions;
  @override
  final AgentRunRepository runs;
  @override
  final ToolRegistry registry;
  @override
  final RuntimeRunContextRegistry contexts;
  @override
  final AgentModelResolver models;

  @override
  Future<RuntimePreparedTurn> prepare({
    required AgentSessionRecord session,
    required Conversation conversation,
    required UnifiedModel model,
    required AgentModelService service,
    required AgentChatSettings chatSettings,
    required AgentRuntimeSettings settings,
    required AgentRunCancellationToken Function(AgentRun) tokenFor,
    required int assistantMessageId,
    required String userText,
    bool analyticsAsked = false,
    bool zdrEnabled = false,
    String? resumedFromRunSyncId,
    void Function()? requireCurrent,
    Future<void>? cancelled,
  }) async {
    final surface = await registry.build(
      ToolSurfaceRequest(
        kind: TurnKind.live,
        conversationId: conversation.id,
        projectId: null,
        model: model,
        modelProfile: models.profileFor(model),
        privateChat: false,
        memoryEnabled: true,
        userProfileEnabled: true,
        grantedSshTargets: const [],
        mcpServers: const [],
        connectorAccountsLinked: false,
        platform: TargetPlatform.android,
      ),
    );
    final prompt = FrozenPrompt(
      systemPrompt: 'system',
      stableChars: 6,
      toolSchemas: surface.functionSchemas,
      surface: surface.toManifest(),
      inputsFingerprint: 'harness',
      modelKey: model.uniqueKey,
      frozenAt: DateTime.utc(2026),
    );
    await sessions.freezePrompt(session.id, prompt);
    final run = await runs.createRun(
      query: 'harness',
      title: conversation.title,
      conversationId: conversation.id,
      assistantMessageId: assistantMessageId,
      runType: 'agent_v2',
      metadata: {
        'agentRuntimeVersion': 2,
        'sessionUuid': session.sessionUuid,
        'modelProvider': model.provider.name,
        'modelId': model.id,
        'modelSupportsTools': true,
        'resumedFromRunSyncId': ?resumedFromRunSyncId,
      },
    );
    final ledger = SkillReadLedger();
    final scope = RuntimeTurnScope(
      analytics: TurnAnalytics(composerAsked: analyticsAsked),
      run: run,
      session: (await sessions.getSession(session.id))!,
      kind: TurnKind.live,
      model: model,
      workspace: WorkspaceScopeBinding(conversationId: conversation.id),
      token: tokenFor(run),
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
      settings: settings,
    );
    contexts.bind(run.id, scope);
    return RuntimePreparedTurn(
      scope: scope,
      prompt: prompt,
      cache: const PromptCacheDirectives(),
    );
  }
}

/// Builds a facade over the real loop, tool rounds and session store. Each
/// call is a fresh runtime graph, as after a pause/resume rebuild.
AgentRuntimeFacadeImpl buildHarnessFacade({
  required AppDatabase db,
  required SessionStore sessions,
  required AgentRunRepository runs,
  required MessageRepository messages,
  required ConversationRepository conversations,
  required ScriptedModel model,
  required RuntimeCapabilityGateway gateway,
  Future<void> Function(int conversationId, String userMessage)? onTitle,
  RuntimeTitleGeneration? onOwnedTitle,
  bool backgroundLeaseFails = false,
  Future<UnifiedModel?> Function(UnifiedModel)? fallbackLookup,
  Future<bool> Function()? budgetWait,
  Future<bool> Function(GenerationAdmissionReservation)? admittedBudgetWait,
  PromptInputsResolver? promptInputs,
  LocalDataWorkAdmissionBarrier? barrier,
  PrivacyPolicySource? privacyPolicy,
  AgentBrowserSessionService? browserSessions,
  TurnLoop? loopOverride,
  WorkspaceFileStore? files,
  LearningCoordinator? learning,
  void Function()? onFreeTierTurnSettled,
  FirstTokenObserver? firstTokenObserver,
  void Function(String)? recordFeature,
  DateTime Function() now = DateTime.now,
  Timer Function(Duration, void Function()) budgetTimer = Timer.new,
}) {
  final contexts = InMemoryRuntimeRunContextRegistry();
  final resolver = _Models(model, fallbackLookup);
  final registry = RuntimeToolRegistry(
    schemas: const HermesToolSchemaCatalog(),
    families: [
      const CoreRuntimeToolFamily(),
      FileToolFamily(),
      const RuntimeMemoryToolFamily(),
    ],
  );
  final dispatcher = RuntimeToolDispatcherImpl(
    registry: registry,
    gateway: gateway,
    store: sessions,
    files: files ?? _Files(),
    recordFeature: recordFeature,
  );
  return AgentRuntimeFacadeImpl(
    onFreeTierTurnSettled: onFreeTierTurnSettled,
    now: now,
    budgetTimer: budgetTimer,
    learning: learning,
    browserCleanup:
        browserSessions ??
        AgentBrowserSessionService(
          engine: const UnavailableBrowserSessionEngine(),
        ),
    privacyPolicy: privacyPolicy ?? runtimePrivacyPolicyFixture,
    sessions: sessions,
    runs: runs,
    messages: messages,
    conversations: conversations,
    attachments: AttachmentRepository(db),
    files: files ?? _Files(),
    bootstrap: promptInputs == null
        ? _Bootstrap(sessions, runs, registry, contexts, resolver)
        : TurnBootstrap(
            sessions: sessions,
            runs: runs,
            registry: registry,
            models: resolver,
            files: files ?? _Files(),
            memory: DriftMemoryRepository(db),
            contexts: contexts,
            promptInputs: promptInputs,
            promptAssembler: const PromptAssembler(HermesPromptTextsAdapter()),
          ),
    loop:
        loopOverride ??
        TurnLoopImpl(
          recordFeature: recordFeature,
          firstTokenObserver: firstTokenObserver,
          now: now,
          resume: RuntimeTurnResume(
            store: sessions,
            gateway: gateway,
            dispatcher: dispatcher,
          ),
          store: sessions,
          models: resolver,
          gateway: gateway,
          rounds: ToolRoundExecutor(store: sessions, dispatcher: dispatcher),
          context: _Context(),
          texts: _Texts(),
          retryDelay: (_) async {},
        ),
    gateway: gateway,
    contexts: contexts,
    models: resolver,
    barrier: barrier ?? LocalDataWorkAdmissionBarrier(db.localDataIdentity),
    settings: () => const AgentRuntimeSettings(),
    chatSettings: (_) async => AgentChatSettings(),
    consentCurrent: (_) => true,
    budgetBlocked: budgetWait ?? () async => false,
    budgetBlockedForAdmission: admittedBudgetWait,
    localizations: AppLocalizationsEn.new,
    acquireBackgroundLease: backgroundLeaseFails
        ? (_, _, _) async => throw StateError('lease_unavailable')
        : null,
    triggerTitleGeneration:
        onOwnedTitle ??
        (onTitle == null
            ? null
            : (conversationId, userMessage, _, _, _, _, _, _) =>
                  onTitle(conversationId, userMessage)),
  );
}
