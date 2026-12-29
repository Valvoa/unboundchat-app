// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/code_bubble.dart';

import '../../helpers/test_app.dart';

void main() {
  setUp(initTestPreferences);

  testWidgets('long code settles after the capped reveal', (tester) async {
    final code = List.filled(300, 'line();').join(String.fromCharCode(10));
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Directionality(
          textDirection: TextDirection.rtl,
          child: Scaffold(
            body: SingleChildScrollView(
              child: CodeBubble(
                language: 'dart',
                code: code,
                freshArrival: true,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 1400));
    final selectable = find.byType(SelectableText);
    expect(selectable, findsOneWidget);
    expect(Directionality.of(tester.element(selectable)), TextDirection.ltr);
  });

  for (final (fresh, reduced) in <(bool, bool)>[
    (true, false),
    (false, false),
    (true, true),
  ]) {
    testWidgets('code line reveal fresh=$fresh reduced=$reduced', (
      tester,
    ) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: MediaQuery(
            data: MediaQueryData(disableAnimations: reduced),
            child: Scaffold(
              body: CodeBubble(
                language: 'dart',
                code: 'first();\nsecond();',
                freshArrival: fresh,
              ),
            ),
          ),
        ),
      );

      if (fresh && !reduced) {
        expect(find.byType(SelectableText), findsNothing);
        await tester.pump(const Duration(milliseconds: 460));
      }

      final code = tester.widget<SelectableText>(find.byType(SelectableText));
      expect(code.data ?? code.textSpan!.toPlainText(), 'first();\nsecond();');
    });
  }
}
