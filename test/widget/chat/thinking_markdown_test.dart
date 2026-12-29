// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/lightweight_markdown.dart';
import 'package:unboundchat/features/chat/presentation/widgets/thinking_section.dart';
import '../../helpers/test_app.dart';

void main() {
  for (final streaming in [false, true]) {
    testWidgets(
      'expanded thinking formats inline markdown; streaming=$streaming',
      (tester) async {
        await initTestPreferences();
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: Scaffold(
              body: ThinkingSection(
                thinkingContent:
                    '**Planning** *carefully* `code` ![remote](https://example.com/pixel.png)',
                initiallyExpanded: true,
                isStreaming: streaming,
                startedAt: DateTime(2026, 10, 11),
              ),
            ),
          ),
        );
        expect(find.byType(LightweightMarkdown), findsOneWidget);
        final text = tester.widget<SelectableText>(
          find.descendant(
            of: find.byType(LightweightMarkdown),
            matching: find.byType(SelectableText),
          ),
        );
        expect(
          text.textSpan!.toPlainText(),
          contains('Planning carefully code'),
        );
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
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }
}
