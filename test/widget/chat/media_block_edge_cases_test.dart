// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/recipe/recipe.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/types/tabs/inline_answer.dart';

import '../../helpers/test_app.dart';

void main() {
  test('tiny recipe quantities keep their exponent when scaled', () {
    expect(
      const UiIngredient(
        qty: 4e-10,
        unit: 'g',
        name: 'spice',
      ).scaledQuantity(1, 4),
      '1e-10',
    );
  });

  testWidgets('inline answers render bold Markdown without image requests', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(
          body: UiInlineAnswer(
            '**Tenerife** and ![coast](https://example.org/photo.png)',
          ),
        ),
      ),
    );
    final text = find.byWidgetPredicate(
      (widget) =>
          widget is RichText && widget.text.toPlainText().contains('Tenerife'),
    );
    expect(text, findsOneWidget);
    final rich = tester.widget<RichText>(text).text.toPlainText();
    expect(rich, isNot(contains('**')));
    expect(find.byType(Image), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
