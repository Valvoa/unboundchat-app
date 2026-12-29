// SPDX-License-Identifier: MIT
import 'dart:async';
import '../../trace/agent_trace.dart';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/foundation.dart' show TargetPlatform;

import '../../../../core/database/database_provider.dart';
import '../../../../core/local_data/identity_pinned_reader.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../features/agent/data/providers/agent_chat_settings_provider.dart';
import '../../../../features/agent/data/providers/agent_runtime_provider.dart';
import '../../../../features/agent/data/providers/agent_runtime_settings_provider.dart';
import '../../../../features/agent/data/repositories/agent_run_repository.dart';
import '../../../../features/agent/data/repositories/agent_schedule_job_repository.dart';
import '../../../../features/agent/data/repositories/agent_schedule_repository.dart';
import '../../../../features/agent/data/repositories/agent_skill_store_repository.dart';
import '../../../../features/agent/data/repositories/agent_workspace_repository.dart';
import '../../../../features/connectors/data/mcp_server_repository.dart';
import '../../../../services/helpers/helper_model_notifier.dart';
import '../../../../features/agent/domain/agent_permission.dart';
import '../../../../features/chat/presentation/providers/chat_providers.dart';
import '../../../../features/models/data/repositories/model_repository.dart';
import '../../../../features/settings/data/repositories/system_prompt_repository.dart';
import '../../../../features/workspace/data/workspace_providers.dart';
import '../../../../services/agent/agent_capability_kernel.dart';
import '../../../../services/agent/agent_orchestrator_service.dart';
import '../../../../services/agent/agent_schedule_notification_service.dart';
import '../../../../shared/providers/app_localizations_provider.dart';
import '../bridge/orchestrator_runtime_gateway.dart';
import '../code/code_rpc_bridge.dart';
import '../contracts/run_context_registry.dart';
import '../memory/memory_providers.dart';
import '../facade/turn_bootstrap.dart';
import '../prompt/hermes_prompt_texts_adapter.dart';
import '../prompt/prompt_assembler.dart';
import '../prompt/prompt_inputs_resolver.dart';
import '../provider/agent_model_resolver_impl.dart';
import '../provider/runtime_privacy_admission.dart';
import '../session/drift_session_store.dart';
import '../tools/runtime_tool_families.dart';
import '../tools/tool_registry_impl.dart';
import '../tools/tool_schema_catalog_adapter.dart';
import '../../code/agent_code_sandbox.dart';
import '../../trace/agent_tool_fault.dart';
import '../../browser/agent_browser_session_service.dart';
import 'cron_tool_family.dart';
import 'current_schedule_engine.dart';
import 'schedule_engine.dart';
import 'schedule_diagnostics.dart';
import 'schedule_migration.dart';
import 'schedule_notifier.dart';
import 'schedule_platform.dart';
import 'schedule_runtime_fire.dart';
import 'scheduled_gateway.dart';
import 'schedule_run_ownership.dart';
import '../../../privacy/ai_transfer_consent_provider.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_fields.dart';

/// Null selects the real host; tests can exercise native schedule channels.
final runtimeScheduleTargetPlatformProvider = Provider<TargetPlatform?>(
  (ref) => null,
);

/// Imports saved legacy schedules before either the engine or UI reads jobs.
final legacyScheduleNotificationCleanupProvider =
    Provider<LegacyAgentScheduleNotificationCleanup>(
      (ref) =>
          LegacyAgentScheduleNotificationCleanup(ref.watch(databaseProvider)),
    );

final runtimeScheduleMigrationProvider = FutureProvider<void>((ref) async {
  final database = ref.watch(databaseProvider);
  final jobs = AgentScheduleJobRepository(database);
  final cleanup = ref.watch(legacyScheduleNotificationCleanupProvider);
  final migration = ref.watch(runtimeV2DataMigrationProvider.future);
  final legacyFuture = ref.watch(agentScheduleRepositoryProvider.future);
  await Future.wait<Object?>([migration, legacyFuture]);
  final legacy = await legacyFuture;
  if (!ref.mounted) throw const LocalDataWorkAdmissionException();
  await SchedulesToCronMigration(database, legacy, jobs).run();
  if (!ref.mounted) throw const LocalDataWorkAdmissionException();
  await cleanup.run();
});

/// Composes the independent cron graph for foreground and headless wakes.
final runtimeScheduleGraphProvider = FutureProvider<ScheduleEngine>(
  (ref) async {
    var phase = 'graph_dependencies';
    try {
      final identity = ref.watch(localDataIdentityProvider);
      final barrier = ref.watch(localDataWorkAdmissionBarrierProvider);
      final generation = barrier.graphGeneration;
      final reader = ref.read(identityPinnedReaderProvider(identity));
      final database = ref.watch(databaseProvider);
      final jobs = AgentScheduleJobRepository(database);
      final runFiles = ref.watch(agentWorkspaceRepositoryProvider);
      final mcp = ref.watch(mcpServerRepositoryProvider);
      final sessions = DriftSessionStore(database);
      final runs = ref.watch(agentRunRepositoryProvider);
      final traceWriter = ref.read(agentTraceWriterProvider);
      final contexts = ref.watch(runtimeRunContextRegistryProvider);
      final models = AgentModelResolverImpl(ref, reader: reader);
      final baseGateway = OrchestratorRuntimeGateway(
        orchestrator: ref.watch(agentOrchestratorServiceProvider),
        kernel: ref.watch(agentCapabilityKernelProvider),
        models: models,
      );
      final gateway = ScheduledCapabilityGateway(baseGateway);
      final sandbox = ref.watch(agentCodeSandboxProvider);
      final memory = ref.watch(memoryRepositoryProvider);
      final messages = ref.watch(messageRepositoryProvider);
      final migration = ref.watch(runtimeScheduleMigrationProvider.future);
      final filesFuture = ref.watch(workspaceFileStoreProvider.future);
      phase = 'graph_migration';
      await Future.wait<Object?>([migration, filesFuture]);
      final files = await filesFuture;
      if (!ref.mounted) throw const LocalDataWorkAdmissionException();
      barrier.requireGeneration(identity, generation);
      final families = buildRuntimeToolFamilies(
        files: () => files,
        runFiles: runFiles,
        connectorDefinitions: reader
            .read(agentCapabilityKernelProvider)
            .definitions,
        listMcpTools: mcp.listTools,
        codeAvailable:
            sandbox is LimitedCodeSandbox &&
            sandbox.inner is! UnavailableCodeSandbox,
        imageAvailable: () => reader
            .read(allModelsProvider)
            .any((model) => model.supportsImageGeneration),
        speechAvailable: () =>
            reader.read(helperModelSettingsProvider).audioPlaybackModelKey !=
            null,
      );
      if (!families.any((family) => family.familyId == 'cron')) {
        families.add(const CronToolFamily());
      }
      final registry = RuntimeToolRegistry(
        schemas: const HermesToolSchemaCatalog(),
        families: families,
        files: () => files,
      );
      const texts = HermesPromptTextsAdapter();
      final scheduled = createScheduledTurnLoop(
        runs: runs,
        traceWriter: traceWriter,
        faultSink: () => reader.isCurrent
            ? reader.read(agentToolFaultSinkProvider)
            : const NoopAgentToolFaultSink(),
        sessions: sessions,
        registry: registry,
        files: files,
        models: models,
        gateway: gateway,
        texts: texts,
        stalledToolCallNotice: (tools) => reader
            .read(appLocalizationsProvider)
            .agentRuntimeStreamStalledToolCall(tools),
      );
      barrier.requireGeneration(identity, generation);
      final skills = DriftSkillRepository(
        database,
        projectFiles: files,
        admission: barrier,
      );
      phase = 'graph_skills';
      await skills.refresh();
      if (!ref.mounted) throw const LocalDataWorkAdmissionException();
      barrier.requireGeneration(identity, generation);
      phase = 'graph_inputs';
      final inputs = PromptInputsResolver(
        chatSettings: () =>
            reader.read(agentChatSettingsResolverProvider).resolve(null),
        identity: WorkspaceIdentityService(files),
        personalities: ConversationPersonalityResolver(
          reader.read(conversationRepositoryProvider).getConversation,
          reader.read(systemPromptRepositoryProvider).getPromptById,
        ),
        files: files,
        skills: skills,
        memory: memory,
        environment: const DeviceRuntimeEnvironmentProbe(),
        texts: texts,
      );
      final platform = SchedulePlatform(
        jobs,
        platform: ref.watch(runtimeScheduleTargetPlatformProvider),
        wakeTitle: () => reader
            .read(appLocalizationsProvider)
            .agentScheduleNotificationTitle,
        wakeBody: () => reader
            .read(appLocalizationsProvider)
            .agentScheduleNotificationBody('UnboundChat'),
      );
      phase = 'graph_timezone';
      final zone = await platform.timeZone();
      if (!ref.mounted) throw const LocalDataWorkAdmissionException();
      barrier.requireGeneration(identity, generation);
      final engine = DriftScheduleEngine(
        authority: ScheduleRunAuthority(
          identity: identity,
          barrier: barrier,
          generation: generation,
          beginTransfer: () => reader
              .read(aiTransferConsentServiceProvider)
              ?.beginOperation(expectedIdentity: identity),
          privacyPolicy: (owner) => captureRuntimePrivacyPolicy(reader, owner),
        ),
        registerOwner: (run, token, completion) {
          reader
              .read(agentOrchestratorServiceProvider)
              .runtimeV2Register(
                runId: run.id,
                syncId: run.syncId ?? run.id.toString(),
                token: token,
                completion: completion,
              );
        },
        database: database,
        jobs: jobs,
        sessions: sessions,
        runs: runs,
        messages: messages,
        files: files,
        fire: RuntimeScheduleFireDelegate(
          traceWriter: traceWriter,
          browserCleanup: ref.watch(agentBrowserSessionServiceProvider),
          models: models,
          modelForJob: (job) async {
            await reader
                .read(modelsNotifierProvider.notifier)
                .fetchModels(isAppStart: true);
            final chat = job.conversationId == null
                ? null
                : await reader
                      .read(conversationRepositoryProvider)
                      .getConversation(job.conversationId!);
            if (chat?.agentSettings != null) {
              final data = jsonDecode(chat!.agentSettings!);
              if (data is Map && data['privateChat'] == true) return null;
            }
            final key =
                job.pinnedModelKey ??
                (chat?.modelId != null && chat?.providerId != null
                    ? '${chat!.providerId}:${chat.modelId}'
                    : reader.read(lastUsedModelProvider));
            if (key == null) return null;
            for (final model in reader.read(modelsProvider)) {
              if (model.uniqueKey == key) return model;
            }
            return null;
          },
          sessions: sessions,
          registry: registry,
          promptInputs: inputs,
          assembler: const PromptAssembler(texts),
          contexts: contexts,
          gateway: gateway,
          loop: scheduled.loop,
          code: CodeRpcBridgeImpl(
            reader.read(agentCodeSandboxProvider) as AgentCodeRpcSandbox,
            scheduled.dispatcher,
          ),
          skills: skills,
          settings: () => reader.read(agentRuntimeSettingsProvider),
        ),
        notifier: LocalScheduleDeliveryNotifier(
          title: () =>
              reader.read(appLocalizationsProvider).agentProgressCompleted,
          body: (job) => job.name ?? 'UnboundChat',
        ),
        timeZone: () => zone,
        registerPlatform: platform.register,
        unregisterPlatform: platform.unregister,
        runMetadata: (job) async {
          final chat = job.conversationId == null
              ? null
              : await reader
                    .read(conversationRepositoryProvider)
                    .getConversation(job.conversationId!);
          if (chat == null) return const {};
          final settings = await reader
              .read(agentChatSettingsResolverProvider)
              .resolve(chat.agentSettings);
          return {
            agentPermissionsMetadataKey: settings.toPermissionState().toJson(),
            ...settings.toSafeMetadata(),
          };
        },
      );
      // A replaced graph must not keep ticking beside its successor.
      phase = 'graph_close_hook';
      final removeCloseHook = barrier.addCloseHook(engine.stop);
      ref.onDispose(
        () => unawaited(
          engine.stop().then<void>(
            (_) => removeCloseHook(),
            onError: (Object error, StackTrace stack) {
              // Retain the hook: a failed stop remains a partition drain debt.
              AppLogger.instance.event(
                scheduleTickErrorEvent(error),
                fields: {
                  'trigger': LogValue.token('provider'),
                  'phase': LogValue.token('dispose_cleanup'),
                  'reason': LogValue.token(scheduleFailureReason(error)),
                  'errorCode': LogValue.errorCode(scheduleErrorCode(error)),
                },
                error: scheduleUnderlyingError(error),
                stackTrace: stack,
              );
            },
          ),
        ),
      );
      return engine;
    } catch (error, stack) {
      Error.throwWithStackTrace(
        ScheduleOperationFailure(error, phase: phase),
        stack,
      );
    }
  },
  retry: (count, error) => ProviderContainer.defaultRetry(
    count,
    // Adding a diagnostic stage must not change Riverpod's retry policy.
    error is ScheduleOperationFailure ? error.cause : error,
  ),
);

/// Stable foreground and headless adapter that follows the current cron graph.
/// Actions resolve readiness; an early refused graph cannot poison this adapter.
final runtimeScheduleEngineProvider = FutureProvider<ScheduleEngine>((ref) {
  final engine = CurrentScheduleEngine(
    () async {
      while (true) {
        if (!ref.mounted) throw const LocalDataWorkAdmissionException();
        final graph = await ref.read(runtimeScheduleGraphProvider.future);
        if (!ref.mounted) throw const LocalDataWorkAdmissionException();
        final state = ref.read(runtimeScheduleGraphProvider);
        if (!state.isLoading && identical(state.asData?.value, graph)) {
          return graph;
        }
      }
    },
    admitOrigin: (turn) {
      if (turn.token.localDataIdentity != ref.read(localDataIdentityProvider)) {
        throw const LocalDataWorkAdmissionException();
      }
    },
  );
  ref.onDispose(engine.dispose);
  ref.listen(runtimeScheduleGraphProvider, (_, next) {
    if (next.hasValue && !next.isLoading) {
      // refresh logs failures and keeps later graph transitions usable.
      engine.requestRefresh();
    }
  });
  return engine;
});
