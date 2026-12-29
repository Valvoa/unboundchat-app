// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gpt_markdown/custom_widgets/custom_divider.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/lightweight_markdown.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

void main() {
  for (final ancestor in [false, true]) {
    testWidgets(
      'inline code speech and selection use text ancestor=$ancestor',
      (tester) async {
        final semantics = tester.ensureSemantics();
        try {
          await tester.pumpWidget(
            createTestApp(
              overrides: [],
              child: Scaffold(
                body: LightweightMarkdown(
                  content: 'returned `foo_bar`.',
                  selectionOwnedByAncestor: ancestor,
                ),
              ),
            ),
          );
          await tester.pump();
          if (ancestor) {
            expect(find.bySemanticsLabel('returned foo_bar.'), findsWidgets);
          } else {
            expect(
              tester.getSemantics(find.byType(EditableText)).value,
              'returned foo_bar.',
            );
          }
          expect(find.bySemanticsLabel(RegExp('\uFFFC')), findsNothing);
          final span = ancestor
              ? tester
                    .widget<Text>(
                      find.byWidgetPredicate(
                        (w) => w is Text && w.textSpan != null,
                      ),
                    )
                    .textSpan!
              : tester
                    .widget<SelectableText>(find.byType(SelectableText))
                    .textSpan!;
          expect(span.toPlainText(), 'returned foo_bar.');
          if (!ancestor) {
            final editable = tester.state<EditableTextState>(
              find.byType(EditableText),
            );
            expect(editable.textEditingValue.text, 'returned foo_bar.');
            String? copied;
            final messenger = tester.binding.defaultBinaryMessenger;
            messenger.setMockMethodCallHandler(SystemChannels.platform, (
              call,
            ) async {
              if (call.method == 'Clipboard.setData') {
                copied = (call.arguments as Map)['text'] as String;
              }
              return null;
            });
            try {
              editable.selectAll(SelectionChangedCause.keyboard);
              editable.copySelection(SelectionChangedCause.keyboard);
              await tester.pump();
              expect(copied, 'returned foo_bar.');
            } finally {
              messenger.setMockMethodCallHandler(SystemChannels.platform, null);
            }
          }
        } finally {
          semantics.dispose();
        }
      },
    );
  }

  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = true;
  });
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  Widget subject(String content) => createTestApp(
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
        ),
      ),
    ),
  );

  bool hasSpan(String text, bool Function(TextStyle?) check) {
    for (final element in find.byType(RichText).evaluate()) {
      final span = (element.renderObject! as RenderParagraph).text;
      var found = false;
      span.visitChildren((child) {
        if (child is TextSpan && child.text == text && check(child.style)) {
          found = true;
        }
        return true;
      });
      if (found) return true;
    }
    return false;
  }

  testWidgets('full Markdown inline code remains spoken', (tester) async {
    final semantics = tester.ensureSemantics();
    try {
      await tester.pumpWidget(subject('## Result\n\nreturned `foo_bar`.'));
      await tester.pump();
      expect(find.bySemanticsLabel(RegExp('foo_bar')), findsWidgets);
      expect(find.bySemanticsLabel(RegExp('\uFFFC')), findsNothing);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('asterisk and underscore rules render as lines', (tester) async {
    for (final rule in ['***', '___']) {
      await tester.pumpWidget(subject('Above\n\n$rule\n\nBelow'));
      await tester.pump();
      expect(find.byType(CustomDivider), findsOneWidget, reason: rule);
    }
  });

  testWidgets('colon-aligned table renders as a table', (tester) async {
    await tester.pumpWidget(subject('| A | B |\n|:-:|:--|\n| 1 | 2 |'));
    await tester.pump();
    expect(find.byType(Table), findsOneWidget);
    await tester.pumpWidget(subject('A | B\n:-: | :--\n1 | 2'));
    await tester.pump();
    expect(find.byType(Table), findsOneWidget);
  });

  testWidgets('table scrollbar stays at the table edge above system insets', (
    tester,
  ) async {
    for (final variant in [
      (
        width: 320.0,
        brightness: Brightness.dark,
        scale: 1.0,
        seed: Colors.yellow,
      ),
      (
        width: 412.0,
        brightness: Brightness.light,
        scale: 2.0,
        seed: Colors.black,
      ),
      (
        width: 1200.0,
        brightness: Brightness.light,
        scale: 1.0,
        seed: Colors.yellow,
      ),
      (
        width: 1200.0,
        brightness: Brightness.dark,
        scale: 2.0,
        seed: Colors.black,
      ),
    ]) {
      await tester.binding.setSurfaceSize(Size(variant.width, 1200));
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          theme: AppTheme.fromSeed(
            variant.seed,
            variant.brightness,
          ).copyWith(platform: TargetPlatform.android),
          child: MediaQuery(
            data: MediaQueryData(
              padding: const EdgeInsets.only(bottom: 48),
              textScaler: TextScaler.linear(variant.scale),
              disableAnimations: true,
            ),
            child: Scaffold(
              body: SizedBox(
                width: variant.width,
                child: TextBubble(
                  message: buildTestMessage(
                    role: MessageRole.assistant,
                    content:
                        '| Day | Weather with a deliberately wide column |\n|---|---|\n'
                        '| Monday | A very long weather description that overflows |\n'
                        '| Tuesday | Clear |\n| Wednesday | Cloudy |\n| Thursday | Rain |',
                  ),
                  isUser: false,
                  selectionOwnedByAncestor: true,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final painter = tester
          .widgetList<CustomPaint>(find.byType(CustomPaint))
          .map((widget) => widget.foregroundPainter)
          .whereType<ScrollbarPainter>()
          .single;
      expect(painter.padding, EdgeInsets.zero);
      expect(tester.takeException(), isNull);
    }
    addTearDown(() => tester.binding.setSurfaceSize(null));
  });

  testWidgets('table scales once under accessible text scaling', (
    tester,
  ) async {
    await initTestPreferences();
    final heights = <double>[];
    for (final scale in [1.0, 2.0]) {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          theme: AppTheme.light,
          child: MediaQuery(
            data: MediaQueryData(
              size: const Size(412, 892),
              textScaler: TextScaler.linear(scale),
            ),
            child: Scaffold(
              body: TextBubble(
                message: buildTestMessage(
                  role: MessageRole.assistant,
                  content:
                      '| Day | Weather |\n|---|---|\n| Monday | Clear |\n| Tuesday | Cloudy |',
                ),
                isUser: false,
                selectionOwnedByAncestor: true,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      heights.add(
        tester.getBottomRight(find.byType(Table)).dy -
            tester.getTopLeft(find.byType(Table)).dy,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    }
    expect(
      heights.last,
      closeTo(heights.first * 2, 1),
      reason: 'Table text should follow system scaling once',
    );
  });

  testWidgets('headings follow accessible text scaling exactly once', (
    tester,
  ) async {
    final heights = <double>[];
    for (final scale in [1.0, 2.0]) {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          theme: AppTheme.light,
          child: MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(scale)),
            child: Scaffold(
              body: TextBubble(
                message: buildTestMessage(
                  role: MessageRole.assistant,
                  content: '### Heading',
                ),
                isUser: false,
                selectionOwnedByAncestor: true,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final heading = find.byWidgetPredicate(
        (widget) =>
            widget is Text && widget.textSpan?.toPlainText() == 'HEADING',
      );
      heights.add(
        tester.getBottomRight(heading).dy - tester.getTopLeft(heading).dy,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    }
    expect(heights.last, closeTo(heights.first * 2, 1));
  });

  testWidgets('safe dollar math is math, currency stays text', (tester) async {
    await tester.pumpWidget(subject(r'Area is $x^2$.'));
    await tester.pump();
    expect(find.byType(GptMarkdown), findsOneWidget);
    expect(
      tester.widget<GptMarkdown>(find.byType(GptMarkdown)).data,
      r'Area is \(x^2\).',
    );

    await tester.pumpWidget(subject(r'Costs $5 and $10.'));
    await tester.pump();
    expect(find.byType(LightweightMarkdown), findsOneWidget);
    expect(
      find.textContaining(r'Costs $5 and $10.', findRichText: true),
      findsOneWidget,
    );
  });

  testWidgets('top-level plus bullets render as a list', (tester) async {
    await tester.pumpWidget(subject('+ First\n+ Second'));
    await tester.pump();
    expect(find.byType(LightweightMarkdown), findsNothing);
    expect(find.textContaining('+ First', findRichText: true), findsNothing);
  });

  testWidgets('underline HTML renders in a simple message', (tester) async {
    await tester.pumpWidget(subject('A <u>word</u>.'));
    await tester.pump();
    expect(find.byType(LightweightMarkdown), findsNothing);
    expect(
      hasSpan('word', (style) => style?.decoration == TextDecoration.underline),
      isTrue,
    );
  });

  testWidgets('sub, sup and mark HTML render', (tester) async {
    await tester.pumpWidget(
      subject('H<sub>2</sub>O x<sup>2</sup> <mark>key</mark>'),
    );
    await tester.pump();
    expect(find.byType(LightweightMarkdown), findsNothing);
    expect(find.textContaining('<sub>', findRichText: true), findsNothing);
    expect(find.textContaining('<sup>', findRichText: true), findsNothing);
    expect(hasSpan('key', (style) => style?.backgroundColor != null), isTrue);
  });
}
