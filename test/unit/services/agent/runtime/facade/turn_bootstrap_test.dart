// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_skill_store_repository.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_model.dart';
import 'package:unboundchat/services/agent/runtime/skills/skill_tools.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_store_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/agent_private_context.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/facade/turn_bootstrap.dart';
import 'package:unboundchat/services/agent/runtime/prompt/hermes_prompt_texts_adapter.dart';
import 'package:unboundchat/services/agent/runtime/prompt/prompt_assembler.dart';
import 'package:unboundchat/services/agent/runtime/prompt/prompt_inputs_resolver.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';

import '../../../../../helpers/test_database.dart';

class _Service extends Fake implements AgentModelService {}

class _Files extends Fake implements WorkspaceFileStore {}

class _Memory extends Fake implements MemoryRepository {}

class _Contexts extends Fake implements RuntimeRunContextRegistry {
  @override
  void bind(int runId, RuntimeTurnScope turn) {}
}

class _Models extends Fake implements AgentModelResolver {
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
}

class _Registry extends Fake implements ToolRegistry {
  @override
  Future<ToolSurface> build(ToolSurfaceRequest request) async =>
      ToolSurface(tools: const [], serverTools: const [], aliases: const {});
}

class _Inputs extends Fake implements PromptInputsResolver {
  @override
  Future<PromptBuildInputs> resolve({
    required AgentSessionRecord session,
    required int? projectId,
    required UnifiedModel model,
    required ToolSurface surface,
    required bool privateChat,
    required AgentRuntimeSettings settings,
    SkillIndexSource? skillSource,
  }) async => PromptBuildInputs(
    model: model,
    toolNames: const {},
    identity: 'Identity',
    skillsIndex: const {},
    env: const RuntimeEnvironmentFacts(
      platform: 'test',
      osVersion: 'test',
      appVersion: 'test',
      locale: 'en',
      timeZoneName: 'UTC',
      sshTargetLabels: [],
      permissionModeName: 'ask_every_time',
      mounts: ['/home'],
    ),
    now: DateTime.utc(2026),
  );
  @override
  String structuralFingerprint(
    PromptBuildInputs inputs,
    ToolSurface surface, {
    required bool privateChat,
    required AgentRuntimeSettings settings,
  }) => 'fixture';
}

class _UnusedMemory extends Fake implements MemorySnapshotSource {
  @override
  Future<FrozenMemorySnapshot?> snapshot({
    required bool memoryEnabled,
    required bool userProfileEnabled,
  }) async => null;
}

class _Identity extends Fake implements IdentityService {
  @override
  Future<String?> soulDocument() async => 'Identity';
}

class _Personalities extends Fake implements PersonalityResolver {
  @override
  Future<({String name, String content})?> forConversation(int id) async =>
      null;
}

class _Environment extends Fake implements RuntimeEnvironmentProbe {
  @override
  Future<RuntimeEnvironmentFacts> facts({
    required int? conversationId,
    required int? projectId,
    required ToolSurface surface,
  }) async => const RuntimeEnvironmentFacts(
    platform: 'test',
    osVersion: 'test',
    appVersion: 'test',
    locale: 'en',
    timeZoneName: 'UTC',
    sshTargetLabels: [],
    permissionModeName: 'ask_every_time',
    mounts: ['/home'],
  );
}

class _SkillRegistry extends Fake implements ToolRegistry {
  final surface = ToolSurface(
    tools: [
      const RuntimeToolSpec(
        name: 'skill_view',
        functionSchema: {'name': 'skill_view', 'parameters': {}},
        binding: KernelDirectBinding('v2_skill_view'),
        parallelClass: ToolParallelClass.parallelSafe,
        effectClass: ToolEffectClass.readOnly,
        kernelNames: {'v2_skill_view'},
        familyId: 'skills',
      ),
    ],
    serverTools: const [],
    aliases: const {},
  );
  @override
  Future<ToolSurface> build(ToolSurfaceRequest request) async => surface;
  @override
  ToolSurface restore(
    FrozenToolSurfaceManifest manifest, {
    Set<String>? dispatchWhitelist,
  }) => surface;
}

void main() {
  test(
    'skill listing refreshes once after removal, but counters reuse prompt',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final repository = DriftSkillRepository(db);
      await repository.importPackage(
        SkillPackage.fromSkillMd(
          '---\nname: example\ndescription: Test\n---\nBody',
        ),
        provenance: SkillProvenance.agent,
      );
      final conversation = await db
          .into(db.conversations)
          .insertReturning(ConversationsCompanion.insert(title: 'Skills'));
      final sessions = DriftSessionStore(db);
      final session = await sessions.openChatSession(conversation.id);
      final assistantId = await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: conversation.id,
              content: '',
              role: MessageRole.assistant,
              status: MessageStatus.streaming,
            ),
          );
      final contexts = InMemoryRuntimeRunContextRegistry();
      final bootstrap = TurnBootstrap(
        sessions: sessions,
        runs: AgentRunRepository(db),
        registry: _SkillRegistry(),
        models: _Models(),
        files: _Files(),
        memory: _Memory(),
        contexts: contexts,
        skills: repository,
        promptInputs: PromptInputsResolver(
          chatSettings: () async => AgentChatSettings.defaults(),
          identity: _Identity(),
          personalities: _Personalities(),
          files: _Files(),
          skills: repository,
          memory: _UnusedMemory(),
          environment: _Environment(),
          texts: const HermesPromptTextsAdapter(),
        ),
        promptAssembler: const PromptAssembler(HermesPromptTextsAdapter()),
      );
      const model = UnifiedModel(
        id: 'anthropic/test',
        name: 'Test',
        provider: ApiProviderType.openRouter,
        supportsTools: true,
      );
      Future<RuntimePreparedTurn> prepare() async {
        await sessions.patchSession(
          session.id,
          AgentSessionStatePatch(lastModelCallAt: DateTime.now()),
        );
        return bootstrap.prepare(
          session: (await sessions.getSession(session.id))!,
          conversation: conversation,
          model: model,
          service: _Service(),
          chatSettings: AgentChatSettings(),
          settings: const AgentRuntimeSettings(
            memoryEnabled: false,
            userProfileEnabled: false,
          ),
          assistantMessageId: assistantId,
          userText: 'Continue',
          tokenFor: (run) =>
              AgentRunCancellationToken(runId: run.id, syncId: run.syncId!),
        );
      }

      final first = await prepare();
      expect(first.prompt.systemPrompt, contains('    - example: Test'));
      expect(first.scope.skillRepository!.getPackage('example'), isNotNull);
      await repository.recordView('example');
      await repository.recordUse('example');
      expect(repository.getPackage('example')!.viewCount, 1);
      expect(repository.getPackage('example')!.lastUsedAt, isNotNull);
      final countersOnly = await prepare();
      expect(countersOnly.prompt.toJson(), first.prompt.toJson());
      expect(
        countersOnly.cache.systemStableChars,
        first.cache.systemStableChars,
      );
      expect(
        countersOnly.cache.explicitBreakpoints,
        first.cache.explicitBreakpoints,
      );

      // Same external tombstone between turns as the skill-tools reproduction.
      await db.customStatement(
        "UPDATE agent_skills SET is_deleted = 1 WHERE name = 'example'",
      );
      final refreshed = await prepare();
      expect(refreshed.scope.skillRepository!.getPackage('example'), isNull);
      expect(
        refreshed.prompt.systemPrompt,
        isNot(contains('    - example: Test')),
      );
      expect(
        refreshed.prompt.inputsFingerprint,
        isNot(first.prompt.inputsFingerprint),
      );
      final result =
          await RuntimeSkillCapability(
            'v2_skill_view',
            repository,
            contexts,
          ).execute(
            AgentCapabilityCall(
              run: refreshed.scope.run,
              name: 'v2_skill_view',
              arguments: {'name': 'example'},
              executionScope: null,
            ),
          );
      expect(result.data['error_type'], 'not_found');
      final next = await prepare();
      expect(next.prompt.toJson(), refreshed.prompt.toJson());
    },
  );

  test(
    'bootstrap seeds permissions, safe settings, history and URL carry-over',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversation = await db
          .into(db.conversations)
          .insertReturning(ConversationsCompanion.insert(title: 'Bootstrap'));
      final sessions = DriftSessionStore(db);
      var session = await sessions.openChatSession(conversation.id);
      await sessions.append(session.id, [
        const SessionMessageDraft(
          role: SessionRole.user,
          kind: SessionMessageKind.normal,
          content: [SessionTextPart('Earlier question')],
        ),
      ]);
      const priorUrl = 'https://earlier.example/source';
      await sessions.patchSession(
        session.id,
        AgentSessionStatePatch(
          stateUpdates: {
            agentObservedUrlDigestsMetadataKey: [
              agentObservedUrlDigest(priorUrl),
            ],
            agentPermissionsMetadataKey: {
              'scopedGrants': ['url_fetch:previous-task-grant'],
            },
          },
        ),
      );
      session = (await sessions.getSession(session.id))!;
      final runs = AgentRunRepository(db);
      final assistantId = await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: conversation.id,
              content: '',
              role: MessageRole.assistant,
              status: MessageStatus.streaming,
            ),
          );
      final bootstrap = TurnBootstrap(
        sessions: sessions,
        runs: runs,
        registry: _Registry(),
        models: _Models(),
        files: _Files(),
        memory: _Memory(),
        contexts: _Contexts(),
        promptInputs: _Inputs(),
        promptAssembler: const PromptAssembler(HermesPromptTextsAdapter()),
      );
      const model = UnifiedModel(
        id: 'test',
        name: 'Test',
        provider: ApiProviderType.openRouter,
        supportsTools: true,
      );
      final prepared = await bootstrap.prepare(
        session: session,
        conversation: conversation,
        model: model,
        service: _Service(),
        chatSettings: AgentChatSettings(),
        settings: const AgentRuntimeSettings(),
        assistantMessageId: assistantId,
        userText: 'Inspect https://example.com',
        tokenFor: (run) => AgentRunCancellationToken(
          runId: run.id,
          syncId: run.syncId!,
          initialMaxToolIterations: 10,
        ),
      );
      final metadata = runs.decodeMetadata(prepared.scope.run.metadata);
      expect(metadata['agentRuntimeVersion'], 2);
      expect(metadata['sessionUuid'], session.sessionUuid);
      expect(metadata[agentPermissionsMetadataKey], isA<Map>());
      expect(metadata[agentChatSettingsMetadataKey], isA<Map>());
      expect(
        AgentPrivateContextState.fromRunMetadata(metadata).sources,
        contains(AgentPrivateContextSource.history),
      );
      expect(
        metadata[agentObservedUrlDigestsMetadataKey],
        contains(agentObservedUrlDigest(priorUrl)),
      );
      expect(
        AgentPermissionState.fromRunMetadata(metadata).scopedGrants,
        isEmpty,
      );
      const fetch = AgentCapabilityDefinition(
        name: 'v2_web_extract_url',
        description: 'Page read',
        parameters: {},
        requiredPermissionCategory: AgentPermissionCategory.urlFetch,
        purity: AgentCapabilityPurity.pureRead,
        costClass: AgentCapabilityCostClass.cheap,
      );
      final permissions = AgentPermissionService(runs);
      expect(
        permissions
            .check(
              run: prepared.scope.run,
              capability: fetch,
              arguments: {'url': priorUrl},
              observedUrlDigests:
                  (metadata[agentObservedUrlDigestsMetadataKey] as List)
                      .cast<String>()
                      .toSet(),
            )
            .decision,
        AgentPermissionDecision.allow,
      );
      final unseen = permissions.check(
        run: prepared.scope.run,
        capability: fetch,
        arguments: {'url': 'https://new.example/a'},
      );
      await permissions.requestConfirmation(
        run: prepared.scope.run,
        capability: fetch,
        category: unseen.category,
        scope: unseen.scope,
      );
      final granted = await permissions.allowOnceForRun(
        runId: prepared.scope.run.id,
        category: unseen.category,
        scope: unseen.scope,
      );
      expect(granted.applied, true);
      final restart = await bootstrap.prepare(
        session: (await sessions.getSession(session.id))!,
        conversation: conversation,
        model: model,
        service: _Service(),
        chatSettings: AgentChatSettings(),
        settings: const AgentRuntimeSettings(),
        assistantMessageId: assistantId,
        userText: 'Continue',
        resumedFromRunSyncId: prepared.scope.run.syncId,
        tokenFor: (run) =>
            AgentRunCancellationToken(runId: run.id, syncId: run.syncId!),
      );
      expect(
        AgentPermissionState.fromRunMetadata(
          runs.decodeMetadata(restart.scope.run.metadata),
        ).scopedGrants,
        isEmpty,
      );
      expect(
        permissions
            .check(
              run: restart.scope.run,
              capability: fetch,
              arguments: {'url': 'https://new.example/b'},
            )
            .needsConfirmation,
        true,
      );

      final otherChat = await db
          .into(db.conversations)
          .insertReturning(
            ConversationsCompanion.insert(title: 'Separate chat'),
          );
      final otherSession = await sessions.openChatSession(otherChat.id);
      final otherAssistant = await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: otherChat.id,
              content: '',
              role: MessageRole.assistant,
              status: MessageStatus.streaming,
            ),
          );
      final other = await bootstrap.prepare(
        session: otherSession,
        conversation: otherChat,
        model: model,
        service: _Service(),
        chatSettings: AgentChatSettings(),
        settings: const AgentRuntimeSettings(),
        assistantMessageId: otherAssistant,
        userText: 'Continue research',
        tokenFor: (run) =>
            AgentRunCancellationToken(runId: run.id, syncId: run.syncId!),
      );
      final otherMetadata = runs.decodeMetadata(other.scope.run.metadata);
      final otherDigests =
          (otherMetadata[agentObservedUrlDigestsMetadataKey] as List)
              .cast<String>()
              .toSet();
      expect(otherDigests, isNot(contains(agentObservedUrlDigest(priorUrl))));
      expect(
        permissions
            .check(
              run: other.scope.run,
              capability: fetch,
              arguments: {'url': priorUrl},
              observedUrlDigests: otherDigests,
            )
            .decision,
        AgentPermissionDecision.needsConfirmation,
      );
      expect(jsonEncode(metadata), isNot(contains('Earlier question')));
      expect((await sessions.getSession(session.id))!.frozenPrompt, isNotNull);
    },
  );
}
