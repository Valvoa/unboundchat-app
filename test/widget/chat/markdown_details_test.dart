// SPDX-License-Identifier: MIT
import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/markdown_details_section.dart';
import 'package:unboundchat/features/chat/presentation/widgets/diagram_block.dart';
import 'package:unboundchat/features/chat/presentation/widgets/assistant_remote_image.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_only_code_block.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import 'helpers/search_span_inspection.dart';

const sample =
    '<details>\n<summary>More</summary>\n**Secret body**\n</details>';

Widget subject({
  bool hermes = false,
  bool reduced = false,
  String content = sample,
  String? query,
  ThemeData? theme,
  double width = 360,
  double textScale = 1,
}) {
  Widget bubble = TextBubble(
    message: buildTestMessage(content: content, role: MessageRole.assistant),
    isUser: false,
    highlightQuery: query,
    selectionOwnedByAncestor: hermes,
    richContentPolicy: hermes
        ? MessageTextRichContentPolicy.textOnly
        : MessageTextRichContentPolicy.full,
  );
  if (hermes) bubble = SelectionArea(child: bubble);
  return createTestApp(
    overrides: const [],
    theme: theme,
    child: Scaffold(
      body: MediaQuery(
        data: MediaQueryData(
          disableAnimations: reduced,
          textScaler: TextScaler.linear(textScale),
        ),
        child: SizedBox(width: width, child: bubble),
      ),
    ),
  );
}

Finder bodyText() => find.text('Secret body', findRichText: true);

void main() {
  setUp(() {
    PlatformUI.debugIsDesktopOverride = true;
  });
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  for (final hermes in [false, true]) {
    final mode = hermes ? 'Hermes' : 'ordinary';
    testWidgets('$mode collapsed hides body; tap renders bold body', (
      tester,
    ) async {
      await tester.pumpWidget(subject(hermes: hermes));
      expect(find.text('More', findRichText: true), findsOneWidget);
      expect(bodyText(), findsNothing);
      expect(find.byType(MarkdownDetailsSection), findsOneWidget);
      await tester.tap(find.text('More', findRichText: true));
      await tester.pumpAndSettle();
      expect(bodyText(), findsOneWidget);
      final rich = tester.widget<RichText>(bodyText());
      bool bold(InlineSpan span) =>
          span is TextSpan &&
          ((span.toPlainText() == 'Secret body' &&
                  span.style?.fontWeight == FontWeight.bold) ||
              (span.children?.any(bold) ?? false));
      expect(bold(rich.text), isTrue);
    });

    testWidgets('$mode open starts expanded and semantics track toggles', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();

      await tester.pumpWidget(
        subject(
          hermes: hermes,
          content: sample.replaceFirst('<details>', '<details open>'),
        ),
      );
      expect(bodyText(), findsOneWidget);
      var node = tester.getSemantics(find.bySemanticsLabel('More'));
      expect(
        node.getSemanticsData().flagsCollection.isExpanded,
        Tristate.isTrue,
      );
      expect(node.getSemanticsData().flagsCollection.isButton, isTrue);
      await tester.tap(find.text('More', findRichText: true));
      await tester.pumpAndSettle();
      node = tester.getSemantics(find.bySemanticsLabel('More'));
      expect(
        node.getSemanticsData().flagsCollection.isExpanded,
        Tristate.isFalse,
      );
      expect(bodyText(), findsNothing);
      handle.dispose();
    });

    testWidgets('$mode reduced motion expands in one frame', (tester) async {
      await tester.pumpWidget(subject(hermes: hermes, reduced: true));
      await tester.tap(find.text('More', findRichText: true));
      await tester.pump();
      expect(bodyText(), findsOneWidget);
      final transition = tester.widget<SizeTransition>(
        find.byType(SizeTransition),
      );
      expect(transition.sizeFactor.value, 1);
      expect(transition.sizeFactor.isCompleted, isTrue);
    });
  }

  testWidgets('keyboard Enter and Space toggle', (tester) async {
    await tester.pumpWidget(subject());
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(bodyText(), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(bodyText(), findsNothing);
  });

  testWidgets('streaming starts open and closes on completion', (tester) async {
    await tester.pumpWidget(
      subject(content: sample.replaceFirst('</details>', '')),
    );
    expect(bodyText(), findsOneWidget);
    await tester.pumpWidget(subject());
    await tester.pumpAndSettle();
    expect(bodyText(), findsNothing);
  });

  testWidgets('text-only keeps images and diagrams inert inside details', (
    tester,
  ) async {
    await tester.pumpWidget(
      subject(
        hermes: true,
        content:
            '<details open><summary>Media</summary>\n![image](https://example.com/a.png)\n\n```mermaid\ngraph TD; A-->B\n```\n</details>',
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AssistantRemoteImage), findsNothing);
    expect(find.byType(DiagramBlockWidget), findsNothing);
    expect(find.byType(TextOnlyCodeBlock), findsOneWidget);
    expect(
      find.byKey(const ValueKey('hermes-rich-image-placeholder')),
      findsOneWidget,
    );
  });

  testWidgets('nested details stop at depth three with literal deeper tags', (
    tester,
  ) async {
    var content = 'leaf';
    for (var i = 4; i >= 1; i--) {
      content =
          '<details open><summary>Level $i</summary>\n$content\n</details>';
    }
    await tester.pumpWidget(subject(content: content));
    await tester.pumpAndSettle();
    expect(find.byType(MarkdownDetailsSection), findsNWidgets(3));
    expect(
      find.textContaining('<details open>', findRichText: true),
      findsWidgets,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('empty summary uses the localized default', (tester) async {
    await tester.pumpWidget(subject(content: '<details>\nbody\n</details>'));
    expect(find.text('Details', findRichText: true), findsOneWidget);
  });

  testWidgets(
    'long scaled summaries fit light/dark, narrow/wide and accent extremes',
    (tester) async {
      for (final brightness in Brightness.values) {
        for (final width in [280.0, 760.0]) {
          for (final accent in [
            AccentPresets.all.first,
            AccentPresets.all[5],
          ]) {
            PlatformUI.debugIsDesktopOverride = width > 300;
            await tester.pumpWidget(
              subject(
                theme: AppTheme.fromSeed(accent.color, brightness),
                width: width,
                textScale: 2,
                reduced: true,
                content: sample.replaceFirst(
                  'More',
                  'A longer summary with **bold** words that must wrap clearly',
                ),
              ),
            );
            final row = find
                .descendant(
                  of: find.byType(MarkdownDetailsSection),
                  matching: find.byType(InkWell),
                )
                .first;
            expect(tester.getSize(row).height, greaterThanOrEqualTo(44));
            expect(tester.getSize(row).width, width);
            await tester.tap(row);
            await tester.pump();
            expect(bodyText(), findsOneWidget);
            expect(tester.takeException(), isNull);
            await tester.pumpWidget(const SizedBox.shrink());
          }
        }
      }
    },
  );

  // Search used to show the message source, tags and all. It now reads as
  // the message, with the disclosure open as text so the match stays visible.
  testWidgets('search opens a disclosure as text, without its tags', (
    tester,
  ) async {
    await tester.pumpWidget(subject(query: 'Secret'));
    expect(find.byType(MarkdownDetailsSection), findsNothing);
    expect(find.textContaining('<', findRichText: true), findsNothing);
    expect(find.textContaining('**', findRichText: true), findsNothing);
    expect(find.textContaining('More', findRichText: true), findsOneWidget);
    expect(searchSpans(tester, 'Secret'), hasLength(1));
  });
}
