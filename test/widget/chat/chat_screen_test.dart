// SPDX-License-Identifier: MIT
import '../../helpers/free_tier_test_defaults.dart';
import 'dart:async';

import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:flutter/material.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:mocktail/mocktail.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/core/database/tables.dart'
    show AttachmentType, MessageRole, MessageStatus;
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/features/agent/data/providers/agent_engagement_provider.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_history_sheet.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_search_bar.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_key_setup_strip.dart';
import 'package:unboundchat/features/settings/presentation/screens/api_key_setup_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/jump_to_latest_button.dart';
import 'package:unboundchat/shared/widgets/app_feedback.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/composer_card_frame.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/chat/chat_streaming_service.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/free_tier/free_tier_service.dart';
import 'package:unboundchat/services/free_tier/free_tier_providers.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/sync/sync_unlock_state.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';

import '../../helpers/mock_services.dart';
import '../../helpers/fake_agent_runtime_facade.dart';
import '../../helpers/fake_streaming.dart';
import '../../helpers/deployment_fixtures.dart';
import '../../helpers/test_app.dart';
import '../../helpers/android_edge_to_edge.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';

class _FailedPages extends PaginatedMessagesNotifier {
  _FailedPages(super.conversationId, this.failure);
  final Object failure;

  @override
  PaginatedMessagesState build() => PaginatedMessagesState(
    hasMoreMessages: false,
    error: AsyncError<void>(failure, StackTrace.current),
  );
}

void main() {
  testWidgets('dismissed queued send notice closes when it becomes visible', (
    tester,
  ) async {
    late BuildContext feedbackContext;
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: Builder(
            builder: (context) {
              feedbackContext = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );
    final first = AppFeedback.transient(feedbackContext, message: 'First');
    await tester.pumpAndSettle();
    final queued = AppFeedback.transient(feedbackContext, message: 'Queued');
    queued();
    queued();
    first();
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);
  });

  group('ChatScreen', () {
    late AppDatabase db;
    late List<Override> overrides;
    late MockChatStreamingService streamingService;

    setUp(() async {
      await initTestPreferences(
        values: {'last_used_model_key': testModelGpt4o.uniqueKey},
      );
      streamingService = MockChatStreamingService();
      final result = createTestOverrides(
        chatStreamingService: streamingService,
      );
      overrides = result.overrides;
      db = result.db;
      await setupFakeStreamingResponse(
        streamingService,
        MessageRepositoryImpl(db),
        responseContent: 'Regenerated response',
      );
    });

    tearDown(() async {
      await db.close();
    });

    String composerText(WidgetTester tester) => tester
        .widget<TextField>(find.byKey(const ValueKey(ScenarioKeys.chatInput)))
        .controller!
        .text;

    Widget buildSubject({
      int? conversationId,
      List<Message> messages = const [],
      Object? messagesError,
      Stream<List<Message>> Function()? transcriptSource,
      int? scrollToMessageId,
      String? highlightSearchQuery,
      bool desktopEmbedded = false,
      double sidebarWidth = 0,
      TextDirection? direction,
      EdgeInsets? insets,
      Stream<NetworkStatus>? connectivity,
    }) {
      Widget child = ChatScreen(
        conversationId: conversationId,
        scrollToMessageId: scrollToMessageId,
        highlightSearchQuery: highlightSearchQuery,
        desktopEmbedded: desktopEmbedded,
      );
      if (desktopEmbedded) {
        child = Scaffold(
          body: Row(
            children: [
              if (sidebarWidth > 0) SizedBox(width: sidebarWidth),
              Expanded(child: child),
            ],
          ),
        );
      }
      if (direction != null) {
        child = Directionality(textDirection: direction, child: child);
      }
      if (insets != null) {
        child = androidEdgeToEdge(child: child, insets: insets);
      }
      return createTestApp(
        overrides: <Override>[
          ...overrides.where(
            (override) =>
                connectivity == null ||
                override.origin != connectivityStreamProvider,
          ),
          ...streamOverrides(),
          if (connectivity != null)
            connectivityStreamProvider.overrideWith((_) => connectivity),
          if (conversationId != null)
            messagesProvider(conversationId).overrideWith(
              (_) => transcriptSource?.call() ?? Stream.value(messages),
            ),
          if (conversationId != null && messagesError != null)
            paginatedMessagesProvider(
              conversationId,
            ).overrideWith(() => _FailedPages(conversationId, messagesError)),
          if (conversationId != null)
            liveConversationProvider(conversationId).overrideWith(
              (_) => Stream.fromFuture(
                (db.select(db.conversations)
                      ..where((row) => row.id.equals(conversationId)))
                    .getSingleOrNull(),
              ),
            ),
        ],
        child: child,
      );
    }

    /// Pump enough frames for Stream.value() to propagate through
    /// Riverpod's rebuild cycle without hanging on animations.
    Future<void> pumpFrames(WidgetTester tester) async {
      for (int i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    void testChatWidgets(String description, WidgetTesterCallback callback) {
      testWidgets(description, (tester) async {
        try {
          await callback(tester);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 1));
          // The trace writer belongs to this database and owns a daily timer.
          // Close it before testWidgets checks for leaked timers.
          await tester.runAsync(db.close);
        }
      });
    }

    testChatWidgets('opening run history records the fixed inbox counter', (
      tester,
    ) async {
      final features = <String>[];
      overrides.add(agentEngagementProvider.overrideWithValue(features.add));
      final conversation = await insertTestConversation(db);
      await tester.pumpWidget(buildSubject(conversationId: conversation.id));
      await pumpFrames(tester);
      await tester.tap(find.byIcon(AppIcons.moreVert));
      await tester.pumpAndSettle();
      await tester.tap(find.text(AppLocalizationsEn().agentRunHistoryMenu));
      await pumpFrames(tester);
      expect(find.byType(AgentRunHistorySheet), findsOneWidget);
      expect(features, ['run_inbox_opened']);
    });

    testChatWidgets('message list read error writes a safe event', (
      tester,
    ) async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final conversation = await insertTestConversation(db);
      await tester.pumpWidget(
        buildSubject(
          conversationId: conversation.id,
          messagesError: StateError('private message text'),
        ),
      );
      await pumpFrames(tester);
      expect(
        lines,
        contains(
          allOf(
            contains('event=chat.message_list_load.failed'),
            contains('errorType=StateError'),
            contains('errorCode=async_read_failed'),
          ),
        ),
      );
      expect(lines.join(), isNot(contains('private message text')));
    });

    for (final closeFind in [false, true]) {
      testChatWidgets('Retry reloads the expanded transcript with Find '
          '${closeFind ? "closed" : "open"}', (tester) async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final conversation = await insertTestConversation(db);
        final message = await insertTestMessage(
          db,
          conversationId: conversation.id,
          content: 'Recovered full transcript',
        );
        var reads = 0;
        await tester.pumpWidget(
          buildSubject(
            conversationId: conversation.id,
            // The initial search target admits the full transcript, as Find does.
            highlightSearchQuery: 'Recovered',
            scrollToMessageId: message.id,
            transcriptSource: () {
              reads++;
              return reads == 1
                  ? Stream<List<Message>>.error(
                      StateError('private read failure'),
                    )
                  : Stream.value([message]);
            },
          ),
        );
        await pumpFrames(tester);
        expect(reads, 1);
        expect(find.byType(ConversationSearchBar), findsOneWidget);
        if (closeFind) {
          tester
              .widget<ConversationSearchBar>(find.byType(ConversationSearchBar))
              .onClose();
          await pumpFrames(tester);
          expect(find.byType(ConversationSearchBar), findsNothing);
        }
        expect(
          lines,
          contains(
            allOf(
              contains('event=chat.message_list_load.failed'),
              contains('errorCode=async_read_failed'),
            ),
          ),
        );
        expect(lines.join(), isNot(contains('private read failure')));
        await tester.tap(find.text(AppLocalizationsEn().retry));
        await pumpFrames(tester);
        expect(reads, 2);
        expect(find.text(message.content), findsWidgets);
        expect(find.text(AppLocalizationsEn().retry), findsNothing);
        expect(
          find.byType(ConversationSearchBar),
          closeFind ? findsNothing : findsOneWidget,
        );
      });
    }

    testChatWidgets(
      'chat composer clears Android navigation and cutout insets',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(412, 892);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);
        const insets = EdgeInsets.fromLTRB(18, 48, 0, 48);

        await tester.pumpWidget(buildSubject(insets: insets));
        await pumpFrames(tester);

        expectInsideAndroidSafeRect(
          tester,
          find.byType(TextField),
          insets: insets,
        );
      },
    );

    testChatWidgets('blank chat first send starts a v2 session', (
      tester,
    ) async {
      final facade = FakeAgentRuntimeFacade();
      addTearDown(facade.dispose);
      overrides.add(agentRuntimeFacadeProvider.overrideWithValue(facade));
      await tester.pumpWidget(buildSubject());
      await pumpFrames(tester);
      final composer = tester.widget<ChatInput>(find.byType(ChatInput));
      expect(composer.enabled, isTrue);
      expect(composer.modelSelected, isTrue);
      await tester.enterText(
        find.byKey(const ValueKey(ScenarioKeys.chatInput)),
        'First prompt',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey(ScenarioKeys.chatSendButton)));
      for (var i = 0; i < 30 && facade.sends.isEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(facade.sends, hasLength(1));
      final request = facade.sends.single;
      expect(request.text, 'First prompt');
      expect(request.isNewConversation, isTrue);
      expect(request.conversationId, greaterThan(0));
      await pumpFrames(tester);
      expect(
        tester.widget<ChatInput>(find.byType(ChatInput)).conversationId,
        request.conversationId,
      );
    });

    for (final recoverNetwork in [false, true]) {
      testChatWidgets(
        'send notice clears ${recoverNetwork ? "on reconnect" : "on timeout"}',
        (tester) async {
          final network = StreamController<NetworkStatus>.broadcast();
          addTearDown(network.close);
          final facade = FakeAgentRuntimeFacade();
          addTearDown(facade.dispose);
          facade.sendResult = (_) => const RuntimeSendResult(
            status: RuntimeSendStatus.persistenceFailed,
          );
          overrides.addAll([
            agentRuntimeFacadeProvider.overrideWithValue(facade),
          ]);
          await tester.pumpWidget(buildSubject(connectivity: network.stream));
          network.add(NetworkStatus.offline);
          await pumpFrames(tester);
          await tester.enterText(
            find.byKey(const ValueKey(ScenarioKeys.chatInput)),
            'Offline prompt',
          );
          await tester.pump();
          await tester.tap(
            find.byKey(const ValueKey(ScenarioKeys.chatSendButton)),
          );
          for (var i = 0; i < 30 && facade.sends.isEmpty; i++) {
            await tester.pump(const Duration(milliseconds: 50));
          }
          await pumpFrames(tester);
          expect(find.byType(MaterialBanner), findsNothing);
          expect(find.byType(SnackBar), findsOneWidget);
          // Finish the entrance and its next build, which starts the timer.
          await tester.pump(const Duration(seconds: 1));
          await tester.pump();
          if (recoverNetwork) network.add(NetworkStatus.online);
          await tester.pump(
            recoverNetwork
                ? const Duration(milliseconds: 1)
                : const Duration(seconds: 5),
          );
          await tester.pump(const Duration(seconds: 1));
          expect(find.byType(SnackBar), findsNothing);
        },
      );
    }

    testChatWidgets('new chat renders without crash', (tester) async {
      await tester.pumpWidget(buildSubject());
      await pumpFrames(tester);
      expect(find.byType(ChatScreen), findsOneWidget);
    });

    testChatWidgets('input field is visible', (tester) async {
      await tester.pumpWidget(buildSubject());
      await pumpFrames(tester);
      expect(find.byType(TextField), findsWidgets);
    });

    testChatWidgets('send button area exists when input is empty', (
      tester,
    ) async {
      await tester.pumpWidget(buildSubject());
      await pumpFrames(tester);

      final textFields = find.byType(TextField);
      expect(textFields, findsWidgets);
    });

    testChatWidgets('existing conversation loads messages', (tester) async {
      final conv = await insertTestConversation(db, title: 'Test Chat');
      final msg1 = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: 'Hello!',
      );
      final msg2 = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: 'Hi there!',
        role: MessageRole.assistant,
      );

      await tester.pumpWidget(
        buildSubject(conversationId: conv.id, messages: [msg1, msg2]),
      );
      await pumpFrames(tester);
      expect(find.text('Hello!'), findsOneWidget);
      expect(find.text('Hi there!'), findsOneWidget);
    });

    testChatWidgets('older search hit loads its page and becomes visible', (
      tester,
    ) async {
      final conv = await insertTestConversation(db, title: 'Long chat');
      late int targetId;
      for (var i = 0; i < 500; i++) {
        final message = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: i == 10 ? 'Older search hit' : 'Message $i',
        );
        if (i == 10) targetId = message.id;
      }

      await tester.pumpWidget(
        buildSubject(conversationId: conv.id, scrollToMessageId: targetId),
      );
      final container = ProviderScope.containerOf(
        tester.element(find.byType(ChatScreen)),
      );
      for (
        var i = 0;
        i < 60 && find.text('Older search hit').evaluate().isEmpty;
        i++
      ) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      final page = container.read(paginatedMessagesProvider(conv.id));
      expect(page.messages.any((message) => message.id == targetId), isTrue);
      expect(find.text('Older search hit'), findsOneWidget);
      final center = tester.getCenter(find.text('Older search hit'));
      expect(center.dy, inInclusiveRange(100, 500));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 150));
    });

    testChatWidgets(
      'interrupted assistant keeps partial content and offers regeneration',
      (tester) async {
        final l10n = AppLocalizationsEn();
        final conv = await insertTestConversation(
          db,
          title: 'Interrupted Chat',
        );
        final user = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: 'Finish this answer',
        );
        final assistant = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: 'Partial answer that was preserved',
          role: MessageRole.assistant,
          status: MessageStatus.interrupted,
        );

        await tester.pumpWidget(
          buildSubject(conversationId: conv.id, messages: [user, assistant]),
        );
        await pumpFrames(tester);

        final assistantBubble = find.byKey(ValueKey(assistant.id));
        expect(
          find.descendant(
            of: assistantBubble,
            matching: find.text('Partial answer that was preserved'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: assistantBubble,
            matching: find.text(l10n.responseInterrupted),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: assistantBubble,
            matching: find.text(l10n.regenerate),
          ),
          findsOneWidget,
        );
      },
    );

    testChatWidgets('Edit opens a prefilled editor with exact suffix warning', (
      tester,
    ) async {
      final conv = await insertTestConversation(db, title: 'Edit Chat');
      final user = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: 'Original prompt',
      );
      final assistant = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: 'Original response',
        role: MessageRole.assistant,
      );

      await tester.pumpWidget(
        buildSubject(conversationId: conv.id, messages: [user, assistant]),
      );
      await pumpFrames(tester);
      ProviderScope.containerOf(
            tester.element(find.byType(ChatScreen)),
          ).read(selectedModelKeyProvider.notifier).state =
          testModelGpt4o.uniqueKey;
      await pumpFrames(tester);
      final editAction = find.descendant(
        of: find.byKey(ValueKey(user.id)),
        matching: find.text('Edit'),
      );
      expect(editAction, findsOneWidget);
      await tester.tap(editAction);
      await pumpFrames(tester);

      final editor = tester.widget<TextField>(
        find.byKey(const ValueKey('edit-message-field')),
      );
      expect(editor.controller!.text, 'Original prompt');
      expect(
        find.text('Later messages that will be removed: 1.'),
        findsOneWidget,
      );
      expect(find.text('Save & resend'), findsOneWidget);

      await tester.tap(find.text('Cancel'));
      await pumpFrames(tester);
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byKey(const ValueKey('edit-message-field')), findsNothing);
    });

    for (final regenerate in [false, true]) {
      testChatWidgets(
        regenerate
            ? 'a refused Regenerate leaves the composer draft unchanged'
            : 'a refused edit adds its text below the composer draft',
        (tester) async {
          final conv = await insertTestConversation(db, title: 'Refused');
          final user = await insertTestMessage(
            db,
            conversationId: conv.id,
            content: 'Original prompt',
          );
          final assistant = await insertTestMessage(
            db,
            conversationId: conv.id,
            content: 'Original response',
            role: MessageRole.assistant,
          );
          final facade = FakeAgentRuntimeFacade();
          addTearDown(facade.dispose);
          facade.sendResult = (_) async =>
              const RuntimeSendResult(status: RuntimeSendStatus.blockedBudget);
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          overrides.add(agentRuntimeFacadeProvider.overrideWithValue(facade));
          await tester.pumpWidget(
            createTestApp(
              overrides: [...overrides, ...streamOverrides()],
              child: ChatScreen(conversationId: conv.id),
            ),
          );
          await pumpFrames(tester);
          ProviderScope.containerOf(
                tester.element(find.byType(ChatScreen)),
              ).read(selectedModelKeyProvider.notifier).state =
              testModelGpt4o.uniqueKey;
          await pumpFrames(tester);
          await tester.enterText(
            find.byKey(const ValueKey(ScenarioKeys.chatInput)),
            'Draft',
          );
          FocusManager.instance.primaryFocus?.unfocus();
          await pumpFrames(tester);

          if (regenerate) {
            await tester.tap(
              find.descendant(
                of: find.byKey(ValueKey(assistant.id)),
                matching: find.text('Regenerate'),
              ),
            );
          } else {
            await tester.tap(
              find.descendant(
                of: find.byKey(ValueKey(user.id)),
                matching: find.text('Edit'),
              ),
            );
            await pumpFrames(tester);
            await tester.enterText(
              find.byKey(const ValueKey('edit-message-field')),
              'Edited prompt',
            );
            await tester.tap(find.text('Save & resend'));
          }
          for (
            var i = 0;
            i < 30 &&
                !logs.any(
                  (line) =>
                      line.contains('agent.runtime_composer_send.blocked'),
                );
            i++
          ) {
            await tester.pump(const Duration(milliseconds: 50));
          }
          await pumpFrames(tester);

          expect(facade.sends, hasLength(1));
          expect(await MessageRepositoryImpl(db).getMessages(conv.id), [
            user,
            assistant,
          ]);
          expect(
            composerText(tester),
            regenerate ? 'Draft' : 'Draft\nEdited prompt',
          );
        },
      );
    }

    testChatWidgets(
      'an edit refused for an unsupported attachment keeps its text',
      (tester) async {
        final conv = await insertTestConversation(db, title: 'Voice Edit');
        final user = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: 'Original prompt',
        );
        final assistant = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: 'Original response',
          role: MessageRole.assistant,
        );
        await db
            .into(db.attachments)
            .insert(
              AttachmentsCompanion.insert(
                messageId: user.id,
                filePath: '/fixture/voice.m4a',
                fileName: 'voice.m4a',
                type: AttachmentType.audio,
                fileSize: 32,
              ),
            );
        final facade = FakeAgentRuntimeFacade();
        addTearDown(facade.dispose);
        overrides.add(agentRuntimeFacadeProvider.overrideWithValue(facade));
        await tester.pumpWidget(
          createTestApp(
            overrides: [...overrides, ...streamOverrides()],
            child: ChatScreen(conversationId: conv.id),
          ),
        );
        await pumpFrames(tester);
        ProviderScope.containerOf(
              tester.element(find.byType(ChatScreen)),
            ).read(selectedModelKeyProvider.notifier).state =
            testModelGpt4o.uniqueKey;
        await pumpFrames(tester);
        await tester.tap(
          find.descendant(
            of: find.byKey(ValueKey(user.id)),
            matching: find.text('Edit'),
          ),
        );
        await pumpFrames(tester);
        await tester.enterText(
          find.byKey(const ValueKey('edit-message-field')),
          'Edited prompt',
        );
        await tester.tap(find.text('Save & resend'));
        await pumpFrames(tester);

        expect(facade.sends, isEmpty);
        expect(await MessageRepositoryImpl(db).getMessages(conv.id), [
          user,
          assistant,
        ]);
        expect(composerText(tester), 'Edited prompt');
      },
    );

    for (final admitted in [false, true]) {
      testChatWidgets(
        admitted
            ? 'saving an admitted edit preserves the user row and replaces its suffix'
            : 'saving a refused edit preserves the original prompt and suffix',
        (tester) async {
          final conv = await insertTestConversation(
            db,
            title: 'Edit Save Chat',
          );
          final user = await insertTestMessage(
            db,
            conversationId: conv.id,
            content: 'Original prompt',
          );
          final assistant = await insertTestMessage(
            db,
            conversationId: conv.id,
            content: 'Original response',
            role: MessageRole.assistant,
          );
          final facade = FakeAgentRuntimeFacade();
          addTearDown(facade.dispose);
          final store = DriftSessionStore(db);
          final session = await store.openChatSession(conv.id);
          await store.importChatHistory(session.id, conv.id);
          final transcript = await db.select(db.agentSessionMessages).get();
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          facade.sendResult = (request) async {
            // The sender must hand admission the untouched prompt and suffix.
            expect(await MessageRepositoryImpl(db).getMessage(user.id), user);
            expect(await db.select(db.agentSessionMessages).get(), transcript);
            if (!admitted) {
              return const RuntimeSendResult(
                status: RuntimeSendStatus.blockedBudget,
              );
            }
            // A started result promises runtime-owned acceptance. Model that
            // contract here; the real facade is covered by admission tests.
            await db.transaction(() async {
              await MessageRepositoryImpl(db).prepareUserMessageForResend(
                conversationId: request.conversationId,
                userMessageId: request.existingUserMessageId!,
                content: request.text,
                tokenCount: (request.text.length / 4).ceil(),
              );
              await store.rewindAfter(session.id, 0);
            });
            final replacement = await insertTestMessage(
              db,
              conversationId: conv.id,
              content: 'Regenerated response',
              role: MessageRole.assistant,
            );
            return RuntimeSendResult(
              status: RuntimeSendStatus.started,
              userMessageId: request.existingUserMessageId,
              assistantMessageId: replacement.id,
              runSyncId: 'run-edited',
            );
          };
          overrides.add(agentRuntimeFacadeProvider.overrideWithValue(facade));
          await tester.pumpWidget(
            createTestApp(
              overrides: [...overrides, ...streamOverrides()],
              child: ChatScreen(conversationId: conv.id),
            ),
          );
          await pumpFrames(tester);
          final container = ProviderScope.containerOf(
            tester.element(find.byType(ChatScreen)),
          );
          container.read(selectedModelKeyProvider.notifier).state =
              testModelGpt4o.uniqueKey;
          await pumpFrames(tester);
          await tester.tap(
            find.descendant(
              of: find.byKey(ValueKey(user.id)),
              matching: find.text('Edit'),
            ),
          );
          await pumpFrames(tester);
          await tester.enterText(
            find.byKey(const ValueKey('edit-message-field')),
            'Edited prompt',
          );
          await tester.tap(find.text('Save & resend'));
          final terminalEvent = admitted
              ? 'agent.runtime_composer_send.ok'
              : 'agent.runtime_composer_send.blocked';
          for (
            var i = 0;
            i < 30 && !logs.any((line) => line.contains(terminalEvent));
            i++
          ) {
            await tester.pump(const Duration(milliseconds: 50));
          }
          expect(logs.join('\n'), contains(terminalEvent));
          expect(facade.sends, hasLength(1));
          expect(facade.sends.single.existingUserMessageId, user.id);
          expect(facade.sends.single.text, 'Edited prompt');
          final stored = await MessageRepositoryImpl(db).getMessages(conv.id);
          expect(stored, hasLength(2));
          expect(stored.first.id, user.id);
          if (!admitted) {
            expect(stored, [user, assistant]);
            expect(await db.select(db.agentSessionMessages).get(), transcript);
            await store.importChatHistory(session.id, conv.id);
            expect(await db.select(db.agentSessionMessages).get(), transcript);
            expect(
              logs.join('\n'),
              contains('agent.runtime_composer_send.blocked'),
            );
            expect(logs.join('\n'), isNot(contains('Edited prompt')));
            await pumpFrames(tester);
            expect(find.text('Original prompt'), findsOneWidget);
            expect(find.text('Original response'), findsOneWidget);
            // The refused edit's text lands in the empty composer.
            expect(composerText(tester), 'Edited prompt');
            return;
          }
          expect(composerText(tester), isEmpty);
          expect(stored.first.content, 'Edited prompt');
          expect(stored.last.id, isNot(assistant.id));
          expect(stored.last.role, MessageRole.assistant);
          expect(stored.last.content, 'Regenerated response');
          await pumpFrames(tester);
          expect(find.text('Edited prompt'), findsOneWidget);
          expect(find.text('Regenerated response'), findsOneWidget);
          expect(find.text('Original response'), findsNothing);
        },
      );
    }

    testChatWidgets('older Regenerate confirms the exact later-message count', (
      tester,
    ) async {
      final conv = await insertTestConversation(db, title: 'Regenerate Chat');
      final firstUser = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: 'First prompt',
      );
      final firstAssistant = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: 'First response',
        role: MessageRole.assistant,
      );
      final secondUser = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: 'Second prompt',
      );
      final secondAssistant = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: 'Second response',
        role: MessageRole.assistant,
      );

      await tester.pumpWidget(
        buildSubject(
          conversationId: conv.id,
          messages: [firstUser, firstAssistant, secondUser, secondAssistant],
        ),
      );
      await pumpFrames(tester);
      ProviderScope.containerOf(
            tester.element(find.byType(ChatScreen)),
          ).read(selectedModelKeyProvider.notifier).state =
          testModelGpt4o.uniqueKey;
      await pumpFrames(tester);

      final regenerateAction = find.descendant(
        of: find.byKey(ValueKey(firstAssistant.id)),
        matching: find.text('Regenerate'),
      );
      expect(regenerateAction, findsOneWidget);
      await tester.tap(regenerateAction);
      await pumpFrames(tester);
      expect(
        find.text(
          'This response will be replaced. Later messages that will be '
          'removed: 2. The new response will use ${testModelGpt4o.name}.',
        ),
        findsOneWidget,
      );

      await tester.tap(find.text('Cancel'));
      await pumpFrames(tester);
      await tester.pump(const Duration(milliseconds: 500));
    });

    testChatWidgets(
      'latest Regenerate keeps its prompt and replaces the response',
      (tester) async {
        final conv = await insertTestConversation(
          db,
          title: 'Latest Regenerate Chat',
        );
        final user = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: 'Keep this prompt',
        );
        final assistant = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: 'Replace this response',
          role: MessageRole.assistant,
        );
        final facade = FakeAgentRuntimeFacade();
        addTearDown(facade.dispose);
        facade.sendResult = (request) async {
          final replacement = await insertTestMessage(
            db,
            conversationId: conv.id,
            content: 'Regenerated response',
            role: MessageRole.assistant,
            modelId: testModelClaude35.id,
          );
          return RuntimeSendResult(
            status: RuntimeSendStatus.started,
            userMessageId: request.existingUserMessageId,
            assistantMessageId: replacement.id,
            runSyncId: 'run-regenerated',
          );
        };
        overrides.add(agentRuntimeFacadeProvider.overrideWithValue(facade));
        await tester.pumpWidget(
          buildSubject(conversationId: conv.id, messages: [user, assistant]),
        );
        await pumpFrames(tester);
        final container = ProviderScope.containerOf(
          tester.element(find.byType(ChatScreen)),
        );
        container.read(selectedModelKeyProvider.notifier).state =
            testModelClaude35.uniqueKey;
        await pumpFrames(tester);
        await tester.tap(
          find.descendant(
            of: find.byKey(ValueKey(assistant.id)),
            matching: find.text('Regenerate'),
          ),
        );
        for (var i = 0; i < 30 && facade.sends.isEmpty; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(facade.sends, hasLength(1));
        expect(facade.sends.single.existingUserMessageId, user.id);
        final stored = await MessageRepositoryImpl(db).getMessages(conv.id);
        expect(stored, hasLength(2));
        expect(stored.first.id, user.id);
        expect(stored.first.content, 'Keep this prompt');
        expect(stored.last.id, isNot(assistant.id));
        expect(stored.last.content, 'Regenerated response');
        expect(stored.last.modelId, testModelClaude35.id);
      },
    );

    testChatWidgets('Deep Research turns do not expose replay actions', (
      tester,
    ) async {
      final conv = await insertTestConversation(db, title: 'Research Chat');
      final user = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: 'Research this topic',
        requestMetadata: '{"recipeBuiltInKey":"deep_research"}',
      );
      final assistant = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: 'Research report',
        role: MessageRole.assistant,
      );

      await tester.pumpWidget(
        buildSubject(conversationId: conv.id, messages: [user, assistant]),
      );
      await pumpFrames(tester);
      expect(find.text('Edit'), findsNothing);
      expect(find.text('Regenerate'), findsNothing);
    });

    testChatWidgets(
      'desktop strip fills the pane and card uses the chat column',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1;
        PlatformUI.debugIsDesktopOverride = true;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
          PlatformUI.debugIsDesktopOverride = null;
        });
        final conv = await insertTestConversation(db, title: 'Aligned Chat');
        final message = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: 'A readable line',
        );

        await tester.pumpWidget(
          buildSubject(
            conversationId: conv.id,
            messages: [message],
            desktopEmbedded: true,
          ),
        );
        await pumpFrames(tester);

        final transcriptFrame = find.byKey(
          ValueKey('chat-message-frame-${message.id}'),
        );
        final composer = find.byType(ChatInput);
        final card = find.byType(ComposerCardFrame);
        expect(transcriptFrame, findsOneWidget);
        expect(composer, findsOneWidget);
        expect(tester.getSize(composer).width, 1280);
        expect(tester.getTopLeft(composer).dx, 0);
        expect(tester.getSize(card).width, AppLayout.chatMeasure);
        expect(tester.getCenter(card).dx, closeTo(640, 1));
      },
    );

    testChatWidgets('desktop transcript is centred beside the sidebar', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1440, 800);
      tester.view.devicePixelRatio = 1;
      PlatformUI.debugIsDesktopOverride = true;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        PlatformUI.debugIsDesktopOverride = null;
      });
      final conv = await insertTestConversation(db, title: 'Centred Chat');
      final message = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: 'A readable line',
      );
      await tester.pumpWidget(
        buildSubject(
          conversationId: conv.id,
          messages: [message],
          desktopEmbedded: true,
          sidebarWidth: AppLayout.sidebarDesktop,
        ),
      );
      await pumpFrames(tester);

      final frame = find.byKey(ValueKey('chat-message-frame-${message.id}'));
      final rect = tester.getRect(frame);
      const paneLeft = AppLayout.sidebarDesktop;
      const paneWidth = 1440 - paneLeft;
      expect(rect.width, AppLayout.chatMeasure - 32);
      expect(rect.center.dx, closeTo(paneLeft + paneWidth / 2, 1));
      final card = tester.getRect(find.byType(ComposerCardFrame));
      expect(card.width, AppLayout.chatMeasure);
      expect(rect.left - card.left, 16);
      expect(card.center.dx, closeTo(rect.center.dx, 1));
      final jump = tester.getRect(find.byType(JumpToLatestButton));
      expect(jump.right, lessThanOrEqualTo(paneLeft + paneWidth));
      expect(jump.right, greaterThan(rect.right));

      AppFeedback.info(
        tester.element(find.byType(ChatInput)),
        'Aligned',
        placement: ToastPlacement.aboveComposer,
      );
      await tester.pump(const Duration(milliseconds: 500));
      final toast = find.byKey(const ValueKey('app-feedback-toast'));
      expect(tester.getCenter(toast).dx, closeTo(1440 / 2, 1));

      await tester.pumpWidget(
        buildSubject(
          conversationId: conv.id,
          messages: [message],
          desktopEmbedded: true,
          sidebarWidth: AppLayout.sidebarDesktop,
          direction: TextDirection.rtl,
        ),
      );
      await pumpFrames(tester);
      final rtlRect = tester.getRect(frame);
      expect(rtlRect.width, AppLayout.chatMeasure - 32);
      expect(rtlRect.center.dx, closeTo(paneWidth / 2, 1));
      final rtlCard = tester.getRect(find.byType(ComposerCardFrame));
      expect(rtlCard.width, AppLayout.chatMeasure);
      expect(rtlCard.left - rtlRect.left, -16);
    });

    testChatWidgets('phone keeps its full-width composer and message gutters', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 800);
      tester.view.devicePixelRatio = 1;
      PlatformUI.debugIsDesktopOverride = false;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        PlatformUI.debugIsDesktopOverride = null;
      });
      final conv = await insertTestConversation(db, title: 'Phone Chat');
      final message = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: 'A readable line',
      );
      await tester.pumpWidget(
        buildSubject(conversationId: conv.id, messages: [message]),
      );
      await pumpFrames(tester);

      final frame = find.byKey(ValueKey('chat-message-frame-${message.id}'));
      expect(tester.getRect(frame).left, 16);
      expect(tester.getSize(frame).width, 390 - 32);
      expect(tester.getSize(find.byType(ChatInput)).width, 390);
      expect(
        tester.getCenter(find.byType(ComposerCardFrame)).dx,
        closeTo(195, 1),
      );
    });

    testChatWidgets('phone landscape keeps full-width chat', (tester) async {
      tester.view.physicalSize = const Size(892, 412);
      tester.view.devicePixelRatio = 1;
      PlatformUI.debugIsDesktopOverride = false;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
      final conv = await insertTestConversation(db, title: 'Landscape Chat');
      final message = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: 'A readable line',
      );
      await tester.pumpWidget(
        buildSubject(conversationId: conv.id, messages: [message]),
      );
      await pumpFrames(tester);
      expect(tester.getSize(find.byType(ChatInput)).width, 892);
      expect(tester.getSize(find.byType(ComposerCardFrame)).width, 872);
      expect(
        tester
            .getRect(find.byKey(ValueKey('chat-message-frame-${message.id}')))
            .left,
        16,
      );
    });

    for (final scale in [1.0, 1.3]) {
      testChatWidgets('phone failure stays above composer at scale $scale', (
        tester,
      ) async {
        tester.view.physicalSize = const Size(412, 915);
        tester.view.devicePixelRatio = 1;
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        PlatformUI.debugIsDesktopOverride = false;
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
        final conv = await insertTestConversation(db);
        final answer = await insertTestMessage(
          db,
          conversationId: conv.id,
          role: MessageRole.assistant,
          content: 'Previous answer',
        );
        final failed = await insertTestMessage(
          db,
          conversationId: conv.id,
          role: MessageRole.assistant,
          content: '',
          status: MessageStatus.failed,
        );
        await tester.pumpWidget(
          buildSubject(conversationId: conv.id, messages: [answer, failed]),
        );
        await pumpFrames(tester);
        final l10n = AppLocalizationsEn();
        expect(find.text(l10n.failedToSend), findsOneWidget);
        expect(find.text(l10n.retry), findsOneWidget);
        expect(find.text(l10n.noResponse), findsNothing);
        expect(find.byType(MaterialBanner), findsNothing);
        final composer = tester.getRect(find.byType(ChatInput));
        final frame = tester.getRect(
          find.byKey(ValueKey('chat-message-frame-${answer.id}')),
        );
        expect(frame.bottom, lessThanOrEqualTo(composer.top));
        expect(
          tester.getRect(find.text(l10n.retry)).bottom,
          lessThanOrEqualTo(composer.top),
        );
        expect(tester.takeException(), isNull);
      });
    }

    testChatWidgets('old stopped runtime answer has only one stop marker', (
      tester,
    ) async {
      final conv = await insertTestConversation(db);
      final l10n = AppLocalizationsEn();
      final answer = await insertTestMessage(
        db,
        conversationId: conv.id,
        role: MessageRole.assistant,
        status: MessageStatus.cancelled,
        requestMetadata: '{"agentRuntimeVersion":2}',
        content: 'Partial answer\n\n${l10n.agentRuntimeTurnCancelled}',
      );
      await tester.pumpWidget(
        buildSubject(conversationId: conv.id, messages: [answer]),
      );
      await pumpFrames(tester);
      expect(find.textContaining(l10n.agentRuntimeTurnCancelled), findsNothing);
      expect(find.text(l10n.generationStopped), findsOneWidget);
      final borderedAncestors = tester
          .widgetList<Container>(
            find.ancestor(
              of: find.byType(TextBubble),
              matching: find.byType(Container),
            ),
          )
          .where(
            (container) =>
                container.decoration is BoxDecoration &&
                (container.decoration! as BoxDecoration).border != null,
          );
      expect(borderedAncestors, isEmpty);
      expect(find.text(l10n.runtimeActivityStatusStopped), findsNothing);
      expect(find.text(l10n.noResponse), findsNothing);
    });

    testChatWidgets('desktop failure has one inline Retry', (tester) async {
      tester.view.physicalSize = const Size(1440, 800);
      tester.view.devicePixelRatio = 1;
      PlatformUI.debugIsDesktopOverride = true;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
      final conv = await insertTestConversation(db, title: 'Failed Chat');
      final message = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: 'A readable line',
        role: MessageRole.assistant,
        status: MessageStatus.failed,
      );
      await tester.pumpWidget(
        buildSubject(
          conversationId: conv.id,
          messages: [message],
          desktopEmbedded: true,
          sidebarWidth: AppLayout.sidebarDesktop,
        ),
      );
      await pumpFrames(tester);
      expect(find.text(AppLocalizationsEn().failedToSend), findsOneWidget);
      expect(find.text(AppLocalizationsEn().retry), findsOneWidget);
    });

    testChatWidgets('phone failure has one inline Retry', (tester) async {
      tester.view.physicalSize = const Size(390, 800);
      tester.view.devicePixelRatio = 1;
      PlatformUI.debugIsDesktopOverride = false;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
      final conv = await insertTestConversation(db, title: 'Failed Chat');
      final message = await insertTestMessage(
        db,
        conversationId: conv.id,
        content: 'A readable line',
        role: MessageRole.assistant,
        status: MessageStatus.failed,
      );
      await tester.pumpWidget(
        buildSubject(conversationId: conv.id, messages: [message]),
      );
      await pumpFrames(tester);
      expect(find.text(AppLocalizationsEn().failedToSend), findsOneWidget);
      expect(find.text(AppLocalizationsEn().retry), findsOneWidget);
      expect(find.byType(MaterialBanner), findsNothing);
    });

    testChatWidgets(
      'sync locked banner lines up with the desktop message frame',
      (tester) async {
        tester.view.physicalSize = const Size(1440, 900);
        tester.view.devicePixelRatio = 1;
        PlatformUI.debugIsDesktopOverride = true;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
        final conv = await insertTestConversation(db, title: 'Locked Chat');
        final message = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: 'A readable line',
        );
        await tester.pumpWidget(
          createTestApp(
            overrides: <Override>[
              ...overrides,
              ...streamOverrides(),
              messagesProvider(
                conv.id,
              ).overrideWith((_) => Stream.value([message])),
              syncUnlockStateProvider.overrideWithValue(
                const SyncUnlockState.unlockRequired(
                  SyncUnlockReason.keyMaterialAbsent,
                ),
              ),
            ],
            child: Scaffold(
              body: Row(
                children: [
                  const SizedBox(width: AppLayout.sidebarDesktop),
                  Expanded(
                    child: ChatScreen(
                      conversationId: conv.id,
                      desktopEmbedded: true,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        await pumpFrames(tester);

        final banner = find.byKey(const ValueKey('sync-locked-banner'));
        final box = tester.getRect(
          find.descendant(of: banner, matching: find.byType(Container)).first,
        );
        final frame = tester.getRect(
          find.byKey(ValueKey('chat-message-frame-${message.id}')),
        );
        expect(box.left, frame.left);
        expect(box.right, frame.right);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
      },
    );

    testChatWidgets('desktop drag highlights the composer until exit', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      PlatformUI.debugIsDesktopOverride = true;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        PlatformUI.debugIsDesktopOverride = null;
      });

      await tester.pumpWidget(buildSubject(desktopEmbedded: true));
      await pumpFrames(tester);
      final target = tester.widget<DropTarget>(find.byType(DropTarget));
      final details = DropEventDetails(
        localPosition: Offset.zero,
        globalPosition: Offset.zero,
      );
      expect(
        tester.widget<ChatInput>(find.byType(ChatInput)).dropTarget,
        false,
      );

      target.onDragEntered!(details);
      await tester.pump();
      expect(tester.widget<ChatInput>(find.byType(ChatInput)).dropTarget, true);

      target.onDragExited!(details);
      await tester.pump();
      expect(
        tester.widget<ChatInput>(find.byType(ChatInput)).dropTarget,
        false,
      );
    });

    testChatWidgets(
      'agent workbench messages keep the Phase 5 readable frame',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1;
        PlatformUI.debugIsDesktopOverride = true;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
          PlatformUI.debugIsDesktopOverride = null;
        });
        final conv = await insertTestConversation(
          db,
          title: 'Agent workbench',
          isAgentic: true,
        );
        final message = await insertTestMessage(
          db,
          conversationId: conv.id,
          role: MessageRole.assistant,
          requestMetadata: '{"agentRunSyncId":"run-frame-test"}',
        );

        await tester.pumpWidget(
          buildSubject(
            conversationId: conv.id,
            messages: [message],
            desktopEmbedded: true,
          ),
        );
        await pumpFrames(tester);

        final frame = find.byKey(ValueKey('chat-message-frame-${message.id}'));
        expect(frame, findsOneWidget);
        expect(tester.getSize(frame).width, 920);

        // The agent timeline owns database stream subscriptions. Unmount and
        // advance once so their zero-duration cleanup timers complete.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
      },
    );

    testChatWidgets(
      'renders top bar without conversation title (chatapp-5e2.1)',
      (tester) async {
        // Per the redesign the conversation title was dropped from the top
        // bar — the title still lives in the conversations list.
        final conv = await insertTestConversation(db, title: 'My Test Chat');
        final msg = await insertTestMessage(
          db,
          conversationId: conv.id,
          content: 'Test',
        );

        await tester.pumpWidget(
          buildSubject(conversationId: conv.id, messages: [msg]),
        );
        await pumpFrames(tester);

        // Title is intentionally absent.
        expect(find.text('My Test Chat'), findsNothing);
        // The chat screen still builds with a top bar.
        expect(find.byType(ChatScreen), findsOneWidget);
      },
    );

    testChatWidgets(
      'search-target navigation mounts indexed chat list safely',
      (tester) async {
        final conv = await insertTestConversation(db, title: 'Search Chat');
        final messages = <Message>[];
        for (var i = 0; i < 12; i++) {
          messages.add(
            await insertTestMessage(
              db,
              conversationId: conv.id,
              content: 'Message $i',
              role: i.isEven ? MessageRole.user : MessageRole.assistant,
            ),
          );
        }
        final target = messages[8];

        await tester.pumpWidget(
          buildSubject(
            conversationId: conv.id,
            messages: messages,
            scrollToMessageId: target.id,
            highlightSearchQuery: target.content,
          ),
        );
        await pumpFrames(tester);

        expect(find.byType(ScrollablePositionedList), findsOneWidget);
        expect(find.text(target.content), findsWidgets);
      },
    );

    testChatWidgets('screen type is ChatScreen', (tester) async {
      await tester.pumpWidget(buildSubject());
      await pumpFrames(tester);
      expect(find.byType(ChatScreen), findsOneWidget);
    });

    testChatWidgets('selected model provider is set for new chat', (
      tester,
    ) async {
      late WidgetRef capturedRef;

      await tester.pumpWidget(
        createTestApp(
          overrides: <Override>[
            ...overrides,
            ...streamOverrides(),
            selectedModelKeyProvider.overrideWithBuild(
              (ref, notifier) => testModelGpt4o.uniqueKey,
            ),
          ],
          child: Consumer(
            builder: (context, ref, _) {
              capturedRef = ref;
              return const ChatScreen();
            },
          ),
        ),
      );
      await pumpFrames(tester);

      final selectedKey = capturedRef.read(selectedModelKeyProvider);
      expect(selectedKey, testModelGpt4o.uniqueKey);
    });

    for (final subscription in [false, true]) {
      testChatWidgets(
        'key strip routes to API setup (subscription=$subscription)',
        (tester) async {
          final result = createTestOverrides(
            hasApiKey: false,
            isFreeTierMode: true,
          );
          await db.close();
          db = result.db;
          await tester.pumpWidget(
            createTestApp(
              overrides: [
                ...result.overrides,
                ...streamOverrides(),
                freeTierQuotaPresentationProvider.overrideWith(
                  (_) async => true,
                ),
                entitlementAccessProvider.overrideWithValue(
                  EntitlementAccessState(
                    pro: subscription
                        ? EntitlementDecision.granted
                        : EntitlementDecision.denied,
                    sync: EntitlementDecision.denied,
                  ),
                ),
              ],
              child: const ChatScreen(),
            ),
          );
          await pumpFrames(tester);
          expect(find.byType(ChatKeySetupStrip), findsOneWidget);
          await tester.tap(find.byType(ChatKeySetupStrip));
          await pumpFrames(tester);
          expect(find.byType(ApiKeySetupScreen), findsOneWidget);
        },
      );
    }

    for (final (flavor, configured, foss) in [
      ('Play', true, false),
      ('local BYOK', false, false),
      ('FOSS', true, true),
    ]) {
      testChatWidgets(
        '$flavor keyless Pro shows its API-key guidance, not free quota',
        (tester) async {
          final l10n = AppLocalizationsEn();
          BackendBuildProfile.debugSelectedOverride = configured
              ? DeploymentFixtures.production
              : BackendBuildProfile.unconfigured;
          AppConfig.debugFossOverride = foss;
          addTearDown(() => AppConfig.debugFossOverride = null);
          final status = FreeTierStatus.zero();
          final result = createTestOverrides(
            hasApiKey: false,
            isFreeTierMode: true,
            freeTierStatus: status,
          );
          await db.close();
          db = result.db;

          await tester.pumpWidget(
            createTestApp(
              overrides: <Override>[
                ...result.overrides,
                asyncOpenRouterServiceProvider.overrideWith(
                  (ref) async => null,
                ),
                freeTierAdmissionProvider.overrideWith((ref) async => null),
                entitlementAccessProvider.overrideWithValue(
                  const EntitlementAccessState(
                    pro: EntitlementDecision.granted,
                    sync: EntitlementDecision.granted,
                  ),
                ),
                ...streamOverrides(),
              ],
              child: const ChatScreen(),
            ),
          );
          await pumpFrames(tester);

          expect(
            find.text(l10n.freeMessagesRemaining(status.messagesRemaining)),
            findsNothing,
          );
          final paidCopy = configured && !foss;
          expect(
            find.text(
              paidCopy
                  ? l10n.subscriptionRequiresApiKeyDescription
                  : l10n.apiKeyRequiredDescription,
            ),
            findsOneWidget,
          );
          expect(
            find.text(
              paidCopy
                  ? l10n.apiKeyRequiredDescription
                  : l10n.subscriptionRequiresApiKeyDescription,
            ),
            findsNothing,
          );
        },
      );
    }

    testChatWidgets(
      'locked keyless Pro shows sync recovery instead of API-key guidance',
      (tester) async {
        final l10n = AppLocalizationsEn();
        final result = createTestOverrides(
          hasApiKey: false,
          isFreeTierMode: true,
        );
        await db.close();
        db = result.db;

        await tester.pumpWidget(
          createTestApp(
            overrides: <Override>[
              ...result.overrides,
              entitlementAccessProvider.overrideWithValue(
                const EntitlementAccessState(
                  pro: EntitlementDecision.granted,
                  sync: EntitlementDecision.granted,
                ),
              ),
              syncUnlockStateProvider.overrideWithValue(
                const SyncUnlockState.unlockRequired(
                  SyncUnlockReason.keyMaterialAbsent,
                ),
              ),
              ...streamOverrides(),
            ],
            child: const ChatScreen(),
          ),
        );
        await pumpFrames(tester);

        expect(find.text(l10n.syncLocked), findsOneWidget);
        expect(find.text(l10n.apiKeyRequiredDescription), findsNothing);
        expect(
          find.text(l10n.subscriptionRequiresApiKeyDescription),
          findsNothing,
        );
      },
    );

    for (final (flavor, configured, foss) in [
      ('Play', true, false),
      ('local BYOK', false, false),
      ('FOSS', true, true),
    ]) {
      testChatWidgets(
        '$flavor shows the correct title after exhausting stream completes',
        (tester) async {
          BackendBuildProfile.debugSelectedOverride = configured
              ? DeploymentFixtures.production
              : BackendBuildProfile.unconfigured;
          AppConfig.debugFossOverride = foss;
          addTearDown(() => AppConfig.debugFossOverride = null);
          final l10n = AppLocalizationsEn();
          final streamingService = MockChatStreamingService();
          final result = createTestOverrides(
            hasApiKey: false,
            chatStreamingService: streamingService,
            freeTierStatus: FreeTierStatus.exhausted(),
          );
          await db.close();
          db = result.db;
          final conversation = await insertTestConversation(
            db,
            title: 'Last free message',
          );
          final session = StreamingSession(
            conversationId: conversation.id,
            assistantMessageId: 1,
            model: testModelGpt4o,
          );
          addTearDown(session.dispose);
          when(
            () => streamingService.getSession(conversation.id),
          ).thenReturn(session);

          await tester.pumpWidget(
            createTestApp(
              overrides: <Override>[
                ...result.overrides,
                ...noSavedFreeTierAgentOverrides(),
                entitlementAccessProvider.overrideWithValue(
                  const EntitlementAccessState(
                    pro: EntitlementDecision.denied,
                    sync: EntitlementDecision.denied,
                  ),
                ),
                ...streamOverrides(),
              ],
              child: ChatScreen(conversationId: conversation.id),
            ),
          );
          await pumpFrames(tester);

          session.updateStatus(StreamingStatus.completed);
          await pumpFrames(tester);

          final paidCopy = configured && !foss;
          expect(
            find.text(paidCopy ? l10n.freeTrialComplete : l10n.apiKeyRequired),
            findsOneWidget,
          );
          expect(
            find.text(paidCopy ? l10n.apiKeyRequired : l10n.freeTrialComplete),
            findsNothing,
          );
          expect(
            find.textContaining("You've used all 10 free messages"),
            findsOneWidget,
          );

          // Dispose the tree and flush drift's zero-duration stream-cleanup
          // timer inside the test body, or the binding asserts pending timers.
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 1));
        },
      );
    }
  });
}
