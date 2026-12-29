// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import '../../../../../helpers/runtime_privacy_fixture.dart';
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart'
    show MessageRole, MessageStatus;
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_read_models.dart';
import 'package:unboundchat/features/chat/data/repositories/attachment_repository.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/facade/agent_runtime_facade_impl.dart';
import 'package:unboundchat/services/agent/runtime/facade/turn_bootstrap.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_dispatcher.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_round_executor.dart';
import 'package:unboundchat/services/agent/runtime/loop/turn_loop.dart';
import 'package:unboundchat/services/agent/runtime/memory/memory_tool.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/agent/runtime/tools/core/core_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/tools/files/file_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_registry_impl.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_schema_catalog_adapter.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/api/model_server_tools.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';

import '../../../../../helpers/test_database.dart';

const _model = UnifiedModel(
  id: 'scenario',
  name: 'Scenario',
  provider: ApiProviderType.openRouter,
  supportsTools: true,
);

class _Files extends Fake implements WorkspaceFileStore {}

class _L10n extends Fake implements AppLocalizations {}

class _Model extends Fake implements AgentModelService {
  var calls = 0;
  final seen = <List<ChatMessage>>[];
  final secondDelta = Completer<void>();
  final continueSecond = Completer<void>();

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
    seen.add(messages);
    switch (calls++) {
      case 0:
        yield const StreamingChunk(
          content: 'Thinking...',
          finishReason: 'tool_calls',
          toolCalls: [
            {
              'id': 'file-1',
              'function': {
                'name': 'read_file',
                'arguments': '{"path":"/chat/note.txt"}',
              },
            },
            {
              'id': 'memory-1',
              'function': {'name': 'memory', 'arguments': '{"action":"view"}'},
            },
            {
              'id': 'todo-1',
              'function': {
                'name': 'todo_list',
                'arguments': '{"action":"view"}',
              },
            },
          ],
        );
      case 1:
        onServerToolActivity?.call(
          const ModelServerToolActivity(
            count: 1,
            queries: ['site:example.org'],
          ),
        );
        yield const StreamingChunk(content: 'First answer');
        secondDelta.complete();
        await continueSecond.future;
      default:
        yield const StreamingChunk(content: 'Second answer');
    }
  }
}

class _Models extends Fake implements AgentModelResolver {
  _Models(this.service);
  final _Model service;
  @override
  Future<AgentModelService?> serviceFor(UnifiedModel model) async => service;
  @override
  ModelCapabilityProfile profileFor(UnifiedModel model) =>
      const ModelCapabilityProfile(
        supportsTools: true,
        supportsServerWebSearch: false,
        supportsVision: false,
        replayKind: ProviderReplayKind.none,
        contextLength: 8192,
        cacheRoute: PromptCacheRoute.none,
      );
  @override
  Future<UnifiedModel?> fallbackFor(UnifiedModel model) async => null;
}

class _Gateway extends Fake implements RuntimeCapabilityGateway {
  @override
  Future<void> recordSearchSourceUrls(
    RuntimeTurnScope turn,
    Iterable<String> urls,
  ) async {}

  final called = <String>[];
  GenerationAdmissionReservation? Function(RuntimeTurnScope)? onAdmit;
  @override
  Future<KernelInvocationResult> invoke(KernelInvocationRequest request) async {
    called.add(request.kernelName);
    return KernelInvocationResult(
      kernelName: request.kernelName,
      result: AgentCapabilityResult.ok({
        'value': '${request.kernelName}-result',
      }),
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
  ) async {
    final admission = onAdmit?.call(turn);
    if (admission != null) {
      turn.token.replaceBudgetAdmissionReservation(admission);
    }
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
  }) async {}
  @override
  Future<void> registerTurn(
    RuntimeTurnScope turn,
    Future<void> completion,
  ) async {}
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

class _Bootstrap extends Fake implements TurnBootstrap {
  _Bootstrap(
    this.sessions,
    this.runs,
    this.registry,
    this.contexts,
    this.models, {
    this.entered,
    this.proceed,
  });
  final Completer<void>? entered;
  final Future<void>? proceed;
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
    entered?.complete();
    if (proceed != null) await proceed;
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
      inputsFingerprint: 'scenario',
      modelKey: model.uniqueKey,
      frozenAt: DateTime.utc(2026),
    );
    await sessions.freezePrompt(session.id, prompt);
    final run = await runs.createRun(
      query: 'scenario',
      title: 'Scenario',
      conversationId: conversation.id,
      assistantMessageId: assistantMessageId,
      runType: 'agent_v2',
      metadata: const {'agentRuntimeVersion': 2},
    );
    final ledger = SkillReadLedger();
    final scope = RuntimeTurnScope(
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

void main() {
  test(
    'saved tools survive restart and a new chat title gets the turn admission',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversationId = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Scenario'));
      final model = _Model();
      final gateway = _Gateway();
      GenerationAdmissionReservation? firstAdmission;
      gateway.onAdmit = (turn) {
        final admission = GenerationAdmissionReservation(
          identity: db.localDataIdentity,
          reservationId: 'runtime-title-${turn.run.id}',
          release: () {},
        );
        firstAdmission ??= admission;
        return admission;
      };
      final titleParent = Completer<GenerationAdmissionReservation?>();
      final sessions = DriftSessionStore(db);
      final runs = AgentRunRepository(db);
      final messages = MessageRepositoryImpl(db);
      final bootstrapEntered = Completer<void>();
      final bootstrapContinue = Completer<void>();
      var firstBootstrap = true;
      AgentRuntimeFacadeImpl facade() {
        final contexts = InMemoryRuntimeRunContextRegistry();
        final resolver = _Models(model);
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
          files: _Files(),
        );
        return AgentRuntimeFacadeImpl(
          browserCleanup: AgentBrowserSessionService(
            engine: const UnavailableBrowserSessionEngine(),
          ),
          privacyPolicy: runtimePrivacyPolicyFixture,
          sessions: sessions,
          runs: runs,
          messages: messages,
          conversations: ConversationRepositoryImpl(db),
          attachments: AttachmentRepository(db),
          files: _Files(),
          bootstrap: _Bootstrap(
            sessions,
            runs,
            registry,
            contexts,
            resolver,
            entered: firstBootstrap ? bootstrapEntered : null,
            proceed: firstBootstrap ? bootstrapContinue.future : null,
          ),
          loop: TurnLoopImpl(
            store: sessions,
            models: resolver,
            gateway: gateway,
            rounds: ToolRoundExecutor(store: sessions, dispatcher: dispatcher),
            context: _Context(),
            texts: _Texts(),
          ),
          gateway: gateway,
          contexts: contexts,
          models: resolver,
          barrier: LocalDataWorkAdmissionBarrier(db.localDataIdentity),
          settings: () => const AgentRuntimeSettings(),
          chatSettings: (_) async => AgentChatSettings(),
          consentCurrent: (_) => true,
          budgetBlocked: () async => false,
          localizations: _L10n.new,
          triggerTitleGeneration:
              (_, text, recipient, _, parentAdmission, _, _, _) async {
                expect(text, 'Read the file and plan.');
                expect(recipient.model, same(_model));
                expect(recipient.client, same(model));
                titleParent.complete(parentAdmission);
              },
        );
      }

      final firstFacade = facade();
      firstBootstrap = false;
      final liveStates = <RuntimeTurnState>[];
      final turnSubscription = firstFacade
          .watchTurn(conversationId)
          .listen(liveStates.add);
      addTearDown(turnSubscription.cancel);
      final firstSend = firstFacade.send(
        RuntimeSendRequest(
          conversationId: conversationId,
          isNewConversation: true,
          text: 'Read the file and plan.',
          model: _model,
          identity: db.localDataIdentity,
        ),
      );
      await bootstrapEntered.future;
      final placeholder = (await messages.getMessages(
        conversationId,
      )).lastWhere((message) => message.role == MessageRole.assistant);
      expect(placeholder.status, MessageStatus.streaming);
      expect(
        jsonDecode(placeholder.requestMetadata!)['agentRuntimeVersion'],
        2,
      );
      bootstrapContinue.complete();
      final first = await firstSend;
      expect(first.status, RuntimeSendStatus.started);
      expect(await titleParent.future, same(firstAdmission));
      expect(firstAdmission, isNotNull);
      await model.secondDelta.future;
      // The model remains held. Await the actual coalesced UI publication,
      // rather than assuming a yielded provider delta is already a snapshot.
      final whileAnswering = await firstFacade
          .watchTurn(conversationId)
          .firstWhere(
            (state) => state.active && state.streamingText == 'First answer',
          )
          .timeout(const Duration(seconds: 2));
      expect(whileAnswering.streamingText, 'First answer');
      model.continueSecond.complete();
      final firstState = await firstFacade
          .watchTurn(conversationId)
          .firstWhere(
            (state) =>
                !state.active &&
                state.lastStopReason == TurnStopReason.completed,
          );
      expect(firstState.serverToolQueries, ['site:example.org']);
      expect(
        liveStates.any((state) => state.activeToolNames.contains('read_file')),
        isTrue,
      );
      final firstRows = await sessions.messagesForRun(
        (await sessions.getChatSession(conversationId))!.id,
        firstState.runId!,
      );
      expect(
        firstRows.where((row) => row.role == SessionRole.tool),
        everyElement(
          isA<SessionMessage>().having(
            (row) => row.display.durationMs,
            'durationMs',
            isNotNull,
          ),
        ),
      );
      expect(
        firstRows
            .lastWhere((row) => row.role == SessionRole.assistant)
            .display
            .serverToolQueries,
        ['site:example.org'],
      );
      expect(
        gateway.called,
        containsAll(['v2_read_file', 'v2_memory', 'v2_todo_list']),
      );
      final afterRestart = facade();
      final second = await afterRestart.send(
        RuntimeSendRequest(
          conversationId: conversationId,
          isNewConversation: false,
          text: 'What did those tools find?',
          model: _model,
          identity: db.localDataIdentity,
        ),
      );
      expect(second.status, RuntimeSendStatus.started);
      await afterRestart
          .watchTurn(conversationId)
          .firstWhere(
            (state) =>
                !state.active &&
                state.lastStopReason == TurnStopReason.completed,
          );
      expect(model.seen, hasLength(3));
      final finalCall = model.seen.last;
      expect(
        finalCall.where((message) => message.role == 'tool'),
        hasLength(3),
      );
      expect(
        finalCall.map((message) => message.content).join(' '),
        contains('v2_read_file-result'),
      );
      expect(
        (await messages.getMessage(second.assistantMessageId!))!.content,
        'Second answer',
      );
    },
  );
}
