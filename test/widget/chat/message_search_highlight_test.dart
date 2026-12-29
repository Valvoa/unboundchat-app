// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import 'helpers/hermes_news_fixture.dart';
import 'helpers/search_span_inspection.dart';

void main() {
  setUp(initTestPreferences);
  setUpAll(loadDesignGoldenFonts);
  tearDown(SearchHighlightKey.clear);

  testWidgets('visual search uses readable text and recalculates raw offsets', (
    tester,
  ) async {
    const source =
        '```ui\n{"type":"stats","items":[{"label":"needle","value":"12"}]}\n```';
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(
          body: TextBubble.content(
            content: source,
            isUser: false,
            highlightQuery: 'needle',
            registerHighlightKey: true,
            highlightRange: SearchTextRange(start: 46, end: 52),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(searchSpans(tester, 'needle'), hasLength(1));
    expect(find.textContaining('"type"', findRichText: true), findsNothing);
    expect(find.textContaining('```ui', findRichText: true), findsNothing);
    expect(SearchHighlightKey.currentKey?.currentContext, isNotNull);
  });

  for (final brightness in Brightness.values) {
    for (final desktop in [false, true]) {
      testWidgets('inline find highlight ${brightness.name} desktop=$desktop', (
        tester,
      ) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = desktop
            ? const Size(1100, 800)
            : const Size(412, 892);
        addTearDown(tester.view.reset);
        final scale = desktop ? 1.0 : 2.0;
        final root = GlobalKey();
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: RepaintBoundary(
              key: root,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final preset in [
                    AccentPresets.all.first,
                    AccentPresets.all[5],
                    AccentPresets.all.last,
                  ])
                    Theme(
                      data: AppTheme.fromSeed(preset.color, brightness),
                      child: Builder(
                        builder: (context) => Expanded(
                          child: ColoredBox(
                            color: context.chroma.canvas,
                            child: Padding(
                              padding: const EdgeInsets.all(24),
                              child: MediaQuery(
                                data: MediaQuery.of(context).copyWith(
                                  textScaler: TextScaler.linear(scale),
                                  disableAnimations: true,
                                ),
                                child: DefaultTextStyle(
                                  style: Theme.of(context).textTheme.bodyLarge!,
                                  child: const TextBubble.content(
                                    content:
                                        'A clear needle appears here. Another needle stays softer.',
                                    isUser: false,
                                    highlightQuery: 'needle',
                                    registerHighlightKey: true,
                                    highlightRange: SearchTextRange(
                                      start: 8,
                                      end: 14,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final highlights = searchSpans(tester, 'needle');
        expect(highlights, hasLength(6));
        for (var i = 0; i < 3; i++) {
          final chroma = tester.element(find.byType(TextBubble).at(i)).chroma;
          expect(highlights[2 * i].style!.backgroundColor, chroma.accent);
          expect(highlights[2 * i].style!.color, chroma.onAccent);
          expect(
            highlights[2 * i + 1].style!.backgroundColor,
            chroma.accentContainer,
          );
          expect(highlights[2 * i + 1].style!.color, chroma.textPrimary);
        }
        expect(SearchHighlightKey.currentKey?.currentContext, isNotNull);
        expect(tester.binding.hasScheduledFrame, isFalse);
        await expectLater(
          find.byKey(root),
          matchesGoldenFile(
            'goldens/message_find_${brightness.name}_${desktop ? 'desktop' : 'mobile'}.png',
          ),
        );
      });
    }
  }

  testWidgets('long matched phrases wrap without overflow at 2x', (
    tester,
  ) async {
    const phrase =
        'A long highlighted phrase that needs several lines on a narrow phone';
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: const TextScaler.linear(2),
              disableAnimations: false,
            ),
            child: const Scaffold(
              body: SizedBox(
                width: 240,
                child: TextBubble.content(
                  content: phrase,
                  isUser: false,
                  highlightQuery: phrase,
                  registerHighlightKey: true,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(phrase), findsOneWidget);
    expect(tester.takeException(), isNull);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  // Phone check 1.5.158: in-chat search put a Hermes answer back into its
  // source (`**…**`, `[label](url)`) until search closed.
  group('search mode renders Markdown', () {
    Future<void> pumpSearch(
      WidgetTester tester,
      String content,
      String query, {
      SearchTextRange? range,
    }) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: SingleChildScrollView(
              child: TextBubble.content(
                content: content,
                isUser: false,
                highlightQuery: query,
                highlightRange: range,
                registerHighlightKey: true,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    /// The highlighted message as read, matches included, in order.
    String shownText(WidgetTester tester) {
      final paragraph = tester.widget<Text>(
        find
            .descendant(
              of: find.byType(TextBubble),
              matching: find.byWidgetPredicate(
                (widget) => widget is Text && widget.textSpan != null,
              ),
            )
            .first,
      );
      final buffer = StringBuffer();
      void visit(InlineSpan span) {
        if (span is TextSpan) {
          buffer.write(span.text ?? '');
          span.children?.forEach(visit);
        } else if (span is WidgetSpan) {
          final match = find.descendant(
            of: find.byWidget(span.child),
            matching: find.byType(Text),
          );
          final text = tester.widget<Text>(match.first);
          buffer.write(text.data ?? text.textSpan!.toPlainText());
        }
      }

      visit(paragraph.textSpan!);
      return buffer.toString();
    }

    TextStyle? styleOf(WidgetTester tester, String text) {
      TextStyle? found;
      final paragraph = tester.widget<Text>(
        find
            .descendant(
              of: find.byType(TextBubble),
              matching: find.byWidgetPredicate(
                (widget) => widget is Text && widget.textSpan != null,
              ),
            )
            .first,
      );
      paragraph.textSpan!.visitChildren((span) {
        if (span is TextSpan && (span.text ?? '').contains(text)) {
          found = span.style;
          return false;
        }
        return true;
      });
      return found;
    }

    testWidgets('a Hermes news item reads as the message, not its source', (
      tester,
    ) async {
      await pumpSearch(tester, hermesNewsItem, 'Harbour');

      final shown = shownText(tester);
      expect(shown, isNot(contains('**')));
      expect(shown, isNot(contains('](')));
      expect(shown, isNot(contains('https://')));
      expect(
        shown,
        contains(
          'Источники: DEMO — Lighthouse Survey · '
          'DEMO — Island Lighthouses · Tide & Harbour',
        ),
      );
      expect(searchSpans(tester, 'Harbour'), hasLength(3));
      expect(styleOf(tester, 'Почему важно:')?.fontWeight, FontWeight.bold);
      expect(
        styleOf(tester, 'DEMO — Lighthouse Survey')?.decoration,
        TextDecoration.underline,
      );
      expect(SearchHighlightKey.currentKey?.currentContext, isNotNull);
    });

    testWidgets('a query inside a hidden link destination stays hidden', (
      tester,
    ) async {
      await pumpSearch(tester, hermesNewsItem, 'tideandharbour');

      final shown = shownText(tester);
      expect(shown, contains('Tide & Harbour'));
      expect(shown, isNot(contains(hermesNewsTideAndHarbourUrl)));
      expect(shown, isNot(contains(hermesNewsIslandsUrl)));
      expect(find.text('tideandharbour'), findsNothing);
    });

    testWidgets('code spans and blocks stay literal', (tester) async {
      await pumpSearch(
        tester,
        'Escape `**x**` and `&amp;` here.\n\n```md\n**x** [a](b)\n```',
        'x',
      );

      final shown = shownText(tester);
      expect(shown, contains('Escape **x** and &amp; here.'));
      expect(shown, contains('**x** [a](b)'));
      expect(shown, isNot(contains('```')));
    });

    testWidgets('a global search match keeps its place among the matches', (
      tester,
    ) async {
      const content =
          'One **needle** here. Then [a needle](https://example.com/a) '
          'and a third needle.';
      final second = content.indexOf('needle', content.indexOf('needle') + 1);
      await pumpSearch(
        tester,
        content,
        'needle',
        range: SearchTextRange(start: second, end: second + 6),
      );

      final highlights = searchSpans(tester, 'needle');
      final chroma = tester.element(find.byType(TextBubble)).chroma;
      expect(highlights.map((hit) => hit.style!.backgroundColor), [
        chroma.accentContainer,
        chroma.accent,
        chroma.accentContainer,
      ]);
    });
  });
}
