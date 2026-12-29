// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/shared_code_block.dart';
import 'package:unboundchat/features/chat/presentation/widgets/markdown_code_highlight.dart';

import '../../helpers/test_app.dart';

void main() {
  setUp(initTestPreferences);
  testWidgets('a long streaming fence keeps a bounded paragraph tree', (
    tester,
  ) async {
    final source = List.generate(
      300,
      (index) => 'value_$index = $index',
    ).join('\n');
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: SingleChildScrollView(
            child: SharedCodeBlock(
              language: 'python',
              code: source,
              isStreaming: true,
            ),
          ),
        ),
      ),
    );
    expect(
      find
          .descendant(
            of: find.byType(SharedCodeBlock),
            matching: find.byType(Text),
          )
          .evaluate()
          .length,
      lessThan(10),
      reason: 'Line numbers must not add one native paragraph per source line',
    );
  });

  testWidgets('streaming code stays plain until its fence closes', (
    tester,
  ) async {
    const raw = 'def greet():\n    return "hello"';
    Widget subject(bool streaming) => createTestApp(
      overrides: [],
      child: Scaffold(
        body: MarkdownCodeFence(
          isStreaming: streaming,
          child: const SharedCodeBlock(
            language: 'python',
            code: raw,
            selectableBody: true,
          ),
        ),
      ),
    );
    await tester.pumpWidget(subject(true));
    expect(
      tester.widget<SelectableText>(find.byType(SelectableText)).data,
      raw,
    );
    await tester.runAsync(() async {
      await CodeHighlightCache.shared.highlight(raw, 'python');
    });
    await tester.pump();
    expect(
      tester.widget<SelectableText>(find.byType(SelectableText)).data,
      raw,
      reason: 'Even a warm cache cannot colour a streaming fence',
    );
    await tester.pumpWidget(subject(false));
    await tester.pump();
    final code = tester.widget<SelectableText>(find.byType(SelectableText));
    expect(code.textSpan, isNotNull);
    expect(code.textSpan!.toPlainText(), raw);
  });
}
