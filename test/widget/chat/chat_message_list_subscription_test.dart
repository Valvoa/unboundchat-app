// SPDX-License-Identifier: MIT
import 'dart:collection';
import 'dart:convert';
import 'package:drift/drift.dart' show Value;
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_streaming_controller.dart';
import 'package:unboundchat/features/chat/presentation/widgets/animated_message_bubble.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_message_list.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_reading_column.dart';
import 'package:unboundchat/features/chat/presentation/widgets/streaming_indicator.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_geometry.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/chat/chat_streaming_service.dart';

import '../../helpers/mock_services.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';

Future<void> _frames(WidgetTester tester) async {
  for (var i = 0; i < 5; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  late AppDatabase db;
  late List<Override> overrides;
  late MockChatStreamingService service;
  final now = DateTime(2026, 7, 13, 14);

  setUp(() async {
    await initTestPreferences(
      values: {'last_used_model_key': testModelGpt4o.uniqueKey},
    );
    service = MockChatStreamingService();
    final result = createTestOverrides(chatStreamingService: service);
    db = result.db;
    overrides = [
      ...result.overrides,
      ...streamOverrides(settled: true),
      selectedModelKeyProvider.overrideWithBuild(
        (ref, notifier) => testModelGpt4o.uniqueKey,
      ),
      chatNowProvider.overrideWithValue(now),
    ];
  });

  tearDown(() async => db.close());

  void listWidgets(String name, WidgetTesterCallback body) {
    testWidgets(name, (tester) async {
      try {
        await body(tester);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        // The trace tail can own fake-clock continuations and native SQL.
        // Let both loops settle before the binding checks for leaked timers.
        var closed = false;
        final closing = db.close().then((_) => closed = true);
        for (var i = 0; i < 500 && !closed; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 1)),
          );
          await tester.pump();
        }
        expect(closed, isTrue, reason: 'database trace buffers must settle');
        await closing;
      }
    });
  }

  listWidgets(
    'completed agent replies scroll continuously after reopening history',
    (tester) async {
      PlatformUI.debugIsDesktopOverride = false;
      addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
      await tester.binding.setSurfaceSize(const Size(412, 892));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final conversation = (await tester.runAsync(
        () => insertTestConversation(db),
      ))!;
      final repository = AgentRunRepository(db);
      final messages = <Message>[];
      final extra = <Override>[];
      final subscriptionStarts = <int, int>{};
      final releasedSubscriptions = <int>{};
      await tester.runAsync(() async {
        for (var i = 0; i < 8; i++) {
          final isUser = i.isEven;
          if (isUser) {
            extra.add(
              messageAttachmentsProvider(i + 1).overrideWith((ref) async* {
                ref.onDispose(() => releasedSubscriptions.add(i + 1));
                subscriptionStarts.update(
                  i + 1,
                  (count) => count + 1,
                  ifAbsent: () => 1,
                );
                await Future<void>.delayed(const Duration(milliseconds: 120));
                yield [
                  for (var n = 0; n < 4; n++)
                    Attachment(
                      id: n,
                      messageId: i + 1,
                      filePath: '/unavailable/fixture.pdf',
                      fileName: 'Representative document $n.pdf',
                      type: AttachmentType.document,
                      fileSize: 10,
                    ),
                ];
              }),
            );
          }
          final run = isUser
              ? null
              : await repository.createRun(
                  query: 'Find products',
                  title: 'Shopping',
                  conversationId: conversation.id,
                  runType: 'agent_v2',
                );
          if (run != null) {
            await (db.update(
              db.agentRuns,
            )..where((t) => t.id.equals(run.id))).write(
              const AgentRunsCompanion(status: Value(AgentRunStatus.completed)),
            );
            extra.add(
              sessionRunMessagesProvider((
                conversationId: conversation.id,
                runId: run.id,
              )).overrideWith((_) => Stream.value(const [])),
            );
          }
          messages.add(
            buildTestMessage(
              id: i + 1,
              conversationId: conversation.id,
              role: isUser ? MessageRole.user : MessageRole.assistant,
              createdAt: now,
              modelId: testModelGpt4o.id,
              requestMetadata: run == null
                  ? null
                  : jsonEncode({
                      'agentRuntimeVersion': 2,
                      'agentRunSyncId': run.syncId,
                    }),
              content: isUser
                  ? 'What about this model?'
                  : '## Products\n\n${List.filled(i == 3 ? 12 : 6, '### Supplier\n\n**Model:** Example 200 A.\n\n- Price includes tax.\n- Delivery takes three days.\n\n').join()}',
            ),
          );
        }
      });
      final scroll = ChatScrollController(
        scrollTargetMessageId: null,
        onScrolledToTarget: () {},
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: [...overrides, ...extra],
          child: Scaffold(
            body: _list(
              messages: messages,
              scroll: scroll,
              onMessagesComputed: (_) {},
            ),
          ),
        ),
      );
      await _frames(tester);
      scroll.itemScrollController.jumpTo(index: 0, alignment: 0);
      await _frames(tester);
      for (final delta in [
        for (var i = 0; i < 35; i++) const Offset(0, 350),
        for (var i = 0; i < 35; i++) const Offset(0, -350),
      ]) {
        await tester.fling(find.byType(ScrollablePositionedList), delta, 2200);
        for (var frame = 0; frame < 50; frame++) {
          final before = scroll.itemPositionsListener.itemPositions.value
              .toList();
          await tester.pump(const Duration(milliseconds: 16));
          final after = scroll.itemPositionsListener.itemPositions.value
              .toList();
          final common = before.where(
            (b) => after.any((a) => a.index == b.index),
          );
          expect(
            common,
            isNotEmpty,
            reason: 'One frame cannot skip an entire reply',
          );
          for (final b in common) {
            final a = after.firstWhere((a) => a.index == b.index);
            expect(
              ((a.itemLeadingEdge - b.itemLeadingEdge) * 892).abs(),
              lessThanOrEqualTo(90),
              reason: 'Reply ${b.index} cannot snap during a touch fling',
            );
          }
        }
        expect(tester.takeException(), isNull);
      }
      expect(subscriptionStarts, hasLength(4));
      expect(subscriptionStarts.values, everyElement(1));
      expect(releasedSubscriptions, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      scroll.dispose();
      await _frames(tester);
      expect(releasedSubscriptions, {1, 3, 5, 7});
    },
  );

  listWidgets('screen streams each update without rebuilding history', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1200, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final conversation = await insertTestConversation(db);
    final messages = List<Message>.unmodifiable([
      for (var i = 1; i <= 30; i++)
        buildTestMessage(
          id: i,
          conversationId: conversation.id,
          content: 'Saved message $i',
          role: i.isOdd ? MessageRole.user : MessageRole.assistant,
          createdAt: now,
        ),
    ]);
    final session = StreamingSession(
      conversationId: conversation.id,
      assistantMessageId: 31,
      model: testModelGpt4o,
    )..content = 'First';
    addTearDown(session.dispose);
    when(() => service.getSession(conversation.id)).thenReturn(session);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          paginatedMessagesProvider(
            conversation.id,
          ).overrideWith(() => _FixedPages(conversation.id, messages)),
          liveConversationProvider(
            conversation.id,
          ).overrideWithValue(AsyncData(conversation)),
        ],
        child: ChatScreen(conversationId: conversation.id),
      ),
    );
    await _frames(tester);
    final listElement = tester.element(find.byType(ChatMessageList));
    var builds = 0;
    final previousHook = debugOnRebuildDirtyWidget;
    debugOnRebuildDirtyWidget = (element, builtOnce) {
      previousHook?.call(element, builtOnce);
      if (identical(element, listElement)) builds++;
    };
    addTearDown(() => debugOnRebuildDirtyWidget = previousHook);

    for (final content in [
      'First second',
      'First second third',
      'Complete text',
    ]) {
      session.updateContent(content);
      await _frames(tester);
      expect(
        tester
            .widget<StreamingIndicator>(find.byType(StreamingIndicator))
            .streamingContent,
        content,
      );
      expect(find.textContaining(content, findRichText: true), findsWidgets);
    }
    expect(builds, 0);
    await tester.pumpWidget(const SizedBox.shrink());
    await _frames(tester);
  });

  for (final desktop in [false, true]) {
    listWidgets(
      'history bubbles stay still during tokens on ${desktop ? 'desktop' : 'phone'}',
      (tester) async {
        PlatformUI.debugIsDesktopOverride = desktop;
        addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
        await tester.binding.setSurfaceSize(
          desktop ? const Size(1200, 1000) : const Size(412, 892),
        );
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final conversation = await insertTestConversation(db);
        final messages = List<Message>.unmodifiable([
          for (var i = 1; i <= 30; i++)
            buildTestMessage(
              id: i,
              conversationId: conversation.id,
              content: 'Saved message $i',
              role: i.isOdd ? MessageRole.user : MessageRole.assistant,
              createdAt: now,
            ),
        ]);
        final session = StreamingSession(
          conversationId: conversation.id,
          assistantMessageId: 31,
          model: testModelGpt4o,
        )..content = 'First';
        addTearDown(session.dispose);
        when(() => service.getSession(conversation.id)).thenReturn(session);
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...overrides,
              paginatedMessagesProvider(
                conversation.id,
              ).overrideWith(() => _FixedPages(conversation.id, messages)),
              liveConversationProvider(
                conversation.id,
              ).overrideWithValue(AsyncData(conversation)),
            ],
            child: ChatScreen(conversationId: conversation.id),
          ),
        );
        await _frames(tester);
        var historyBuilds = 0;
        final previousHook = debugOnRebuildDirtyWidget;
        debugOnRebuildDirtyWidget = (element, builtOnce) {
          previousHook?.call(element, builtOnce);
          if (element.widget is MessageBubble) historyBuilds++;
        };
        addTearDown(() => debugOnRebuildDirtyWidget = previousHook);
        for (final content in [
          'First second',
          'First second third',
          'First second third fourth',
          'First second third fourth fifth',
        ]) {
          session.updateContent(content);
          await _frames(tester);
        }
        expect(historyBuilds, 0);
        await tester.pumpWidget(const SizedBox.shrink());
        await _frames(tester);
      },
    );
  }

  listWidgets('scrolling to oldest loaded row asks for another page', (
    tester,
  ) async {
    final scroll = ChatScrollController(
      scrollTargetMessageId: null,
      onScrolledToTarget: () {},
    );
    addTearDown(scroll.dispose);
    var loads = 0;
    await tester.pumpWidget(
      createTestApp(
        overrides: overrides,
        child: Scaffold(
          body: ChatMessageList(
            messages: [
              for (var i = 0; i < 50; i++)
                buildTestMessage(
                  id: i + 1,
                  content: 'Row $i',
                  createdAt: now.add(Duration(minutes: i)),
                ),
            ],
            conversationId: 1,
            scroll: scroll,
            highlightQuery: null,
            searchNavigationTarget: null,
            onMessagesComputed: (_) {},
            hasMoreMessages: true,
            onLoadMore: () => loads++,
            onTapImage: (_) {},
            onRetryFailedAssistant: (_) {},
            onDeleteMessage: (_) async {},
            onRegenerateAssistant: (_) {},
            onEditUserMessage: (_) {},
            historyActionsEnabled: false,
            onRefineResearch: (_, _) {},
            onResumeAgentRun: (_, _) async {},
          ),
        ),
      ),
    );
    await _frames(tester);
    expect(loads, 0);
    scroll.itemScrollController.jumpTo(index: 49);
    await _frames(tester);
    expect(loads, greaterThan(0));
    await tester.pumpWidget(const SizedBox.shrink());
    await _frames(tester);
  });

  listWidgets('host rebuild reuses snapshot and replacements refresh it', (
    tester,
  ) async {
    final scroll = ChatScrollController(
      scrollTargetMessageId: null,
      onScrolledToTarget: () {},
    );
    addTearDown(scroll.dispose);
    final source = _ReadCountingList([
      buildTestMessage(id: 1, content: 'Original', createdAt: now),
      buildTestMessage(id: 2, content: 'Second', createdAt: now),
    ]);
    List<Message> messages = source;
    var conversationId = 1;
    final received = <List<Message>>[];
    late StateSetter rebuild;
    await tester.pumpWidget(
      createTestApp(
        overrides: overrides,
        child: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              rebuild = setState;
              return ChatMessageList(
                messages: messages,
                conversationId: conversationId,
                scroll: scroll,
                highlightQuery: null,
                searchNavigationTarget: null,
                onMessagesComputed: received.add,
                onTapImage: (_) {},
                onRetryFailedAssistant: (_) {},
                onDeleteMessage: (_) async {},
                onRegenerateAssistant: (_) {},
                onEditUserMessage: (_) {},
                historyActionsEnabled: false,
                onRefineResearch: (_, _) {},
                onResumeAgentRun: (_, _) async {},
              );
            },
          ),
        ),
      ),
    );
    await _frames(tester);
    final original = received.last;
    received.clear();
    source.reads = 0;
    rebuild(() {});
    await _frames(tester);
    expect(received, hasLength(1));
    expect(received.single, same(original));
    expect(source.reads, 0);

    rebuild(() {
      messages = List.unmodifiable([
        messages.first.copyWith(
          content: 'Edited',
          status: MessageStatus.cancelled,
        ),
        buildTestMessage(
          id: 2,
          role: MessageRole.assistant,
          content: '',
          toolCalls: '[]',
          createdAt: now,
        ),
      ]);
    });
    await _frames(tester);
    expect(received.last, isNot(same(original)));
    expect(received.last.first.content, 'Edited');
    expect(received.last.first.status, MessageStatus.cancelled);
    expect(received.last.last.toolCalls, '[]');
    expect(find.text('Edited'), findsOneWidget);

    rebuild(() {
      messages = List.unmodifiable([...messages, buildTestMessage(id: 3)]);
    });
    await _frames(tester);
    expect(received.last.map((m) => m.id), [1, 2, 3]);
    rebuild(() => messages = List.unmodifiable([messages.first]));
    await _frames(tester);
    expect(received.last.map((m) => m.id), [1]);
    final beforeConversation = received.last;
    rebuild(() => conversationId = 2);
    await _frames(tester);
    expect(received.last, isNot(same(beforeConversation)));
    expect(received.last.map((m) => m.id), [1]);
    await tester.pumpWidget(const SizedBox.shrink());
    await _frames(tester);
  });

  listWidgets('older replay rows reuse the 50000-message snapshot', (
    tester,
  ) async {
    var idReads = 0;
    final source = _ReadCountingList([
      for (var i = 0; i < 50000; i++)
        _IdReadCountingMessage(i + 1, now, () => idReads++),
    ]);
    final scroll = ChatScrollController(
      scrollTargetMessageId: null,
      onScrolledToTarget: () {},
    );
    addTearDown(scroll.dispose);
    await tester.pumpWidget(
      createTestApp(
        overrides: overrides,
        child: Scaffold(
          body: _list(
            messages: source,
            scroll: scroll,
            onMessagesComputed: (_) {},
          ),
        ),
      ),
    );
    await _frames(tester);
    expect(source.reads, lessThan(15 * source.length));
    idReads = 0;
    scroll.itemScrollController.jumpTo(index: 24999);
    await _frames(tester);
    expect(idReads, lessThan(5000), reason: 'display lookup must be indexed');
    final list = tester.widget<ScrollablePositionedList>(
      find.byType(ScrollablePositionedList),
    );
    final context = tester.element(find.byType(ChatMessageList));
    source.reads = 0;
    // Exercise both user and assistant rows at the oldest end, independently
    // of viewport size, without relying on machine-dependent timing.
    for (var i = 0; i < 20; i++) {
      list.itemBuilder(context, source.length - 1 - i);
    }
    expect(source.reads, 0, reason: 'row lookup must not traverse history');
    scroll.itemScrollController.jumpTo(index: 49990);
    await _frames(tester);
    expect(
      source.reads,
      0,
      reason: 'mounted older rows must reuse the snapshot',
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await _frames(tester);
  });

  for (final blocker in [
    (MessageRole.tool, null, null),
    (MessageRole.assistant, '[]', null),
    (MessageRole.user, null, '{"agentModeVersion":1}'),
    (MessageRole.user, null, '{"agentRunType":"research"}'),
    (MessageRole.user, null, '{"agentRunSyncId":"legacy"}'),
    (MessageRole.user, null, '{"recipeBuiltInKey":"deep_research"}'),
    (MessageRole.user, null, '{"agentRuntimeVersion":2,"agentRunSyncId":"v2"}'),
    (MessageRole.assistant, '[]', '{"agentRuntimeVersion":2}'),
  ]) {
    listWidgets('replay snapshot preserves exclusions $blocker', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1200, 1800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final scroll = ChatScrollController(
        scrollTargetMessageId: null,
        onScrolledToTarget: () {},
      );
      addTearDown(scroll.dispose);
      List<Message> messages = [
        buildTestMessage(id: 1, role: MessageRole.assistant, content: 'Orphan'),
        buildTestMessage(id: 2),
        buildTestMessage(id: 3, role: MessageRole.assistant),
        buildTestMessage(
          id: 4,
          role: blocker.$1,
          toolCalls: blocker.$2,
          requestMetadata: blocker.$3,
        ),
        buildTestMessage(id: 5),
        buildTestMessage(id: 6, role: MessageRole.assistant),
      ];
      late StateSetter update;
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: StatefulBuilder(
            builder: (context, setState) {
              update = setState;
              return Scaffold(
                body: _list(
                  messages: messages,
                  scroll: scroll,
                  onMessagesComputed: (_) {},
                ),
              );
            },
          ),
        ),
      );
      await _frames(tester);
      AnimatedMessageBubble bubble(int id) => tester
          .widgetList<AnimatedMessageBubble>(find.byType(AnimatedMessageBubble))
          .firstWhere((bubble) => bubble.message.id == id);
      final allowed =
          blocker.$3?.contains('agentRuntimeVersion') == true &&
          blocker.$2 == null;
      expect(bubble(1).onRegenerate, isNull);
      expect(bubble(2).onEdit != null, allowed);
      expect(bubble(3).onRegenerate != null, allowed);
      expect(bubble(5).onEdit, isNotNull);
      expect(bubble(6).onRegenerate, isNotNull);

      update(
        () => messages = [
          for (final message in messages)
            if (message.id != 4) message,
        ],
      );
      await _frames(tester);
      expect(bubble(2).onEdit, isNotNull);
      expect(bubble(3).onRegenerate, isNotNull);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await _frames(tester);
    });
  }

  listWidgets('bubble fields stay live without recomputing history', (
    tester,
  ) async {
    final controller = _ControlledStreaming();
    final scroll = ChatScrollController(
      scrollTargetMessageId: null,
      onScrolledToTarget: () {},
    );
    addTearDown(scroll.dispose);
    final snapshots = <List<Message>>[];
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          chatStreamingControllerProvider.overrideWith(() => controller),
        ],
        child: Scaffold(
          body: _list(
            messages: [buildTestMessage()],
            scroll: scroll,
            onMessagesComputed: snapshots.add,
          ),
        ),
      ),
    );
    await _frames(tester);
    controller.emit(
      const ChatStreamingState(
        isStreaming: true,
        streamingModelId: 'openai/gpt-4o',
      ),
    );
    await _frames(tester);
    final snapshot = snapshots.last;
    snapshots.clear();

    for (final update in [
      const ChatStreamingState(
        isStreaming: true,
        preprocessingLabel: 'Searching',
      ),
      const ChatStreamingState(
        isStreaming: true,
        streamingThinkingContent: 'A fresh thought',
      ),
      const ChatStreamingState(
        isStreaming: true,
        streamingModelId: 'anthropic/claude-3.5-sonnet',
      ),
      const ChatStreamingState(
        isStreaming: true,
        streamingContent: 'Live reply',
      ),
    ]) {
      controller.emit(update);
      await _frames(tester);
      final indicator = tester.widget<StreamingIndicator>(
        find.byType(StreamingIndicator),
      );
      expect(indicator.streamingContent, update.streamingContent);
      expect(
        indicator.streamingThinkingContent,
        update.streamingThinkingContent,
      );
      expect(indicator.streamingModelId, update.streamingModelId);
      expect(indicator.preprocessingLabel, update.preprocessingLabel);
      if (update.preprocessingLabel != null) {
        expect(find.text('Searching'), findsOneWidget);
      }
      if (update.streamingThinkingContent.isNotEmpty) {
        expect(
          find.textContaining('A fresh thought', findRichText: true),
          findsWidgets,
        );
      }
      if (update.streamingModelId != null) {
        expect(
          find.text(formatStreamingModelName(update.streamingModelId!)),
          findsOneWidget,
        );
      }
      expect(snapshots, isEmpty);
    }

    final leaf = tester.element(find.byType(StreamingIndicator));
    var leafBuilds = 0;
    final previousHook = debugOnRebuildDirtyWidget;
    debugOnRebuildDirtyWidget = (element, builtOnce) {
      previousHook?.call(element, builtOnce);
      if (identical(element, leaf)) leafBuilds++;
    };
    addTearDown(() => debugOnRebuildDirtyWidget = previousHook);
    controller.emit(
      ChatStreamingState(
        isStreaming: true,
        streamingContent: 'Live reply',
        thinkingStartedAt: now,
      ),
    );
    await _frames(tester);
    expect(leafBuilds, 0);
    expect(snapshots, isEmpty);
    controller.emit(const ChatStreamingState());
    await _frames(tester);
    expect(find.byType(StreamingIndicator), findsNothing);
    expect(snapshots.single, same(snapshot));
    await tester.pumpWidget(const SizedBox.shrink());
    await _frames(tester);
  });

  listWidgets(
    'filtered rows keep source replay safety, keys and search offsets',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 1800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final controller = _ControlledStreaming();
      var targetCalls = 0;
      final scroll = ChatScrollController(
        scrollTargetMessageId: 7,
        onScrolledToTarget: () => targetCalls++,
        reduceMotion: () => true,
      );
      addTearDown(scroll.dispose);
      final messages = [
        buildTestMessage(id: 1, content: 'Unsafe question'),
        buildTestMessage(
          id: 2,
          role: MessageRole.assistant,
          content: '',
          toolCalls: '[]',
        ),
        buildTestMessage(id: 3, role: MessageRole.tool, content: 'Tool result'),
        // Synced intermediate rows can be followed by another assistant.
        buildTestMessage(
          id: 4,
          role: MessageRole.assistant,
          content: '',
          toolCalls: '[]',
        ),
        buildTestMessage(
          id: 5,
          role: MessageRole.assistant,
          content: 'Final answer',
        ),
        buildTestMessage(id: 6, content: 'Safe question'),
        buildTestMessage(
          id: 7,
          role: MessageRole.assistant,
          content: 'Safe answer',
        ),
        buildTestMessage(
          id: 8,
          role: MessageRole.assistant,
          status: MessageStatus.streaming,
          content: 'Hidden placeholder',
        ),
      ];
      final snapshots = <List<Message>>[];
      final edited = <int>[];
      final regenerated = <int>[];
      const range = SearchTextRange(start: 0, end: 4);
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            chatStreamingControllerProvider.overrideWith(() => controller),
          ],
          child: Scaffold(
            body: _list(
              messages: messages,
              scroll: scroll,
              onMessagesComputed: snapshots.add,
              onEdit: (message) => edited.add(message.id),
              onRegenerate: (message) => regenerated.add(message.id),
              target: const SearchNavigationTarget(
                conversationId: 1,
                messageId: 7,
                query: 'Safe',
                contentRange: range,
              ),
            ),
          ),
        ),
      );
      await _frames(tester);
      expect(snapshots.last.map((message) => message.id), [1, 5, 6, 7]);
      expect(targetCalls, 1);
      expect(scroll.hasScrolledToTarget, isTrue);

      AnimatedMessageBubble bubbleIn(ChatReadingColumn frame) =>
          (frame.child as Column).children
              .whereType<MessageGeometry>()
              .map((anchor) => anchor.child)
              .whereType<AnimatedMessageBubble>()
              .single;

      // Inspect message frames, excluding the list's separate registry keys.
      // A target jump can retain both transition lists; every mounted copy
      // must preserve the same replay controls and search ranges.
      ChatReadingColumn row(int id) {
        final copies = tester
            .widgetList<ChatReadingColumn>(
              find.byWidgetPredicate(
                (widget) =>
                    widget is ChatReadingColumn && widget.key == ValueKey(id),
              ),
            )
            .toList();
        expect(copies, isNotEmpty);
        final first = bubbleIn(copies.first);
        for (final copy in copies) {
          expect(copy.key, ValueKey(id));
          final current = bubbleIn(copy);
          expect(current.message, first.message);
          expect(current.onEdit != null, first.onEdit != null);
          expect(current.onRegenerate != null, first.onRegenerate != null);
          expect(
            current.onRefineResearch != null,
            first.onRefineResearch != null,
          );
          expect(current.highlightQuery, first.highlightQuery);
          expect(current.highlightRange, first.highlightRange);
          expect(current.registerHighlightKey, first.registerHighlightKey);
        }
        return copies.first;
      }

      AnimatedMessageBubble bubble(int id) => bubbleIn(row(id));
      void checkRows(bool streaming) {
        final list = tester.widget<ScrollablePositionedList>(
          find.byType(ScrollablePositionedList),
        );
        expect(list.reverse, isTrue);
        expect(list.itemCount, streaming ? 5 : 4);
        final context = tester.element(find.byType(ChatMessageList));
        final keys = [
          for (var index = 0; index < list.itemCount; index++)
            list.itemBuilder(context, index).key,
        ];
        expect(keys, [
          if (streaming) const ValueKey('chat-streaming-indicator'),
          const ValueKey<(String, int)>(('transcript_row', 7)),
          const ValueKey<(String, int)>(('transcript_row', 6)),
          const ValueKey<(String, int)>(('transcript_row', 5)),
          const ValueKey<(String, int)>(('transcript_row', 1)),
        ]);
        expect(keys.toSet(), hasLength(keys.length));
        for (final id in [1, 5, 6, 7]) {
          expect(row(id).key, ValueKey(id));
        }
        expect(
          find.byKey(const ValueKey('chat-streaming-indicator')),
          streaming ? findsOneWidget : findsNothing,
        );
      }

      checkRows(false);
      expect(bubble(1).onEdit, isNull);
      expect(bubble(5).onRegenerate, isNull);
      bubble(6).onEdit!();
      bubble(7).onRegenerate!();
      expect(edited, [6]);
      expect(regenerated, [7]);
      expect(bubble(7).highlightQuery, 'Safe');
      expect(bubble(7).highlightRange, range);
      expect(bubble(7).registerHighlightKey, isTrue);
      expect(bubble(5).registerHighlightKey, isFalse);

      final cached = snapshots.last;
      controller.emit(
        const ChatStreamingState(
          isStreaming: true,
          streamingContent: 'Growing',
        ),
      );
      await _frames(tester);
      checkRows(true);
      expect(snapshots.last, same(cached));
      for (final id in [1, 5, 6, 7]) {
        expect(bubble(id).onEdit, isNull);
        expect(bubble(id).onRegenerate, isNull);
        expect(bubble(id).onRefineResearch, isNull);
      }
      expect(targetCalls, 1);
      controller.emit(const ChatStreamingState());
      await _frames(tester);
      checkRows(false);
      expect(snapshots.last, same(cached));
      expect(bubble(6).onEdit, isNotNull);
      expect(bubble(7).onRegenerate, isNotNull);
      expect(tester.takeException(), isNull);
      scroll.dispose();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
    },
  );
}

ChatMessageList _list({
  required List<Message> messages,
  required ChatScrollController scroll,
  required ValueChanged<List<Message>> onMessagesComputed,
  ValueChanged<Message>? onEdit,
  ValueChanged<Message>? onRegenerate,
  SearchNavigationTarget? target,
}) => ChatMessageList(
  messages: messages,
  conversationId: 1,
  scroll: scroll,
  highlightQuery: target?.query,
  searchNavigationTarget: target,
  onMessagesComputed: onMessagesComputed,
  onTapImage: (_) {},
  onRetryFailedAssistant: (_) {},
  onDeleteMessage: (_) async {},
  onRegenerateAssistant: onRegenerate ?? (_) {},
  onEditUserMessage: onEdit ?? (_) {},
  historyActionsEnabled: true,
  onRefineResearch: (_, _) {},
  onResumeAgentRun: (_, _) async {},
);

class _ControlledStreaming extends ChatStreamingController {
  @override
  ChatStreamingState build() => const ChatStreamingState();

  void emit(ChatStreamingState next) => state = next;
}

class _FixedPages extends PaginatedMessagesNotifier {
  _FixedPages(super.conversationId, this.fixture);

  final List<Message> fixture;

  @override
  PaginatedMessagesState build() =>
      PaginatedMessagesState(messages: fixture, hasMoreMessages: false);
}

class _ReadCountingList extends ListBase<Message> {
  _ReadCountingList(List<Message> messages)
    : _messages = List.unmodifiable(messages);

  final List<Message> _messages;
  int reads = 0;

  @override
  int get length => _messages.length;

  @override
  Message operator [](int index) {
    reads++;
    return _messages[index];
  }

  @override
  set length(int value) => throw UnsupportedError('Immutable fixture');

  @override
  void operator []=(int index, Message value) =>
      throw UnsupportedError('Immutable fixture');
}

class _IdReadCountingMessage extends Message {
  _IdReadCountingMessage(int id, DateTime now, this.onIdRead)
    : super(
        id: id,
        conversationId: 1,
        content: 'Row $id',
        role: id.isOdd ? MessageRole.user : MessageRole.assistant,
        status: MessageStatus.sent,
        createdAt: now,
        webSearchUsed: false,
        localRevision: 0,
        pendingSync: false,
        isDeleted: false,
      );

  final VoidCallback onIdRead;

  @override
  int get id {
    onIdRead();
    return super.id;
  }
}
