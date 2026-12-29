// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_unavailable.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_table.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

// Models emit a visual as one compact JSON line. Past 256 characters without
// whitespace, layout preparation inserts soft breaks; the emulator's 1.5 KB
// table failed as malformed JSON because the bubble parsed that prepared text.
String compactTable(int rows) => jsonEncode({
  'type': 'table',
  'title': 'Expenses',
  'columns': [
    {'label': 'Item'},
    {'label': 'Category'},
    {'label': 'Cost'},
  ],
  'rows': [
    for (var i = 1; i <= rows; i++) ['Item$i', 'Category$i', i * 10],
  ],
});

Widget subject(String content) => createTestApp(
  overrides: const [],
  child: Scaffold(
    body: SingleChildScrollView(
      child: SizedBox(
        width: 360,
        child: TextBubble(
          message: buildTestMessage(
            content: content,
            role: MessageRole.assistant,
          ),
          isUser: false,
          richContentPolicy: MessageTextRichContentPolicy.full,
        ),
      ),
    ),
  ),
);

void main() {
  setUp(() => PlatformUI.debugIsDesktopOverride = true);
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  testWidgets(
    'a compact table line longer than a layout run renders natively',
    (tester) async {
      final source = compactTable(20);
      expect(source.length, greaterThan(256));
      expect(source.contains(' '), isFalse);

      await tester.pumpWidget(subject('Here it is:\n\n```ui\n$source\n```'));
      await tester.pumpAndSettle();

      expect(find.byType(UiBlockUnavailable), findsNothing);
      expect(find.byType(UiTable), findsOneWidget);
    },
  );

  testWidgets('prose around a visual keeps its layout soft breaks', (
    tester,
  ) async {
    final run = 'x' * 400;
    await tester.pumpWidget(subject('$run\n\n```ui\n${compactTable(3)}\n```'));
    await tester.pumpAndSettle();

    final prose = find.byWidgetPredicate(
      (widget) =>
          widget is RichText &&
          widget.text.toPlainText().replaceAll('\u200B', '').contains(run),
    );
    expect(prose, findsOneWidget);
    expect(
      tester.widget<RichText>(prose).text.toPlainText(),
      contains('\u200B'),
    );
    expect(
      find.ancestor(of: prose, matching: find.byType(SelectionArea)),
      findsWidgets,
    );
    final parsed = tester.widget<GptMarkdown>(find.byType(GptMarkdown)).data;
    expect(parsed, contains(run));
    expect(parsed, isNot(contains('\u200B')));
  });
}
