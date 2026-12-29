// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_search_bar.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';

import '../../helpers/test_app.dart';

void main() {
  setUp(initTestPreferences);

  testWidgets('four occurrences in two messages navigate and wrap', (
    tester,
  ) async {
    final visited = <int?>[];
    final offsets = <int>[];
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: ConversationSearchBar(
            messageContents: const [
              'тестостерона тестостерон',
              'Тестостерон естественным',
            ],
            onMatchChanged: visited.add,
            onOccurrenceChanged: (hit) {
              if (hit != null) offsets.add(hit.range.start);
            },
            onClose: () {},
          ),
        ),
      ),
    );
    await tester.enterText(find.byType(TextField), 'тест');
    await tester.pump();
    expect(find.text('1 of 4'), findsOneWidget);
    for (var i = 0; i < 4; i++) {
      await tester.tap(find.byTooltip('Next match'));
      await tester.pump();
      expect(find.text('${(i + 1) % 4 + 1} of 4'), findsOneWidget);
    }
    expect(visited.whereType<int>(), [0, 0, 1, 1, 0]);
    expect(offsets, [0, 13, 0, 14, 0]);
    await tester.tap(find.byTooltip('Previous match'));
    await tester.pump();
    expect(find.text('4 of 4'), findsOneWidget);
  });
  for (final isUser in [false, true]) {
    testWidgets('search highlights stay inline isUser=$isUser', (tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: TextBubble.content(
              content: 'Тестостерон естественным',
              isUser: isUser,
              highlightQuery: 'тест',
              registerHighlightKey: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final texts = tester.widgetList<RichText>(find.byType(RichText));
      expect(texts, hasLength(1));
      final spans = <InlineSpan>[];
      texts.single.text.visitChildren((span) {
        spans.add(span);
        return true;
      });
      expect(spans.whereType<WidgetSpan>(), isEmpty);
      expect(
        spans.whereType<TextSpan>().where(
          (s) => s.style?.backgroundColor != null,
        ),
        hasLength(2),
      );
      expect(texts.single.text.toPlainText(), 'Тестостерон естественным');
    });
  }
  for (final source in [
    '**needle** in `needle`',
    '```dart\nneedle needle\n```',
    '| name | value |\n| --- | --- |\n| needle | needle |',
  ]) {
    testWidgets('Markdown marks stay in one paragraph: $source', (
      tester,
    ) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: TextBubble.content(
              content: source,
              isUser: false,
              highlightQuery: 'needle',
              registerHighlightKey: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final texts = tester.widgetList<RichText>(find.byType(RichText));
      expect(texts, hasLength(1));
      final children = <InlineSpan>[];
      texts.single.text.visitChildren((span) {
        children.add(span);
        return true;
      });
      expect(children.whereType<WidgetSpan>(), isEmpty);
      expect(
        children.whereType<TextSpan>().where(
          (span) =>
              span.text == 'needle' && span.style?.backgroundColor != null,
        ),
        hasLength(2),
      );
    });
  }
}
