// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/agent/runtime/prompt/prompt_inputs_resolver.dart';
import 'dart:io';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/data/runtime/runtime_resend_rewinder.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_activity_labels.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_turn_phase.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/chat/domain/agent_message_metadata.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/chat/domain/runtime_v2_message_metadata.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_message_list.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/facade/agent_runtime_facade_impl.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';
import 'package:unboundchat/services/sync/sync_pipeline/pull_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/push_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../../../helpers/fake_supabase_adapter.dart';
import '../../../../../helpers/fake_sync_server.dart';
import '../../../../../helpers/mock_services.dart';
import '../../../../../helpers/sync_fixtures.dart';
import '../../../../../helpers/test_database.dart';
import 'runtime_facade_harness.dart';

class _UnavailablePromptInputs extends Fake implements PromptInputsResolver {}

final _l10n = AppLocalizationsEn();

Future<RuntimeTurnState> _settled(
  AgentRuntimeFacadeImpl facade,
  int conversationId,
) => facade
    .watchTurn(conversationId)
    .firstWhere((state) => !state.active && state.lastStopReason != null);

/// Fails the first write that should settle a row as failed, the way a
/// concurrent writer that moved the row's revision does.
class _FlakyStatusMessages extends MessageRepositoryImpl {
  _FlakyStatusMessages(super.db);
  var failures = 1;

  @override
  Future<bool> updateStatus(int id, MessageStatus status) {
    if (status == MessageStatus.failed && failures > 0) {
      failures--;
      return Future.value(false);
    }
    return super.updateStatus(id, status);
  }
}

/// Answers every request with a 429.
class _RateLimitedAdapter implements HttpClientAdapter {
  _RateLimitedAdapter(this.retryAfter, this.code);
  final String? retryAfter;
  final String? code;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    jsonEncode({
      'error': {'message': 'synthetic', 'code': ?code},
    }),
    429,
    headers: {
      Headers.contentTypeHeader: ['application/json'],
      'retry-after': ?(retryAfter == null ? null : [retryAfter!]),
    },
  );

  @override
  void close({bool force = false}) {}
}

/// One request of the real Google or OpenAI service, refused with a 429.
Stream<StreamingChunk> _directRateLimited(
  UnifiedModel model,
  String? retryAfter,
  String? code,
) {
  final dio = Dio()..httpClientAdapter = _RateLimitedAdapter(retryAfter, code);
  addTearDown(() => dio.close(force: true));
  return model.provider == ApiProviderType.google
      ? GeminiService(apiKey: 'synthetic', dio: dio).streamMessage(
          modelId: model.id,
          messages: const [GeminiChatMessage(role: 'user', content: 'hi')],
        )
      : OpenAIService(
          apiKey: 'synthetic',
          dio: dio,
        ).streamMessage(modelId: model.id, messages: const []);
}

void main() {
  group('the phone scenario: tools, then a provider 400', () {
    const userId = 'failed-turn-lifecycle-user';
    late AppDatabase db;
    late FakeSupabaseAdapter adapter;
    late SyncEncryptionService encryption;
    late SyncQueueManager queue;
    late SyncStateMachine state;
    late CursorManager cursors;
    late MockSyncAuthService auth;

    setUp(() async {
      db = createTestDatabase();
      final server = FakeSyncServer.entitled();
      adapter = FakeSupabaseAdapter(
        server.newClient(userId: userId),
        userEmail: '$userId@test.com',
      );
      auth = MockSyncAuthService();
      when(() => auth.userId).thenReturn(userId);
      encryption = await initTestEncryption();
      queue = SyncQueueManager(db);
      state = SyncStateMachine(SentryService(analytics: AnalyticsService()));
      cursors = CursorManager(db);
    });

    tearDown(() async {
      state.dispose();
      await (adapter.auth as dynamic).dispose();
      await db.close();
    });

    Future<void> syncCycle() async {
      final push = await PushPipeline(
        db: db,
        encryption: encryption,
        auth: auth,
        queueManager: queue,
        supabase: adapter,
        state: state,
      ).drain();
      expect(push.success, isTrue, reason: push.error);
      final pull = await PullPipeline(
        db: db,
        encryption: encryption,
        auth: auth,
        queueManager: queue,
        supabase: adapter,
        cursors: cursors,
        state: state,
      ).apply();
      expect(pull.success, isTrue, reason: pull.error);
    }

    test('the failed row survives sync, title, app resume and reopening '
        'the chat; only the banner close control removes it', () async {
      final sessions = DriftSessionStore(db);
      final runs = AgentRunRepository(db, queue);
      final messages = MessageRepositoryImpl(db, queue);
      final conversations = ConversationRepositoryImpl(db, queue);
      final model = ScriptedModel([
        for (var i = 1; i <= 6; i++) toolCallReply('skill-$i'),
        badRequestReply(),
      ]);
      final gateway = CountingGateway();
      AgentRuntimeFacadeImpl graph() => buildHarnessFacade(
        db: db,
        sessions: sessions,
        runs: runs,
        messages: messages,
        conversations: conversations,
        model: model,
        gateway: gateway,
        onTitle: (id, _) => conversations.updateTitle(id, 'Week plan'),
      );

      // New chat, one message, synced like any new conversation.
      final chat = await conversations.createConversation(
        title: 'New Chat',
        modelId: harnessModel.id,
        providerId: harnessModel.provider.name,
      );
      await syncCycle();
      final facade = graph();
      final sent = await facade.send(
        RuntimeSendRequest(
          conversationId: chat.id,
          isNewConversation: true,
          text: 'Plan my week',
          model: harnessModel,
          identity: db.localDataIdentity,
        ),
      );
      expect(sent.status, RuntimeSendStatus.started);
      final end = await _settled(facade, chat.id);
      expect(end.lastStopReason, TurnStopReason.modelFailed);
      expect(gateway.invoked, hasLength(6));
      final assistantId = sent.assistantMessageId!;

      Future<void> expectFailedRowShown(String phase) async {
        final row = await messages.getMessage(assistantId);
        expect(row, isNotNull, reason: phase);
        expect(row!.isDeleted, isFalse, reason: phase);
        expect(row.status, MessageStatus.failed, reason: phase);
        expect(row.content, _l10n.agentRuntimeTurnFailed, reason: phase);
        expect(
          isRuntimeV2MessageRequestMetadata(row.requestMetadata),
          isTrue,
          reason: phase,
        );
        // The run card reads the row's run link.
        expect(
          agentRunSyncIdFromRequestMetadata(row.requestMetadata),
          sent.runSyncId,
          reason: phase,
        );
        final run = await runs.getRunBySyncId(sent.runSyncId!);
        expect(run!.status, AgentRunStatus.failed, reason: phase);
        expect(run.assistantMessageId, assistantId, reason: phase);
      }

      await expectFailedRowShown('after the failure');

      // The two refused Retry taps: the resend rule refuses before any write.
      final rewinder = RuntimeResendRewinder(sessions);
      for (var tap = 0; tap < 2; tap++) {
        final plan = await rewinder.plan(
          conversationId: chat.id,
          userMessageId: sent.userMessageId!,
        );
        expect(plan.status, RuntimeResendStatus.usedTools);
      }
      await expectFailedRowShown('after the refused retries');

      // The periodic cycle right after the failure pushes the run but not
      // the row: a failed v2 row is never queued. Its pull brings this
      // device's own rows back.
      await syncCycle();
      await syncCycle();
      expect(
        (await conversations.getConversation(chat.id))!.title,
        'Week plan',
      );
      await expectFailedRowShown('after two sync cycles');
      expect((await messages.getMessage(assistantId))!.syncId, isNull);
      final pushedRun = (await runs.getRunBySyncId(sent.runSyncId!))!;
      expect(pushedRun.pendingSync, isFalse);
      expect(pushedRun.localRevision, greaterThan(0));

      // Pause and resume: a rebuilt graph reconciles at startup, the shell
      // reconciles streaming rows and runs, and sync runs again.
      final resumed = graph();
      await resumed.reconcileAtStartup();
      await messages.reconcileInterruptedStreamingMessages();
      await runs.reconcileInterruptedActiveRuns(
        safeMessage: AgentRunLifecycle.interruptedSafeMessage,
      );
      await syncCycle();
      await expectFailedRowShown('after resume');

      // Reopening the chat: first page, live window, transcript filter,
      // banner source and chat-list preview.
      final page = await messages.getMessagesPaginated(chat.id, limit: 50);
      expect(page.map((m) => m.id), [sent.userMessageId, assistantId]);
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      addTearDown(container.dispose);
      final window = await container
          .read(messageWindowWatchProvider)(
            chat.id,
            MessagePageCursor.fromMessage(page.first),
          )
          .first;
      expect(chatDisplayMessages(window).map((m) => m.id), [
        sent.userMessageId,
        assistantId,
      ]);
      expect(
        (await messages.getMessages(
          chat.id,
        )).where((m) => m.status == MessageStatus.failed).map((m) => m.id),
        [assistantId],
      );
      expect(
        await messages.watchLatestMessageContent(chat.id).first,
        _l10n.agentRuntimeTurnFailed,
      );

      // What the failed-messages banner's close control did before it
      // became a dismiss: a silent hard delete. It reproduces the phone's
      // end state exactly - user row only, no banner, the user text as the
      // preview, and the run still listed as failed without its row.
      await messages.deleteMessage(assistantId);
      expect((await messages.getMessages(chat.id)).map((m) => m.id), [
        sent.userMessageId,
      ]);
      expect(
        await messages.watchLatestMessageContent(chat.id).first,
        'Plan my week',
      );
      final orphaned = await runs.getRunBySyncId(sent.runSyncId!);
      expect(orphaned!.status, AgentRunStatus.failed);
      expect(orphaned.assistantMessageId, isNull);
    });

    test('a failed row that a late cost settlement made syncable survives '
        'its push and echo pull', () async {
      final sessions = DriftSessionStore(db);
      final runs = AgentRunRepository(db, queue);
      final messages = MessageRepositoryImpl(db, queue);
      final conversations = ConversationRepositoryImpl(db, queue);
      final facade = buildHarnessFacade(
        db: db,
        sessions: sessions,
        runs: runs,
        messages: messages,
        conversations: conversations,
        model: ScriptedModel([toolCallReply('skill-1'), badRequestReply()]),
        gateway: CountingGateway(),
      );
      final chat = await conversations.createConversation(title: 'New Chat');
      await syncCycle();
      final sent = await facade.send(
        RuntimeSendRequest(
          conversationId: chat.id,
          isNewConversation: false,
          text: 'Plan my week',
          model: harnessModel,
          identity: db.localDataIdentity,
        ),
      );
      await _settled(facade, chat.id);
      final assistantId = sent.assistantMessageId!;

      // Settlement after the row left streaming is the one write that
      // queues a failed row for sync.
      expect(await messages.settleAgentCost(assistantId, 'gen-2', 0.06), true);
      await syncCycle();
      await syncCycle();

      final row = (await messages.getMessage(assistantId))!;
      expect(row.syncId, isNotNull);
      expect(row.isDeleted, isFalse);
      expect(row.status, MessageStatus.failed);
      expect(row.content, _l10n.agentRuntimeTurnFailed);
      expect(
        agentRunSyncIdFromRequestMetadata(row.requestMetadata),
        sent.runSyncId,
      );
      expect(
        (await runs.getRunBySyncId(sent.runSyncId!))!.assistantMessageId,
        assistantId,
      );
    });
  });

  group('failed turns', () {
    late AppDatabase db;
    late DriftSessionStore sessions;
    late AgentRunRepository runs;
    late ConversationRepositoryImpl conversations;
    late int conversationId;

    setUp(() async {
      db = createTestDatabase();
      sessions = DriftSessionStore(db);
      runs = AgentRunRepository(db);
      conversations = ConversationRepositoryImpl(db);
      conversationId = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Failed turns'));
    });

    tearDown(() => db.close());

    Future<RuntimeSendResult> sendAndSettle(
      AgentRuntimeFacadeImpl facade,
      String text, {
      UnifiedModel model = harnessModel,
    }) async {
      final result = await facade.send(
        RuntimeSendRequest(
          conversationId: conversationId,
          isNewConversation: false,
          text: text,
          model: model,
          identity: db.localDataIdentity,
        ),
      );
      expect(result.status, RuntimeSendStatus.started);
      await _settled(facade, conversationId);
      return result;
    }

    test(
      '400 shows localized recovery and the next send can complete',
      () async {
        final messages = MessageRepositoryImpl(db);
        final model = ScriptedModel([
          () async* {
            throw OpenRouterException(
              'PRIVATE_PROVIDER_BODY',
              code: ApiErrorCode.invalidRequest,
              statusCode: 400,
            );
          },
          textReply('Recovered'),
        ]);
        final facade = buildHarnessFacade(
          db: db,
          sessions: sessions,
          runs: runs,
          messages: messages,
          conversations: conversations,
          model: model,
          gateway: CountingGateway(),
        );
        final failed = await sendAndSettle(facade, 'first');
        final row = (await messages.getMessage(failed.assistantMessageId!))!;
        expect(row.status, MessageStatus.failed);
        // One localized sentence, not two strings glued without a full stop.
        expect(row.content, _l10n.agentFailureRecoveryTryDifferentApproach);
        expect(row.content, isNot(contains('PRIVATE_PROVIDER_BODY')));
        final recovered = await sendAndSettle(facade, 'next');
        expect(
          (await messages.getMessage(recovered.assistantMessageId!))!.content,
          'Recovered',
        );
        expect(model.seen, hasLength(2));
        expect(
          model.seen.last.where(
            (m) =>
                m.role == 'assistant' &&
                m.content.trim().isEmpty &&
                (m.toolCalls?.isEmpty ?? true),
          ),
          isEmpty,
        );
      },
    );

    test(
      'a provider 400 is a refusal, not a model silent after retries',
      () async {
        final model = ScriptedModel([
          () async* {
            throw OpenRouterException(
              'PRIVATE_PROVIDER_BODY',
              code: ApiErrorCode.invalidRequest,
              statusCode: 400,
            );
          },
        ]);
        final facade = buildHarnessFacade(
          db: db,
          sessions: sessions,
          runs: runs,
          messages: MessageRepositoryImpl(db),
          conversations: conversations,
          model: model,
          gateway: CountingGateway(),
        );
        await sendAndSettle(facade, 'first');
        expect(model.seen, hasLength(1));
        final run = (await db.select(db.agentRuns).get()).single;
        final reason =
            runs.decodeMetadata(run.metadata)[AgentRunLifecycle.statusReason]
                as String?;
        expect(reason, 'invalidRequest');
        expect(
          runtimeFailureExplanation(_l10n, runtimeFailureReasonFor(reason)),
          _l10n.agentFailureRecoveryTryDifferentApproach,
        );
      },
    );

    test('Retry continues a failed tool turn in its own row and runs no '
        'tool again', () async {
      final messages = MessageRepositoryImpl(db);
      final model = ScriptedModel([
        toolCallReply('call-1'),
        toolCallReply('call-2'),
        badRequestReply(),
        textReply('Final answer'),
      ]);
      final gateway = CountingGateway();
      final facade = buildHarnessFacade(
        db: db,
        sessions: sessions,
        runs: runs,
        messages: messages,
        conversations: conversations,
        model: model,
        gateway: gateway,
      );

      final failed = await sendAndSettle(facade, 'Look it up');
      expect(gateway.invoked, hasLength(2));
      final session = (await sessions.getChatSession(conversationId))!;
      expect(session.state['interruptedRunSyncId'], failed.runSyncId);
      // The failed attempt's spend is already on its row.
      expect(
        await messages.settleAgentCost(failed.assistantMessageId!, 'g1', 0.02),
        isTrue,
      );

      final resumed = await facade.resumeInterrupted(
        conversationId,
        identity: db.localDataIdentity,
      );
      expect(resumed.status, RuntimeSendStatus.started);
      expect(resumed.assistantMessageId, failed.assistantMessageId);
      final end = await _settled(facade, conversationId);
      expect(end.lastStopReason, TurnStopReason.completed);

      // Nothing already executed ran again; the model saw both results.
      expect(gateway.invoked, hasLength(2));
      expect(
        model.seen.last.where((message) => message.role == 'tool'),
        hasLength(2),
      );
      final row = (await messages.getMessage(failed.assistantMessageId!))!;
      expect(row.status, MessageStatus.sent);
      expect(row.content, 'Final answer');
      expect(row.cost, 0.02);
      expect(
        AgentMessageCostReceipt.fromMetadata(row.requestMetadata)!.settled,
        {'g1': 0.02},
      );
      expect(
        agentRunSyncIdFromRequestMetadata(row.requestMetadata),
        resumed.runSyncId,
      );
      final assistants = (await messages.getMessages(
        conversationId,
      )).where((m) => m.role == MessageRole.assistant);
      expect(assistants.map((m) => m.id), [failed.assistantMessageId]);
      final continued = (await runs.getRunBySyncId(resumed.runSyncId!))!;
      expect(continued.status, AgentRunStatus.completed);
      expect(
        runs.decodeMetadata(continued.metadata)['resumedFromRunSyncId'],
        failed.runSyncId,
      );
      expect(
        (await runs.getRunBySyncId(failed.runSyncId!))!.status,
        AgentRunStatus.failed,
      );
      expect(
        (await sessions.getChatSession(
          conversationId,
        ))!.state.containsKey('interruptedRunSyncId'),
        isFalse,
      );
    });

    test(
      'a continuation that cannot start leaves the failed row as it was',
      () async {
        final messages = MessageRepositoryImpl(db);
        final model = ScriptedModel([
          toolCallReply('call-1'),
          badRequestReply(),
        ]);
        final gateway = CountingGateway();
        AgentRuntimeFacadeImpl graph({bool leaseFails = false}) =>
            buildHarnessFacade(
              db: db,
              sessions: sessions,
              runs: runs,
              messages: messages,
              conversations: conversations,
              model: model,
              gateway: gateway,
              backgroundLeaseFails: leaseFails,
            );
        final failed = await sendAndSettle(graph(), 'Look it up');
        final before = (await messages.getMessage(failed.assistantMessageId!))!;

        final refused = await graph(
          leaseFails: true,
        ).resumeInterrupted(conversationId, identity: db.localDataIdentity);

        expect(refused.status, RuntimeSendStatus.persistenceFailed);
        final after = (await messages.getMessage(failed.assistantMessageId!))!;
        expect(after.status, MessageStatus.failed);
        expect(after.content, before.content);
        expect(after.requestMetadata, before.requestMetadata);
        expect(
          (await sessions.getChatSession(
            conversationId,
          ))!.state['interruptedRunSyncId'],
          failed.runSyncId,
        );
        expect(gateway.invoked, hasLength(1));
      },
    );

    test(
      'a new message supersedes the failed turn Retry would continue',
      () async {
        final messages = MessageRepositoryImpl(db);
        final facade = buildHarnessFacade(
          db: db,
          sessions: sessions,
          runs: runs,
          messages: messages,
          conversations: conversations,
          model: ScriptedModel([
            toolCallReply('call-1'),
            badRequestReply(),
            textReply('Fresh answer'),
          ]),
          gateway: CountingGateway(),
        );

        await sendAndSettle(facade, 'First');
        await sendAndSettle(facade, 'Something else');

        expect(
          (await sessions.getChatSession(
            conversationId,
          ))!.state.containsKey('interruptedRunSyncId'),
          isFalse,
        );
        final refused = await facade.resumeInterrupted(
          conversationId,
          identity: db.localDataIdentity,
        );
        expect(refused.status, RuntimeSendStatus.unsupportedModel);
      },
    );

    test('bootstrap failure never stores an empty answer', () async {
      final messages = MessageRepositoryImpl(db);
      final facade = buildHarnessFacade(
        db: db,
        sessions: sessions,
        runs: runs,
        messages: messages,
        conversations: conversations,
        model: ScriptedModel([textReply('Unused')]),
        gateway: CountingGateway(),
        promptInputs: _UnavailablePromptInputs(),
      );
      final result = await facade.send(
        RuntimeSendRequest(
          conversationId: conversationId,
          isNewConversation: false,
          text: 'Question',
          model: harnessModel,
          identity: db.localDataIdentity,
        ),
      );
      expect(result.status, RuntimeSendStatus.persistenceFailed);
      final row = (await messages.getMessage(result.assistantMessageId!))!;
      expect(row.status, MessageStatus.failed);
      expect(row.content, _l10n.agentRuntimeTurnFailed);
    });

    test('offline model failure saves the network reason', () async {
      final messages = MessageRepositoryImpl(db);
      final facade = buildHarnessFacade(
        db: db,
        sessions: sessions,
        runs: runs,
        messages: messages,
        conversations: conversations,
        model: ScriptedModel(
          List.generate(
            8,
            (_) =>
                () => Stream<StreamingChunk>.error(
                  const SocketException('offline'),
                ),
          ),
        ),
        gateway: CountingGateway(),
      );
      final result = await sendAndSettle(facade, 'Question');
      final row = (await messages.getMessage(result.assistantMessageId!))!;
      expect(row.status, MessageStatus.failed);
      expect(row.content, _l10n.agentFailureCategoryNetwork);
    });

    late ScriptedModel refusingModel;
    Future<RuntimeSendResult> failEveryAttempt(
      MessageRepositoryImpl messages,
      Object Function() refusal,
    ) {
      refusingModel = ScriptedModel(
        List.generate(
          8,
          (_) =>
              () => Stream<StreamingChunk>.error(refusal()),
        ),
      );
      final facade = buildHarnessFacade(
        db: db,
        sessions: sessions,
        runs: runs,
        messages: messages,
        conversations: conversations,
        model: refusingModel,
        gateway: CountingGateway(),
      );
      return sendAndSettle(facade, 'Question');
    }

    test('a model that keeps refusing with 429 saves the rate-limit '
        'notice, not the network one', () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final messages = MessageRepositoryImpl(db);
      final result = await failEveryAttempt(
        messages,
        () => OpenRouterException(
          'Rate limit exceeded',
          code: ApiErrorCode.rateLimit,
          statusCode: 429,
        ),
      );
      final row = (await messages.getMessage(result.assistantMessageId!))!;
      expect(row.status, MessageStatus.failed);
      expect(row.content, _l10n.agentFailureRateLimitedNotice);
      expect(row.content, isNot(contains(_l10n.agentFailureCategoryNetwork)));
      expect(
        logs,
        contains(
          allOf(
            contains('event=agent.orchestrator_run.degraded'),
            contains('phase=model_retries_exhausted'),
            contains('errorCode=provider_rate_limited'),
          ),
        ),
      );
      final run = (await runs.getRunBySyncId(result.runSyncId!))!;
      expect(
        runs.decodeMetadata(run.metadata)['failureCategory'],
        'rate_limited',
      );
    });

    const googleModel = UnifiedModel(
      id: 'gemini-test',
      name: 'gemini-test',
      provider: ApiProviderType.google,
      supportsTools: true,
    );
    const openAiModel = UnifiedModel(
      id: 'gpt-test',
      name: 'gpt-test',
      provider: ApiProviderType.openAi,
      supportsTools: true,
    );

    /// Three 429s answered over fake HTTP by the real direct-key service of
    /// [model], then an answer. A turn makes at most three attempts, so only
    /// the next manual send reaches the answer. Returns the failed notice.
    Future<String> noticeThenRecovery(
      UnifiedModel model, {
      String? retryAfter,
      String? providerCode,
      int attempts = 3,
    }) async {
      final messages = MessageRepositoryImpl(db);
      final scripted = ScriptedModel([
        for (var i = 0; i < attempts; i++)
          () => _directRateLimited(model, retryAfter, providerCode),
        textReply('Recovered'),
      ]);
      final facade = buildHarnessFacade(
        db: db,
        sessions: sessions,
        runs: runs,
        messages: messages,
        conversations: conversations,
        model: scripted,
        gateway: CountingGateway(),
      );
      final failed = await sendAndSettle(facade, 'Question', model: model);
      final row = (await messages.getMessage(failed.assistantMessageId!))!;
      expect(row.status, MessageStatus.failed);
      expect(scripted.seen, hasLength(attempts));

      final next = await sendAndSettle(facade, 'again', model: model);
      expect(
        (await messages.getMessage(next.assistantMessageId!))!.content,
        'Recovered',
      );
      expect(scripted.seen, hasLength(attempts + 1));
      return row.content;
    }

    for (final (model, brand) in [
      (googleModel, 'Google Gemini'),
      (openAiModel, 'OpenAI'),
    ]) {
      for (final (header, wait) in [
        ('45', _l10n.secondsFormat(45)),
        ('61', _l10n.minutes(2)),
        // Longer than the 60 s a retry may wait: the notice still says it.
        ('600', _l10n.minutes(10)),
      ]) {
        test('$brand key limited for $header s names the wait', () async {
          expect(
            await noticeThenRecovery(model, retryAfter: header),
            _l10n.providerRateLimitedWait(brand, '429', wait),
          );
        });
      }

      for (final (reason, header) in [
        ('no Retry-After', null),
        ('a zero wait', '0'),
        ('an unreadable wait', 'soon-ish'),
        ('more seconds than a Duration holds', '9223372036855'),
        // Wraps to a positive 1 h 11 min when multiplied unchecked.
        ('a wait that wraps to a positive one', '18446744078004'),
        ('more digits than an int holds', '99999999999999999999'),
      ]) {
        test('$brand key limited with $reason names no wait', () async {
          expect(
            await noticeThenRecovery(model, retryAfter: header),
            _l10n.providerRateLimited(brand, '429'),
          );
        });
      }
    }

    /// The stored notices of consecutive sends in one chat. Each send lists
    /// its 429s: the model refused, the seconds since the refusal before it,
    /// and the Retry-After.
    Future<List<String>> noticesOf(
      List<List<(UnifiedModel, int, String?)>> sends, {
      UnifiedModel? fallback,
    }) async {
      var clock = DateTime.utc(2026, 12, 22, 12);
      final messages = MessageRepositoryImpl(db);
      final scripted = ScriptedModel([
        for (final (model, seconds, retryAfter) in sends.expand((s) => s))
          () {
            clock = clock.add(Duration(seconds: seconds));
            return _directRateLimited(model, retryAfter, null);
          },
      ]);
      final facade = buildHarnessFacade(
        db: db,
        sessions: sessions,
        runs: runs,
        messages: messages,
        conversations: conversations,
        model: scripted,
        gateway: CountingGateway(),
        fallbackLookup: (_) async => fallback,
        now: () => clock,
      );
      final notices = <String>[];
      var attempts = 0;
      for (final send in sends) {
        final failed = await sendAndSettle(
          facade,
          'Question',
          model: send.first.$1,
        );
        final row = (await messages.getMessage(failed.assistantMessageId!))!;
        expect(row.status, MessageStatus.failed);
        expect(scripted.seen, hasLength(attempts += send.length));
        notices.add(row.content);
      }
      return notices;
    }

    for (final (model, brand) in [
      (googleModel, 'Google Gemini'),
      (openAiModel, 'OpenAI'),
    ]) {
      for (final (reason, second, wait) in [
        ('what is left of it', null, _l10n.minutes(9)),
        ('what is left of a newer one', '30', _l10n.secondsFormat(25)),
      ]) {
        test('$brand key: a wait the last 429 omits shows $reason', () async {
          expect(
            await noticesOf([
              [(model, 0, '600'), (model, 60, second), (model, 5, null)],
              // The next send starts without the earlier wait.
              [(model, 1, null), (model, 1, null), (model, 1, null)],
            ]),
            [
              _l10n.providerRateLimitedWait(brand, '429', wait),
              _l10n.providerRateLimited(brand, '429'),
            ],
          );
        });
      }

      test('$brand key: a wait that has passed is not shown', () async {
        expect(
          await noticesOf([
            [(model, 0, '5'), (model, 5, null), (model, 5, null)],
          ]),
          [_l10n.providerRateLimited(brand, '429')],
        );
      });

      test('$brand key: the longest wait survives a later 429', () async {
        expect(
          await noticesOf([
            [(model, 0, '9223372036854'), (model, 60, null), (model, 5, null)],
          ]),
          [
            _l10n.providerRateLimitedWait(
              brand,
              '429',
              _l10n.minutes(((9223372036854 - 65) / 60).ceil()),
            ),
          ],
        );
      });
    }

    test('a fallback model does not show the wait of the primary', () async {
      expect(
        await noticesOf([
          [
            (googleModel, 0, '600'),
            (googleModel, 60, null),
            (googleModel, 5, null),
            (openAiModel, 5, null),
          ],
        ], fallback: openAiModel),
        [_l10n.providerRateLimited('OpenAI', '429')],
      );
    });

    test('an OpenAI key with a used-up quota names no wait', () async {
      expect(
        await noticeThenRecovery(
          openAiModel,
          retryAfter: '5',
          providerCode: 'insufficient_quota',
          attempts: 1,
        ),
        _l10n.providerRateLimited('OpenAI', '429'),
      );
    });

    test(
      'a Google limit streamed without its number still names Google',
      () async {
        final messages = MessageRepositoryImpl(db);
        final facade = buildHarnessFacade(
          db: db,
          sessions: sessions,
          runs: runs,
          messages: messages,
          conversations: conversations,
          model: ScriptedModel([
            for (var i = 0; i < 3; i++)
              () => Stream<StreamingChunk>.error(
                GeminiException('synthetic', code: 'rate_limit'),
              ),
          ]),
          gateway: CountingGateway(),
        );
        final failed = await sendAndSettle(
          facade,
          'Question',
          model: googleModel,
        );
        expect(
          (await messages.getMessage(failed.assistantMessageId!))!.content,
          _l10n.providerRateLimited('Google Gemini', '429'),
        );
      },
    );

    test('an OpenRouter 429 with a wait keeps the general notice', () async {
      final messages = MessageRepositoryImpl(db);
      final result = await failEveryAttempt(
        messages,
        () => OpenRouterException(
          'Rate limit exceeded',
          code: ApiErrorCode.rateLimit,
          statusCode: 429,
          retryAfter: const Duration(seconds: 30),
        ),
      );
      final row = (await messages.getMessage(result.assistantMessageId!))!;
      expect(row.content, _l10n.agentFailureRateLimitedNotice);
    });

    test('a busy free tier saves the free-tier busy notice', () async {
      final messages = MessageRepositoryImpl(db);
      final result = await failEveryAttempt(
        messages,
        () => OpenRouterException(
          'Free tier busy',
          code: ApiErrorCode.freeTierBusy,
          statusCode: 429,
        ),
      );
      final row = (await messages.getMessage(result.assistantMessageId!))!;
      expect(row.status, MessageStatus.failed);
      expect(row.content, _l10n.freeTierBusyError);
    });

    test('a free-tier client limit saves the client-limit notice, not the '
        'network one', () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final messages = MessageRepositoryImpl(db);
      final result = await failEveryAttempt(
        messages,
        () => OpenRouterException(
          'Free tier temporarily unavailable for this client',
          code: ApiErrorCode.freeTierClientLimit,
          statusCode: 429,
        ),
      );
      final row = (await messages.getMessage(result.assistantMessageId!))!;
      expect(row.status, MessageStatus.failed);
      expect(row.content, _l10n.freeTierClientLimitError);
      // A per-network quota does not clear in seconds: one proxy call only.
      expect(refusingModel.seen, hasLength(1));
      expect(logs, isNot(contains(contains('phase=model_retries_exhausted'))));
      expect(
        logs.join('\n'),
        contains('errorCode=provider_free_tier_client_limit'),
      );
      final run = (await runs.getRunBySyncId(result.runSyncId!))!;
      expect(
        runs.decodeMetadata(run.metadata)['failureCategory'],
        'rate_limited',
      );
    });

    test('a provider 503 still saves the network reason', () async {
      final messages = MessageRepositoryImpl(db);
      final result = await failEveryAttempt(
        messages,
        () => OpenRouterException(
          'Service unavailable',
          code: ApiErrorCode.serviceUnavailable,
          statusCode: 503,
        ),
      );
      final row = (await messages.getMessage(result.assistantMessageId!))!;
      expect(row.status, MessageStatus.failed);
      expect(row.content, _l10n.agentFailureCategoryNetwork);
      final run = (await runs.getRunBySyncId(result.runSyncId!))!;
      expect(runs.decodeMetadata(run.metadata)['failureCategory'], 'network');
    });

    test('Stop saves only the partial answer without a stop notice', () async {
      final messages = MessageRepositoryImpl(db);
      final release = Completer<void>();
      final facade = buildHarnessFacade(
        db: db,
        sessions: sessions,
        runs: runs,
        messages: messages,
        conversations: conversations,
        model: ScriptedModel([
          () async* {
            yield const StreamingChunk(content: 'Partial answer');
            await release.future;
            throw const SocketException('cancelled');
          },
        ]),
        gateway: CountingGateway(),
      );
      final prefix = facade
          .watchTurn(conversationId)
          .firstWhere((state) => state.streamingText == 'Partial answer');
      final done = _settled(facade, conversationId);
      final result = await facade.send(
        RuntimeSendRequest(
          conversationId: conversationId,
          isNewConversation: false,
          text: 'Question',
          model: harnessModel,
          identity: db.localDataIdentity,
        ),
      );
      await prefix;
      final stopping = facade.stop(conversationId);
      await Future<void>.delayed(Duration.zero);
      release.complete();
      await stopping;
      await done;
      final row = (await messages.getMessage(result.assistantMessageId!))!;
      expect(row.status, MessageStatus.cancelled);
      expect(row.content, 'Partial answer');
    });

    test('a failure keeps the answer text that already streamed', () async {
      final messages = MessageRepositoryImpl(db);
      final facade = buildHarnessFacade(
        db: db,
        sessions: sessions,
        runs: runs,
        messages: messages,
        conversations: conversations,
        model: ScriptedModel([
          toolCallReply('call-1'),
          badRequestReply(partial: 'Monday: gym. Tuesday'),
        ]),
        gateway: CountingGateway(),
      );

      final result = await sendAndSettle(facade, 'Plan my week');

      final row = (await messages.getMessage(result.assistantMessageId!))!;
      expect(row.status, MessageStatus.failed);
      expect(
        row.content,
        'Monday: gym. Tuesday\n\n${_l10n.agentRuntimeTurnFailed}',
      );
    });

    test('a failure with no answer text shows only the notice', () async {
      final messages = MessageRepositoryImpl(db);
      final facade = buildHarnessFacade(
        db: db,
        sessions: sessions,
        runs: runs,
        messages: messages,
        conversations: conversations,
        model: ScriptedModel([badRequestReply()]),
        gateway: CountingGateway(),
      );

      final result = await sendAndSettle(facade, 'Plan my week');

      final row = (await messages.getMessage(result.assistantMessageId!))!;
      expect(row.status, MessageStatus.failed);
      expect(row.content, _l10n.agentRuntimeTurnFailed);
    });

    test('a terminal write that changed nothing is logged and retried, so '
        'the row never stays streaming', () async {
      // Agent events reach the support sink only as a field-allowlisted
      // projection, so the full local line is read where it is printed.
      final lines = <String>[];
      final print = debugPrint;
      debugPrint = (message, {wrapWidth}) {
        if (message != null) lines.add(message);
      };
      addTearDown(() => debugPrint = print);
      final messages = _FlakyStatusMessages(db);
      final facade = buildHarnessFacade(
        db: db,
        sessions: sessions,
        runs: runs,
        messages: messages,
        conversations: conversations,
        model: ScriptedModel([badRequestReply()]),
        gateway: CountingGateway(),
      );

      final result = await sendAndSettle(facade, 'Plan my week');

      final row = (await messages.getMessage(result.assistantMessageId!))!;
      expect(messages.failures, 0);
      expect(row.status, MessageStatus.failed);
      expect(row.content, _l10n.agentRuntimeTurnFailed);
      final settle = lines.where(
        (line) => line.contains('phase=visible_row_settle'),
      );
      expect(settle, hasLength(1));
      expect(settle.single, contains('willRetry=true'));
      expect(settle.single, isNot(contains('Plan my week')));
    });
  });
}
