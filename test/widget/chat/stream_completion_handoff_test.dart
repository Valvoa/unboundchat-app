// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_streaming_controller.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_message_list.dart';
import 'package:unboundchat/features/chat/presentation/widgets/animated_message_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/message_actions.dart';
import 'package:unboundchat/features/chat/presentation/widgets/streaming_indicator.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

const _answer = '\x60\x60\x60dart\nprint(1);\n\x60\x60\x60';

class _HandoffStream extends ChatStreamingController {
  @override
  ChatStreamingState build() =>
      const ChatStreamingState(isStreaming: true, streamingContent: _answer);

  void complete() => state = const ChatStreamingState();
}

void main() {
  testWidgets('rich answer keeps its first glyph aligned in Arabic UI', (
    tester,
  ) async {
    await initTestPreferences();
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    const content = 'Intro line.\n\n\x60\x60\x60dart\nx();\n\x60\x60\x60';
    const model = 'anthropic/claude-opus-4';
    Future<double> firstGlyphX(Widget body) async {
      await tester.pumpWidget(
        createTestApp(
          locale: const Locale('ar'),
          overrides: overrides,
          child: Scaffold(body: body),
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));
      final editable = find.byWidgetPredicate(
        (widget) =>
            widget is EditableText &&
            widget.controller.text.startsWith('Intro line.'),
      );
      if (editable.evaluate().isNotEmpty) {
        final render = tester
            .state<EditableTextState>(editable.first)
            .renderEditable;
        final box = render
            .getBoxesForSelection(
              const TextSelection(baseOffset: 0, extentOffset: 1),
            )
            .first;
        return render.localToGlobal(box.toRect().topLeft).dx;
      }
      final paragraph = tester.renderObject<RenderParagraph>(
        find
            .byWidgetPredicate(
              (widget) =>
                  widget is RichText &&
                  widget.text.toPlainText().startsWith('Intro line.'),
            )
            .first,
      );
      final box = paragraph
          .getBoxesForSelection(
            const TextSelection(baseOffset: 0, extentOffset: 1),
          )
          .first;
      return paragraph.localToGlobal(box.toRect().topLeft).dx;
    }

    final streamed = await firstGlyphX(
      const StreamingIndicator(
        streamingContent: content,
        streamingThinkingContent: '',
        streamingModelId: model,
      ),
    );
    final persisted = await firstGlyphX(
      MessageBubble(
        message: buildTestMessage(
          id: 2,
          role: MessageRole.assistant,
          content: content,
          modelId: model,
        ),
      ),
    );
    expect(
      (streamed - persisted).abs(),
      lessThanOrEqualTo(1),
      reason: 'streamed=$streamed persisted=$persisted',
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 250));
  });

  testWidgets('persisted answer before reset skips body arrival', (
    tester,
  ) async {
    await initTestPreferences();
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final scroll = ChatScrollController(
      scrollTargetMessageId: null,
      onScrolledToTarget: () {},
    );
    addTearDown(scroll.dispose);
    final user = buildTestMessage(id: 1, role: MessageRole.user);
    var messages = <Message>[
      user,
      buildTestMessage(
        id: 2,
        role: MessageRole.assistant,
        content: _answer,
        status: MessageStatus.streaming,
      ),
    ];
    late StateSetter update;
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          chatStreamingControllerProvider.overrideWith(_HandoffStream.new),
        ],
        child: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              update = setState;
              return ChatMessageList(
                messages: messages,
                conversationId: 1,
                scroll: scroll,
                highlightQuery: null,
                searchNavigationTarget: null,
                onMessagesComputed: (_) {},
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
    update(() {
      messages = [
        user,
        buildTestMessage(
          id: 2,
          role: MessageRole.assistant,
          content: _answer,
          status: MessageStatus.sent,
        ),
      ];
    });
    await tester.pump();
    final assistant = tester
        .widgetList<AnimatedMessageBubble>(find.byType(AnimatedMessageBubble))
        .firstWhere((bubble) => bubble.message.id == 2);
    expect(assistant.metaFade, isTrue);
    expect(
      find.byKey(const ValueKey('message-arrival-animation')),
      findsNothing,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 250));
  });

  for (final stopped in [MessageStatus.failed, MessageStatus.cancelled]) {
    testWidgets('$stopped does not hide a later assistant entrance', (
      tester,
    ) async {
      await initTestPreferences();
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      final scroll = ChatScrollController(
        scrollTargetMessageId: null,
        onScrolledToTarget: () {},
      );
      addTearDown(scroll.dispose);
      final user = buildTestMessage(id: 1, role: MessageRole.user);
      var messages = <Message>[
        user,
        buildTestMessage(
          id: 2,
          role: MessageRole.assistant,
          content: _answer,
          status: MessageStatus.streaming,
        ),
      ];
      late StateSetter update;
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            chatStreamingControllerProvider.overrideWith(_HandoffStream.new),
          ],
          child: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                update = setState;
                return ChatMessageList(
                  messages: messages,
                  conversationId: 1,
                  scroll: scroll,
                  highlightQuery: null,
                  searchNavigationTarget: null,
                  onMessagesComputed: (_) {},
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
      final container = ProviderScope.containerOf(
        tester.element(find.byType(ChatMessageList)),
      );
      (container.read(chatStreamingControllerProvider.notifier)
              as _HandoffStream)
          .complete();
      update(() {
        messages = [
          user,
          buildTestMessage(
            id: 2,
            role: MessageRole.assistant,
            content: _answer,
            status: stopped,
          ),
        ];
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      update(() {
        messages = [
          ...messages,
          buildTestMessage(
            id: 3,
            role: MessageRole.assistant,
            content: 'A separate synced answer',
          ),
        ];
      });
      await tester.pump();
      final assistant = tester
          .widgetList<AnimatedMessageBubble>(find.byType(AnimatedMessageBubble))
          .firstWhere((bubble) => bubble.message.id == 3);
      expect(assistant.metaFade, isFalse);
      expect(
        find.byKey(const ValueKey('message-arrival-animation')),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 250));
    });
  }

  for (final locale in const [Locale('en'), Locale('ar')]) {
    testWidgets('stream and final body align in ${locale.languageCode}', (
      tester,
    ) async {
      await initTestPreferences();
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      const content = 'Aligned text';
      const model = 'anthropic/claude-opus-4';
      Future<Offset> bodyStart(Widget body, {required bool streaming}) async {
        await tester.pumpWidget(
          createTestApp(
            locale: locale,
            overrides: overrides,
            child: Scaffold(body: body),
          ),
        );
        await tester.pump(const Duration(milliseconds: 500));
        if (streaming) {
          final paragraph = tester.renderObject<RenderParagraph>(
            find
                .descendant(
                  of: find.byType(StreamingIndicator),
                  matching: find.byType(RichText),
                )
                .last,
          );
          final box = paragraph
              .getBoxesForSelection(
                const TextSelection(baseOffset: 0, extentOffset: 1),
              )
              .first;
          return paragraph.localToGlobal(box.toRect().topLeft);
        }
        final editable = tester
            .state<EditableTextState>(find.byType(EditableText))
            .renderEditable;
        final box = editable
            .getBoxesForSelection(
              const TextSelection(baseOffset: 0, extentOffset: 1),
            )
            .first;
        return editable.localToGlobal(box.toRect().topLeft);
      }

      final streamed = await bodyStart(
        const StreamingIndicator(
          streamingContent: content,
          streamingThinkingContent: '',
          streamingModelId: model,
        ),
        streaming: true,
      );
      final persisted = await bodyStart(
        MessageBubble(
          message: buildTestMessage(
            id: 2,
            role: MessageRole.assistant,
            content: content,
            modelId: model,
          ),
        ),
        streaming: false,
      );
      expect(
        (streamed.dx - persisted.dx).abs(),
        lessThanOrEqualTo(1),
        reason: 'streamed=$streamed persisted=$persisted',
      );
      expect(
        (streamed.dy - persisted.dy).abs(),
        lessThanOrEqualTo(1),
        reason: 'streamed=$streamed persisted=$persisted',
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 250));
    });
  }

  testWidgets('stream completion keeps the body and fades only metadata', (
    tester,
  ) async {
    await initTestPreferences();
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final scroll = ChatScrollController(
      scrollTargetMessageId: null,
      onScrolledToTarget: () {},
    );
    addTearDown(scroll.dispose);
    var messages = <Message>[
      buildTestMessage(id: 1, role: MessageRole.user, content: 'Question'),
    ];
    late StateSetter update;
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          chatStreamingControllerProvider.overrideWith(_HandoffStream.new),
        ],
        child: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              update = setState;
              return ChatMessageList(
                messages: messages,
                conversationId: 1,
                scroll: scroll,
                highlightQuery: null,
                searchNavigationTarget: null,
                onMessagesComputed: (_) {},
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
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ChatMessageList)),
    );
    (container.read(chatStreamingControllerProvider.notifier) as _HandoffStream)
        .complete();
    update(() {
      messages = [
        ...messages,
        buildTestMessage(id: 2, role: MessageRole.assistant, content: _answer),
      ];
    });
    await tester.pump();
    final assistant = tester
        .widgetList<AnimatedMessageBubble>(find.byType(AnimatedMessageBubble))
        .firstWhere((bubble) => bubble.message.id == 2);
    expect(assistant.metaFade, isTrue);
    expect(
      find.byKey(const ValueKey('message-arrival-animation')),
      findsNothing,
    );
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget.key is ValueKey<String> &&
            (widget.key! as ValueKey<String>).value.startsWith(
              'code-line-reveal-',
            ),
      ),
      findsNothing,
    );
    final assistantActions = find.descendant(
      of: find.byWidgetPredicate(
        (widget) => widget is MessageBubble && widget.message.id == 2,
      ),
      matching: find.byType(MessageActions),
    );
    expect(assistantActions, findsOneWidget);
    final metaOpacity = tester.widgetList<Opacity>(
      find.ancestor(of: assistantActions, matching: find.byType(Opacity)),
    );
    expect(
      metaOpacity.any((opacity) => opacity.opacity < 1),
      isTrue,
      reason: '${metaOpacity.map((opacity) => opacity.opacity).toList()}',
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 250));
  });
}
