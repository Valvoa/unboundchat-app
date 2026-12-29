// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'package:unboundchat/core/database/tables.dart'
    as tables
    show AttachmentType;
import 'package:unboundchat/features/chat/data/repositories/attachment_repository.dart';
import 'package:unboundchat/features/chat/domain/message_sentinels.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/services/api/model_server_tools.dart';
import '../../services/agent/runtime/facade/runtime_facade_harness.dart';
import 'package:unboundchat/features/chat/data/providers/draft_provider.dart';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_route.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_sender.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/runtime_composer_intent.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/data/models/budget_settings.dart';
import 'package:unboundchat/features/settings/data/repositories/system_prompt_repository.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/app_lifecycle_service.dart';
import 'package:unboundchat/services/chat/chat_streaming_service.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent.dart';
import 'package:unboundchat/services/privacy/privacy_settings_provider.dart';

import '../../../helpers/fake_agent_runtime_facade.dart';
import '../../../helpers/test_app.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_models.dart';
import '../../../helpers/test_provider_overrides.dart';

class _Scroll extends Mock implements ChatScrollController {}

class _Lifecycle extends Mock implements AppLifecycleService {}

class _Files extends Mock implements FilePickerService {}

class _Budget extends BudgetNotifier {
  @override
  BudgetSettings build() => BudgetSettings.defaults;

  @override
  Future<bool> shouldBlockSending() async => false;

  @override
  BudgetWarning? getBudgetWarning() => null;
}

class _Streaming extends ChatStreamingService {
  _Streaming(super.ref);

  @override
  Future<void> triggerTitleGeneration({
    required int conversationId,
    required String userMessage,
    ({UnifiedModel model, Object client})? recipient,
    String? audioPath,
    AiTransferConsentOperation? transferOperation,
    GenerationAdmissionReservation? parentAdmission,
    PrivacyPolicyRequest? privacyPolicy,
    Future<void>? cancellationSignal,
    bool Function()? requestIsCurrent,
  }) async {}
}

void main() {
  late AppDatabase db;
  late FakeAgentRuntimeFacade facade;
  late ChatSender sender;
  late ProviderContainer container;
  late List<({String message, SnackBarKind kind})> snackBars;
  late List<int> announced;
  int? conversationId;

  Future<void> pumpSender(
    WidgetTester tester, {
    List<RuntimeComposerSkill> skills = const [],
    ScriptedModel? runtimeModel,
    UnifiedModel model = testModelGpt4o,
    void Function(String)? recordFeature,
  }) async {
    await initTestPreferences();
    final setup = createTestOverrides();
    db = setup.db;
    addTearDown(db.close);
    facade = FakeAgentRuntimeFacade();
    addTearDown(facade.dispose);
    final realFacade = runtimeModel == null
        ? null
        : buildHarnessFacade(
            db: db,
            sessions: DriftSessionStore(db),
            runs: AgentRunRepository(db),
            messages: MessageRepositoryImpl(db),
            conversations: ConversationRepositoryImpl(db),
            model: runtimeModel,
            gateway: CountingGateway(),
            recordFeature: recordFeature,
          );
    if (realFacade != null) addTearDown(realFacade.dispose);
    snackBars = [];
    announced = [];
    await tester.pumpWidget(
      ProviderScope(
        retry: (retryCount, error) => null,
        overrides: [
          ...setup.overrides.where(
            (override) =>
                override.origin != chatStreamingServiceProvider &&
                override.origin != selectedModelProvider,
          ),
          selectedModelProvider.overrideWithValue(model),
          budgetProvider.overrideWith(_Budget.new),
          agentRuntimeFacadeProvider.overrideWithValue(realFacade ?? facade),
          runtimeComposerSkillsProvider.overrideWith(
            (ref) => Stream.value(skills),
          ),
          chatStreamingServiceProvider.overrideWith((ref) {
            final streaming = _Streaming(ref);
            ref.onDispose(streaming.dispose);
            return streaming;
          }),
        ],
        child: Consumer(
          builder: (context, ref, _) {
            container = ProviderScope.containerOf(context, listen: false);
            // Keep the skills stream subscribed, as the composer does.
            ref.watch(runtimeComposerSkillsProvider);
            sender = ChatSender(
              ref: ref,
              container: container,
              scroll: _Scroll(),
              lifecycle: _Lifecycle(),
              filePicker: _Files(),
              getConversationId: () => conversationId,
              setConversationId: (id) => conversationId = id,
              notifyConversationCreated: announced.add,
              attachStreamingObservers: () {},
              isMounted: () => true,
              showSnackBar:
                  ({
                    required String message,
                    SnackBarKind kind = SnackBarKind.neutral,
                    String? actionLabel,
                    VoidCallback? onAction,
                  }) => snackBars.add((message: message, kind: kind)),
            );
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    await tester.pump();
  }

  Future<bool?> send(
    WidgetTester tester,
    String text, {
    void Function(int)? onAccepted,
  }) async {
    final accepted = await tester.runAsync(
      () => sender.sendText(
        AppLocalizationsEn(),
        text,
        const [],
        onAccepted: onAccepted,
      ),
    );
    await tester.pump();
    return accepted;
  }

  setUp(() => conversationId = null);

  testWidgets('a new chat sends through the facade, not Agent Mode', (
    tester,
  ) async {
    await pumpSender(tester);
    final acceptedIds = <int>[];

    final accepted = await send(
      tester,
      'plan a trip',
      onAccepted: acceptedIds.add,
    );

    expect(accepted, isTrue);
    final request = facade.sends.single;
    expect(request.text, 'plan a trip');
    expect(request.isNewConversation, isTrue);
    expect(request.conversationId, conversationId);
    expect(request.command, isNull);
    expect(request.preloadSkills, isEmpty);
    expect(request.plainWebSearch, isFalse);
    expect(acceptedIds, [conversationId]);
    expect(announced, [conversationId]);
    final row = await tester.runAsync(
      () => (db.select(
        db.conversations,
      )..where((t) => t.id.equals(conversationId!))).getSingle(),
    );
    // Every chat is the agent: there is no Agent Mode lock to set.
    expect(row!.isAgentic, isFalse);
  });

  testWidgets(
    'a new chat reads its persisted default without a list listener',
    (tester) async {
      await pumpSender(tester);
      final prompt = await tester.runAsync(
        () => SystemPromptRepository(db).createPrompt(
          name: 'Default persona',
          content: 'Use these persisted instructions',
          isDefault: true,
        ),
      );

      expect(await send(tester, 'hello'), isTrue);
      final row = await tester.runAsync(
        () => (db.select(
          db.conversations,
        )..where((table) => table.id.equals(conversationId!))).getSingle(),
      );
      expect(row!.systemPromptId, prompt!.id);
    },
  );

  testWidgets('Deep research preloads its skill; typed commands resolve', (
    tester,
  ) async {
    await pumpSender(
      tester,
      skills: const [
        RuntimeComposerSkill(name: 'tracker', description: 'Track'),
      ],
    );
    container.read(runtimeComposerIntentProvider.notifier).state =
        const RuntimeDeepResearchIntent();
    await send(tester, 'compare heat pumps');
    expect(facade.sends.last.preloadSkills, [runtimeDeepResearchSkill]);
    expect(facade.sends.last.text, 'compare heat pumps');

    container.read(runtimeComposerIntentProvider.notifier).state = null;
    await send(tester, '/learn https://example.com');
    expect(facade.sends.last.command, isA<RuntimeLearnCommand>());

    await send(tester, '/tracker 2 coffees');
    final skill = facade.sends.last.command! as RuntimeSkillCommand;
    expect(skill.skillName, 'tracker');
    expect(facade.sends.last.text, '2 coffees');
  });

  testWidgets('unsupported agent model explains tool calling refusal', (
    tester,
  ) async {
    await pumpSender(tester);
    facade.sendResult = (_) =>
        const RuntimeSendResult(status: RuntimeSendStatus.unsupportedModel);
    expect(await send(tester, '/refine'), isFalse);
    expect(
      snackBars.single.message,
      AppLocalizationsEn().agentUnsupportedModelTools,
    );
  });

  testWidgets('a command the runtime cannot run yet says so', (tester) async {
    await pumpSender(tester);
    facade.sendResult = (_) =>
        const RuntimeSendResult(status: RuntimeSendStatus.serviceUnavailable);

    final accepted = await send(tester, '/refine');

    expect(accepted, isFalse);
    expect(
      snackBars.single.message,
      AppLocalizationsEn().runtimeComposerCommandUnavailable,
    );
  });

  testWidgets('the plain web toggle rides only on tool-less models', (
    tester,
  ) async {
    await pumpSender(tester);
    container.read(runtimePlainWebSearchProvider.notifier).state = true;

    facade.route = RuntimeRoute.v2Plain;
    await send(tester, 'news today');
    expect(facade.sends.last.plainWebSearch, isTrue);

    facade.route = RuntimeRoute.v2Agent;
    await send(tester, 'news today');
    expect(facade.sends.last.plainWebSearch, isFalse);
  });

  for (final webToggle in [true, false]) {
    testWidgets('real send classifies web activity with toggle $webToggle', (
      tester,
    ) async {
      final features = <String>[];
      final model = ScriptedModel([
        textReply('Search answer'),
      ], serverActivity: const ModelServerToolActivity(count: 1, queries: []));
      await pumpSender(
        tester,
        runtimeModel: model,
        model: UnifiedModel(
          id: 'search-model',
          name: 'Search model',
          provider: ApiProviderType.openRouter,
          supportsTools: !webToggle,
        ),
        recordFeature: features.add,
      );
      container.read(runtimePlainWebSearchProvider.notifier).state = webToggle;
      expect(await send(tester, 'news today'), isTrue);
      await tester.runAsync(
        () => container
            .read(agentRuntimeFacadeProvider)
            .watchTurn(conversationId!)
            .firstWhere(
              (state) => !state.active && state.lastStopReason != null,
            ),
      );
      expect(snackBars, isEmpty);
      expect(model.webSearchRequests, [webToggle]);
      expect(features.where((key) => key.startsWith('tool_web_')), [
        webToggle ? 'tool_web_asked' : 'tool_web_auto',
      ]);
    });
  }

  testWidgets('Private chat picked in a new chat is stored before the turn', (
    tester,
  ) async {
    await pumpSender(tester);
    container.read(runtimePendingPrivateChatProvider.notifier).state = true;

    await send(tester, 'keep this private');

    final row = await tester.runAsync(
      () => (db.select(
        db.conversations,
      )..where((t) => t.id.equals(conversationId!))).getSingle(),
    );
    expect(
      AgentChatSettingsOverride.decode(row!.agentSettings).privateChat,
      true,
    );
    expect(container.read(runtimePendingPrivateChatProvider), isFalse);
  });

  testWidgets('typing during a running turn steers it', (tester) async {
    await pumpSender(tester);
    final existing = await tester.runAsync(() => insertTestConversation(db));
    conversationId = existing!.id;
    facade.activeTurns.add(existing.id);

    final accepted = await send(tester, 'use metric units');

    expect(accepted, isTrue);
    expect(facade.sends, isEmpty);
    expect(facade.steers.single.text, 'use metric units');

    // Commands and files wait for the turn to finish.
    final refused = await send(tester, '/refine');
    expect(refused, isFalse);
    expect(facade.steers, hasLength(1));
    expect(
      snackBars.last.message,
      AppLocalizationsEn().runtimeComposerSteerTextOnly,
    );
  });

  testWidgets('a steer that misses the turn is sent as a new turn', (
    tester,
  ) async {
    await pumpSender(tester);
    final existing = await tester.runAsync(() => insertTestConversation(db));
    conversationId = existing!.id;
    facade.activeTurns.add(existing.id);
    facade.steerResult = false;

    final accepted = await send(tester, 'late note');

    expect(accepted, isTrue);
    expect(facade.steers, hasLength(1));
    expect(facade.sends.single.text, 'late note');
  });

  group('edit and regenerate', () {
    Future<({int user, int reply})> seedTurn(
      WidgetTester tester, {
      required bool usedTools,
    }) async {
      final seeded = await tester.runAsync(() async {
        final conversation = await insertTestConversation(db);
        final user = await insertTestMessage(
          db,
          conversationId: conversation.id,
          content: 'first',
          requestMetadata: '{"agentRuntimeVersion":2,"modelKey":"m"}',
        );
        final reply = await insertTestMessage(
          db,
          conversationId: conversation.id,
          content: 'answer',
          role: MessageRole.assistant,
          requestMetadata: '{"agentRuntimeVersion":2,"agentRunSyncId":"r1"}',
        );
        final store = DriftSessionStore(db);
        final session = await store.openChatSession(conversation.id);
        await store.append(session.id, [
          SessionMessageDraft(
            role: SessionRole.user,
            kind: SessionMessageKind.normal,
            content: const [SessionTextPart('first')],
            chatMessageId: user.id,
          ),
          if (usedTools) ...[
            const SessionMessageDraft(
              role: SessionRole.assistant,
              kind: SessionMessageKind.normal,
              content: [SessionTextPart('')],
              toolCalls: [
                SessionToolCall(
                  id: 'c1',
                  name: 'write_file',
                  argumentsJson: '{}',
                ),
              ],
            ),
            const SessionMessageDraft(
              role: SessionRole.tool,
              kind: SessionMessageKind.normal,
              content: [SessionTextPart('ok')],
              toolCallId: 'c1',
              toolName: 'write_file',
            ),
          ],
          SessionMessageDraft(
            role: SessionRole.assistant,
            kind: SessionMessageKind.normal,
            content: const [SessionTextPart('answer')],
            chatMessageId: reply.id,
          ),
        ]);
        conversationId = conversation.id;
        return (user: user.id, reply: reply.id);
      });
      return seeded!;
    }

    for (final status in [
      RuntimeSendStatus.blockedBudget,
      RuntimeSendStatus.serviceUnavailable,
      RuntimeSendStatus.blockedConsent,
      RuntimeSendStatus.persistenceFailed,
    ]) {
      testWidgets('refused edit preserves exact history: ${status.name}', (
        tester,
      ) async {
        await pumpSender(tester);
        final turn = await seedTurn(tester, usedTools: false);
        final before = await tester.runAsync(
          () async => (
            messages: await db.select(db.messages).get(),
            transcript: await db.select(db.agentSessionMessages).get(),
            sessions: await db.select(db.agentSessions).get(),
          ),
        );
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        facade.sendResult = (_) => RuntimeSendResult(status: status);

        final accepted = await tester.runAsync(
          () => sender.sendText(
            AppLocalizationsEn(),
            'synthetic edited prompt',
            const [],
            resendUserMessageId: turn.user,
          ),
        );
        await tester.pump();

        expect(accepted, isFalse);
        expect(facade.sends, hasLength(1));
        await tester.runAsync(() async {
          expect(await db.select(db.messages).get(), before!.messages);
          expect(
            await db.select(db.agentSessionMessages).get(),
            before.transcript,
          );
          expect(await db.select(db.agentSessions).get(), before.sessions);
          final store = DriftSessionStore(db);
          final session = (await store.getChatSession(conversationId!))!;
          await store.importChatHistory(session.id, conversationId!);
          expect(
            await db.select(db.agentSessionMessages).get(),
            before.transcript,
          );
        });
        expect(
          logs.join('\n'),
          contains('agent.runtime_composer_send.blocked'),
        );
        expect(logs.join('\n'), isNot(contains('synthetic edited prompt')));
      });
    }

    testWidgets('an accepted tool-free replacement retires its UI suffix', (
      tester,
    ) async {
      await pumpSender(tester);
      final turn = await seedTurn(tester, usedTools: false);
      facade.sendResult = (request) async {
        // The runtime owns acceptance. The sender must hand it an intact
        // prompt and transcript, then retire the visible suffix on success.
        expect((await db.select(db.messages).get()).first.content, 'first');
        final store = DriftSessionStore(db);
        final session = (await store.getChatSession(request.conversationId))!;
        expect(await store.activeMessages(session.id), hasLength(2));
        await container
            .read(messageRepositoryProvider)
            .prepareUserMessageForResend(
              conversationId: request.conversationId,
              userMessageId: request.existingUserMessageId!,
              content: request.text,
              tokenCount: (request.text.length / 4).ceil(),
            );
        await store.rewindAfter(session.id, 0);
        final placeholder = await insertTestMessage(
          db,
          conversationId: request.conversationId,
          content: '',
          role: MessageRole.assistant,
          status: MessageStatus.streaming,
        );
        return RuntimeSendResult(
          status: RuntimeSendStatus.started,
          userMessageId: request.existingUserMessageId,
          assistantMessageId: placeholder.id,
        );
      };

      final accepted = await tester.runAsync(
        () => sender.sendText(
          AppLocalizationsEn(),
          'first, edited',
          const [],
          resendUserMessageId: turn.user,
        ),
      );
      await tester.pump();

      expect(accepted, isTrue);
      final request = facade.sends.single;
      expect(request.existingUserMessageId, turn.user);
      expect(request.text, 'first, edited');
      final rows = await tester.runAsync(
        () =>
            (db.select(db.messages)
                  ..where((t) => t.conversationId.equals(conversationId!))
                  ..where((t) => t.isDeleted.equals(false)))
                .get(),
      );
      // The edited user row stays; the old answer is gone.
      expect(rows!.map((m) => m.id), isNot(contains(turn.reply)));
      expect(
        rows.firstWhere((m) => m.id == turn.user).content,
        'first, edited',
      );
      final store = DriftSessionStore(db);
      final session = await tester.runAsync(
        () => store.getChatSession(conversationId!),
      );
      final active = await tester.runAsync(
        () => store.activeMessages(session!.id),
      );
      expect(active, isEmpty);
    });

    testWidgets('a turn that used tools cannot be replayed', (tester) async {
      await pumpSender(tester);
      final turn = await seedTurn(tester, usedTools: true);

      final accepted = await tester.runAsync(
        () => sender.sendText(
          AppLocalizationsEn(),
          'again',
          const [],
          resendUserMessageId: turn.user,
        ),
      );
      await tester.pump();

      expect(accepted, isFalse);
      expect(facade.sends, isEmpty);
      expect(
        snackBars.single.message,
        AppLocalizationsEn().runtimeComposerResendUsedTools,
      );
    });

    Future<({int user, int reply, String path})> seedFileTurn(
      WidgetTester tester, {
      tables.AttachmentType type = tables.AttachmentType.image,
      bool failed = false,
    }) async {
      final seeded = await tester.runAsync(() async {
        final dir = Directory.systemTemp.createTempSync('resend_files');
        addTearDown(() => dir.deleteSync(recursive: true));
        final file = File('${dir.path}/photo.png')..writeAsBytesSync([1, 2]);
        final conversation = await insertTestConversation(db);
        final user = await insertTestMessage(
          db,
          conversationId: conversation.id,
          content: agentAttachmentOnlyMessageSentinel,
          requestMetadata: '{"agentRuntimeVersion":2,"modelKey":"m"}',
        );
        await AttachmentRepository(db).createAttachment(
          messageId: user.id,
          filePath: file.path,
          fileName: 'photo.png',
          type: type,
          fileSize: 2,
          mimeType: 'image/png',
        );
        final reply = await insertTestMessage(
          db,
          conversationId: conversation.id,
          content: failed ? 'The turn failed. Try again.' : 'a photo',
          role: MessageRole.assistant,
          status: failed ? MessageStatus.failed : MessageStatus.sent,
          requestMetadata: '{"agentRuntimeVersion":2,"agentRunSyncId":"r1"}',
        );
        final store = DriftSessionStore(db);
        final session = await store.openChatSession(conversation.id);
        await store.append(session.id, [
          SessionMessageDraft(
            role: SessionRole.user,
            kind: SessionMessageKind.normal,
            content: const [SessionTextPart('')],
            chatMessageId: user.id,
          ),
          if (!failed)
            SessionMessageDraft(
              role: SessionRole.assistant,
              kind: SessionMessageKind.normal,
              content: const [SessionTextPart('a photo')],
              chatMessageId: reply.id,
            ),
        ]);
        conversationId = conversation.id;
        return (user: user.id, reply: reply.id, path: file.path);
      });
      return seeded!;
    }

    for (final edited in [false, true]) {
      testWidgets(
        '${edited ? 'Edit' : 'Regenerate'} sends the saved photo again',
        (tester) async {
          await pumpSender(tester);
          final turn = await seedFileTurn(tester);
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);

          final accepted = await tester.runAsync(
            () => sender.sendText(
              AppLocalizationsEn(),
              edited ? 'what is this?' : agentAttachmentOnlyMessageSentinel,
              const [],
              resendUserMessageId: turn.user,
            ),
          );
          await tester.pump();

          expect(accepted, isTrue);
          final request = facade.sends.single;
          expect(request.existingUserMessageId, turn.user);
          // The stored placeholder of a photo-only turn is not sent as text.
          expect(request.text, edited ? 'what is this?' : isEmpty);
          expect(
            request.attachments.map(
              (input) => (
                input.sourcePath,
                input.fileName,
                input.mimeType,
                input.isImage,
              ),
            ),
            [(turn.path, 'photo.png', 'image/png', true)],
          );
          expect(logs.join('\n'), isNot(contains('reason=attachments')));
        },
      );
    }

    testWidgets('Retry of a failed answer sends the saved photo again', (
      tester,
    ) async {
      await pumpSender(tester);
      final turn = await seedFileTurn(tester, failed: true);
      final failed = await tester.runAsync(
        () => MessageRepositoryImpl(db).getMessage(turn.reply),
      );

      await tester.runAsync(
        () => sender.retryMessage(AppLocalizationsEn(), failed!),
      );
      await tester.pump();

      expect(facade.resumes, isEmpty);
      final request = facade.sends.single;
      expect(request.existingUserMessageId, turn.user);
      expect(request.attachments.single.sourcePath, turn.path);
      expect(snackBars, isEmpty);
    });

    testWidgets('a turn with a voice recording is still not replayed', (
      tester,
    ) async {
      await pumpSender(tester);
      final turn = await seedFileTurn(
        tester,
        type: tables.AttachmentType.audio,
      );

      final accepted = await tester.runAsync(
        () => sender.sendText(
          AppLocalizationsEn(),
          'again',
          const [],
          resendUserMessageId: turn.user,
        ),
      );
      await tester.pump();

      expect(accepted, isFalse);
      expect(facade.sends, isEmpty);
      expect(
        snackBars.single.message,
        AppLocalizationsEn().messageResendUnsupportedAttachments,
      );
    });

    testWidgets('a saved photo is not resent to a model without vision', (
      tester,
    ) async {
      await pumpSender(tester, model: testModelReasoning);
      final turn = await seedFileTurn(tester);

      final accepted = await tester.runAsync(
        () => sender.sendText(
          AppLocalizationsEn(),
          'again',
          const [],
          resendUserMessageId: turn.user,
        ),
      );
      await tester.pump();

      expect(accepted, isFalse);
      expect(facade.sends, isEmpty);
      expect(
        snackBars.single.message,
        AppLocalizationsEn().fileTypeNotSupported('o3-mini', 'photo.png'),
      );
    });

    testWidgets('a saved file that is gone is not resent', (tester) async {
      await pumpSender(tester);
      final turn = await seedFileTurn(tester);
      File(turn.path).deleteSync();

      final accepted = await tester.runAsync(
        () => sender.sendText(
          AppLocalizationsEn(),
          'again',
          const [],
          resendUserMessageId: turn.user,
        ),
      );
      await tester.pump();

      expect(accepted, isFalse);
      expect(facade.sends, isEmpty);
      expect(
        snackBars.single.message,
        AppLocalizationsEn().attachmentsNoLongerAvailable('photo.png'),
      );
    });

    Future<Message> seedFailedToolTurn(
      WidgetTester tester, {
      required bool resumable,
    }) async {
      final seeded = await tester.runAsync(() async {
        final conversation = await insertTestConversation(db);
        final user = await insertTestMessage(
          db,
          conversationId: conversation.id,
          content: 'look it up',
          requestMetadata: '{"agentRuntimeVersion":2,"modelKey":"m"}',
        );
        final reply = await insertTestMessage(
          db,
          conversationId: conversation.id,
          content: 'The turn failed. Try again.',
          role: MessageRole.assistant,
          status: MessageStatus.failed,
          requestMetadata: '{"agentRuntimeVersion":2,"agentRunSyncId":"r1"}',
        );
        final store = DriftSessionStore(db);
        final session = await store.openChatSession(conversation.id);
        await store.append(session.id, [
          SessionMessageDraft(
            role: SessionRole.user,
            kind: SessionMessageKind.normal,
            content: const [SessionTextPart('look it up')],
            chatMessageId: user.id,
          ),
          const SessionMessageDraft(
            role: SessionRole.assistant,
            kind: SessionMessageKind.normal,
            content: [SessionTextPart('')],
            toolCalls: [
              SessionToolCall(
                id: 'c1',
                name: 'skill_view',
                argumentsJson: '{}',
              ),
            ],
          ),
          const SessionMessageDraft(
            role: SessionRole.tool,
            kind: SessionMessageKind.normal,
            content: [SessionTextPart('ok')],
            toolCallId: 'c1',
            toolName: 'skill_view',
          ),
        ]);
        if (resumable) {
          await store.patchSession(
            session.id,
            const AgentSessionStatePatch(
              stateUpdates: {'interruptedRunSyncId': 'r1'},
            ),
          );
        }
        conversationId = conversation.id;
        return reply;
      });
      return seeded!;
    }

    testWidgets('Retry continues a failed turn that used tools', (
      tester,
    ) async {
      await pumpSender(tester);
      final failed = await seedFailedToolTurn(tester, resumable: true);
      container
          .read(draftProvider.notifier)
          .updateDraft(conversationId.toString(), 'look it up');
      await tester.pump();

      await tester.runAsync(
        () => sender.retryMessage(AppLocalizationsEn(), failed),
      );
      await tester.pump();

      expect(
        container
            .read(draftProvider.notifier)
            .getDraft(conversationId.toString()),
        isEmpty,
      );
      expect(facade.resumes, [conversationId]);
      expect(facade.sends, isEmpty);
      expect(snackBars, isEmpty);
      final rows = await tester.runAsync(
        () => (db.select(
          db.messages,
        )..where((t) => t.conversationId.equals(conversationId!))).get(),
      );
      // Nothing is deleted or rewritten before the runtime takes over.
      expect(rows!.map((m) => m.id), contains(failed.id));
      expect(rows.every((m) => !m.isDeleted), isTrue);
    });

    testWidgets('Retry leaves a different composer draft alone', (
      tester,
    ) async {
      await pumpSender(tester);
      final failed = await seedFailedToolTurn(tester, resumable: true);
      container
          .read(draftProvider.notifier)
          .updateDraft(conversationId.toString(), 'A new question');
      await tester.pump();
      await tester.runAsync(
        () => sender.retryMessage(AppLocalizationsEn(), failed),
      );
      await tester.pump();
      expect(
        container
            .read(draftProvider.notifier)
            .getDraft(conversationId.toString()),
        'A new question',
      );
      expect(facade.resumes, [conversationId]);
    });

    testWidgets('a refused continuation says why', (tester) async {
      await pumpSender(tester);
      final failed = await seedFailedToolTurn(tester, resumable: true);
      facade.resumeResult = const RuntimeSendResult(
        status: RuntimeSendStatus.serviceUnavailable,
      );

      await tester.runAsync(
        () => sender.retryMessage(AppLocalizationsEn(), failed),
      );
      await tester.pump();

      expect(facade.resumes, [conversationId]);
      expect(
        snackBars.single.message,
        AppLocalizationsEn().agentUnsupportedModelServiceUnavailable,
      );
    });

    testWidgets(
      'a failed tool turn with nothing to continue is still not replayed',
      (tester) async {
        await pumpSender(tester);
        final failed = await seedFailedToolTurn(tester, resumable: false);

        await tester.runAsync(
          () => sender.retryMessage(AppLocalizationsEn(), failed),
        );
        await tester.pump();

        expect(facade.resumes, isEmpty);
        expect(facade.sends, isEmpty);
        expect(
          snackBars.single.message,
          AppLocalizationsEn().runtimeComposerResendUsedTools,
        );
      },
    );

    test('v2 rows are replayable at the transcript level', () {
      Message row(int id, String? metadata) => Message(
        id: id,
        conversationId: 1,
        role: MessageRole.assistant,
        content: 'x',
        status: MessageStatus.sent,
        createdAt: DateTime(2026),
        requestMetadata: metadata,
        isDeleted: false,
        webSearchUsed: false,
        pendingSync: false,
        localRevision: 0,
      );
      expect(
        isReplayableChatSuffix([
          row(1, jsonEncode({'agentRuntimeVersion': 2, 'agentRunSyncId': 'r'})),
        ], 0),
        isTrue,
      );
      expect(
        isReplayableChatSuffix([
          row(1, jsonEncode({'agentModeVersion': 1, 'agentRunSyncId': 'r'})),
        ], 0),
        isFalse,
      );
    });
  });
}
