// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gpt_markdown/custom_widgets/custom_divider.dart';
import 'package:mocktail/mocktail.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:unboundchat/features/chat/presentation/widgets/markdown_answer_table.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/chat/data/providers/chat_utility_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/shared/widgets/linear_markdown_components.dart';

import '../../helpers/test_app.dart';

class _Clipboard extends Mock implements ChatClipboardController {}

void main() {
  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = true;
  });
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  Widget subject(String source, {ChatClipboardController? clipboard}) =>
      createTestApp(
        overrides: [
          if (clipboard != null)
            chatClipboardControllerProvider.overrideWithValue(clipboard),
        ],
        child: Scaffold(
          body: SingleChildScrollView(
            child: SizedBox(
              width: 390,
              child: TextBubble.content(content: source, isUser: false),
            ),
          ),
        ),
      );

  testWidgets('uppercase labels preserve case-sensitive link destinations', (
    tester,
  ) async {
    final opened = <String>[];
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: GptMarkdown(
            '### [Guide](https://example.com/CaseSensitive)\n\n'
            '| [Docs](https://example.com/ApiV2) |\n|---|\n| Read |',
            components: linearMarkdownComponents(
              MarkdownComponent.globalComponents,
              answerStyle: true,
            ),
            tableBuilder: (context, rows, style, config) =>
                MarkdownAnswerTable(rows: rows, config: config),
            linkBuilder: (context, span, url, style) => Text.rich(span),
            onLinkTap: (url, title) => opened.add(url),
          ),
        ),
      ),
    );
    await tester.tap(find.text('GUIDE', findRichText: true));
    await tester.tap(find.text('DOCS', findRichText: true));
    expect(opened, [
      'https://example.com/CaseSensitive',
      'https://example.com/ApiV2',
    ]);
  });

  testWidgets('headings use calm roles without an h1 rule', (tester) async {
    await tester.pumpWidget(
      subject('# Main title\n\n## Next part\n\n### Small label'),
    );
    expect(find.byType(CustomDivider), findsNothing);
    TextStyle styleOf(String text) {
      final paragraph = tester.renderObject<RenderParagraph>(
        find.text(text, findRichText: true).first,
      );
      TextStyle? result;
      paragraph.text.visitChildren((span) {
        if (span is TextSpan && span.text == text) result = span.style;
        return true;
      });
      return result!;
    }

    expect(styleOf('Main title').fontSize, 20);
    expect(styleOf('Main title').letterSpacing, -.2);
    expect(styleOf('Next part').fontSize, 16.5);
    expect(styleOf('SMALL LABEL').fontSize, 10.5);
    expect(styleOf('SMALL LABEL').letterSpacing, .9);
  });

  testWidgets('nested and ordered lists use their own square markers', (
    tester,
  ) async {
    await tester.pumpWidget(
      subject('- Top\n  - Nested\n\n1. First\n\n- [x] Packed'),
    );
    final markers = tester
        .widgetList<MarkdownListMarker>(find.byType(MarkdownListMarker))
        .toList();
    expect(markers, hasLength(3));
    expect(markers.where((m) => m.nested), hasLength(1));
    expect(markers.where((m) => m.number == '1'), hasLength(1));
  });

  testWidgets('table copy uses CSV and Expand keeps the table usable', (
    tester,
  ) async {
    final clipboard = _Clipboard();
    when(() => clipboard.copyPlainText(any())).thenAnswer((_) async {});
    await tester.pumpWidget(
      subject(
        '| Place | Cost |\n|---|---|\n| Old town | €15 |\n| Park, north | €0 |',
        clipboard: clipboard,
      ),
    );
    await tester.pump();
    final table = tester.widget<Table>(find.byType(Table));
    expect(table.border!.verticalInside, BorderSide.none);
    expect(table.border!.horizontalInside.width, 1);
    await tester.tap(find.text('Copy'));
    await tester.pump();
    verify(
      () => clipboard.copyPlainText(
        'Place,Cost\r\nOld town,€15\r\n"Park, north",€0',
      ),
    ).called(1);
    await tester.tap(find.text('Expand'));
    await tester.pumpAndSettle();
    expect(find.byType(CloseButton), findsOneWidget);
    expect(find.byType(Table), findsNWidgets(2));
    await tester.tap(find.byType(CloseButton));
    await tester.pumpAndSettle();
    expect(find.byType(Table), findsOneWidget);
  });
}
