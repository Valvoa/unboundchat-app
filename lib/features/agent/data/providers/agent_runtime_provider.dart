// SPDX-License-Identifier: MIT
import '../../../../core/async/bounded.dart';
import 'dart:async';

import '../../../../core/errors/exceptions.dart';
import '../../../../services/analytics/engagement_analytics_service.dart';
import '../../../../services/agent/trace/agent_trace.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../../core/database/database.dart' show Conversation;
import '../../../../core/database/database_provider.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/identity_pinned_reader.dart';
import '../../../../services/agent/agent_capability_kernel.dart';
import '../../../../services/agent/browser/agent_browser_session_service.dart';
import '../../../../services/agent/agent_orchestrator_service.dart';
import '../../../../services/agent/runtime/bridge/orchestrator_runtime_gateway.dart';
import '../../../../services/agent/runtime/compression/context_compressor.dart';
import '../../../../services/agent/runtime/delegation/delegation_runner.dart';
import '../../../../services/agent/runtime/learning/learning_coordinator_impl.dart';
import '../../../../services/agent/runtime/learning/review_fork_runner.dart';
import '../../../../services/agent/runtime/learning/curator_prompt_factory.dart';
import '../../../../services/agent/runtime/learning/skill_curator.dart';
import '../../../../services/agent/runtime/migration/runtime_v2_migration_providers.dart';
import '../../../../services/agent/runtime/contracts/capability_gateway.dart';
import '../../../../services/agent/runtime/contracts/model_call.dart';
import '../../../../services/agent/runtime/contracts/run_context_registry.dart';
import '../../../../services/agent/runtime/contracts/session_store.dart';
import '../../../../services/agent/runtime/contracts/turn_types.dart';
import '../../../../services/agent/runtime/contracts/tool_surface.dart';
import '../../../../services/agent/runtime/facade/agent_runtime_facade_impl.dart';
import '../../../../services/agent/runtime/facade/runtime_graph_start.dart';
import '../../../../services/agent/runtime/facade/turn_bootstrap.dart';
import '../../../../services/agent/runtime/facade/turn_loop_context.dart';
import '../../../../services/agent/runtime/loop/tool_dispatcher.dart';
import '../../../../services/agent/trace/agent_tool_fault.dart';
import '../../../../services/agent/runtime/loop/tool_round_executor.dart';
import '../../../../services/agent/runtime/loop/turn_loop.dart';
import '../../../../services/agent/runtime/loop/turn_resume.dart';
import '../../../../services/agent/runtime/memory/memory_providers.dart';
import '../../../../services/agent/runtime/prompt/hermes_prompt_texts_adapter.dart';
import '../../../../services/agent/runtime/prompt/prompt_assembler.dart';
import '../../../../services/agent/runtime/prompt/prompt_inputs_resolver.dart';
import '../../../../services/agent/runtime/provider/agent_model_resolver_impl.dart';
import '../../../../services/agent/runtime/provider/plain_model_services.dart';
import '../../../../services/agent/runtime/provider/self_hosted_agent_model_service.dart';
import '../../../../services/agent/runtime/provider/runtime_privacy_admission.dart';
import '../../../../services/agent/runtime/session/drift_session_store.dart';
import '../../../../services/agent/runtime/tools/runtime_v2_executors.dart';
import '../../../../services/agent/runtime/tools/runtime_tool_families.dart';
import '../../../../services/agent/runtime/tools/tool_registry_impl.dart';
import '../../../../services/agent/runtime/tools/tool_schema_catalog_adapter.dart';
import '../../../../services/chat/chat_streaming_service.dart';
import '../../../../services/free_tier/free_tier_status_refresh.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/window/desktop_exit_guard.dart';
import '../../../../features/agent/data/repositories/agent_run_repository.dart';
import '../../../../features/agent/data/repositories/agent_learning_job_repository.dart';
import '../../../../features/agent/data/repositories/agent_workspace_repository.dart';
import '../../../../features/connectors/data/mcp_server_repository.dart';
import '../../../../features/connectors/data/repositories/connector_repository.dart';
import '../../../../features/connectors/domain/models/connector_models.dart';
import '../../../../services/agent/runtime/tools/remote/mcp_connector_tool_family.dart'
    show linkedConnectorServicesForAccounts;
import '../../../../features/ssh/data/ssh_authority_service.dart';
import '../../../../services/agent/code/agent_code_sandbox.dart';
import '../../../../services/agent/runtime/skills/bundled_skill_loader.dart';
import '../../../../services/helpers/helper_model_notifier.dart';
import 'package:flutter/services.dart' show rootBundle;
import '../../../../features/chat/data/repositories/attachment_repository.dart';
import '../../../../features/chat/presentation/providers/chat_providers.dart';
import '../../../../features/models/data/repositories/model_repository.dart';
import '../../../../features/settings/data/providers/budget_provider.dart';
import '../../../../features/settings/data/repositories/system_prompt_repository.dart';
import '../../../../features/workspace/data/workspace_providers.dart';
import '../../../../shared/providers/app_localizations_provider.dart';
import '../../../../services/privacy/ai_transfer_consent_provider.dart';
import '../../domain/runtime/runtime_route.dart';
import '../../domain/runtime/session_message.dart';
import '../../data/runtime/agent_runtime_api.dart';
import 'agent_runtime_settings_provider.dart';
import 'agent_chat_settings_provider.dart';

/// Skill versions used by the runtime learning receipt adapter.
final agentRuntimeSkillStoreProvider = runtimeV2SkillRepositoryProvider;

final _runtimeSessionsProvider = Provider<SessionStore>(
  (ref) => DriftSessionStore(ref.watch(databaseProvider)),
);

final _runtimeModelsProvider = Provider<AgentModelResolver>(
  (ref) => AgentModelResolverImpl(
    ref,
    reader: ref.read(
      identityPinnedReaderProvider(ref.watch(localDataIdentityProvider)),
    ),
  ),
);

final _runtimeGatewayProvider = Provider<RuntimeCapabilityGateway>(
  (ref) => OrchestratorRuntimeGateway(
    orchestrator: ref.watch(agentOrchestratorServiceProvider),
    kernel: ref.watch(agentCapabilityKernelProvider),
    models: ref.watch(_runtimeModelsProvider),
  ),
);

/// Runs device-local runtime migrations once the database and workspace open.
///
/// Completes even when a legacy-data step fails: the migrator logs the step,
/// marks it `failed` and retries it on the next pass, and no step is needed
/// for a correct new turn. Chat, sync and scheduled work wait on this
/// provider, so it must not turn one bad legacy row into a dead app.
final runtimeV2DataMigrationProvider = FutureProvider<void>((ref) async {
  final migrator = await ref.watch(runtimeV2DataMigratorProvider.future);
  await migrator.runPending();
  // The old per-install choice must never disable this runtime after cutover.
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('agent_runtime_v2_override_v1');
  } catch (error, stackTrace) {
    AppLogger.instance.event(
      LogEvents.agentRuntimePrefCleanupDegraded,
      fields: {'phase': LogValue.token('runtime_flag_cleanup')},
      error: error,
      stackTrace: stackTrace,
    );
  }
});

class _RuntimeGraph {
  _RuntimeGraph(
    this.identity,
    this.facade,
    this.dispatcher,
    this.contexts,
    this.delegation,
    this.learning,
    this.gateway,
  ) {
    facade.onWorkSettled = () => onWorkSettled?.call();
  }
  final LocalDataIdentity identity;
  final AgentRuntimeFacadeImpl facade;
  final RuntimeToolDispatcherImpl dispatcher;
  final RuntimeRunContextRegistry contexts;
  final DelegationRunner delegation;
  final LearningCoordinatorImpl learning;
  final RuntimeCapabilityGateway gateway;
  bool released = false;
  final Map<int, int> _starting = {};
  final Map<int, Completer<void>> _startSettled = {};

  bool isStarting(int conversationId) => _starting.containsKey(conversationId);
  Future<void> waitForStart(int conversationId) =>
      _startSettled[conversationId]?.future ?? Future<void>.value();
  void Function()? onWorkSettled;

  bool get hasLiveWork => _starting.isNotEmpty || facade.hasActiveTurns;
  bool isTurnInProgress(int conversationId) =>
      _starting.containsKey(conversationId) ||
      facade.isTurnInProgress(conversationId);

  void beginStart(int conversationId) {
    _startSettled.putIfAbsent(conversationId, Completer<void>.new);
    _starting.update(conversationId, (count) => count + 1, ifAbsent: () => 1);
  }

  void endStart(int conversationId) {
    final count = _starting[conversationId]!;
    if (count == 1) {
      _starting.remove(conversationId);
      _startSettled.remove(conversationId)?.complete();
    } else {
      _starting[conversationId] = count - 1;
    }
    onWorkSettled?.call();
  }
}

final _runtimeGraphProvider = FutureProvider<_RuntimeGraph>((ref) async {
  // Identity changes always create a fresh account-bound graph.
  final identity = ref.watch(localDataIdentityProvider);
  final liveRef = ref.read(identityPinnedReaderProvider(identity));
  final graphBarrier = ref.watch(localDataWorkAdmissionBarrierProvider);
  final graphGeneration = graphBarrier.captureGeneration(identity);
  final sessions = ref.watch(_runtimeSessionsProvider);
  final models = ref.watch(_runtimeModelsProvider);
  final gateway = ref.watch(_runtimeGatewayProvider);
  final contexts = ref.watch(runtimeRunContextRegistryProvider);
  final runs = ref.watch(agentRunRepositoryProvider);
  final runFiles = ref.watch(agentWorkspaceRepositoryProvider);
  final mcp = ref.watch(mcpServerRepositoryProvider);
  final connector = ref.watch(connectorRepositoryProvider);
  final sandbox = ref.watch(agentCodeSandboxProvider);
  final connectorDefinitions = ref
      .read(agentCapabilityKernelProvider)
      .definitions;
  final getConversation = ref
      .read(conversationRepositoryProvider)
      .getConversation;
  final getPrompt = ref.read(systemPromptRepositoryProvider).getPromptById;
  final memory = ref.watch(memoryRepositoryProvider);
  final learningJobs = ref.watch(agentLearningJobRepositoryProvider);
  final browserCleanup = ref.watch(agentBrowserSessionServiceProvider);
  final messages = ref.watch(messageRepositoryProvider);
  final conversations = ref.watch(conversationRepositoryProvider);
  final attachments = ref.watch(attachmentRepositoryProvider);
  final traceWriter = ref.read(agentTraceWriterProvider);
  final filesFuture = ref.watch(workspaceFileStoreProvider.future);
  final migrationFuture = ref.watch(runtimeV2DataMigrationProvider.future);
  final skillsFuture = ref.watch(runtimeV2SkillRepositoryProvider.future);
  // Resolve the account's privacy choices before a turn or learning job can
  // snapshot settings. Watching only the notifier keeps edits live per call.
  final settingsLoaded = ref
      .watch(agentRuntimeSettingsProvider.notifier)
      .waitForLoad();
  // Capture dependencies before any await; a rebuild retires this Ref.
  await Future.wait<Object?>([
    filesFuture,
    migrationFuture,
    skillsFuture,
    settingsLoaded,
  ]);
  final files = await filesFuture;
  final skills = await skillsFuture;
  if (!ref.mounted) throw const LocalDataWorkAdmissionException();
  graphBarrier.requireGeneration(identity, graphGeneration);
  const texts = HermesPromptTextsAdapter();
  final registry = RuntimeToolRegistry(
    schemas: const HermesToolSchemaCatalog(),
    families: buildRuntimeToolFamilies(
      files: () => files,
      runFiles: runFiles,
      connectorDefinitions: connectorDefinitions,
      listMcpTools: mcp.listTools,
      listMcpToolsWithCancellation: mcp.listTools,
      codeAvailable:
          sandbox is LimitedCodeSandbox &&
          sandbox.inner is! UnavailableCodeSandbox,
      imageAvailable: () => liveRef
          .read(allModelsProvider)
          .any((model) => model.supportsImageGeneration),
      speechAvailable: () =>
          liveRef.read(helperModelSettingsProvider).audioPlaybackModelKey !=
          null,
    ),
    files: () => files,
  );
  final dispatcher = RuntimeToolDispatcherImpl(
    recordFeature: (feature) {
      if (!liveRef.isCurrent) return;
      liveRef
          .read(engagementAnalyticsServiceProvider)
          .recordFeatureDetached(feature);
    },
    faultSink: () => liveRef.isCurrent
        ? liveRef.read(agentToolFaultSinkProvider)
        : const NoopAgentToolFaultSink(),
    registry: registry,
    gateway: gateway,
    store: sessions,
    files: files,
  );
  final loop = TurnLoopImpl(
    recordFeature: (feature) {
      if (!liveRef.isCurrent) return;
      liveRef
          .read(engagementAnalyticsServiceProvider)
          .recordFeatureDetached(feature);
    },
    firstTokenObserver: (route, provider, elapsed, promptTokens, toolCalls) {
      if (!liveRef.isCurrent) return;
      runDetachedAction(
        event: LogEvents.analyticsEngagementRpcDegraded,
        action: () => liveRef
            .read(engagementAnalyticsServiceProvider)
            .recordFirstToken(
              route: route,
              provider: provider,
              elapsed: elapsed,
              promptTokens: promptTokens,
              toolCalls: toolCalls,
            ),
      );
    },
    runs: runs,
    traceWriter: traceWriter,
    store: sessions,
    models: models,
    gateway: gateway,
    rounds: ToolRoundExecutor(store: sessions, dispatcher: dispatcher),
    context: FacadeTurnLoopContext(
      store: sessions,
      files: files,
      compressor: ContextCompressor(texts: texts),
      models: models,
      gateway: gateway,
    ),
    texts: texts,
    researchStrings: () => liveRef.read(appLocalizationsProvider),
    stalledToolCallNotice: (tools) => liveRef
        .read(appLocalizationsProvider)
        .agentRuntimeStreamStalledToolCall(tools),
    resume: RuntimeTurnResume(
      store: sessions,
      gateway: gateway,
      dispatcher: dispatcher,
    ),
  );
  final inputs = PromptInputsResolver(
    chatSettings: () =>
        liveRef.read(agentChatSettingsResolverProvider).resolve(null),
    identity: WorkspaceIdentityService(files),
    personalities: ConversationPersonalityResolver(getConversation, getPrompt),
    files: files,
    skills: skills,
    memory: memory,
    environment: const DeviceRuntimeEnvironmentProbe(),
    texts: texts,
  );
  final bootstrap = TurnBootstrap(
    traceWriter: traceWriter,
    skills: skills,
    sessions: sessions,
    runs: runs,
    registry: registry,
    models: models,
    files: files,
    memory: memory,
    contexts: contexts,
    promptInputs: inputs,
    promptAssembler: const PromptAssembler(texts),
    grantedSshTargets: (conversationId) async => [
      for (final target
          in await liveRef
              .read(sshAuthorityServiceProvider)
              .grantedTargets(conversationId, optionalDiscovery: true))
        SshTargetSummary(target.id, target.label),
    ],
    mcpServers: mcp.listServers,
    linkedConnectorServices: () async {
      final accounts = await connector.listAccounts(
        statuses: {ConnectorAccountStatus.connected},
      );
      return linkedConnectorServicesForAccounts(accounts);
    },
  );
  final learning = LearningCoordinatorImpl(
    jobs: learningJobs,
    sessions: sessions,
    runs: runs,
    models: models,
    skills: skills,
    memory: memory,
    forks: LearningForkRunner(
      traceWriter: traceWriter,
      jobs: learningJobs,
      sessions: sessions,
      runs: runs,
      registry: registry,
      contexts: contexts,
      gateway: gateway,
      loopFactory: (forkGateway) => TurnLoopImpl(
        runs: runs,
        traceWriter: traceWriter,
        store: sessions,
        models: models,
        gateway: forkGateway,
        rounds: ToolRoundExecutor(store: sessions, dispatcher: dispatcher),
        context: FacadeTurnLoopContext(
          store: sessions,
          files: files,
          compressor: ContextCompressor(texts: texts),
          models: models,
          gateway: forkGateway,
        ),
        texts: texts,
      ),
      promptAssembler: const PromptAssembler(texts),
    ),
    texts: texts,
    settings: () => liveRef.read(agentRuntimeSettingsProvider),
    authority: () async {
      try {
        // After a switch the pinned read refuses; learning defers the job.
        graphBarrier.requireGeneration(identity, graphGeneration);
        graphBarrier.acquire(identity).release();
        final consent = liveRef.read(aiTransferConsentServiceProvider);
        final policy = await captureRuntimePrivacyPolicy(liveRef, identity);
        return LearningRunAuthority(
          identity: identity,
          barrier: graphBarrier,
          privacyPolicy: policy,
          transferOperation: consent?.beginOperation(
            expectedIdentity: identity,
          ),
          acquireBackgroundLease: (syncId, modelName, conversationId) => liveRef
              .read(agentOrchestratorServiceProvider)
              .runtimeV2AcquireLease(
                syncId: syncId,
                modelName: modelName,
                conversationId: conversationId,
              ),
        );
      } on LocalDataWorkAdmissionException catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.agentOrchestratorRunDegraded,
          fields: {'phase': LogValue.token('learning_identity_admission')},
          error: error,
          stackTrace: stackTrace,
        );
        return null;
      } on StateError catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.agentOrchestratorRunDegraded,
          fields: {'phase': LogValue.token('learning_consent_operation')},
          error: error,
          stackTrace: stackTrace,
        );
        return null;
      }
    },
    curatorSchedule: SharedPreferencesCuratorScheduleStore(
      SharedPreferences.getInstance,
      localDataPreferenceKey(
        identity,
        SharedPreferencesCuratorScheduleStore.storageKey,
      ),
    ),
    curatorPrompt: HermesCuratorPromptFactory(
      registry: registry,
      models: models,
      skills: skills,
      texts: texts,
      environment: const DeviceRuntimeEnvironmentProbe(),
    ).call,
    registerStartOwner: (cancel, completion) {
      if (!liveRef.isCurrent) throw const LocalDataWorkAdmissionException();
      graphBarrier.requireGeneration(identity, graphGeneration);
      final lease = graphBarrier.acquire(identity);
      try {
        return graphBarrier.addCloseHook(() {
          cancel();
          return completion;
        });
      } finally {
        lease.release();
      }
    },
    startupSettled: () => runs.startupReconciliationComplete,
  );
  return _RuntimeGraph(
    identity,
    AgentRuntimeFacadeImpl(
      browserCleanup: browserCleanup,
      sessions: sessions,
      runs: runs,
      messages: messages,
      conversations: conversations,
      attachments: attachments,
      files: files,
      bootstrap: bootstrap,
      loop: loop,
      gateway: gateway,
      contexts: contexts,
      models: models,
      barrier: graphBarrier,
      onFreeTierTurnSettled: () {
        if (!liveRef.isCurrent) return;
        liveRef.read(freeTierStatusRefreshProvider)();
      },
      settings: () => liveRef.read(agentRuntimeSettingsProvider),
      chatSettings: (override) =>
          liveRef.read(agentChatSettingsResolverProvider).resolve(override),
      consentCurrent: (operation) {
        if (liveRef.read(localDataIdentityProvider) != identity) return false;
        if (!liveRef.read(aiTransferConsentApplePlatformProvider)) return true;
        if (operation == null) return false;
        return liveRef
                .read(aiTransferConsentServiceProvider)
                ?.isOperationCurrent(operation) ??
            false;
      },
      budgetBlocked: () =>
          liveRef.read(budgetProvider.notifier).shouldBlockSending(),
      budgetBlockedForAdmission: (admission) => liveRef
          .read(budgetProvider.notifier)
          .shouldBlockSendingForAdmission(admission),
      privacyPolicy: (owner) => captureRuntimePrivacyPolicy(liveRef, owner),
      localizations: () => liveRef.read(appLocalizationsProvider),
      skills: skills,
      loadBundledSkills: () => BundledSkillLoader(rootBundle).sync(skills),
      learning: learning,
      acquireBackgroundLease: (syncId, modelName, conversationId) => liveRef
          .read(agentOrchestratorServiceProvider)
          .runtimeV2AcquireLease(
            syncId: syncId,
            modelName: modelName,
            conversationId: conversationId,
          ),
      triggerTitleGeneration:
          (
            conversationId,
            userMessage,
            recipient,
            transferOperation,
            parentAdmission,
            privacyPolicy,
            requestIsCurrent,
            cancellationSignal,
          ) => liveRef
              .read(chatStreamingServiceProvider)
              .triggerTitleGeneration(
                conversationId: conversationId,
                userMessage: userMessage,
                recipient: (
                  model: recipient.model,
                  client: switch (recipient.client) {
                    OpenAiPlainModelService(:final service) => service,
                    GeminiPlainModelService(:final service) => service,
                    SelfHostedAgentModelService(:final service) => service,
                    final client => client,
                  },
                ),
                transferOperation: transferOperation,
                parentAdmission: parentAdmission,
                privacyPolicy: privacyPolicy,
                requestIsCurrent: requestIsCurrent,
                cancellationSignal: cancellationSignal,
              ),
    ),
    dispatcher,
    contexts,
    RuntimeDelegationRunner(
      traceWriter: traceWriter,
      sessions: sessions,
      runs: runs,
      registry: registry,
      contexts: contexts,
      loop: loop,
      models: models,
      inputs: inputs,
      assembler: const PromptAssembler(texts),
      gateway: gateway,
      browserCleanup: browserCleanup,
    ),
    learning,
    gateway,
  );
});

/// The learning loop used by receipts and idle review work.
final agentLearningCoordinatorProvider =
    FutureProvider<LearningCoordinatorImpl>(
      (ref) async => (await ref.watch(_runtimeGraphProvider.future)).learning,
    );

/// Resolves child turns through the same graph as their parent turn.
final runtimeDelegationRunnerProvider = FutureProvider<DelegationRunner>(
  (ref) async => (await ref.watch(_runtimeGraphProvider.future)).delegation,
);

/// Keeps child turns on the graph that owns their parent's live scope.
Future<DelegationRunner> runtimeDelegationForTurn(
  IdentityPinnedReader ref,
  RuntimeTurnScope turn,
) async {
  final facade = ref.read(agentRuntimeFacadeProvider);
  if (facade is _LazyRuntimeFacade) {
    final conversationId = turn.run.conversationId;
    if (conversationId != null) {
      final graph = facade._activeGraph(
        conversationId,
        turn.token.localDataIdentity,
      );
      if (graph != null) return graph.delegation;
    }
  }
  final graph = await ref.read(_runtimeGraphProvider.future);
  if (turn.token.localDataIdentity != graph.identity) {
    throw const LocalDataWorkAdmissionException();
  }
  return graph.delegation;
}

/// Stable synchronous UI entry point backed by the async workspace graph.
final agentRuntimeFacadeProvider = Provider<AgentRuntimeFacade>(
  (ref) => _LazyRuntimeFacade(ref),
);

/// The runtime work a desktop exit asks about before cutting it.
///
/// Reading it does not build the runtime: until a chat first uses the
/// runtime facade there is no work to count or stop.
final desktopExitGuardProvider = Provider<DesktopExitGuard>(
  (ref) => _RuntimeExitGuard(ref),
);

class _RuntimeExitGuard implements DesktopExitGuard {
  _RuntimeExitGuard(this.ref);
  final Ref ref;

  DesktopExitGuard? get _runtime => ref.exists(agentRuntimeFacadeProvider)
      ? switch (ref.read(agentRuntimeFacadeProvider)) {
          final DesktopExitGuard guard => guard,
          _ => null,
        }
      : null;

  @override
  int get runningWorkCount => _runtime?.runningWorkCount ?? 0;

  @override
  Future<void> stopRunningWork() async => _runtime?.stopRunningWork();
}

/// Retains a replaced graph only while one of its turns is still active.
/// The identity check prevents an old account's turn from receiving a new
/// account's send, even when conversation ids happen to match.
class RuntimeGraphSelection<T> {
  RuntimeGraphSelection({
    required this.identityOf,
    required this.isActive,
    required this.hasActiveTurns,
    this.onRelease,
  });

  final LocalDataIdentity Function(T) identityOf;
  final bool Function(T, int) isActive;
  final bool Function(T) hasActiveTurns;
  final void Function(T)? onRelease;
  T? _current;
  final List<T> _retired = [];

  T? get current => _current;
  Iterable<T> get live {
    prune();
    return [?_current, ..._retired];
  }

  void replace(T? next) {
    final old = _current;
    if (old != null && !identical(old, next)) _retired.add(old);
    _current = next;
    prune();
  }

  T? activeFor(int conversationId, [LocalDataIdentity? identity]) {
    prune();
    final current = _current;
    if (current != null &&
        (identity == null || identityOf(current) == identity) &&
        isActive(current, conversationId)) {
      return current;
    }
    for (final graph in _retired.reversed) {
      if ((identity == null || identityOf(graph) == identity) &&
          isActive(graph, conversationId)) {
        return graph;
      }
    }
    return null;
  }

  /// Release idle graphs as soon as their owner reports turn settlement.
  void prune() {
    final idle = _retired.where((graph) => !hasActiveTurns(graph)).toList();
    _retired.removeWhere(idle.contains);
    for (final graph in idle) {
      onRelease?.call(graph);
    }
  }
}

class _LazyRuntimeFacade implements AgentRuntimeFacade, DesktopExitGuard {
  _LazyRuntimeFacade(this.ref) {
    ref.listen(_runtimeGraphProvider, (previous, next) {
      _replace(next.asData?.value);
    });
    ref.listen(localDataIdentityProvider, (_, _) => _refresh());
    ref.onDispose(() {
      _disposed = true;
      for (final graph in _selection.live) {
        graph.onWorkSettled = null;
        graph.facade.dispose();
      }
      unawaited(_graphChanges.close());
    });
  }
  final Ref ref;
  bool _disposed = false;
  final _graphChanges = StreamController<void>.broadcast();
  final _selection = RuntimeGraphSelection<_RuntimeGraph>(
    identityOf: (graph) => graph.identity,
    isActive: (graph, id) => graph.isTurnInProgress(id),
    hasActiveTurns: (graph) => graph.hasLiveWork,
    onRelease: (graph) {
      graph.released = true;
      graph.onWorkSettled = null;
      graph.facade.dispose();
    },
  );

  _RuntimeGraph? _activeGraph(
    int conversationId, [
    LocalDataIdentity? identity,
  ]) => _selection.activeFor(conversationId, identity);

  void _refresh() {
    _selection.prune();
    if (!_graphChanges.isClosed) _graphChanges.add(null);
  }

  void _replace(_RuntimeGraph? graph) {
    if (graph != null) graph.onWorkSettled = _refresh;
    _selection.replace(graph);
    _refresh();
  }

  Future<_RuntimeGraph> get _graph async {
    while (true) {
      if (!ref.mounted) throw const LocalDataWorkAdmissionException();
      final graph = await ref.read(_runtimeGraphProvider.future);
      if (!ref.mounted) throw const LocalDataWorkAdmissionException();
      // A dependency can change while the async graph is being resolved.
      final state = ref.read(_runtimeGraphProvider);
      if (state.isLoading || !identical(state.asData?.value, graph)) {
        continue;
      }
      _replace(graph);
      return graph;
    }
  }

  Future<RuntimeToolDispatcherImpl> dispatcherFor(RuntimeTurnScope turn) async {
    final conversationId = turn.run.conversationId;
    if (conversationId != null) {
      final active = _activeGraph(conversationId, turn.token.localDataIdentity);
      if (active != null &&
          identical(active.contexts.lookup(turn.run.id), turn)) {
        return active.dispatcher;
      }
    }
    for (final graph in _selection.live) {
      if (graph.identity == turn.token.localDataIdentity &&
          identical(graph.contexts.lookup(turn.run.id), turn)) {
        return graph.dispatcher;
      }
    }
    final graph = await _graph;
    if (turn.token.localDataIdentity != graph.identity) {
      throw const LocalDataWorkAdmissionException();
    }
    return graph.dispatcher;
  }

  @override
  RuntimeRoute routeFor({
    required Conversation? conversation,
    required UnifiedModel model,
  }) => selectAgentRuntimeRoute(
    conversation: conversation,
    model: model,
    profile: () => ref.read(_runtimeModelsProvider).profileFor(model),
  );

  Future<_RuntimeGraph> _beginStart(
    int conversationId,
    LocalDataIdentity identity,
  ) => acquireRuntimeGraphStart(
    conversationId: conversationId,
    resolve: () async => _activeGraph(conversationId, identity) ?? await _graph,
    isReleased: (graph) => graph.released,
    isStarting: (graph, id) =>
        graph.isStarting(id) && !graph.facade.isTurnActive(id),
    waitForStart: (graph, id) => graph.waitForStart(id),
    beginStart: (graph, id) => graph.beginStart(id),
    endStart: (graph, id) => graph.endStart(id),
  );

  @override
  Future<RuntimeSendResult> send(RuntimeSendRequest request) async {
    final graph = await _beginStart(request.conversationId, request.identity);
    try {
      return await graph.facade.send(request);
    } finally {
      graph.endStart(request.conversationId);
    }
  }

  @override
  Future<bool> steer({
    required int conversationId,
    required String text,
    required identity,
    bool plainWebSearch = false,
  }) async =>
      (_activeGraph(conversationId, identity)?.facade ?? (await _graph).facade)
          .steer(
            conversationId: conversationId,
            text: text,
            identity: identity,
            plainWebSearch: plainWebSearch,
          );
  @override
  Future<void> stop(int conversationId) async {
    final graph =
        _activeGraph(conversationId, ref.read(localDataIdentityProvider)) ??
        await _graph;
    if (!graph.facade.isTurnActive(conversationId)) {
      await graph.waitForStart(conversationId);
    }
    await graph.facade.stop(conversationId);
  }

  // Running work per live graph, the retired graphs of an old account too.
  Map<_RuntimeGraph, Set<int>> _liveWork() => {
    for (final graph in _selection.live)
      graph: {...graph.facade.liveConversationIds, ...graph._starting.keys},
  };

  @override
  int get runningWorkCount =>
      {for (final ids in _liveWork().values) ...ids}.length;

  @override
  Future<void> stopRunningWork() => Future.wait([
    for (final MapEntry(key: graph, value: ids) in _liveWork().entries)
      for (final id in ids) graph.facade.stop(id),
  ]);

  @override
  Future<RuntimeSendResult> resumeInterrupted(
    int conversationId, {
    required identity,
    transferOperation,
  }) async {
    final graph = await _beginStart(conversationId, identity);
    try {
      return await graph.facade.resumeInterrupted(
        conversationId,
        identity: identity,
        transferOperation: transferOperation,
      );
    } finally {
      graph.endStart(conversationId);
    }
  }

  @override
  bool isTurnActive(int conversationId) =>
      _activeGraph(conversationId, ref.read(localDataIdentityProvider)) != null;
  @override
  Stream<RuntimeTurnState> watchTurn(int conversationId) => Stream.multi((
    sink,
  ) {
    StreamSubscription<RuntimeTurnState>? states;
    _RuntimeGraph? bound;
    var closed = false;
    void bind() {
      if (closed || _disposed) return;
      final identity = ref.read(localDataIdentityProvider);
      final current = _selection.current;
      final graph =
          _activeGraph(conversationId, identity) ??
          (current?.identity == identity ? current : null);
      if (graph == null) {
        if (bound != null && bound!.identity != identity) {
          bound = null;
          unawaited(states?.cancel());
          states = null;
          sink.add(
            RuntimeTurnState(conversationId: conversationId, active: false),
          );
        }
        return;
      }
      if (identical(graph, bound)) return;
      bound = graph;
      unawaited(states?.cancel());
      states = graph.facade.watchTurn(conversationId).listen((state) {
        // Queued events from the outgoing account must not reach its successor.
        if (!closed &&
            !_disposed &&
            graph.identity == ref.read(localDataIdentityProvider)) {
          sink.add(state);
        }
      }, onError: sink.addError);
    }

    final changes = _graphChanges.stream.listen(
      (_) => bind(),
      onDone: () {
        closed = true;
        unawaited(states?.cancel());
        sink.close();
      },
    );
    sink.onCancel = () async {
      closed = true;
      await changes.cancel();
      await states?.cancel();
    };
    bind();
    unawaited(
      _graph.then(
        (_) => bind(),
        onError: (Object error, StackTrace stack) {
          AppLogger.instance.event(
            LogEvents.uiAsyncDependencyDegraded,
            fields: {
              'entityKind': LogValue.token('agent_runtime_provider'),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
            },
            error: error,
          );

          if (!closed && !_disposed) sink.addError(error, stack);
        },
      ),
    );
  });

  @override
  Future<void> reconcileAtStartup() async {
    final graph = await _graph;
    await graph.facade.reconcileAtStartup();
    graph.gateway.setParkedPauseResumer(
      _resumeParkedOnCurrent,
      privacyPolicy: graph.facade.privacyPolicy,
    );
  }

  Future<void> _resumeParkedOnCurrent(RuntimeV2ResumeTicket ticket) async {
    final conversationId = ticket.run.conversationId;
    if (conversationId == null || ticket.token.localDataIdentity == null) {
      throw const FormatException('permission_payload_changed');
    }
    final graph = await _beginStart(
      conversationId,
      ticket.token.localDataIdentity!,
    );
    var reserved = true;
    // Once the turn is registered, its active entry retains the graph. Ending
    // the reservation there lets Stop reach the turn instead of waiting for
    // the whole resumed turn to finish.
    void release() {
      if (!reserved) return;
      reserved = false;
      graph.endStart(conversationId);
    }

    try {
      if (graph.identity != ticket.token.localDataIdentity ||
          !ticket.pause.belongsTo(graph.identity)) {
        throw const LocalDataWorkAdmissionException();
      }
      if (graph.facade.isTurnInProgress(conversationId)) {
        throw StateError('turn_already_active');
      }
      await graph.facade.resumeParked(ticket, onRegistered: release);
    } finally {
      release();
    }
  }
}

/// Streams one conversation's current turn state.
final runtimeTurnStateProvider = StreamProvider.autoDispose
    .family<RuntimeTurnState, int>(
      (ref, conversationId) =>
          ref.watch(agentRuntimeFacadeProvider).watchTurn(conversationId),
    );

/// Streams session rows for one run without exposing database tables to UI.
final sessionRunMessagesProvider = StreamProvider.autoDispose
    .family<List<SessionMessage>, ({int conversationId, int runId})>((
      ref,
      key,
    ) {
      final store = ref.watch(_runtimeSessionsProvider);
      // Stream listeners may start after this provider has been retired.
      return Stream.fromFuture(
        store.getChatSession(key.conversationId),
      ).asyncExpand(
        (session) => session == null
            ? Stream.value(const <SessionMessage>[])
            : store.watchRun(session.id, key.runId),
      );
    });

/// Sync id of the interrupted run a chat can resume (§3.7.9 a), if any.
///
/// Only runs the startup reconciler repaired are resumable; the chat's Resume
/// button reads this instead of guessing from run metadata.
final runtimeResumableRunSyncIdProvider = FutureProvider.autoDispose
    .family<String?, int>((ref, conversationId) async {
      final session = await ref
          .watch(_runtimeSessionsProvider)
          .getChatSession(conversationId);
      final value = session?.state['interruptedRunSyncId'];
      return value is String ? value : null;
    });

/// Tool dispatcher exposed for runtime integrations that need a single call.
final runtimeToolDispatcherProvider = Provider<RuntimeToolDispatcher>(
  (ref) => _LazyRuntimeDispatcher(ref),
);

class _LazyRuntimeDispatcher implements RuntimeToolDispatcher {
  const _LazyRuntimeDispatcher(this.ref);
  final Ref ref;
  @override
  Future<ToolExecutionOutcome> dispatch(
    RuntimeTurnScope turn, {
    required String toolCallId,
    required String toolName,
    required Map<String, Object?> arguments,
  }) async {
    final facade = ref.read(agentRuntimeFacadeProvider);
    late final RuntimeToolDispatcherImpl dispatcher;
    if (facade is _LazyRuntimeFacade) {
      dispatcher = await facade.dispatcherFor(turn);
    } else {
      final graph = await ref.read(_runtimeGraphProvider.future);
      if (turn.token.localDataIdentity != graph.identity) {
        throw const LocalDataWorkAdmissionException();
      }
      dispatcher = graph.dispatcher;
    }
    return dispatcher.dispatch(
      turn,
      toolCallId: toolCallId,
      toolName: toolName,
      arguments: arguments,
    );
  }
}
