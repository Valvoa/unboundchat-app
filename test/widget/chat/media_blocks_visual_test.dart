// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_shell.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';
import 'package:unboundchat/shared/widgets/linear_markdown_components.dart';

import '../../fixtures/media_blocks.dart';
import '../../helpers/test_app.dart';

Future<void> _mount(
  WidgetTester tester,
  String type, [
  Map<String, dynamic> extra = const {},
]) => tester.pumpWidget(
  createTestApp(
    overrides: const [],
    child: Scaffold(
      body: UiBlockView(
        block: parseUiBlock(
          jsonEncode({'type': type, ...mediaExamples[type]!, ...extra}),
        ),
      ),
    ),
  ),
);

void main() {
  setUpAll(initTestPreferences);

  for (final type in ['faq', 'links']) {
    for (final header in [false, true]) {
      testWidgets('$type only divides rows and a present header: $header', (
        tester,
      ) async {
        await _mount(tester, type, {
          if (header) 'title': 'Travel notes',
          'items': type == 'faq'
              ? [
                  {'q': 'Where?', 'a': 'Tenerife'},
                  {'q': 'When?', 'a': 'October'},
                ]
              : [
                  {'title': 'Guide', 'url': 'https://example.org/guide'},
                  {'title': 'Map', 'url': 'https://example.org/map'},
                ],
        });
        expect(find.byType(Divider), findsNWidgets(header ? 2 : 1));
      });
    }
  }

  testWidgets('first checklist row has no top rule', (tester) async {
    await _mount(tester, 'checklist');
    final first = find.byKey(const ValueKey('checklist-0'));
    expect(
      find.ancestor(
        of: first,
        matching: find.byWidgetPredicate((widget) {
          if (widget is! DecoratedBox || widget.decoration is! BoxDecoration) {
            return false;
          }
          final border = (widget.decoration as BoxDecoration).border;
          return border is Border && border.top.style == BorderStyle.solid;
        }),
      ),
      findsNothing,
    );
    expect(find.byType(Divider), findsOneWidget);
  });

  testWidgets('recipe pill reaches the header trailing inset', (tester) async {
    await _mount(tester, 'recipe');
    expect(
      tester.getRect(find.byKey(const ValueKey('recipe-servings-pill'))).right,
      closeTo(
        tester.getRect(find.byType(UiBlockShell)).right -
            UiBlockShell.horizontalInset,
        .01,
      ),
    );
  });

  testWidgets('checklist count reaches the header trailing inset', (
    tester,
  ) async {
    await _mount(tester, 'checklist');
    final shell = tester.getRect(find.byType(UiBlockShell));
    expect(
      tester.getRect(find.text('1 / 2')).right,
      closeTo(shell.right - UiBlockShell.horizontalInset, .01),
    );
    final style = tester.widget<Text>(find.text('1 / 2')).style!;
    expect(style.fontFamily, 'JetBrainsMono');
    expect(style.fontSize, 10);
    expect(style.letterSpacing, .8);
  });

  testWidgets('checklist groups and rows use the compact mockup style', (
    tester,
  ) async {
    await _mount(tester, 'checklist');
    final c = tester.element(find.byType(UiBlockShell)).chroma;
    expect(find.text('BEACH'), findsOneWidget);
    final group = tester.widget<Text>(find.text('BEACH')).style!;
    expect(group.fontFamily, 'JetBrainsMono');
    expect(group.fontSize, 10);
    expect(group.letterSpacing, .8);
    expect(group.color, c.textTertiary);
    // No line above the first group row; one line between its two rows.
    expect(find.byType(Divider), findsOneWidget);
    final row = find.byKey(const ValueKey('checklist-0'));
    final padding = tester.widgetList<Padding>(
      find.descendant(of: row, matching: find.byType(Padding)),
    );
    expect(
      padding.any(
        (p) =>
            p.padding ==
            const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      ),
      isTrue,
    );
    final box = find.byKey(const ValueKey('checklist-box-0'));
    expect(tester.getSize(box), const Size(20, 20));
    expect(
      (tester.widget<Container>(box).decoration! as BoxDecoration).borderRadius,
      BorderRadius.circular(AppRadius.badge),
    );
    final checked = tester.widget<Text>(find.text('Water')).style!;
    expect(checked.color, c.textTertiary);
    expect(checked.decoration, TextDecoration.lineThrough);
    expect(
      tester.getSize(row).height,
      greaterThanOrEqualTo(AppLayout.hitTarget),
    );
  });

  testWidgets('recipe has a small pill, mono time and fixed quantity grid', (
    tester,
  ) async {
    await _mount(tester, 'recipe');
    final c = tester.element(find.byType(UiBlockShell)).chroma;
    final time = tester.widget<Text>(find.text('30 min')).style!;
    expect(time.fontFamily, 'JetBrainsMono');
    expect(time.color, c.textTertiary);
    final qty = tester.widget<Text>(find.text('½ tsp'));
    expect(qty.textAlign, TextAlign.end);
    expect(qty.style!.fontWeight, FontWeight.w600);
    expect(qty.style!.color, c.accentInk);
    expect(
      tester.getSize(find.byKey(const ValueKey('recipe-servings-pill'))).height,
      30,
    );
    final first = tester.getRect(find.byKey(const ValueKey('recipe-qty-0')));
    final second = tester.getRect(find.byKey(const ValueKey('recipe-qty-1')));
    expect(first.width, 70);
    expect(second.left, first.left);
    expect(second.width, first.width);
    expect(tester.widget<Text>(find.text('salt')).style!.color, c.textPrimary);
  });

  testWidgets('recipe steps reuse the Markdown numbered plates', (
    tester,
  ) async {
    await _mount(tester, 'recipe');
    final plates = find.byType(MarkdownListMarker);
    expect(plates, findsNWidgets(2));
    expect(tester.getSize(plates.first), const Size(18, 18));
    expect(tester.widget<MarkdownListMarker>(plates.first).number, '1');
    expect(find.text('1. Mix'), findsNothing);
    expect(find.text('Mix'), findsOneWidget);
  });

  testWidgets('large text keeps recipe numbers inside their plates', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(2)),
          child: Scaffold(
            body: UiBlockView(
              block: parseUiBlock(
                jsonEncode({
                  'type': 'recipe',
                  ...mediaExamples['recipe']!,
                  'servings': 100,
                }),
              ),
            ),
          ),
        ),
      ),
    );
    final number = tester.renderObject<RenderParagraph>(find.text('1'));
    final painter = TextPainter(
      text: number.text,
      textDirection: number.textDirection,
      textScaler: number.textScaler,
    )..layout();
    addTearDown(painter.dispose);
    expect(
      painter.height,
      lessThanOrEqualTo(
        tester.getSize(find.byType(MarkdownListMarker).first).height,
      ),
    );
    expect(
      tester.getSize(find.text('100')).height,
      lessThanOrEqualTo(
        tester
            .getSize(find.byKey(const ValueKey('recipe-servings-pill')))
            .height,
      ),
    );
  });

  testWidgets('FAQ answer is regular secondary copy; question stays strong', (
    tester,
  ) async {
    await _mount(tester, 'faq');
    final c = tester.element(find.byType(UiBlockShell)).chroma;
    final answer = tester.widget<GptMarkdown>(find.byType(GptMarkdown)).style!;
    expect(answer.fontSize, 13.5);
    expect(answer.fontWeight, FontWeight.w400);
    expect(answer.height, 1.5);
    expect(answer.color, c.textSecondary);
    final question = tester.widget<Text>(find.text('Where?')).style!;
    expect(question.fontSize, 14);
    expect(question.fontWeight, FontWeight.w600);
    expect(question.color, c.textPrimary);
  });

  testWidgets('calendar action is primary; link stays secondary', (
    tester,
  ) async {
    await _mount(tester, 'event', {'url': 'https://example.org/walk'});
    final calendar = find.byKey(const ValueKey('event-calendar'));
    expect(tester.widget(calendar), isA<FilledButton>());
    final c = tester.element(calendar).chroma;
    final style = tester.widget<FilledButton>(calendar).style!;
    expect(style.backgroundColor!.resolve({}), c.accent);
    expect(style.foregroundColor!.resolve({}), c.onAccent);
    expect(find.byType(OutlinedButton), findsOneWidget);
  });
}
