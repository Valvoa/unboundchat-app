// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/providers/chat_utility_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/code_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/message_actions.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

class _Clipboard extends Mock implements ChatClipboardController {}

/// Covers the markdown pre-normalizer at the widget level: the unit tests own
/// the rewriting rules, these own the claim that the rewriting actually
/// changes what `GptMarkdown` puts on screen.
void main() {
  const r5Source = 'Before.\n\$\$\nx^2 + y^2 = z^2\n\$\$\nAfter.';
  // Math is owned by GptMarkdown's transitive dependency, not by the app.
  Finder mathWidgets() => find.byWidgetPredicate(
    (widget) => widget.runtimeType.toString() == 'Math',
    description: 'flutter_math_fork Math widget',
  );
  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = true;
  });

  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
  });

  Widget subject(
    String content, {
    MessageTextRichContentPolicy policy = MessageTextRichContentPolicy.full,
  }) {
    return createTestApp(
      overrides: const [],
      theme: AppTheme.light.copyWith(platform: TargetPlatform.linux),
      child: Scaffold(
        body: SizedBox(
          width: 600,
          child: TextBubble(
            message: buildTestMessage(
              role: MessageRole.assistant,
              content: content,
            ),
            isUser: false,
            selectionOwnedByAncestor: true,
            richContentPolicy: policy,
          ),
        ),
      ),
    );
  }

  /// Absolute x of the first glyph of [needle], wherever it is laid out.
  ///
  /// A nested item is folded into the surrounding paragraph rather than given
  /// its own widget, so the paragraph origin alone would not see the indent.
  double glyphX(WidgetTester tester, String needle) {
    final finder = find.textContaining(needle, findRichText: true).first;
    final paragraph = tester.renderObject<RenderParagraph>(finder);
    final plain = paragraph.text.toPlainText(
      includeSemanticsLabels: false,
      includePlaceholders: false,
    );
    final caret = paragraph.getOffsetForCaret(
      TextPosition(offset: plain.indexOf(needle)),
      Rect.zero,
    );
    return tester.getTopLeft(finder).dx + caret.dx;
  }

  bool hasBoldSpan(WidgetTester tester, String text) {
    for (final element in find.byType(RichText).evaluate()) {
      final span = (element.renderObject! as RenderParagraph).text;
      var found = false;
      span.visitChildren((child) {
        if (child is TextSpan &&
            child.text == text &&
            (child.style?.fontWeight == FontWeight.bold ||
                child.style?.fontWeight == FontWeight.w700)) {
          found = true;
        }
        return true;
      });
      if (found) return true;
    }
    return false;
  }

  testWidgets('a long answer renders __bold__ as bold', (tester) async {
    await tester.pumpWidget(
      subject(
        '# Summary\n\nThe relay is __healthy__ right now.\n\n'
        '- It reconnects automatically\n- It retries idempotently\n',
      ),
    );
    await tester.pump();

    expect(hasBoldSpan(tester, 'healthy'), isTrue);
    expect(
      find.textContaining('__healthy__', findRichText: true),
      findsNothing,
    );
  });

  testWidgets('R5 display math renders a formula without dollar text', (
    tester,
  ) async {
    await tester.pumpWidget(subject(r5Source));
    await tester.pump();

    expect(mathWidgets(), findsOneWidget);
    expect(find.textContaining(r'$$', findRichText: true), findsNothing);
    expect(find.textContaining('Before.', findRichText: true), findsWidgets);
    expect(find.textContaining('After.', findRichText: true), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  for (final price in [r'$20', r'$20$']) {
    testWidgets('currency table keeps every row and literal $price', (
      tester,
    ) async {
      await tester.pumpWidget(
        subject(
          '| Restaurant | Price | Notes |\n|---|---|---|\n'
          '| First | $price | Great brunch |\n'
          r'| Second | $25 | Friendly vibe |'
          '\n'
          r'| Third | $30 | Gastropub |',
        ),
      );
      await tester.pump();

      final table = find.byType(Table);
      expect(table, findsOneWidget);
      expect(tester.widget<Table>(table).children, hasLength(4));
      for (final text in [
        price,
        r'$25',
        r'$30',
        'Friendly vibe',
        'Gastropub',
      ]) {
        expect(
          find.descendant(
            of: table,
            matching: find.textContaining(text, findRichText: true),
          ),
          findsOneWidget,
        );
      }
      expect(mathWidgets(), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('currency in rich prose stays literal', (tester) async {
    await tester.pumpWidget(subject('## Prices\n\nCosts \$5 and \$10.'));
    await tester.pump();
    expect(find.byType(GptMarkdown), findsOneWidget);
    expect(
      find.textContaining(r'Costs $5 and $10.', findRichText: true),
      findsOneWidget,
    );
    expect(mathWidgets(), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('restaurant price tiers preserve every table cell', (
    tester,
  ) async {
    const prices = [r'$20', r'$', r'$$', r'$$$', r'$$$$', r'$$-$$$'];
    await tester.pumpWidget(
      subject(
        '| Restaurant | Area | Price | Rating | Notes |\n'
        '|---|---|---|---|---|\n'
        r'| First | Centre | $20 | 4.5/5 | Great brunch |'
        '\n'
        r'| Second | Lower Town | $ | 4.5/5 | Friendly vibe |'
        '\n'
        r'| Bistro Špajza | Lower Town | $$ | 4.5/5 | Gastropub |'
        '\n'
        r'| Otto and Frank | Upper Town | $$$| 4.5/5 | Seasonal menu |'
        '\n'
        r'| Fifth | Centre | $$$$ | 4.5/5 | Fine dining |'
        '\n'
        r'| Sixth | Centre | $$-$$$ | 4.5/5 | Price range |',
      ),
    );
    await tester.pump();

    final table = find.byType(Table);
    expect(table, findsOneWidget);
    final rows = tester.widget<Table>(table).children;
    expect(rows, hasLength(prices.length + 1));
    for (var i = 0; i < prices.length; i++) {
      expect(rows[i + 1].children, hasLength(5));
      expect(
        find.descendant(
          of: find.byWidget(rows[i + 1].children[2]),
          matching: find.text(prices[i], findRichText: true),
        ),
        findsOneWidget,
      );
    }
    expect(mathWidgets(), findsNothing);
    expect(tester.takeException(), isNull);
  });

  for (final cell in [r'$$ ', r'$$', r'$$-$$$']) {
    testWidgets('price tier at row end stays literal: $cell', (tester) async {
      await tester.pumpWidget(
        subject(
          '| Name | Price |\n|---|---|\n| First |$cell|\n| Second |$cell|',
        ),
      );
      await tester.pump();
      final table = find.byType(Table);
      expect(table, findsOneWidget);
      expect(tester.widget<Table>(table).children, hasLength(3));
      expect(mathWidgets(), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  for (final delimiters in [
    (r'$', r'$'),
    (r'$$', r'$$'),
    (r'\(', r'\)'),
    (r'\[', r'\]'),
  ]) {
    final (open, close) = delimiters;
    testWidgets('math cannot cross table cells: $open', (tester) async {
      await tester.pumpWidget(
        subject('| Value | Notes |\n|---|---|\n| ${open}x | y$close |'),
      );
      await tester.pump();
      expect(mathWidgets(), findsNothing);
      final table = find.byType(Table);
      expect(table, findsOneWidget);
      expect(tester.widget<Table>(table).children, hasLength(2));
      expect(tester.takeException(), isNull);
    });

    testWidgets('complete math stays within a table cell: $open', (
      tester,
    ) async {
      await tester.pumpWidget(
        subject('| Value | Notes |\n|---|---|\n| ${open}x^2$close | Formula |'),
      );
      await tester.pump();
      expect(find.byType(Table), findsOneWidget);
      expect(mathWidgets(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  for (final source in [
    '\$\$x\n| Value | Notes |\n|---|---|\n| y\$\$ | End |',
    '\\[x\n| Value | Notes |\n|---|---|\n| y\\] | End |',
    '\$\$x\n--- | ---\ny\$\$',
    '\\[x\n--- | ---\ny\\]',
    '| \\[x | Notes |\ny\\]',
    '| \\[x | y\\] |',
    '| \\(x | y\\) |',
    '\\[x\r\n  | Value | Notes |\r\ny\\]',
    '\\[x\n:--- | ---:\ny\\]',
    '| Value | Notes |\n|---|---|\n| \\[   \\] | Empty |',
  ]) {
    testWidgets('display math cannot consume table rows: $source', (
      tester,
    ) async {
      await tester.pumpWidget(subject('## Result\n\n$source'));
      await tester.pump();
      expect(mathWidgets(), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  for (final source in [
    '## Result\n\n\$x\n+y\$',
    '## Result\n\n\\(x\n+y\\)',
    '## Result\n\n\\(x\r+y\\)',
    '| Value | Notes |\n|---|---|\n| \\(x | First |\n| y\\) | Second |',
  ]) {
    testWidgets('inline math cannot cross a row or newline: $source', (
      tester,
    ) async {
      await tester.pumpWidget(subject(source));
      await tester.pump();
      expect(mathWidgets(), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  for (final source in [
    r'$x^2$',
    r'$\frac{a}{b}$',
    r'$$E=mc^2$$',
    r'\(x^2\)',
    '\$\$E=\nmc^2\$\$',
    '\\[E=\nmc^2\\]',
    r'$$\int x\,dx$$',
    r'Before $$\int x\,dx$$ after.',
    r'\(x | y\)',
    r'\[x | y\]',
  ]) {
    testWidgets('real math still renders: $source', (tester) async {
      await tester.pumpWidget(subject('## Result\n\n$source'));
      await tester.pump();
      expect(mathWidgets(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  for (final source in [
    r'Before. $$x^2$$ After.',
    r'Before. \[x^2\] After.',
    'Before.\n\\[\nx^2\n\\]\nAfter.',
  ]) {
    testWidgets('display math has its own row: $source', (tester) async {
      await tester.pumpWidget(subject(source));
      await tester.pump();

      expect(find.byType(GptMarkdown), findsOneWidget);
      expect(mathWidgets(), findsOneWidget);
      expect(find.textContaining(r'$$', findRichText: true), findsNothing);
      expect(find.textContaining(r'\[', findRichText: true), findsNothing);

      final paragraphFinder = find
          .textContaining('Before.', findRichText: true)
          .first;
      final paragraph = tester.renderObject<RenderParagraph>(paragraphFinder);
      final text = paragraph.text.toPlainText();
      final top = tester.getTopLeft(paragraphFinder).dy;
      double textY(String needle) =>
          top +
          paragraph
              .getOffsetForCaret(
                TextPosition(offset: text.indexOf(needle)),
                Rect.zero,
              )
              .dy;
      final math = tester.getRect(mathWidgets());
      expect(math.top, greaterThan(textY('Before.')));
      expect(textY('After.'), greaterThanOrEqualTo(math.bottom));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('copy and share keep dollar source after math is rendered', (
    tester,
  ) async {
    final message = buildTestMessage(
      role: MessageRole.assistant,
      content: r5Source,
    );
    final clipboard = _Clipboard();
    when(() => clipboard.copyAsRichText(any())).thenAnswer((_) async => true);
    when(() => clipboard.copyPlainText(any())).thenAnswer((_) async {});
    final shares = <MethodCall>[];
    const channel = MethodChannel('dev.fluttercommunity.plus/share');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      shares.add(call);
      return 'dev.fluttercommunity.plus/share/success';
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          chatClipboardControllerProvider.overrideWithValue(clipboard),
        ],
        child: Scaffold(
          body: Column(
            children: [
              TextBubble(
                message: message,
                isUser: false,
                selectionOwnedByAncestor: true,
              ),
              Builder(
                builder: (context) => MessageActions(
                  message: message,
                  isUser: false,
                  colorScheme: Theme.of(context).colorScheme,
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(mathWidgets(), findsOneWidget);

    await tester.tap(find.text('Copy'));
    await tester.pumpAndSettle();
    verify(() => clipboard.copyAsRichText(r5Source)).called(1);
    for (final label in ['Copy text', 'Copy as Markdown', 'More…']) {
      await tester.tap(find.text('Share'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }
    final copies = verify(
      () => clipboard.copyPlainText(captureAny()),
    ).captured.cast<String>();
    expect(copies, hasLength(2));
    expect(copies.first, contains(r'$$'));
    expect(copies.first, isNot(contains(r'\[')));
    expect(copies.last, r5Source);
    expect((shares.single.arguments as Map)['text'], r5Source);
    expect(message.content, r5Source);
  });

  testWidgets('nested list levels land on visibly different columns', (
    tester,
  ) async {
    await tester.pumpWidget(
      subject(
        '# Plan\n\n- Level1\n    - Level2\n        - Level3\n'
        '            - Level4\n',
      ),
    );
    await tester.pump();

    final x1 = glyphX(tester, 'Level1');
    final x2 = glyphX(tester, 'Level2');
    final x3 = glyphX(tester, 'Level3');
    final x4 = glyphX(tester, 'Level4');

    expect(x2 - x1, greaterThan(8));
    expect(x3 - x2, greaterThan(8));
    expect(x4 - x3, greaterThan(8));
  });

  testWidgets('a nested ordered list keeps its numbers and indents', (
    tester,
  ) async {
    await tester.pumpWidget(subject('# Steps\n\n1. First\n    1. Inner\n'));
    await tester.pump();

    expect(glyphX(tester, 'Inner'), greaterThan(glyphX(tester, 'First')));
    expect(find.textContaining('Inner', findRichText: true), findsWidgets);
  });

  testWidgets('a table without outer pipes renders as a table', (tester) async {
    await tester.pumpWidget(
      subject('# Status\n\nName | Age\n--- | ---\nAda | 36\nAlan | 41\n'),
    );
    await tester.pump();

    expect(find.byType(Table), findsOneWidget);
    expect(find.textContaining('Ada | 36', findRichText: true), findsNothing);
  });

  testWidgets('a URL inside a fenced block is not linkified', (tester) async {
    const url = 'https://api.example.com/v1/items?id=7';
    await tester.pumpWidget(
      subject('# Call\n\n```bash\ncurl $url\n```\n\nSee $url for docs.\n'),
    );
    await tester.pump();

    final code = tester.widget<CodeBubble>(find.byType(CodeBubble)).code;
    expect(code.trim(), 'curl $url');
    expect(code, isNot(contains('](')));
    // The prose copy outside the fence still becomes a tappable link.
    expect(find.byType(MouseRegion), findsWidgets);
  });

  testWidgets('a URL inside an inline code span is not linkified', (
    tester,
  ) async {
    const url = 'https://api.example.com/ping';
    await tester.pumpWidget(subject('# Ping\n\nRun `curl $url` now.\n'));
    await tester.pump();

    final rendered = find
        .byType(RichText)
        .evaluate()
        .map(
          (e) => (e.renderObject! as RenderParagraph).text.toPlainText(
            includeSemanticsLabels: false,
            includePlaceholders: false,
          ),
        )
        .join('\n');
    expect(rendered, contains('curl $url'));
    expect(rendered, isNot(contains('](')));
  });

  testWidgets('text-only rich content stays inert after normalization', (
    tester,
  ) async {
    await tester.pumpWidget(
      subject(
        '# Hermes\n\n__Bold__ reply.\n\n'
        '```mermaid\ngraph TD; A-->B;\n```\n\n'
        '![remote](https://example.com/a.png)\n',
        policy: MessageTextRichContentPolicy.textOnly,
      ),
    );
    await tester.pump();

    expect(hasBoldSpan(tester, 'Bold'), isTrue);
    expect(
      find.byKey(const ValueKey('hermes-rich-image-placeholder')),
      findsOneWidget,
    );
    expect(find.byType(CodeBubble), findsNothing);
  });
}
