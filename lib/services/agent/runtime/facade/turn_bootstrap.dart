// SPDX-License-Identifier: MIT
import '../contracts/turn_analytics.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../../../core/database/database.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../features/agent/data/repositories/agent_memory_store_repository.dart';
import '../../../../features/agent/data/repositories/agent_run_repository.dart';
import '../../../../features/agent/data/repositories/agent_skill_store_repository.dart';
import '../../../../features/agent/domain/agent_chat_settings.dart';
import '../../../../features/agent/domain/agent_permission.dart';
import '../../../../features/agent/domain/agent_private_context.dart';
import '../../../../features/agent/domain/memory_store/memory_store.dart';
import '../../../../features/agent/domain/runtime/runtime_settings.dart';
import '../../../../features/agent/domain/runtime/turn_event.dart';
import '../../../../features/agent/domain/skills/skill_batch_planner.dart';
import '../../../../features/agent/domain/skills/skill_read_models.dart';
import '../../../../features/connectors/data/mcp_server_repository.dart';
import '../../../../features/models/data/repositories/model_repository.dart';
import '../../../../features/workspace/domain/workspace_file_store.dart';
import '../../../../features/workspace/domain/workspace_path.dart';
import '../../../api/openrouter/openrouter_client.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';
import '../../agent_permission_service.dart';
import '../../agent_run_lifecycle.dart';
import '../../trace/agent_trace.dart';
import '../contracts/model_call.dart';
import '../contracts/prompt_types.dart';
import '../contracts/run_context_registry.dart';
import '../contracts/session_store.dart';
import '../contracts/tool_surface.dart';
import '../contracts/turn_types.dart';
import '../identity/runtime_context_file_reader.dart';
import '../prompt/prompt_assembler.dart';
import '../prompt/prompt_inputs_resolver.dart';

/// The frozen inputs and run authority prepared for one user send.
class RuntimePreparedTurn {
  const RuntimePreparedTurn({
    required this.scope,
    required this.prompt,
    required this.cache,
  });
  final RuntimeTurnScope scope;
  final FrozenPrompt prompt;
  final PromptCacheDirectives cache;
}

/// Creates a run and freezes the prompt and permissions at a turn boundary.
class TurnBootstrap {
  TurnBootstrap({
    required this.sessions,
    required this.runs,
    required this.registry,
    required this.models,
    required this.files,
    required this.memory,
    required this.contexts,
    required this.promptInputs,
    required this.promptAssembler,
    this.skills,
    this.grantedSshTargets,
    this.mcpServers,
    this.linkedConnectorServices,
    this.traceWriter = const NoopAgentTraceWriter(),
  });

  /// Shared writer supplied by the runtime provider.
  final AgentTraceWriter traceWriter;
  final SkillRepository? skills;
  final SessionStore sessions;
  final AgentRunRepository runs;
  final ToolRegistry registry;
  final AgentModelResolver models;
  final WorkspaceFileStore files;
  final MemoryRepository memory;
  final RuntimeRunContextRegistry contexts;
  final PromptInputsResolver promptInputs;
  final PromptAssembler promptAssembler;
  final Future<List<SshTargetSummary>> Function(int conversationId)?
  grantedSshTargets;
  final Future<List<McpServer>> Function()? mcpServers;
  final Future<Set<String>> Function()? linkedConnectorServices;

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
    Future<T> read<T>(Future<T> future) async {
      requireCurrent?.call();
      final value = cancelled == null
          ? await future
          : await Future.any<T>([
              future,
              cancelled.then<T>(
                (_) => throw const AgentRunCancelledException(),
              ),
            ]);
      requireCurrent?.call();
      return value;
    }

    requireCurrent?.call();
    final privateChat = _privateChat(conversation.agentSettings);
    final profile = models.profileFor(model);
    final availableProfile = service is OpenRouterService && service.isFreeTier
        ? ModelCapabilityProfile(
            supportsTools: false,
            supportsServerWebSearch: false,
            supportsVision: profile.supportsVision,
            replayKind: ProviderReplayKind.none,
            contextLength: profile.contextLength,
            cacheRoute: PromptCacheRoute.none,
          )
        : profile;
    final projectId = conversation.projectId;
    final connectorServices = await read(
      linkedConnectorServices?.call() ?? Future.value(const <String>{}),
    );
    final surface = await read(
      registry.build(
        ToolSurfaceRequest(
          kind: TurnKind.live,
          conversationId: conversation.id,
          projectId: projectId,
          model: model,
          modelProfile: availableProfile,
          privateChat: privateChat,
          memoryEnabled: settings.memoryEnabled,
          userProfileEnabled: settings.userProfileEnabled,
          grantedSshTargets: await read(
            grantedSshTargets?.call(conversation.id) ??
                Future.value(const <SshTargetSummary>[]),
          ),
          activeSshTargetId: AgentChatSettingsOverride.decode(
            conversation.agentSettings,
          ).sshActiveTargetId,
          mcpServers: await read(
            mcpServers?.call() ?? Future.value(const <McpServer>[]),
          ),
          connectorAccountsLinked: connectorServices.isNotEmpty,
          linkedConnectorServices: connectorServices,
          platform: defaultTargetPlatform,
        ),
      ),
    );
    final skillSnapshot = skills == null
        ? null
        : await read(skills!.snapshotForScope(projectId: projectId));
    // Prompt resolution owns actual workspace extraction and its native close.
    // Cancellation denies publication after that join; it cannot orphan it.
    requireCurrent?.call();
    final inputs = await promptInputs.resolve(
      session: session,
      projectId: projectId,
      model: model,
      surface: surface,
      privateChat: privateChat,
      settings: settings,
      skillSource: skillSnapshot,
    );
    requireCurrent?.call();
    final fingerprint = promptInputs.structuralFingerprint(
      inputs,
      surface,
      privateChat: privateChat,
      settings: settings,
    );
    final now = DateTime.now();
    final refreeze = promptAssembler.shouldRefreeze(
      frozen: session.frozenPrompt,
      inputsFingerprint: fingerprint,
      modelKey: model.uniqueKey,
      lastModelCallAt: session.lastModelCallAt,
      now: now,
      compacted: false,
    );
    final frozen = refreeze
        ? promptAssembler.freeze(
            tiers: promptAssembler.build(inputs),
            surface: surface,
            inputsFingerprint: fingerprint,
            modelKey: model.uniqueKey,
            now: now,
          )
        : session.frozenPrompt!;
    requireCurrent?.call();
    if (refreeze) await sessions.freezePrompt(session.id, frozen);
    requireCurrent?.call();
    final activeSurface = refreeze ? surface : registry.restore(frozen.surface);
    final history = await read(sessions.activeMessages(session.id));
    final privateSources = <AgentPrivateContextSource>{
      if (history.isNotEmpty) AgentPrivateContextSource.history,
      if (!privateChat &&
          inputs.memory != null &&
          (inputs.memory!.memoryBlock?.isNotEmpty == true ||
              inputs.memory!.userBlock?.isNotEmpty == true))
        AgentPrivateContextSource.memory,
      if (projectId != null && inputs.projectAgentsMd != null)
        AgentPrivateContextSource.projectVault,
    };
    final metadata = <String, dynamic>{
      'agentRuntimeVersion': 2,
      'sessionUuid': session.sessionUuid,
      'modelProvider': model.provider.name,
      'modelId': model.id,
      'modelSupportsTools': availableProfile.supportsTools,
      'modelSupportsVision': model.supportsVision,
      'modelSupportsZdr': model.supportsZdr,
      'zdrEnabled': zdrEnabled,
      'privateChat': privateChat,
      agentPermissionsMetadataKey: chatSettings.toPermissionState().toJson(),
      ...chatSettings.toSafeMetadata(),
      agentObservedUrlDigestsMetadataKey: [
        ...?session.state[agentObservedUrlDigestsMetadataKey] as List?,
        ...agentObservedUrlDigestsInText(userText),
      ],
      if (privateSources.isNotEmpty)
        agentPrivateContextMetadataKey: AgentPrivateContextState.empty
            .merge(privateSources, sinceStepIndex: 0)
            .toJson(),
      'attachedProjectId': ?projectId,
      'resumedFromRunSyncId': ?resumedFromRunSyncId,
      'v2ToolCallCount': 0,
      'analyticsComposerAsked': analyticsAsked,
    };
    final refreshed = (await read(sessions.getSession(session.id)))!;
    requireCurrent?.call();
    final run = await runs.createRun(
      query: 'Agent request (${utf8.encode(userText).length} bytes)',
      title: conversation.title.length > 255
          ? conversation.title.substring(0, 255)
          : conversation.title,
      conversationId: conversation.id,
      assistantMessageId: assistantMessageId,
      runType: 'agent_v2',
      metadata: metadata,
    );
    final token = tokenFor(run);
    requireCurrent?.call();
    final ledger = SkillReadLedger();
    final scope = RuntimeTurnScope(
      analytics: TurnAnalytics(composerAsked: analyticsAsked),
      run: run,
      trace: traceWriter.open(
        runId: run.syncId ?? run.id.toString(),
        sessionId: refreshed.sessionUuid,
        conversationId: conversation.id.toString(),
      ),
      skillRepository: skillSnapshot,
      session: refreshed,
      kind: TurnKind.live,
      model: model,
      workspace: WorkspaceScopeBinding(
        conversationId: conversation.id,
        projectId: projectId,
      ),
      token: token,
      surface: activeSurface,
      skillLedger: ledger,
      skillViews: SkillReadSession(ledger),
      memoryApplier: MemoryBatchApplier(),
      trustedUrlFetchHosts: const {},
      attended: true,
      skillActor: SkillActor.foregroundAgent,
      userRequestedSkillEdit: false,
      privateChat: privateChat,
      projectId: projectId,
      settings: settings,
    );
    contexts.bind(run.id, scope);
    return RuntimePreparedTurn(
      scope: scope,
      prompt: frozen,
      cache: promptAssembler.cacheDirectives(
        prompt: frozen,
        model: model,
        sessionUuid: session.sessionUuid,
        kind: TurnKind.live,
      ),
    );
  }

  bool _privateChat(String? raw) {
    if (raw == null) return false;
    try {
      final json = jsonDecode(raw);
      return json is! Map || json['privateChat'] == true;
    } on FormatException catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentOrchestratorRunDegraded,
        fields: {'phase': LogValue.token('private_chat_settings')},
        error: error,
        stackTrace: stackTrace,
      );
      return true;
    }
  }
}

/// Reads the user-edited SOUL file from the synced workspace mount.
class WorkspaceIdentityService implements IdentityService {
  const WorkspaceIdentityService(this.files);
  final WorkspaceFileStore files;
  @override
  Future<String?> soulDocument() async {
    final path = WorkspacePath.parse('/home/SOUL.md');
    try {
      return await readRuntimeContextFile(
        files,
        const WorkspaceScopeBinding(),
        path,
      );
    } on WorkspaceException catch (error) {
      if (error.errorCode == AppErrorCode.workspaceNotFound) return null;
      rethrow;
    }
  }
}

/// Supplies prompt environment facts without reading user content.
class DeviceRuntimeEnvironmentProbe implements RuntimeEnvironmentProbe {
  const DeviceRuntimeEnvironmentProbe();
  @override
  Future<RuntimeEnvironmentFacts> facts({
    required int? conversationId,
    required int? projectId,
    required ToolSurface surface,
  }) async => RuntimeEnvironmentFacts(
    platform: Platform.operatingSystem,
    osVersion: Platform.operatingSystemVersion,
    appVersion: 'UnboundChat',
    locale: Platform.localeName,
    timeZoneName: DateTime.now().timeZoneName,
    sshTargetLabels: const [],
    permissionModeName: 'ask_every_time',
    mounts: ['/home', '/chat', if (projectId != null) '/project'],
  );
}

/// Resolves the chat's selected personality for prompt freezing.
///
/// A deleted chat, or a prompt that is
/// deleted, hidden (a retired workflow persona) or blank, yields no
/// personality, so the turn falls back to SOUL alone.
class ConversationPersonalityResolver implements PersonalityResolver {
  const ConversationPersonalityResolver(this.conversation, this.prompt);
  final Future<Conversation?> Function(int) conversation;
  final Future<SystemPrompt?> Function(int) prompt;
  @override
  Future<({String name, String content})?> forConversation(int id) async {
    final chat = await conversation(id);
    final selected = chat?.systemPromptId;
    if (chat == null || chat.isDeleted || selected == null) return null;
    final row = await prompt(selected);
    if (row == null ||
        row.isDeleted ||
        row.hiddenAt != null ||
        row.content.trim().isEmpty) {
      return null;
    }
    return (name: row.name, content: row.content);
  }
}

/// Skill storage is supplied by the skills lane when it is installed.
class EmptyRuntimeSkillIndex implements SkillIndexSource {
  const EmptyRuntimeSkillIndex();
  @override
  Future<Map<String, List<SkillIndexEntry>>> index({
    required Set<String> availableTools,
    int? projectId,
  }) async => const {};
}
