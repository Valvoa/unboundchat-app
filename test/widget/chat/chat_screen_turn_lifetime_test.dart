// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart'
    show MessageRole, MessageStatus;
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_streaming_controller.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/chat/chat_streaming_service.dart';

import '../../helpers/fake_agent_runtime_facade.dart';
import '../../helpers/mock_services.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  group('ChatScreen turn lifetime', () {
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
      db = result.db;
      overrides = result.overrides;
    });

    tearDown(() => db.close());

    Widget buildSubject() => createTestApp(
      overrides: [...overrides, ...streamOverrides()],
      child: const ChatScreen(),
    );

    Future<void> pumpFrames(WidgetTester tester) async {
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    void testChatWidgets(String description, WidgetTesterCallback callback) {
      testWidgets(description, (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(412, 915);
        PlatformUI.debugIsDesktopOverride = false;
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
        try {
          await callback(tester);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 1));
          await tester.runAsync(db.close);
        }
      });
    }

    for (final terminal in [
      StreamingStatus.completed,
      StreamingStatus.cancelled,
      StreamingStatus.failed,
    ]) {
      testChatWidgets('retained A $terminal cannot reset live B', (
        tester,
      ) async {
        final a = await insertTestConversation(db, title: 'Streaming A');
        final b = await insertTestConversation(db, title: 'Streaming B');
        final sessionA = StreamingSession(
          conversationId: a.id,
          assistantMessageId: 1,
          model: testModelGpt4o,
        )..content = 'A answer';
        final sessionB = StreamingSession(
          conversationId: b.id,
          assistantMessageId: 2,
          model: testModelGpt4o,
        )..content = 'B answer';
        addTearDown(sessionA.dispose);
        addTearDown(sessionB.dispose);
        when(() => streamingService.getSession(a.id)).thenReturn(sessionA);
        when(() => streamingService.getSession(b.id)).thenReturn(sessionB);
        final navigator = GlobalKey<NavigatorState>();
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...overrides,
              ...streamOverrides(),
              selectedModelKeyProvider.overrideWithBuild(
                (ref, notifier) => testModelGpt4o.uniqueKey,
              ),
              for (final conversation in [a, b])
                liveConversationProvider(
                  conversation.id,
                ).overrideWith((_) => Stream.value(conversation)),
            ],
            child: Navigator(
              key: navigator,
              onGenerateRoute: (_) => MaterialPageRoute<void>(
                builder: (_) => ChatScreen(conversationId: a.id),
              ),
            ),
          ),
        );
        await pumpFrames(tester);
        final container = ProviderScope.containerOf(
          tester.element(find.byType(ChatScreen)),
        );
        unawaited(
          navigator.currentState!.push(
            MaterialPageRoute<void>(
              builder: (_) => ChatScreen(conversationId: b.id),
            ),
          ),
        );
        await pumpFrames(tester);
        expect(find.byType(ChatScreen, skipOffstage: false), findsNWidgets(2));
        expect(
          container.read(chatStreamingControllerProvider).streamingContent,
          'B answer',
        );
        sessionA.updateStatus(terminal);
        await pumpFrames(tester);
        sessionB.updateContent('B continues');
        await pumpFrames(tester);
        expect(
          container.read(chatStreamingControllerProvider).isStreaming,
          isTrue,
        );
        expect(
          container.read(chatStreamingControllerProvider).streamingContent,
          'B continues',
        );
        expect(
          tester.widget<ChatInput>(find.byType(ChatInput)).isLoading,
          isTrue,
        );
        expect(
          tester.widget<ChatInput>(find.byType(ChatInput)).enabled,
          isFalse,
        );
        expect(sessionB.isCancelled, isFalse);
      });
    }

    testChatWidgets('returning to retained A restores its live projection', (
      tester,
    ) async {
      final a = await insertTestConversation(db, title: 'Streaming A');
      final b = await insertTestConversation(db, title: 'Streaming B');
      final sessionA = StreamingSession(
        conversationId: a.id,
        assistantMessageId: 1,
        model: testModelGpt4o,
      )..content = 'A answer';
      final sessionB = StreamingSession(
        conversationId: b.id,
        assistantMessageId: 2,
        model: testModelGpt4o,
      )..content = 'B answer';
      addTearDown(sessionA.dispose);
      addTearDown(sessionB.dispose);
      when(() => streamingService.getSession(a.id)).thenReturn(sessionA);
      when(() => streamingService.getSession(b.id)).thenReturn(sessionB);
      final navigator = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            ...streamOverrides(),
            for (final conversation in [a, b])
              liveConversationProvider(
                conversation.id,
              ).overrideWith((_) => Stream.value(conversation)),
          ],
          child: Navigator(
            key: navigator,
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (_) => ChatScreen(conversationId: a.id),
            ),
          ),
        ),
      );
      await pumpFrames(tester);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(ChatScreen)),
      );
      unawaited(
        navigator.currentState!.push(
          MaterialPageRoute<void>(
            builder: (_) => ChatScreen(conversationId: b.id),
          ),
        ),
      );
      await pumpFrames(tester);
      sessionA.updateContent('A background progress');
      navigator.currentState!.pop();
      await pumpFrames(tester);
      expect(
        container.read(chatStreamingControllerProvider).streamingContent,
        'A background progress',
      );
      sessionA.updateContent('A after return');
      await pumpFrames(tester);
      expect(
        container.read(chatStreamingControllerProvider).streamingContent,
        'A after return',
      );
      expect(sessionA.isCancelled, isFalse);
      expect(sessionB.isCancelled, isFalse);
    });

    testChatWidgets('opening idle B clears A stream and enables the composer', (
      tester,
    ) async {
      final a = await insertTestConversation(db, title: 'Streaming A');
      final b = await insertTestConversation(db, title: 'Idle B');
      final session = StreamingSession(
        conversationId: a.id,
        assistantMessageId: 1,
        model: testModelGpt4o,
      )..content = 'partial answer';
      addTearDown(session.dispose);
      when(() => streamingService.getSession(a.id)).thenReturn(session);
      when(() => streamingService.getSession(b.id)).thenReturn(null);
      final messages = {
        a.id: [await insertTestMessage(db, conversationId: a.id)],
        b.id: [await insertTestMessage(db, conversationId: b.id)],
      };
      final openConversation = ValueNotifier(a.id);
      addTearDown(openConversation.dispose);

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            ...streamOverrides(),
            selectedModelKeyProvider.overrideWithBuild(
              (ref, notifier) => testModelGpt4o.uniqueKey,
            ),
            for (final conversation in [a, b]) ...[
              messagesProvider(
                conversation.id,
              ).overrideWith((_) => Stream.value(messages[conversation.id]!)),
              liveConversationProvider(
                conversation.id,
              ).overrideWith((_) => Stream.value(conversation)),
            ],
          ],
          child: ValueListenableBuilder<int>(
            valueListenable: openConversation,
            builder: (_, id, _) => ChatScreen(conversationId: id),
          ),
        ),
      );
      await pumpFrames(tester);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(ChatScreen)),
      );
      expect(
        find.byKey(const ValueKey('chat-streaming-indicator')),
        findsOneWidget,
      );
      expect(tester.widget<ChatInput>(find.byType(ChatInput)).enabled, isFalse);

      openConversation.value = b.id;
      await pumpFrames(tester);
      expect(
        ProviderScope.containerOf(tester.element(find.byType(ChatScreen))),
        same(container),
      );
      expect(
        find.byKey(const ValueKey('chat-streaming-indicator')),
        findsNothing,
      );
      final composer = tester.widget<ChatInput>(find.byType(ChatInput));
      expect(composer.enabled, isTrue);
      expect(composer.isLoading, isFalse);
      expect(session.isCancelled, isFalse);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    });

    testChatWidgets(
      'switching live chats clears tool labels and reattaches content',
      (tester) async {
        final a = await insertTestConversation(db, title: 'Streaming A');
        final b = await insertTestConversation(db, title: 'Idle B');
        final session = StreamingSession(
          conversationId: a.id,
          assistantMessageId: 1,
          model: testModelGpt4o,
        )..content = 'partial answer';
        addTearDown(session.dispose);
        when(() => streamingService.getSession(a.id)).thenReturn(session);
        final sessionB = StreamingSession(
          conversationId: b.id,
          assistantMessageId: 2,
          model: testModelClaude35,
        );
        addTearDown(sessionB.dispose);
        when(() => streamingService.getSession(b.id)).thenReturn(sessionB);
        final messages = {
          a.id: [await insertTestMessage(db, conversationId: a.id)],
          b.id: [await insertTestMessage(db, conversationId: b.id)],
        };
        final openConversation = ValueNotifier(a.id);
        addTearDown(openConversation.dispose);

        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...overrides,
              ...streamOverrides(),
              selectedModelKeyProvider.overrideWithBuild(
                (ref, notifier) => testModelGpt4o.uniqueKey,
              ),
              for (final conversation in [a, b]) ...[
                messagesProvider(
                  conversation.id,
                ).overrideWith((_) => Stream.value(messages[conversation.id]!)),
                liveConversationProvider(
                  conversation.id,
                ).overrideWith((_) => Stream.value(conversation)),
              ],
            ],
            child: ValueListenableBuilder<int>(
              valueListenable: openConversation,
              builder: (_, id, _) => ChatScreen(conversationId: id),
            ),
          ),
        );
        await pumpFrames(tester);
        final container = ProviderScope.containerOf(
          tester.element(find.byType(ChatScreen)),
        );
        expect(
          find.byKey(const ValueKey('chat-streaming-indicator')),
          findsOneWidget,
        );
        expect(
          tester.widget<ChatInput>(find.byType(ChatInput)).enabled,
          isFalse,
        );

        session.addToolStatus('A tool');
        await pumpFrames(tester);
        expect(
          container.read(chatStreamingControllerProvider).preprocessingLabel,
          'A tool',
        );
        openConversation.value = b.id;
        await pumpFrames(tester);
        expect(
          ProviderScope.containerOf(tester.element(find.byType(ChatScreen))),
          same(container),
        );
        expect(find.text('A tool'), findsNothing);
        expect(
          container.read(chatStreamingControllerProvider).preprocessingLabel,
          isNull,
        );
        sessionB.addToolStatus('B tool');
        await pumpFrames(tester);
        expect(find.text('B tool'), findsOneWidget);
        session.updateContent('A continued in background');
        openConversation.value = a.id;
        await pumpFrames(tester);
        expect(
          container.read(chatStreamingControllerProvider).streamingContent,
          'A continued in background',
        );
        expect(find.text('B tool'), findsNothing);
        expect(session.isCancelled, isFalse);
        expect(sessionB.isCancelled, isFalse);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
      },
    );

    testChatWidgets(
      'opening blank chat clears A stream and enables the composer',
      (tester) async {
        final a = await insertTestConversation(db, title: 'Streaming A');
        final b = await insertTestConversation(db, title: 'Idle B');
        final session = StreamingSession(
          conversationId: a.id,
          assistantMessageId: 1,
          model: testModelGpt4o,
        )..content = 'partial answer';
        addTearDown(session.dispose);
        when(() => streamingService.getSession(a.id)).thenReturn(session);
        when(() => streamingService.getSession(b.id)).thenReturn(null);
        final messages = {
          a.id: [await insertTestMessage(db, conversationId: a.id)],
          b.id: [await insertTestMessage(db, conversationId: b.id)],
        };
        final openConversation = ValueNotifier<int?>(a.id);
        addTearDown(openConversation.dispose);

        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...overrides,
              ...streamOverrides(),
              selectedModelKeyProvider.overrideWithBuild(
                (ref, notifier) => testModelGpt4o.uniqueKey,
              ),
              for (final conversation in [a, b]) ...[
                messagesProvider(
                  conversation.id,
                ).overrideWith((_) => Stream.value(messages[conversation.id]!)),
                liveConversationProvider(
                  conversation.id,
                ).overrideWith((_) => Stream.value(conversation)),
              ],
            ],
            child: ValueListenableBuilder<int?>(
              valueListenable: openConversation,
              builder: (_, id, _) => ChatScreen(conversationId: id),
            ),
          ),
        );
        await pumpFrames(tester);
        final container = ProviderScope.containerOf(
          tester.element(find.byType(ChatScreen)),
        );
        expect(
          find.byKey(const ValueKey('chat-streaming-indicator')),
          findsOneWidget,
        );
        expect(
          tester.widget<ChatInput>(find.byType(ChatInput)).enabled,
          isFalse,
        );

        session.addToolStatus('A tool');
        session.reasoning.append('A thought');
        await pumpFrames(tester);
        expect(
          container.read(chatStreamingControllerProvider).preprocessingLabel,
          'A tool',
        );
        expect(
          container.read(chatStreamingControllerProvider).thinkingStartedAt,
          isNotNull,
        );
        openConversation.value = null;
        await pumpFrames(tester);
        expect(
          ProviderScope.containerOf(tester.element(find.byType(ChatScreen))),
          same(container),
        );
        expect(
          find.byKey(const ValueKey('chat-streaming-indicator')),
          findsNothing,
        );
        final state = container.read(chatStreamingControllerProvider);
        expect(state.isStreaming, isFalse);
        expect(state.streamingContent, '');
        expect(state.streamingThinkingContent, '');
        expect(state.streamingModelId, isNull);
        expect(state.preprocessingLabel, isNull);
        expect(state.thinkingStartedAt, isNull);
        expect(container.read(selectedModelProvider), isNotNull);
        final composer = tester.widget<ChatInput>(find.byType(ChatInput));
        expect(composer.enabled, isTrue);
        expect(composer.isLoading, isFalse);
        expect(session.isCancelled, isFalse);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
      },
    );

    // In a new chat the turn once ran but nothing showed until the chat was
    // reopened. The screen switches to the new id before the runtime writes the
    // turn's rows, so its first page is empty; the rows written afterwards must
    // still reach the open screen.
    testChatWidgets(
      'blank chat first send shows the live turn without reopening',
      (tester) async {
        final facade = FakeAgentRuntimeFacade();
        addTearDown(facade.dispose);
        final rowsWritten = Completer<void>();
        final writeRows = Completer<void>();
        facade.sendResult = (request) async {
          // The real facade awaits budget, the model service and the session
          // import before it writes the user and streaming answer rows.
          await writeRows.future;
          final user = await insertTestMessage(
            db,
            conversationId: request.conversationId,
            content: request.text,
            requestMetadata: '{"agentRuntimeVersion":2}',
          );
          final answer = await insertTestMessage(
            db,
            conversationId: request.conversationId,
            content: '',
            role: MessageRole.assistant,
            status: MessageStatus.streaming,
            requestMetadata:
                '{"agentRuntimeVersion":2,"agentRunSyncId":"run-fresh"}',
          );
          facade.emit(
            RuntimeTurnState(
              conversationId: request.conversationId,
              active: true,
              runSyncId: 'run-fresh',
              streamingText: 'Streaming the first answer',
            ),
          );
          rowsWritten.complete();
          return RuntimeSendResult(
            status: RuntimeSendStatus.started,
            userMessageId: user.id,
            assistantMessageId: answer.id,
            runSyncId: 'run-fresh',
          );
        };
        overrides.add(agentRuntimeFacadeProvider.overrideWithValue(facade));
        await tester.pumpWidget(buildSubject());
        await pumpFrames(tester);
        await tester.enterText(
          find.byKey(const ValueKey(ScenarioKeys.chatInput)),
          'First prompt',
        );
        await tester.pump();
        await tester.tap(
          find.byKey(const ValueKey(ScenarioKeys.chatSendButton)),
        );
        for (var i = 0; i < 30 && facade.sends.isEmpty; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(facade.sends, hasLength(1));
        // The screen now shows the new, still empty conversation.
        await pumpFrames(tester);
        expect(
          tester.widget<ChatInput>(find.byType(ChatInput)).conversationId,
          facade.sends.single.conversationId,
        );
        writeRows.complete();
        for (var i = 0; i < 30 && !rowsWritten.isCompleted; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(rowsWritten.isCompleted, isTrue);
        await pumpFrames(tester);

        expect(find.text('First prompt'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('runtime-v2-streaming-answer')),
          findsOneWidget,
        );
        expect(find.text('Streaming the first answer'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
      },
    );
  });
}
