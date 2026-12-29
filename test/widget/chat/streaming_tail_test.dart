// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/streaming/streaming_tail.dart';
import 'package:unboundchat/features/chat/presentation/widgets/lightweight_markdown.dart';
import 'package:unboundchat/features/chat/presentation/widgets/streaming/pixel_cursor.dart';
import 'package:unboundchat/features/chat/presentation/widgets/streaming_indicator.dart';
import 'package:unboundchat/features/chat/presentation/widgets/thinking_section.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/code_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_streaming_controller.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_message_list.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/shared/widgets/open_rail/wait_indicator.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

List<TextSpan> tailWords(WidgetTester tester) {
  final text = tester.widget<Text>(
    find
        .descendant(
          of: find.byType(StreamingTail),
          matching: find.byWidgetPredicate(
            (widget) =>
                widget is Text &&
                widget.textSpan is TextSpan &&
                (widget.textSpan! as TextSpan).children?.isNotEmpty == true,
          ),
        )
        .last,
  );
  return (text.textSpan! as TextSpan).children!.whereType<TextSpan>().toList();
}

class _ReasoningStream extends ChatStreamingController {
  @override
  ChatStreamingState build() => ChatStreamingState(
    thinkingStartedAt: DateTime.now().subtract(const Duration(seconds: 2)),
  );
}

class _WaitingStream extends ChatStreamingController {
  @override
  ChatStreamingState build() => const ChatStreamingState(isStreaming: true);
}

void main() {
  testWidgets(
    'streaming inline code keeps underscores and excludes cursor speech',
    (tester) async {
      await initTestPreferences();
      final semantics = tester.ensureSemantics();
      try {
        await tester.pumpWidget(
          createTestApp(
            overrides: [],
            child: const Scaffold(
              body: StreamingTail(content: 'returned `foo_bar`.'),
            ),
          ),
        );
        expect(find.bySemanticsLabel('returned foo_bar.'), findsWidgets);
        expect(find.bySemanticsLabel(RegExp('\uFFFC')), findsNothing);
        expect(
          tailWords(tester).map((span) => span.text).join(),
          'returned foo_bar.',
        );
        await tester.pumpWidget(const SizedBox.shrink());
      } finally {
        semantics.dispose();
      }
    },
  );

  testWidgets('streaming links and images show their text, never \$1', (
    tester,
  ) async {
    await initTestPreferences();
    await tester.pumpWidget(
      createTestApp(
        overrides: [],
        child: const Scaffold(
          body: StreamingTail(
            content:
                'see [the docs](https://example.com/d) and ![chart](c.png)',
          ),
        ),
      ),
    );
    expect(
      tailWords(tester).map((span) => span.text).join(),
      'see the docs and chart',
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final (source, expected) in [
    ('Use C# with foo_bar and ~10 items', 'Use C# with foo_bar and ~10 items'),
    (
      r'Escaped \*literal\* and \_name\_ and \#tag and \~10',
      'Escaped *literal* and _name_ and #tag and ~10',
    ),
    ('**bold** _emphasis_ ~~old~~ and 2 * 3', 'bold emphasis old and 2 * 3'),
    ('Unclosed *mark and `code_name', 'Unclosed *mark and `code_name'),
    ('Use ``a`b_#~`` and foo_bar_baz', 'Use a`b_#~ and foo_bar_baz'),
    ('[**nested** label](https://example.com/a_(b))', 'nested label'),
  ]) {
    testWidgets(
      'streaming projects Markdown without deleting literals: $source',
      (tester) async {
        await initTestPreferences();
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: Scaffold(body: StreamingTail(content: source)),
          ),
        );
        expect(tailWords(tester).map((span) => span.text).join(), expected);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('literal punctuation append preserves settled arrival offsets', (
    tester,
  ) async {
    await initTestPreferences();
    var now = DateTime(2026, 11, 6);
    Widget host(String tail) => createTestApp(
      overrides: const [],
      child: Scaffold(
        body: StreamingTail(
          content: '**Complete** block.\n\n$tail',
          now: () => now,
        ),
      ),
    );
    await tester.pumpWidget(host('Use C# with foo_bar '));
    final completed = tester.widget<TextBubble>(find.byType(TextBubble));
    now = now.add(const Duration(milliseconds: 450));
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pumpWidget(host('Use C# with foo_bar and ~10 items'));
    final words = tailWords(tester);
    expect(
      words.map((span) => span.text).join(),
      'Use C# with foo_bar and ~10 items',
    );
    expect(words.first.style!.foreground!.color.a, 1);
    expect(words.last.style!.foreground!.color.a, 0);
    expect(tester.widget<TextBubble>(find.byType(TextBubble)), same(completed));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final (label, chunks) in <(String, List<String>)>[
    ('paragraph', ['Para one', 'Para one\n', 'Para one\nmore']),
    ('list', ['- alpha', '- alpha\n', '- alpha\n- beta']),
  ]) {
    testWidgets('a single newline keeps the $label tail settled', (
      tester,
    ) async {
      await initTestPreferences();
      var now = DateTime(2026, 9, 28);
      Widget host(String content) => createTestApp(
        overrides: const [],
        child: Scaffold(
          body: StreamingTail(content: content, now: () => now),
        ),
      );
      await tester.pumpWidget(host(chunks.first));
      now = now.add(const Duration(milliseconds: 450));
      await tester.pump(const Duration(milliseconds: 450));
      for (final chunk in chunks.skip(1)) {
        await tester.pumpWidget(host(chunk));
        expect(
          find.descendant(
            of: find.byType(StreamingTail),
            matching: find.byType(TextBubble),
          ),
          findsNothing,
        );
        expect(tailWords(tester).first.style!.foreground!.color.a, 1);
      }
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  test('word fade has start, middle and settled states', () {
    expect(streamingWordProgress(Duration.zero, reduced: false), 0);
    expect(
      streamingWordProgress(const Duration(milliseconds: 225), reduced: false),
      inInclusiveRange(.5, 1),
    );
    expect(
      streamingWordProgress(const Duration(milliseconds: 450), reduced: false),
      1,
    );
    expect(streamingWordProgress(Duration.zero, reduced: true), 1);
  });

  testWidgets('settled paragraph stays intact while only new words fade', (
    tester,
  ) async {
    await initTestPreferences();
    var now = DateTime(2026, 9, 28);
    Widget host(String content) => createTestApp(
      overrides: const [],
      child: Scaffold(
        body: StreamingTail(content: content, now: () => now),
      ),
    );

    await tester.pumpWidget(host('**First** paragraph.\n\nNew'));
    await tester.pump();
    expect(find.byType(LightweightMarkdown), findsOneWidget);
    expect(tailWords(tester).map((word) => word.text).join(), 'New');
    expect(tailWords(tester).single.style!.foreground!.color.a, 0);

    now = now.add(const Duration(milliseconds: 450));
    await tester.pump(const Duration(milliseconds: 120));
    expect(tailWords(tester).single.style!.foreground!.color.a, 1);

    await tester.pumpWidget(host('**First** paragraph.\n\nNew word'));
    await tester.pump();
    final words = tailWords(tester);
    expect(words.map((word) => word.text).join(), 'New word');
    expect(words.last.style!.foreground!.color.a, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final (before, after) in [
    ('The quick', 'The quick brown'),
    ('你好', '你好世界'),
    ('สวัสดี', 'สวัสดีครับ'),
    ('مرحبا', 'مرحبا بالعالم'),
  ]) {
    testWidgets('old prefix stays visible when $after arrives', (tester) async {
      await initTestPreferences();
      var now = DateTime(2026, 9, 28);
      Widget host(String content) => createTestApp(
        overrides: const [],
        child: Scaffold(
          body: StreamingTail(content: content, now: () => now),
        ),
      );
      await tester.pumpWidget(host(before));
      now = now.add(const Duration(milliseconds: 450));
      await tester.pump(const Duration(milliseconds: 450));
      expect(tailWords(tester).first.style!.foreground!.color.a, 1);
      await tester.pumpWidget(host(after));
      expect(tailWords(tester).first.style!.foreground!.color.a, 1);
      expect(tailWords(tester).last.style!.foreground!.color.a, 0);
      expect(tailWords(tester).map((part) => part.text).join(), after);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('closed fence with blank line renders before completion', (
    tester,
  ) async {
    await initTestPreferences();
    final fence = String.fromCharCodes([96, 96, 96]);
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: StreamingTail(
            content:
                'A paragraph.\n\n${fence}dart\nfinal a = 1;\n\nfinal b = 2;\n$fence\n\n- a bullet',
          ),
        ),
      ),
    );
    expect(find.byType(CodeBubble), findsOneWidget);
    expect(find.textContaining(fence, findRichText: true), findsNothing);
  });

  testWidgets('reduced motion shows streamed words at full opacity', (
    tester,
  ) async {
    await initTestPreferences();
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const MediaQuery(
          data: MediaQueryData(disableAnimations: true),
          child: Scaffold(body: StreamingTail(content: 'Visible now')),
        ),
      ),
    );
    await tester.pump();
    expect(
      tailWords(tester).every((word) => word.style!.foreground!.color.a == 1),
      isTrue,
    );
    final cursorOpacity = tester.widget<Opacity>(
      find.descendant(
        of: find.byType(StreamingCursor),
        matching: find.byType(Opacity),
      ),
    );
    expect(cursorOpacity.opacity, 1);
  });

  testWidgets('legacy image stream wait uses the thinking label', (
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
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          chatStreamingControllerProvider.overrideWith(_WaitingStream.new),
        ],
        child: Scaffold(
          body: ChatMessageList(
            messages: const [],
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
          ),
        ),
      ),
    );
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatMessageList)),
    )!;
    expect(find.text(l10n.thinking), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('wait squares give way to the first streamed token', (
    tester,
  ) async {
    await initTestPreferences();
    Widget host(String content) => createTestApp(
      overrides: const [],
      child: Scaffold(
        body: StreamingIndicator(
          streamingContent: content,
          streamingThinkingContent: '',
        ),
      ),
    );

    await tester.pumpWidget(host(''));
    expect(find.byType(PixelHopIndicator), findsOneWidget);
    expect(find.byType(StreamingTail), findsNothing);

    await tester.pumpWidget(host('First token'));
    expect(find.byType(PixelHopIndicator), findsNothing);
    expect(find.byType(StreamingTail), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('reasoning settles and collapses when answer starts', (
    tester,
  ) async {
    await initTestPreferences();
    Widget host(bool streaming) => createTestApp(
      overrides: const [],
      child: Scaffold(
        body: ThinkingSection(
          thinkingContent: 'Reasoning',
          initiallyExpanded: true,
          isStreaming: streaming,
          duration: const Duration(seconds: 2),
        ),
      ),
    );
    await tester.pumpWidget(host(true));
    await tester.pumpWidget(host(false));
    await tester.pump(const Duration(milliseconds: 320));
    expect(find.textContaining('Thought for'), findsOneWidget);
    expect(
      tester
          .widget<SizeTransition>(find.byType(SizeTransition))
          .sizeFactor
          .value,
      0,
    );
  });

  testWidgets(
    'live reasoning reads its own clock without rebuilding the host',
    (tester) async {
      await initTestPreferences();
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            chatStreamingControllerProvider.overrideWith(_ReasoningStream.new),
          ],
          child: const Scaffold(
            body: ThinkingSection(
              thinkingContent: 'Checking the result',
              isStreaming: true,
            ),
          ),
        ),
      );
      expect(find.textContaining(RegExp(r'\d+ seconds')), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
