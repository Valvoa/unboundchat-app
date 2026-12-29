// SPDX-License-Identifier: MIT
import 'dart:ui' show SemanticsAction;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_thinking_strip.dart';
import 'package:unboundchat/features/chat/presentation/widgets/lightweight_markdown.dart';
import '../../helpers/test_app.dart';

void main() {
  Future<void> pumpThinking(WidgetTester tester, {int turnIndex = 1}) async {
    await initTestPreferences();
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: AgentThinkingStrip(
            turnIndex: turnIndex,
            reasoningText:
                '**Planning** *carefully* `code` ![remote](https://example.com/pixel.png)',
          ),
        ),
      ),
    );
  }

  testWidgets('regression reasoning exposes semantic activation and content', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    try {
      await pumpThinking(tester);
      final root = find.byWidgetPredicate(
        (widget) =>
            widget is Semantics &&
            widget.properties.button == true &&
            widget.properties.expanded != null,
      );
      var node = tester.getSemantics(root);
      expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      node.owner!.performAction(node.id, SemanticsAction.tap);
      await tester.pump();
      node = tester.getSemantics(root);
      expect(
        node.getSemanticsData().value,
        contains('Planning carefully code'),
      );
      expect(node.getSemanticsData().value, isNot(contains('https://')));
      expect(find.byType(Image), findsNothing);
      node.owner!.performAction(node.id, SemanticsAction.tap);
      await tester.pump();
      expect(tester.getSemantics(root).getSemanticsData().value, isEmpty);
      node = tester.getSemantics(root);
      node.owner!.performAction(node.id, SemanticsAction.tap);
      await tester.pump();
      await pumpThinking(tester, turnIndex: 2);
      expect(tester.getSemantics(root).getSemanticsData().value, isEmpty);
      expect(find.byType(LightweightMarkdown), findsNothing);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('thinking preview strips markdown and images', (tester) async {
    await pumpThinking(tester);
    expect(find.text('Planning carefully code'), findsOneWidget);
    expect(find.byType(Image), findsNothing);
  });

  testWidgets('expanded agent thinking formats inline markdown', (
    tester,
  ) async {
    await pumpThinking(tester);
    await tester.tap(find.byType(AgentThinkingStrip));
    await tester.pump();
    expect(find.byType(LightweightMarkdown), findsOneWidget);
    final text = tester.widget<SelectableText>(
      find.descendant(
        of: find.byType(LightweightMarkdown),
        matching: find.byType(SelectableText),
      ),
    );
    expect(text.textSpan!.toPlainText(), contains('Planning carefully code'));
    expect(text.textSpan!.toPlainText(), isNot(contains('**')));
    expect(
      text.textSpan!.children!.whereType<TextSpan>().any(
        (span) =>
            span.toPlainText() == 'Planning' &&
            span.style?.fontWeight == FontWeight.bold,
      ),
      isTrue,
    );
    expect(find.byType(Image), findsNothing);
  });
}
