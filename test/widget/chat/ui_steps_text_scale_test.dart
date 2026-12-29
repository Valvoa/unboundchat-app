// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/steps/steps.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  testWidgets('two-digit step numbers stay fully visible at large text sizes', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(2)),
          child: Scaffold(
            body: SingleChildScrollView(
              child: UiBlockView(
                block: UiStepsBlock(
                  items: List.generate(
                    20,
                    (i) => UiStepItem(title: 'Step ${i + 1}'),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    for (final number in ['10', '20']) {
      final paragraph = tester.renderObject<RenderParagraph>(
        find.descendant(of: find.text(number), matching: find.byType(RichText)),
      );
      final boxes = paragraph.getBoxesForSelection(
        TextSelection(baseOffset: 0, extentOffset: number.length),
      );
      expect(boxes, isNotEmpty);
      for (final box in boxes) {
        expect(box.right, lessThanOrEqualTo(paragraph.size.width + .01));
        expect(box.bottom, lessThanOrEqualTo(paragraph.size.height + .01));
      }
    }
    expect(tester.takeException(), isNull);
  });
}
