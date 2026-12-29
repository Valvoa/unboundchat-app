// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import '../../../../../helpers/runtime_privacy_fixture.dart';
import 'dart:convert';
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_pause_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_skill_store_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_failure_taxonomy.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_read_models.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_model.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/chat/domain/agent_message_metadata.dart';
import 'package:unboundchat/features/chat/domain/runtime_v2_message_metadata.dart';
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
import 'package:unboundchat/services/agent/runtime/loop/native_discovery_progress.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/api/model_server_tools.dart';

import '../../../../../helpers/test_database.dart';

class _Service extends Fake implements AgentModelService {}

class _Files extends Fake implements WorkspaceFileStore {}

class _Loop extends Fake implements TurnLoop {
  _Loop({this.firstRelease, this.outcome});
  final Completer<void>? firstRelease;
  final TurnOutcome? outcome;
  var starts = 0;
  TurnRequest? lastRequest;
  final requests = <TurnRequest>[];
  @override
  TurnHandle start(TurnRequest request) {
    starts++;
    lastRequest = request;
    requests.add(request);
    final release = starts == 1 ? firstRelease : null;
    return _Handle(
      request.scope.run,
      release == null
          ? Future.value(outcome ?? _completed())
          : release.future.then(
              (_) => _completed(pendingSteers: request.steering.drain()),
            ),
    );
  }
}

TurnOutcome _completed({List<PendingSteer> pendingSteers = const []}) =>
    TurnOutcome(
      reason: TurnStopReason.completed,
      finalText: 'Continued answer',
      iterationsUsed: 1,
      toolCallCount: 0,
      reviewMemory: false,
      reviewSkills: false,
      pendingSteers: pendingSteers,
      citations: const [
        ModelCitation(url: 'https://example.com/source', title: 'Source'),
      ],
    );

class _Gateway extends Fake implements RuntimeCapabilityGateway {
  @override
  Future<void> recordSearchSourceUrls(
    RuntimeTurnScope turn,
    Iterable<String> urls,
  ) async {}

  @override
  void setParkedPauseResumer(
    RuntimeV2PauseResumer resumer, {
    required PrivacyPolicySource privacyPolicy,
  }) {}

  @override
  Future<void> registerTurn(
    RuntimeTurnScope turn,
    Future<void> completion,
  ) async {}
}

class _Contexts extends Fake implements RuntimeRunContextRegistry {
  @override
  void bind(int runId, RuntimeTurnScope scope) {}

  @override
  void unbind(int runId) {}
}

class _L10n extends Fake implements AppLocalizations {
  @override
  String get agentRuntimeTurnFailed => 'The turn failed.';

  @override
  String get agentRuntimeLearningUnavailable =>
      'Learning commands are not yet available.';
}

class _Models extends Fake implements AgentModelResolver {
  @override
  Future<AgentModelService?> serviceFor(UnifiedModel model) async => _Service();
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

class _Handle extends Fake implements TurnHandle {
  _Handle(this.run, this._outcome);
  final AgentRun run;
  final Future<TurnOutcome> _outcome;
  @override
  int get runId => run.id;
  @override
  String get runSyncId => run.syncId!;
  @override
  Stream<TurnEvent> get events => const Stream.empty();
  @override
  Future<TurnOutcome> get outcome => _outcome;
  @override
  void cancel() {}
}

class _SuccessBootstrap extends Fake implements TurnBootstrap {
  _SuccessBootstrap(this._runs);
  final AgentRunRepository _runs;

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
    final run = await _runs.createRun(
      query: 'resume',
      title: 'Resume',
      conversationId: conversation.id,
      assistantMessageId: assistantMessageId,
      runType: 'agent_v2',
      metadata: {
        'agentRuntimeVersion': 2,
        'resumedFromRunSyncId': resumedFromRunSyncId,
      },
    );
    final surface = ToolSurface(
      tools: const [],
      serverTools: const [],
      aliases: const {},
    );
    final prompt = FrozenPrompt(
      systemPrompt: 'system',
      stableChars: 6,
      toolSchemas: const [],
      surface: surface.toManifest(),
      inputsFingerprint: 'fixture',
      modelKey: model.uniqueKey,
      frozenAt: DateTime(2026),
    );
    final ledger = SkillReadLedger();
    return RuntimePreparedTurn(
      scope: RuntimeTurnScope(
        run: run,
        session: session,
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
      ),
      prompt: prompt,
      cache: const PromptCacheDirectives(),
    );
  }
}

class _FailBootstrap extends Fake implements TurnBootstrap {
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
  }) async => throw StateError('stop after parked-pause settlement');
}

/// A chat whose running v2 run is parked on approval of `call-1`.
class _ParkedChat {
  _ParkedChat._(this.db, this.sessions, this.runs, this.session, this.run);
  final AppDatabase db;
  final DriftSessionStore sessions;
  final AgentRunRepository runs;
  final AgentSessionRecord session;
  final AgentRun run;

  static Future<_ParkedChat> open() async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversationId = await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(title: 'Paused'));
    final sessions = DriftSessionStore(db);
    final session = await sessions.openChatSession(conversationId);
    final runs = AgentRunRepository(db);
    final run = await runs.createRun(
      query: 'old',
      title: 'Old',
      conversationId: conversationId,
      runType: 'agent_v2',
      metadata: const {'agentRuntimeVersion': 2},
    );
    await runs.updateRun(id: run.id, status: AgentRunStatus.running);
    await sessions.patchSession(
      session.id,
      AgentSessionStatePatch(activeTurnRunId: run.id),
    );
    await sessions.append(session.id, [
      SessionMessageDraft(
        role: SessionRole.assistant,
        kind: SessionMessageKind.normal,
        content: const [],
        turnRunId: run.id,
        toolCalls: const [
          SessionToolCall(
            id: 'call-1',
            name: 'write_file',
            argumentsJson: '{}',
          ),
        ],
      ),
    ]);
    const args = <String, dynamic>{};
    final digest = AgentPauseRepository.digestArguments(args);
    await runs.pauses.save(
      AgentPauseRecord(
        runId: run.id,
        accountNamespace: AgentPauseRepository.namespaceFor(
          db.localDataIdentity,
        ),
        capability: 'write_file',
        arguments: args,
        argumentsDigest: digest,
        payloadDigest: digest,
        permissionCategory: 'workspace_write',
        permissionScope: null,
        deadline: DateTime.now().add(const Duration(minutes: 5)),
        stepId: 1,
        toolCallId: 'call-1',
        continuation: const {
          'version': 2,
          'toolCallId': 'call-1',
          'toolName': 'write_file',
        },
      ),
    );
    return _ParkedChat._(db, sessions, runs, session, run);
  }

  Future<RuntimeSendResult> send() =>
      AgentRuntimeFacadeImpl(
        browserCleanup: AgentBrowserSessionService(
          engine: const UnavailableBrowserSessionEngine(),
        ),
        privacyPolicy: runtimePrivacyPolicyFixture,
        sessions: sessions,
        runs: runs,
        messages: MessageRepositoryImpl(db),
        conversations: ConversationRepositoryImpl(db),
        attachments: AttachmentRepository(db),
        files: _Files(),
        bootstrap: _FailBootstrap(),
        loop: _Loop(),
        gateway: _Gateway(),
        contexts: _Contexts(),
        models: _Models(),
        barrier: LocalDataWorkAdmissionBarrier(db.localDataIdentity),
        settings: () => const AgentRuntimeSettings(),
        chatSettings: (_) async => AgentChatSettings(),
        consentCurrent: (_) => true,
        budgetBlocked: () async => false,
        localizations: _L10n.new,
      ).send(
        RuntimeSendRequest(
          conversationId: session.conversationId!,
          isNewConversation: false,
          text: 'New request',
          identity: db.localDataIdentity,
          model: const UnifiedModel(
            id: 'test',
            name: 'Test',
            provider: ApiProviderType.openRouter,
            supportsTools: true,
          ),
        ),
      );

  Future<List<SessionMessage>> toolRows() async => [
    for (final row in await sessions.activeMessages(session.id))
      if (row.role == SessionRole.tool) row,
  ];

  Future<int?> marker() async =>
      (await sessions.getSession(session.id))!.activeTurnRunId;
}

void main() {
  test('version 2 pause accepts an execute_code child RPC id', () {
    const args = <String, dynamic>{'path': '/chat/a'};
    final digest = AgentPauseRepository.digestArguments(args);
    final pause = AgentPauseRecord(
      runId: 1,
      accountNamespace: 'guest',
      capability: 'v2_write_file',
      arguments: args,
      argumentsDigest: digest,
      payloadDigest: digest,
      permissionCategory: 'workspace_write',
      permissionScope: null,
      deadline: DateTime.now().add(const Duration(minutes: 1)),
      stepId: 1,
      toolCallId: 'code-1:rpc:1#0',
      continuation: const {
        'version': 2,
        'pendingTools': [
          {
            'id': 'code-1:rpc:1#0',
            'type': 'function',
            'function': {
              'name': 'v2_write_file',
              'arguments': '{"path":"/chat/a"}',
            },
          },
        ],
      },
    );
    expect(pause.isStructurallyValid, isTrue);
  });

  test('startup loads bundled skills before turn reconciliation', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    var loaded = false;
    final facade = AgentRuntimeFacadeImpl(
      browserCleanup: AgentBrowserSessionService(
        engine: const UnavailableBrowserSessionEngine(),
      ),
      privacyPolicy: runtimePrivacyPolicyFixture,
      sessions: DriftSessionStore(db),
      runs: AgentRunRepository(db),
      messages: MessageRepositoryImpl(db),
      conversations: ConversationRepositoryImpl(db),
      attachments: AttachmentRepository(db),
      files: _Files(),
      bootstrap: _FailBootstrap(),
      loop: _Loop(),
      gateway: _Gateway(),
      contexts: _Contexts(),
      models: _Models(),
      barrier: LocalDataWorkAdmissionBarrier(db.localDataIdentity),
      settings: () => const AgentRuntimeSettings(),
      chatSettings: (_) async => AgentChatSettings(),
      consentCurrent: (_) => true,
      budgetBlocked: () async => false,
      localizations: _L10n.new,
      loadBundledSkills: () async {
        loaded = true;
      },
    );
    await facade.reconcileAtStartup();
    expect(loaded, isTrue);
  });
  test('skill slash command preloads its current SKILL.md', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversationId = await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(title: 'Skills'));
    final repository = DriftSkillRepository(db);
    await repository.importPackage(
      SkillPackage.fromSkillMd(
        '---\nname: demo\ndescription: Demo skill\n---\nFollow demo steps.',
      ),
      provenance: SkillProvenance.user,
    );
    final runs = AgentRunRepository(db);
    final loop = _Loop();
    final facade = AgentRuntimeFacadeImpl(
      browserCleanup: AgentBrowserSessionService(
        engine: const UnavailableBrowserSessionEngine(),
      ),
      privacyPolicy: runtimePrivacyPolicyFixture,
      sessions: DriftSessionStore(db),
      runs: runs,
      messages: MessageRepositoryImpl(db),
      conversations: ConversationRepositoryImpl(db),
      attachments: AttachmentRepository(db),
      files: _Files(),
      bootstrap: _SuccessBootstrap(runs),
      loop: loop,
      gateway: _Gateway(),
      contexts: _Contexts(),
      models: _Models(),
      barrier: LocalDataWorkAdmissionBarrier(db.localDataIdentity),
      settings: () => const AgentRuntimeSettings(),
      chatSettings: (_) async => AgentChatSettings(),
      consentCurrent: (_) => true,
      budgetBlocked: () async => false,
      localizations: _L10n.new,
      skills: repository,
    );
    final result = await facade.send(
      RuntimeSendRequest(
        conversationId: conversationId,
        isNewConversation: false,
        text: '/demo topic',
        command: const RuntimeSkillCommand('demo', 'topic'),
        identity: db.localDataIdentity,
        model: const UnifiedModel(
          id: 'test',
          name: 'Test',
          provider: ApiProviderType.openRouter,
          supportsTools: true,
        ),
      ),
    );
    expect(result.status, RuntimeSendStatus.started);
    expect(
      loop.lastRequest!.ephemeralPrefix.single.text,
      contains('Follow demo steps.'),
    );
    expect(
      loop.lastRequest!.ephemeralPrefix.single.text,
      contains('Skill arguments: topic'),
    );
    await facade
        .watchTurn(conversationId)
        .firstWhere(
          (state) =>
              !state.active && state.lastStopReason == TurnStopReason.completed,
        );
  });

  test(
    'learning slash command sends the Hermes prompt with edit authority',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversationId = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Learning'));
      final messages = MessageRepositoryImpl(db);
      final runs = AgentRunRepository(db);
      final loop = _Loop();
      final facade = AgentRuntimeFacadeImpl(
        browserCleanup: AgentBrowserSessionService(
          engine: const UnavailableBrowserSessionEngine(),
        ),
        privacyPolicy: runtimePrivacyPolicyFixture,
        sessions: DriftSessionStore(db),
        runs: runs,
        messages: messages,
        conversations: ConversationRepositoryImpl(db),
        attachments: AttachmentRepository(db),
        files: _Files(),
        bootstrap: _SuccessBootstrap(runs),
        loop: loop,
        gateway: _Gateway(),
        contexts: _Contexts(),
        models: _Models(),
        barrier: LocalDataWorkAdmissionBarrier(db.localDataIdentity),
        settings: () => const AgentRuntimeSettings(),
        chatSettings: (_) async => AgentChatSettings(),
        consentCurrent: (_) => true,
        budgetBlocked: () async => false,
        localizations: _L10n.new,
      );
      final result = await facade.send(
        RuntimeSendRequest(
          conversationId: conversationId,
          isNewConversation: false,
          text: '/learn topic',
          command: const RuntimeLearnCommand('topic'),
          identity: db.localDataIdentity,
          model: const UnifiedModel(
            id: 'test',
            name: 'Test',
            provider: ApiProviderType.openRouter,
            supportsTools: true,
          ),
        ),
      );
      expect(result.status, RuntimeSendStatus.started);
      expect(loop.lastRequest!.scope.userRequestedSkillEdit, isTrue);
      expect(
        (loop.lastRequest!.newInput.first.content.single as SessionTextPart)
            .text,
        contains('topic'),
      );
      await facade
          .watchTurn(conversationId)
          .firstWhere((state) => !state.active);
    },
  );
  test('a new user send settles a parked v2 call before its new run', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversationId = await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(title: 'Paused'));
    final sessions = DriftSessionStore(db);
    final session = await sessions.openChatSession(conversationId);
    final runs = AgentRunRepository(db);
    final run = await runs.createRun(
      query: 'old',
      title: 'Old',
      conversationId: conversationId,
      runType: 'agent_v2',
      metadata: const {'agentRuntimeVersion': 2},
    );
    await runs.updateRun(id: run.id, status: AgentRunStatus.running);
    await sessions.patchSession(
      session.id,
      AgentSessionStatePatch(activeTurnRunId: run.id),
    );
    await sessions.append(session.id, [
      SessionMessageDraft(
        role: SessionRole.assistant,
        kind: SessionMessageKind.normal,
        content: const [],
        turnRunId: run.id,
        toolCalls: const [
          SessionToolCall(
            id: 'call-1',
            name: 'write_file',
            argumentsJson: '{}',
          ),
        ],
      ),
    ]);
    const args = <String, dynamic>{};
    final digest = AgentPauseRepository.digestArguments(args);
    await runs.pauses.save(
      AgentPauseRecord(
        runId: run.id,
        accountNamespace: AgentPauseRepository.namespaceFor(
          db.localDataIdentity,
        ),
        capability: 'write_file',
        arguments: args,
        argumentsDigest: digest,
        payloadDigest: digest,
        permissionCategory: 'workspace_write',
        permissionScope: null,
        deadline: DateTime.now().add(const Duration(minutes: 5)),
        stepId: 1,
        toolCallId: 'call-1',
        continuation: const {
          'version': 2,
          'toolCallId': 'call-1',
          'toolName': 'write_file',
        },
      ),
    );
    final facade = AgentRuntimeFacadeImpl(
      browserCleanup: AgentBrowserSessionService(
        engine: const UnavailableBrowserSessionEngine(),
      ),
      privacyPolicy: runtimePrivacyPolicyFixture,
      sessions: sessions,
      runs: runs,
      messages: MessageRepositoryImpl(db),
      conversations: ConversationRepositoryImpl(db),
      attachments: AttachmentRepository(db),
      files: _Files(),
      bootstrap: _FailBootstrap(),
      loop: _Loop(),
      gateway: _Gateway(),
      contexts: _Contexts(),
      models: _Models(),
      barrier: LocalDataWorkAdmissionBarrier(db.localDataIdentity),
      settings: () => const AgentRuntimeSettings(),
      chatSettings: (_) async => AgentChatSettings(),
      consentCurrent: (_) => true,
      budgetBlocked: () async => false,
      localizations: _L10n.new,
    );
    final result = await facade.send(
      RuntimeSendRequest(
        conversationId: conversationId,
        isNewConversation: false,
        text: 'New request',
        identity: db.localDataIdentity,
        model: const UnifiedModel(
          id: 'test',
          name: 'Test',
          provider: ApiProviderType.openRouter,
          supportsTools: true,
        ),
      ),
    );
    expect(result.status, RuntimeSendStatus.persistenceFailed);
    expect(await runs.pauses.get(run.id), isNull);
    expect((await runs.getRun(run.id)).status, AgentRunStatus.cancelled);
    final rows = await sessions.activeMessages(session.id);
    expect(
      rows.where((row) => row.kind == SessionMessageKind.syntheticToolResult),
      hasLength(1),
    );
    expect((await sessions.getSession(session.id))!.activeTurnRunId, isNull);
  });

  test(
    'a new user send releases a parked v2 run settled without its pause',
    () async {
      final chat = await _ParkedChat.open();
      await chat.runs.markRunTerminalIfActive(
        id: chat.run.id,
        status: AgentRunStatus.cancelled,
        metadataPatch: const {AgentRunLifecycle.statusReason: 'user_denied'},
      );
      expect(await chat.runs.pauses.get(chat.run.id), isNull);

      await chat.send();

      expect(await chat.runs.pauses.get(chat.run.id), isNull);
      final run = await chat.runs.getRun(chat.run.id);
      expect(run.status, AgentRunStatus.cancelled);
      expect(
        chat.runs.decodeMetadata(run.metadata)[AgentRunLifecycle.statusReason],
        'user_denied',
      );
      final tools = await chat.toolRows();
      expect(tools, hasLength(1));
      expect(tools.single.kind, SessionMessageKind.syntheticToolResult);
      expect(tools.single.toolCallId, 'call-1');
      expect(tools.single.toolName, 'write_file');
      expect(tools.single.turnRunId, chat.run.id);
      expect(jsonDecode(tools.single.text), containsPair('skipped', true));
      expect(await chat.marker(), isNull);
    },
  );

  test(
    'releasing a settled run preserves batch progress owned by another run',
    () async {
      final chat = await _ParkedChat.open();
      const progressKey = NativeDiscoveryProgress.stateKey;
      final progress = {
        'turnRunId': chat.run.id + 1,
        'earlierOutcomeRowIds': [7],
      };
      await chat.sessions.patchSession(
        chat.session.id,
        AgentSessionStatePatch(stateUpdates: {progressKey: progress}),
      );
      await chat.runs.markRunTerminalIfActive(
        id: chat.run.id,
        status: AgentRunStatus.cancelled,
        metadataPatch: const {AgentRunLifecycle.statusReason: 'user_denied'},
      );
      expect(await chat.runs.pauses.get(chat.run.id), isNull);
      expect(await chat.marker(), chat.run.id);

      await chat.send();

      final session = (await chat.sessions.getSession(chat.session.id))!;
      expect(session.state[progressKey], progress);
      expect(session.activeTurnRunId, isNull);
      final settled = await chat.runs.getRun(chat.run.id);
      expect(settled.status, AgentRunStatus.cancelled);
      expect(
        chat.runs.decodeMetadata(
          settled.metadata,
        )[AgentRunLifecycle.statusReason],
        'user_denied',
      );
    },
  );

  test(
    'a settled parked v2 run whose call was answered adds no second result',
    () async {
      final chat = await _ParkedChat.open();
      await chat.sessions.append(chat.session.id, [
        SessionMessageDraft(
          role: SessionRole.tool,
          kind: SessionMessageKind.normal,
          content: const [SessionTextPart('{"ok":true}')],
          toolCallId: 'call-1',
          toolName: 'write_file',
          turnRunId: chat.run.id,
        ),
      ]);
      await chat.runs.markRunTerminalIfActive(
        id: chat.run.id,
        status: AgentRunStatus.cancelled,
      );

      await chat.send();

      final tools = await chat.toolRows();
      expect(tools, hasLength(1));
      expect(tools.single.kind, SessionMessageKind.normal);
      expect(await chat.marker(), isNull);
    },
  );

  test('a running v2 run without a pause keeps its turn marker', () async {
    final chat = await _ParkedChat.open();
    await chat.runs.pauses.delete(chat.run.id);

    await chat.send();

    expect(
      (await chat.runs.getRun(chat.run.id)).status,
      AgentRunStatus.running,
    );
    expect(await chat.toolRows(), isEmpty);
    expect(await chat.marker(), chat.run.id);
  });

  test(
    'interrupted chat resumes in a new run and completes its visible row',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversationId = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Resume'));
      final sessions = DriftSessionStore(db);
      final session = await sessions.openChatSession(conversationId);
      final runs = AgentRunRepository(db);
      final previous = await runs.createRun(
        query: 'old',
        title: 'Old',
        conversationId: conversationId,
        runType: 'agent_v2',
        metadata: const {
          'agentRuntimeVersion': 2,
          'modelId': 'test',
          'modelProvider': 'openRouter',
          'modelSupportsTools': true,
        },
      );
      await runs.updateRun(id: previous.id, status: AgentRunStatus.failed);
      await sessions.patchSession(
        session.id,
        AgentSessionStatePatch(
          stateUpdates: {'interruptedRunSyncId': previous.syncId},
        ),
      );
      final messages = MessageRepositoryImpl(db);
      final facade = AgentRuntimeFacadeImpl(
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
        bootstrap: _SuccessBootstrap(runs),
        loop: _Loop(),
        gateway: _Gateway(),
        contexts: _Contexts(),
        models: _Models(),
        barrier: LocalDataWorkAdmissionBarrier(db.localDataIdentity),
        settings: () => const AgentRuntimeSettings(),
        chatSettings: (_) async => AgentChatSettings(),
        consentCurrent: (_) => true,
        budgetBlocked: () async => false,
        localizations: _L10n.new,
      );
      final result = await facade.resumeInterrupted(
        conversationId,
        identity: db.localDataIdentity,
      );
      expect(result.status, RuntimeSendStatus.started);
      await facade
          .watchTurn(conversationId)
          .firstWhere(
            (state) =>
                !state.active &&
                state.lastStopReason == TurnStopReason.completed,
          );
      final resumed = await runs.getRunBySyncId(result.runSyncId!);
      expect(resumed!.id, isNot(previous.id));
      expect(
        runs.decodeMetadata(resumed.metadata)['resumedFromRunSyncId'],
        previous.syncId,
      );
      expect(resumed.status, AgentRunStatus.completed);
      final continued = (await messages.getMessage(
        result.assistantMessageId!,
      ))!;
      expect(continued.content, 'Continued answer');
      // The new row is a v2 row linked to its run, so it streams visibly and
      // carries the run card.
      expect(
        isRuntimeV2MessageRequestMetadata(continued.requestMetadata),
        isTrue,
      );
      expect(
        agentRunSyncIdFromRequestMetadata(continued.requestMetadata),
        result.runSyncId,
      );
      expect(
        (await sessions.getSession(
          session.id,
        ))!.state.containsKey('interruptedRunSyncId'),
        isFalse,
      );
    },
  );

  test('send persists visible rows, metadata, citations and result', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversationId = await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(title: 'Send'));
    final sessions = DriftSessionStore(db);
    final runs = AgentRunRepository(db);
    final messages = MessageRepositoryImpl(db);
    final facade = AgentRuntimeFacadeImpl(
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
      bootstrap: _SuccessBootstrap(runs),
      loop: _Loop(),
      gateway: _Gateway(),
      contexts: _Contexts(),
      models: _Models(),
      barrier: LocalDataWorkAdmissionBarrier(db.localDataIdentity),
      settings: () => const AgentRuntimeSettings(),
      chatSettings: (_) async => AgentChatSettings(),
      consentCurrent: (_) => true,
      budgetBlocked: () async => false,
      localizations: _L10n.new,
    );
    final result = await facade.send(
      RuntimeSendRequest(
        conversationId: conversationId,
        isNewConversation: false,
        text: 'Question',
        identity: db.localDataIdentity,
        model: const UnifiedModel(
          id: 'test',
          name: 'Test',
          provider: ApiProviderType.openRouter,
          supportsTools: true,
        ),
      ),
    );
    expect(result.status, RuntimeSendStatus.started);
    await facade
        .watchTurn(conversationId)
        .firstWhere(
          (state) =>
              !state.active && state.lastStopReason == TurnStopReason.completed,
        );
    final user = (await messages.getMessage(result.userMessageId!))!;
    final assistant = (await messages.getMessage(result.assistantMessageId!))!;
    expect(user.content, 'Question');
    expect(assistant.content, 'Continued answer');
    expect(jsonDecode(user.requestMetadata!)['agentRuntimeVersion'], 2);
    expect(
      jsonDecode(assistant.requestMetadata!)['agentRunSyncId'],
      result.runSyncId,
    );
    final citations = await messages.getCitations(assistant.id);
    expect(citations.single.url, 'https://example.com/source');
    expect(
      (await runs.getRunBySyncId(result.runSyncId!))!.status,
      AgentRunStatus.completed,
    );
  });

  test('failed turn saves a truthful recovery category', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversationId = await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(title: 'Failure'));
    final runs = AgentRunRepository(db);
    final facade = AgentRuntimeFacadeImpl(
      browserCleanup: AgentBrowserSessionService(
        engine: const UnavailableBrowserSessionEngine(),
      ),
      privacyPolicy: runtimePrivacyPolicyFixture,
      sessions: DriftSessionStore(db),
      runs: runs,
      messages: MessageRepositoryImpl(db),
      conversations: ConversationRepositoryImpl(db),
      attachments: AttachmentRepository(db),
      files: _Files(),
      bootstrap: _SuccessBootstrap(runs),
      loop: _Loop(
        outcome: const TurnOutcome(
          reason: TurnStopReason.modelFailed,
          iterationsUsed: 1,
          toolCallCount: 0,
          reviewMemory: false,
          reviewSkills: false,
          errorCode: 'not_connected',
        ),
      ),
      gateway: _Gateway(),
      contexts: _Contexts(),
      models: _Models(),
      barrier: LocalDataWorkAdmissionBarrier(db.localDataIdentity),
      settings: () => const AgentRuntimeSettings(),
      chatSettings: (_) async => AgentChatSettings(),
      consentCurrent: (_) => true,
      budgetBlocked: () async => false,
      localizations: _L10n.new,
    );
    final result = await facade.send(
      RuntimeSendRequest(
        conversationId: conversationId,
        isNewConversation: false,
        text: 'Try account action',
        identity: db.localDataIdentity,
        model: const UnifiedModel(
          id: 'test',
          name: 'Test',
          provider: ApiProviderType.openRouter,
          supportsTools: true,
        ),
      ),
    );
    expect(result.status, RuntimeSendStatus.started);
    await facade.watchTurn(conversationId).firstWhere((state) => !state.active);
    final metadata = runs.decodeMetadata(
      (await runs.getRunBySyncId(result.runSyncId!))!.metadata,
    );
    expect(
      metadata[agentFailureCategoryMetadataKey],
      AgentFailureCategory.blockedLogin.jsonName,
    );
  });

  test('a steer queued during a turn becomes the next send once', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversationId = await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(title: 'Steer'));
    final sessions = DriftSessionStore(db);
    final runs = AgentRunRepository(db);
    final messages = MessageRepositoryImpl(db);
    final firstRelease = Completer<void>();
    final loop = _Loop(firstRelease: firstRelease);
    final facade = AgentRuntimeFacadeImpl(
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
      bootstrap: _SuccessBootstrap(runs),
      loop: loop,
      gateway: _Gateway(),
      contexts: _Contexts(),
      models: _Models(),
      barrier: LocalDataWorkAdmissionBarrier(db.localDataIdentity),
      settings: () => const AgentRuntimeSettings(),
      chatSettings: (_) async => AgentChatSettings(),
      consentCurrent: (_) => true,
      budgetBlocked: () async => false,
      localizations: _L10n.new,
    );
    final first = await facade.send(
      RuntimeSendRequest(
        conversationId: conversationId,
        isNewConversation: false,
        text: 'First',
        identity: db.localDataIdentity,
        model: const UnifiedModel(
          id: 'test',
          name: 'Test',
          provider: ApiProviderType.openRouter,
          supportsTools: true,
        ),
      ),
    );
    expect(first.status, RuntimeSendStatus.started);
    expect(facade.isTurnActive(conversationId), isTrue);
    expect(
      await facade.steer(
        conversationId: conversationId,
        text: 'Follow up',
        identity: db.localDataIdentity,
        plainWebSearch: true,
      ),
      isTrue,
    );
    final firstRun = await runs.getRunBySyncId(first.runSyncId!);
    final secondDone = facade
        .watchTurn(conversationId)
        .firstWhere(
          (state) =>
              !state.active &&
              state.runId != firstRun!.id &&
              state.runSyncId != first.runSyncId &&
              state.lastStopReason == TurnStopReason.completed,
        );
    firstRelease.complete();
    await secondDone.timeout(const Duration(seconds: 5));
    expect(loop.lastRequest!.plainWebSearch, isTrue);
    final rows = await messages.getMessages(conversationId);
    expect(
      rows
          .where((row) => row.role == MessageRole.user)
          .map((row) => row.content),
      ['First', 'Follow up'],
    );
    expect(
      rows.where((row) => row.role == MessageRole.assistant),
      hasLength(2),
    );
    expect(loop.starts, 2);
  });

  test('two steers queued during a turn are each sent once', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversationId = await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(title: 'Steer'));
    final sessions = DriftSessionStore(db);
    final runs = AgentRunRepository(db);
    final messages = MessageRepositoryImpl(db);
    final firstRelease = Completer<void>();
    final loop = _Loop(firstRelease: firstRelease);
    final facade = AgentRuntimeFacadeImpl(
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
      bootstrap: _SuccessBootstrap(runs),
      loop: loop,
      gateway: _Gateway(),
      contexts: _Contexts(),
      models: _Models(),
      barrier: LocalDataWorkAdmissionBarrier(db.localDataIdentity),
      settings: () => const AgentRuntimeSettings(),
      chatSettings: (_) async => AgentChatSettings(),
      consentCurrent: (_) => true,
      budgetBlocked: () async => false,
      localizations: _L10n.new,
    );
    final settled = Completer<void>();
    facade.onWorkSettled = () {
      if (loop.starts == 3 && !facade.hasActiveTurns && !settled.isCompleted) {
        settled.complete();
      }
    };
    final first = await facade.send(
      RuntimeSendRequest(
        conversationId: conversationId,
        isNewConversation: false,
        text: 'First',
        identity: db.localDataIdentity,
        model: const UnifiedModel(
          id: 'test',
          name: 'Test',
          provider: ApiProviderType.openRouter,
          supportsTools: true,
        ),
      ),
    );
    expect(first.status, RuntimeSendStatus.started);
    for (final text in ['Follow up', 'And one more']) {
      expect(
        await facade.steer(
          conversationId: conversationId,
          text: text,
          identity: db.localDataIdentity,
        ),
        isTrue,
      );
    }
    final queuedRow = (await messages.getMessages(
      conversationId,
    )).singleWhere((row) => row.content == 'And one more');
    firstRelease.complete();
    await settled.future.timeout(const Duration(seconds: 5));
    final rows = await messages.getMessages(conversationId);
    expect(
      rows
          .where((row) => row.role == MessageRole.user)
          .map((row) => row.content),
      ['First', 'Follow up', 'And one more'],
    );
    expect(
      rows.where((row) => row.role == MessageRole.assistant),
      hasLength(3),
    );
    expect(loop.starts, 3);
    final answering = loop.requests.singleWhere(
      (request) => request.newInput.any(
        (input) => input.content.any(
          (part) => part is SessionTextPart && part.text == 'And one more',
        ),
      ),
    );
    expect(answering.newInput.single.chatMessageId, queuedRow.id);
  });
}
