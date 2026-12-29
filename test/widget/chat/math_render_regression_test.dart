// SPDX-License-Identifier: MIT
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

/// Regression test for a crash cluster: flutter_math_fork's custom RenderBoxes
/// throw during layout/intrinsics under Flutter 3.44, corrupting the
/// surrounding sliver so later paint/hit-test/semantics passes crash with null
/// `parentData.layoutOffset` and "RenderBox was not laid out".
///
/// Mirrors the chat message list: a reversed ScrollablePositionedList whose
/// items render LaTeX through GptMarkdown (the complex-assistant path in
/// TextBubble), with semantics enabled like a real device.
void main() {
  const mathHeavyMessages = <String>[
    'Simple text message with no math at all.',
    r'Inline math \(x_i^2\) plus display: $$\sum_{i=1}^{n} x_i^2 = '
        r'\frac{n(n+1)(2n+1)}{6}$$ end.',
    r'$$\int_0^\infty e^{-x^2}\,dx = \frac{\sqrt{\pi}}{2}$$',
    r'Matrix: $$\begin{pmatrix} a & b \\ c & d \end{pmatrix}$$ and scripts '
        r'$${}^{14}_{6}\mathrm{C}$$',
    r'Nested: $$\frac{\sqrt{a^2+b^2}}{\sum_{k=0}^{m} \binom{m}{k} x^k}$$',
    r'Aligned: $$\begin{aligned} f(x) &= x^2 \\ g(x) &= \sqrt{x} \end{aligned}$$',
    'Another plain message between math bubbles.',
    r'Limits and accents: $$\lim_{x \to 0^+} \hat{f}(x) \overline{y}_j$$',
  ];

  Widget buildList() {
    return MaterialApp(
      home: Scaffold(
        body: ScrollablePositionedList.builder(
          reverse: true,
          itemCount: 30,
          itemBuilder: (context, index) {
            final content = mathHeavyMessages[index % mathHeavyMessages.length];
            return Padding(
              key: ValueKey('msg-$index'),
              padding: const EdgeInsets.all(8),
              child: GptMarkdown(content),
            );
          },
        ),
      ),
    );
  }

  testWidgets('LaTeX-heavy chat list lays out, scrolls, and hit-tests without '
      'render exceptions (semantics enabled)', (tester) async {
    final semantics = tester.ensureSemantics();

    await tester.pumpWidget(buildList());
    await tester.pump();
    expect(
      tester.takeException(),
      isNull,
      reason: 'initial layout must not throw',
    );

    // Scroll through the list both ways so items are laid out, painted,
    // and their semantics geometry updated while entering/leaving the
    // cacheExtent (the crashes fire in paint/hitTest/flushSemantics).
    final listFinder = find.byType(ScrollablePositionedList);
    for (var i = 0; i < 6; i++) {
      await tester.drag(listFinder, const Offset(0, 300));
      await tester.pump();
      expect(
        tester.takeException(),
        isNull,
        reason: 'scroll-up frame $i must not throw',
      );
    }
    for (var i = 0; i < 6; i++) {
      await tester.drag(listFinder, const Offset(0, -300));
      await tester.pump();
      expect(
        tester.takeException(),
        isNull,
        reason: 'scroll-down frame $i must not throw',
      );
    }

    // Hit-test the viewport (SelectableRegion/hover paths in production).
    final center = tester.getCenter(listFinder);
    final result = HitTestResult();
    WidgetsBinding.instance.hitTestInView(result, center, tester.view.viewId);
    expect(tester.takeException(), isNull, reason: 'hit test must not throw');

    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    semantics.dispose();
  });

  testWidgets('standalone GptMarkdown multiscripts content lays out', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: GptMarkdown(
              r'$$\sum_{i=1}^{n} {}^{a}_{b}X_{i}^{2}$$ and \(y_k^3\)',
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });
}
