// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'evaluation_common_tool_profile.dart';
import 'evaluation_child_conflict.dart';
import 'evaluation_invocation_observer.dart';
import 'evaluation_native_write_witness.dart';
import 'evaluation_permission_preview_gateway.dart';
import 'evaluation_owned_reasoner.dart';
import 'evaluation_tool_binding_turn.dart';
import 'source_fault_controller.dart';
import 'evaluation_dispatcher_faults.dart';
import 'evaluation_network_pause.dart';
import 'evaluation_context_compressor.dart';
import 'evaluation_local_sources.dart';
// Production lifecycle evaluation. This is not proof of native/account parity.
import 'dart:io';
import 'dart:async';

import 'package:drift/drift.dart' show DatabaseConnection;
import 'package:drift/native.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_store_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_skill_store_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/chat/data/repositories/attachment_repository.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/runtime/code/code_rpc_bridge.dart';
import 'package:unboundchat/services/agent/runtime/code/execute_code_tool.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/agent_reminder_service.dart';
import 'package:unboundchat/services/agent/runtime/bridge/orchestrator_runtime_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/facade/agent_runtime_facade_impl.dart';
import 'package:unboundchat/services/agent/runtime/facade/turn_bootstrap.dart';
import 'package:unboundchat/services/agent/runtime/facade/turn_loop_context.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_dispatcher.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_round_executor.dart';
import 'package:unboundchat/services/agent/runtime/loop/turn_loop.dart';
import 'package:unboundchat/services/agent/runtime/prompt/hermes_prompt_texts_adapter.dart';
import 'package:unboundchat/services/agent/runtime/prompt/prompt_assembler.dart';
import 'package:unboundchat/services/agent/runtime/prompt/prompt_inputs_resolver.dart';
import 'package:unboundchat/services/agent/runtime/loop/turn_resume.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/agent/runtime/tools/core/todo_executor.dart';
import 'package:unboundchat/services/agent/runtime/tools/audio/transcribe_audio_executor.dart';
import 'package:unboundchat/services/agent/runtime/tools/files/file_capabilities.dart';
import 'package:unboundchat/services/agent/runtime/tools/runtime_tool_families.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_registry_impl.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_schema_catalog_adapter.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';

import 'package:unboundchat/features/tasks/data/tasks_repository.dart';
import 'package:unboundchat/services/agent/runtime/memory/memory_tool.dart';
import 'package:unboundchat/services/agent/runtime/skills/skill_tools.dart';
import 'package:unboundchat/services/agent/runtime/recall/session_search_service.dart';
import 'package:unboundchat/services/agent/runtime/recall/session_search_tool.dart';
import 'package:unboundchat/services/agent/runtime/tools/device/device_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/tools/device/task_read_executor.dart';
import 'package:unboundchat/services/agent/runtime/delegation/delegation_runner.dart';
import 'package:unboundchat/services/agent/runtime/delegation/delegation_tool.dart';
import 'package:unboundchat/services/agent/runtime/tools/web/web_extract_executor.dart';
import 'package:unboundchat/services/agent/runtime/web/web_extractor.dart';
import 'package:unboundchat/services/agent/runtime/web/native_web_search.dart';
import 'package:unboundchat/services/agent/runtime/tools/web/web_search_executor.dart';

import '../runtime_privacy_fixture.dart';
import 'evaluation_reasoner.dart';
import 'evaluation_deadlines.dart';

// Explicitly zero-price test transport; no actual provider routing exists here.
const evaluationModel = UnifiedModel(
  id: 'evaluation-own-reasoner',
  name: 'Evaluation own reasoner',
  provider: ApiProviderType.chatGpt,
  supportsTools: true,
);

class EvaluationModelResolver implements AgentModelResolver {
  EvaluationModelResolver(
    this.service, {
    this.supportsVision = false,
    this.contextLength = 128000,
    this.maxOutputTokens = 4096,
  });
  final int contextLength;
  final int maxOutputTokens;
  final bool supportsVision;
  final EvaluationModelService service;
  @override
  Future<AgentModelService?> serviceFor(UnifiedModel model) async => service;
  @override
  Future<UnifiedModel?> fallbackFor(UnifiedModel model) async => null;
  @override
  ModelCapabilityProfile profileFor(UnifiedModel model) =>
      ModelCapabilityProfile(
        supportsTools: true,
        supportsServerWebSearch: false,
        supportsVision: supportsVision,
        replayKind: ProviderReplayKind.none,
        contextLength: contextLength,
        maxOutputTokens: maxOutputTokens,
        cacheRoute: PromptCacheRoute.none,
      );
}

/// Native/workspace lanes inject actual executors using these same scoped stores.
class ResearchEvaluationDependencies {
  ResearchEvaluationDependencies(
    this.db,
    this.files,
    this.runs,
    this.contexts,
    this.permissions,
    this.runFiles,
    this.reminders,
  );
  final AppDatabase db;
  final WorkspaceFileStore files;
  final AgentRunRepository runs;
  final RuntimeRunContextRegistry contexts;
  final AgentPermissionService permissions;
  final AgentWorkspaceRepository runFiles;
  final AgentReminderService? reminders;
  late final RuntimeToolDispatcherImpl dispatcher;
}

/// Defers construction until the real dispatcher has been composed. All RPC
/// dispatch remains in CodeRpcBridgeImpl, including its production permission path.
class EvaluationCodeBridge implements CodeRpcBridge {
  EvaluationCodeBridge(
    this.sandbox,
    this.dependencies, {
    this.localReads,
    this.nativeWrites,
  });
  final EvaluationNativeWrites? nativeWrites;
  final EvaluationLocalReads? localReads;
  final AgentCodeRpcSandbox sandbox;
  final ResearchEvaluationDependencies dependencies;
  @override
  Future<CodeRpcRunResult> run({
    required RuntimeTurnScope turn,
    required String executeCodeCallId,
    required String code,
    Duration wallClock = const Duration(minutes: 5),
    int maxToolCalls = 50,
    int maxStdoutBytes = 50000,
  }) {
    Future<CodeRpcRunResult> execute() =>
        CodeRpcBridgeImpl(
          localReads?.observeSandbox(
                sandbox,
                turn.run.id,
                executeCodeCallId,
                code,
              ) ??
              sandbox,
          dependencies.dispatcher,
          loadStdlib: () => File('assets/agent_code/stdlib.js').readAsString(),
          loadPdf: () => File('assets/agent_code/pdf.mjs').readAsString(),
          loadPdfWorker: () =>
              File('assets/agent_code/pdf.worker.mjs').readAsString(),
          loadXlsx: () =>
              File('assets/agent_code/xlsx.full.min.js').readAsString(),
        ).run(
          turn: turn,
          executeCodeCallId: executeCodeCallId,
          code: code,
          wallClock: wallClock,
          maxToolCalls: maxToolCalls,
          maxStdoutBytes: maxStdoutBytes,
        );
    Future<CodeRpcRunResult> observed() => nativeWrites == null
        ? execute()
        : nativeWrites!.withinCode(
            turn.run.id,
            executeCodeCallId,
            code,
            execute,
          );
    return localReads?.withinCode(
          turn.run.id,
          executeCodeCallId,
          observed,
          code: code,
        ) ??
        observed();
  }
}

typedef EvaluationExecutors =
    List<AgentCapabilityExecutor> Function(
      ResearchEvaluationDependencies dependencies,
    );

/// The genuine completed graph, exposed only to controlled fixture composition.
typedef EvaluationComposedGraph = ({
  ResearchEvaluationHarness harness,
  ResearchEvaluationDependencies dependencies,
  LocalDataWorkAdmissionBarrier barrier,
  int generation,
  EvaluationModelResolver models,
  OrchestratorRuntimeGateway gateway,
  PromptInputsResolver inputs,
  DriftSkillRepository skills,
  AgentCodeRpcSandbox? codeSandbox,
});

typedef EvaluationPostCompose =
    Future<void> Function(
      EvaluationComposedGraph graph,
      void Function(Future<void> Function()) registerCleanup,
    );

/// Retains ownership when a native owner has not proved its retirement.
class EvaluationRetirementFailure implements Exception {
  EvaluationRetirementFailure(
    this.harness,
    this.reason, {
    this.cause,
    this.causeStack,
  });
  final ResearchEvaluationHarness harness;
  final String reason;
  final Object? cause;
  final StackTrace? causeStack;
  @override
  String toString() => reason;
}

/// Native startup failure stays distinct from unsettled cleanup ownership.
class EvaluationInitializationRetirementFailure implements Exception {
  EvaluationInitializationRetirementFailure(
    this.harness,
    this.primary,
    this.primaryStack,
    this.retirement,
    this.retirementStack,
  );
  final ResearchEvaluationHarness harness;
  final Object primary;
  final StackTrace primaryStack;
  final Object retirement;
  final StackTrace retirementStack;
  @override
  String toString() => 'evaluation_initialization_owner_retained';
}

/// A trusted fixture cleanup may report an error after proving owner retirement.
class EvaluationRetiredCleanupFailure implements Exception {
  EvaluationRetiredCleanupFailure(this.error, this.stack);
  final Object error;
  final StackTrace stack;
}

class ResearchEvaluationHarness {
  ResearchEvaluationHarness._(
    this.root,
    this.db,
    this.files,
    this.sessions,
    this.runs,
    this.permissions,
    this.contexts,
    this.model,
    this.facade,
    this.orchestrator,
    this.kernel,
    this.registry,
    this.runtimeFamilyIds,
    this.codeSandbox,
  );
  final Directory root;
  final AgentCodeRpcSandbox? codeSandbox;
  final AppDatabase db;
  final DriftWorkspaceFileStore files;
  final DriftSessionStore sessions;
  final AgentRunRepository runs;
  final AgentPermissionService permissions;
  final RuntimeRunContextRegistry contexts;
  final EvaluationModelService model;
  final AgentRuntimeFacadeImpl facade;
  final AgentOrchestratorService orchestrator;
  final AgentCapabilityKernel kernel;
  final ToolRegistry registry;
  final List<String> runtimeFamilyIds;
  final List<Future<void> Function()> _cleanups = [];
  Future<void>? _pendingCleanup;
  Object? _retiredCleanupError;
  StackTrace? _retiredCleanupStack;
  bool _closed = false;

  /// True only after native owners and the database have actually retired.
  bool get isRetired => _closed;

  static Future<ResearchEvaluationHarness> create({
    required EvaluationReasoner reasoner,
    EvaluationOwnedReasoner? ownedReasoner,
    EvaluationChildConflict? childConflict,
    EvaluationCommonToolProfile? commonToolProfile,
    Future<void> Function(Map<String, Object?>, TurnRequest?)?
    beforeReasonerRequest,
    required String runId,
    EvaluationPostCompose? postCompose,
    Duration initializationRetirementTimeout = evaluationRetirementWait,
    int maxModelCalls = 24,
    bool supportsVision = false,
    bool nativePermissionPreview = false,
    int contextLength = 128000,
    int maxOutputTokens = 4096,
    EvaluationLocalReads? localReads,
    EvaluationNativeWrites? nativeWrites,
    Map<int, String> modelFaults = const {},
    EvaluationNetworkPause? network,
    EvaluationDispatcherFault? dispatcherFault,
    SourceSearchFaultController? searchFault,
    Directory? root,
    AgentChatSettings? chatSettings,
    AgentReminderService? reminders,
    EvaluationExecutors? additionalExecutors,
    AgentCodeRpcSandbox? codeSandbox,
    WebExtractor Function(WebExtractSpillWriter)? webExtractorFactory,
    NativeWebSearch? webSearch,
  }) async {
    final ownedGraph = ownedReasoner?.claimGraph(runId);
    final directory =
        root ?? await Directory.systemTemp.createTemp('research-evaluation-');
    final db = AppDatabase.forTesting(
      // This harness retires a graph instead of rebuilding StreamBuilders.
      // Immediate cache removal avoids Drift 2.34.2's pending-removal timer
      // mutating the stream map while close awaits another stream. It also
      // needs no event-loop drain, which would hang fake-async widget zones.
      DatabaseConnection(
        NativeDatabase(File('${directory.path}/evaluation.sqlite')),
        closeStreamsSynchronously: true,
      ),
    );
    ResearchEvaluationHarness? composed;
    final nativeCleanups = <Future<void> Function()>[
      if (ownedGraph != null) ownedGraph.retire,
    ];
    try {
      final barrier = LocalDataWorkAdmissionBarrier(db.localDataIdentity);
      final graphGeneration = barrier.graphGeneration;
      final storage = WorkspaceStoragePaths(
        Directory('${directory.path}/workspace'),
        identity: db.localDataIdentity,
        admission: barrier,
      );
      final files = DriftWorkspaceFileStore(
        db,
        storage,
        legacyProjects: LegacyProjectMountBackend(ProjectRepository(db)),
      );
      final sessions = DriftSessionStore(db);
      final runs = AgentRunRepository(db);
      final permissions = AgentPermissionService(runs);
      final contexts = InMemoryRuntimeRunContextRegistry();
      final runFiles = AgentWorkspaceRepository(db);
      final dependencies = ResearchEvaluationDependencies(
        db,
        files,
        runs,
        contexts,
        permissions,
        runFiles,
        reminders,
      );
      final memory = DriftMemoryRepository(db);
      final skills = DriftSkillRepository(
        db,
        projectFiles: files,
        admission: barrier,
      );
      late final RuntimeDelegationRunner delegation;
      final kernel = EvaluationObservedCapabilityKernel(
        [
          RuntimeTodoListExecutor(db, contexts),
          RuntimeMemoryCapability(memory, contexts),
          for (final name in [
            'v2_skills_list',
            'v2_skill_view',
            'v2_skill_manage',
          ])
            RuntimeSkillCapability(name, skills, contexts),
          RuntimeTasksExecutor(
            DriftTasksRepository(db, reminders: reminders, admission: barrier),
            contexts,
          ),
          RuntimeTasksExecutor.withNotifications(
            DriftTasksRepository(db, reminders: reminders, admission: barrier),
            contexts,
          ),
          RuntimeTasksReadExecutor(
            DriftTasksRepository(db, reminders: reminders, admission: barrier),
            contexts,
          ),
          RuntimeSessionSearchCapability(
            DriftSessionSearchService(db, MessageRepositoryImpl(db)),
            contexts,
          ),
          AgentAskUserCapability(runs),
          RuntimeDelegateTaskExecutor(contexts, () async => delegation),
          // Audio stays advertised even without a helper. Bind the real
          // executors so it returns the product's typed configuration refusal.
          for (final name in [
            'v2_transcribe_audio',
            'v2_project_transcribe_audio',
          ])
            TranscribeAudioExecutor(
              name: name,
              contexts: contexts,
              files: () => files,
              resolveHelper: (_) async => null,
            ),
          if (webExtractorFactory != null)
            RuntimeWebExtractExecutor(
              contexts: contexts,
              files: () => files,
              extractorFactory: webExtractorFactory,
              sandbox: codeSandbox,
            ),
          for (final name in [
            'read_file',
            'write_file',
            'patch',
            'search_files',
            'file_manage',
          ])
            for (final prefix in ['v2_', 'v2_project_'])
              if (name == 'read_file' && localReads != null)
                localReads.observe(
                  WorkspaceFileCapability(
                    name: '$prefix$name',
                    store: files,
                    contexts: contexts,
                    runs: runs,
                  ),
                  files,
                  contexts,
                  db,
                )
              else if (name == 'write_file' &&
                  prefix == 'v2_' &&
                  nativeWrites != null)
                nativeWrites.observe(
                  WorkspaceFileCapability(
                    name: '$prefix$name',
                    store: files,
                    contexts: contexts,
                    runs: runs,
                  ),
                  files,
                  contexts,
                  db,
                )
              else
                WorkspaceFileCapability(
                  name: '$prefix$name',
                  store: files,
                  contexts: contexts,
                  runs: runs,
                ),
          if (webSearch != null) RuntimeWebSearchExecutor(search: webSearch),
          if (codeSandbox != null)
            RuntimeExecuteCodeExecutor(
              contexts,
              EvaluationCodeBridge(
                codeSandbox,
                dependencies,
                localReads: localReads,
                nativeWrites: nativeWrites,
              ),
            ),
          ...?additionalExecutors?.call(dependencies),
        ],
        runRepository: runs,
        permissionService: permissions,
      );
      childConflict?.bind(runs, contexts);
      final model = EvaluationModelService(
        reasoner: reasoner,
        ownedReasoner: ownedReasoner,
        beforeReasonerRequest: childConflict == null
            ? beforeReasonerRequest
            : (request, turn) async {
                await beforeReasonerRequest?.call(request, turn);
                await childConflict.beforeRequest(request, turn);
              },
        afterOwnedResponse: childConflict?.afterResponse,
        runId: runId,
        maxCalls: maxModelCalls,
        faults: modelFaults,
        observeOutgoingMessages:
            network == null && dispatcherFault == null && searchFault == null
            ? null
            : (messages) {
                network?.observeMessages(messages);
                dispatcherFault?.observeMessages(messages);
                searchFault?.observeMessages(messages);
              },
      );
      final models = EvaluationModelResolver(
        model,
        supportsVision: supportsVision,
        contextLength: contextLength,
        maxOutputTokens: maxOutputTokens,
      );
      final orchestrator = AgentOrchestratorService(runRepository: runs);
      final gateway = nativePermissionPreview
          ? EvaluationPermissionPreviewGateway(
              orchestrator: orchestrator,
              kernel: kernel,
              models: models,
              permissions: permissions,
            )
          : OrchestratorRuntimeGateway(
              orchestrator: orchestrator,
              kernel: kernel,
              models: models,
            );
      final baseRegistry = RuntimeToolRegistry(
        schemas: const HermesToolSchemaCatalog(),
        families: buildRuntimeToolFamilies(
          files: () => files,
          runFiles: runFiles,
          connectorDefinitions: kernel.definitions,
          listMcpTools: (_) async => [],
          codeAvailable: kernel.definitions.any(
            (d) => d.name == 'v2_execute_code',
          ),
          imageAvailable: () => false,
          speechAvailable: () => false,
        ),
        files: () => files,
      );
      final registry = commonToolProfile?.wrap(baseRegistry) ?? baseRegistry;
      final dispatcher = searchFault != null
          ? SourceSearchFaultDispatcher(
              registry: registry,
              gateway: gateway,
              store: sessions,
              files: files,
              fault: searchFault,
              network: network,
            )
          : dispatcherFault != null
          ? EvaluationArgumentDispatcher(
              registry: registry,
              gateway: gateway,
              store: sessions,
              files: files,
              fault: dispatcherFault,
              network: network,
            )
          : network == null
          ? RuntimeToolDispatcherImpl(
              registry: registry,
              gateway: gateway,
              store: sessions,
              files: files,
            )
          : EvaluationNetworkDispatcher(
              registry: registry,
              gateway: gateway,
              store: sessions,
              files: files,
              network: network,
            );
      dependencies.dispatcher = dispatcher;
      const texts = HermesPromptTextsAdapter();
      final inputs = PromptInputsResolver(
        chatSettings: () async => chatSettings ?? AgentChatSettings.defaults(),
        identity: WorkspaceIdentityService(files),
        personalities: ConversationPersonalityResolver(
          (id) => (db.select(
            db.conversations,
          )..where((c) => c.id.equals(id))).getSingleOrNull(),
          (id) => (db.select(
            db.systemPrompts,
          )..where((p) => p.id.equals(id))).getSingleOrNull(),
        ),
        files: files,
        skills: skills,
        memory: memory,
        environment: const DeviceRuntimeEnvironmentProbe(),
        texts: texts,
      );
      final nativeLoop = TurnLoopImpl(
        store: sessions,
        models: models,
        gateway: gateway,
        rounds: ToolRoundExecutor(store: sessions, dispatcher: dispatcher),
        context: FacadeTurnLoopContext(
          store: sessions,
          files: files,
          compressor: EvaluationContextCompressor(texts: texts),
          models: models,
          gateway: gateway,
        ),
        texts: texts,
        resume: RuntimeTurnResume(
          store: sessions,
          gateway: gateway,
          dispatcher: dispatcher,
        ),
      );
      final loop =
          beforeReasonerRequest == null &&
              ownedReasoner == null &&
              childConflict == null
          ? nativeLoop
          : EvaluationToolBindingTurnLoop(nativeLoop);
      delegation = RuntimeDelegationRunner(
        sessions: sessions,
        runs: runs,
        registry: registry,
        contexts: contexts,
        loop: loop,
        models: models,
        inputs: inputs,
        assembler: const PromptAssembler(texts),
        gateway: gateway,
      );
      final facade = AgentRuntimeFacadeImpl(
        browserCleanup: AgentBrowserSessionService(
          engine: const UnavailableBrowserSessionEngine(),
        ),
        sessions: sessions,
        runs: runs,
        messages: MessageRepositoryImpl(db),
        conversations: ConversationRepositoryImpl(db),
        attachments: AttachmentRepository(db),
        files: files,
        bootstrap: TurnBootstrap(
          sessions: sessions,
          runs: runs,
          registry: registry,
          models: models,
          files: files,
          memory: memory,
          contexts: contexts,
          skills: skills,
          promptInputs: inputs,
          promptAssembler: const PromptAssembler(texts),
        ),
        loop: loop,
        gateway: gateway,
        contexts: contexts,
        models: models,
        barrier: barrier,
        settings: () =>
            const AgentRuntimeSettings(backgroundLearningEnabled: false),
        chatSettings: (_) async => chatSettings ?? AgentChatSettings(),
        consentCurrent: (_) => true,
        budgetBlocked: () async => false,
        privacyPolicy: runtimePrivacyPolicyFixture,
        localizations: AppLocalizationsEn.new,
      );
      await facade.reconcileAtStartup();
      final harness = composed = ResearchEvaluationHarness._(
        directory,
        db,
        files,
        sessions,
        runs,
        permissions,
        contexts,
        model,
        facade,
        orchestrator,
        kernel,
        registry,
        baseRegistry.families.map((f) => f.familyId).toList(),
        codeSandbox,
      );
      harness._cleanups.addAll(nativeCleanups);
      if (postCompose != null) {
        await postCompose((
          harness: harness,
          dependencies: dependencies,
          barrier: barrier,
          generation: graphGeneration,
          models: models,
          gateway: gateway,
          inputs: inputs,
          skills: skills,
          codeSandbox: codeSandbox,
        ), harness._cleanups.add);
      }
      return harness;
    } catch (error, stack) {
      if (error is EvaluationRetirementFailure) rethrow;
      if (composed != null) {
        try {
          await composed.close(
            keepRoot: root != null,
            retirementTimeout: initializationRetirementTimeout,
          );
        } catch (retirement, retirementStack) {
          throw EvaluationInitializationRetirementFailure(
            composed,
            error,
            stack,
            retirement,
            retirementStack,
          );
        }
        rethrow;
      }
      for (final cleanup in nativeCleanups.reversed) {
        await cleanup();
      }
      await db.close();
      if (root == null && await directory.exists()) {
        await directory.delete(recursive: true);
      }
      rethrow;
    }
  }

  Future<Map<String, Object?>> inventoryForChat(int conversationId) async {
    final session = await sessions.getChatSession(conversationId);
    if (session?.frozenPrompt == null) {
      throw StateError('evaluation_inventory_requires_actual_turn');
    }
    final tools = session!.frozenPrompt!.surface.tools;
    final installed = kernel.definitions.map((d) => d.name).toSet();
    return {
      'runtime_families': runtimeFamilyIds,
      'actual_frozen_tools': [
        for (final tool in tools)
          {
            'name': tool.name,
            'kernel_names': tool.kernelNames.toList(),
            'harness_wiring': tool.kernelNames.every(installed.contains)
                ? 'actual_executor'
                : 'harness_not_wired',
            'missing_harness_dependencies': tool.kernelNames
                .where((n) => !installed.contains(n))
                .toList(),
          },
      ],
    };
  }

  Future<int> createChat() async =>
      (await ConversationRepositoryImpl(db).createConversation(
        title: 'Synthetic evaluation',
        modelId: evaluationModel.id,
        providerId: evaluationModel.provider.name,
      )).id;

  /// Use keepRoot for a restart pilot; the next graph opens the same SQLite file.
  Future<void> close({
    bool keepRoot = false,
    Duration retirementTimeout = evaluationRetirementWait,
  }) async {
    if (_closed) return;
    // One monotonic budget covers native owners and the facade's final writes.
    final drainClock = Stopwatch()..start();
    while (_cleanups.isNotEmpty) {
      _pendingCleanup ??= Future<void>.sync(_cleanups.last);
      final remaining = retirementTimeout - drainClock.elapsed;
      try {
        if (remaining <= Duration.zero) {
          throw TimeoutException('evaluation_native_owner_retirement_deadline');
        }
        await _pendingCleanup!.timeout(remaining);
      } on EvaluationRetiredCleanupFailure catch (error) {
        _retiredCleanupError ??= error.error;
        _retiredCleanupStack ??= error.stack;
      } on TimeoutException catch (error, stack) {
        throw EvaluationRetirementFailure(
          this,
          'evaluation_native_owner_retirement_deadline',
          cause: error,
          causeStack: stack,
        );
      } catch (error, stack) {
        throw EvaluationRetirementFailure(
          this,
          'evaluation_native_owner_retirement_failed',
          cause: error,
          causeStack: stack,
        );
      }
      _cleanups.removeLast();
      _pendingCleanup = null;
    }
    final settled = Completer<void>();
    final previous = facade.onWorkSettled;
    void checkSettled() {
      if (!facade.hasActiveTurns && !settled.isCompleted) settled.complete();
    }

    facade.onWorkSettled = () {
      previous?.call();
      checkSettled();
    };
    try {
      facade.dispose();
      checkSettled();
      await settled.future.timeout(
        retirementTimeout - drainClock.elapsed,
        onTimeout: () =>
            throw TimeoutException('evaluation_retirement_deadline'),
      );
    } finally {
      facade.onWorkSettled = previous;
    }
    await db.close();
    if (!keepRoot) await root.delete(recursive: true);
    _closed = true;
    if (_retiredCleanupError case final error?) {
      Error.throwWithStackTrace(error, _retiredCleanupStack!);
    }
  }
}
