// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/typography.dart';

import '../../helpers/design_golden_harness.dart' show loadDesignGoldenFonts;
import '../../helpers/hi_res_text_contrast_guideline.dart';
import '../../helpers/open_rail_touch_target_guideline.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final brightness in Brightness.values) {
    testWidgets('3x contrast accepts textSecondary and rejects textDisabled '
        '${brightness.name}', (tester) async {
      final semantics = tester.ensureSemantics();
      tester.view.devicePixelRatio = 3;
      tester.view.physicalSize = const Size(1200, 900);
      addTearDown(tester.view.reset);
      final chroma = AppChroma.from(
        brightness: brightness,
        seed: const Color(0xFF3355CC),
      );
      Future<bool> passes(Color color) async {
        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: ColoredBox(
              color: chroma.canvas,
              child: Center(
                child: Text(
                  '10:30 AM',
                  style: AppTypography.mono.copyWith(
                    fontSize: 11,
                    color: color,
                  ),
                ),
              ),
            ),
          ),
        );
        return (await const HiResTextContrastGuideline().evaluate(
          tester,
        )).passed;
      }

      expect(await passes(chroma.textSecondary), isTrue);
      expect(await passes(chroma.textDisabled), isFalse);
      if (brightness == Brightness.light) {
        expect(await passes(chroma.textSecondary), isTrue);
        expect((await textContrastGuideline.evaluate(tester)).passed, isFalse);
      }
      semantics.dispose();
    });
  }

  testWidgets('44px check exempts selectable prose but still rejects a '
      'small button', (tester) async {
    final semantics = tester.ensureSemantics();
    const guideline = OpenRailTouchTargetGuideline();
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Center(child: SelectableText('A short line to select')),
        ),
      ),
    );
    expect((await guideline.evaluate(tester)).passed, isTrue);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox.square(
              dimension: 24,
              child: IconButton(
                onPressed: () {},
                tooltip: 'Small button',
                padding: EdgeInsets.zero,
                icon: const Icon(Icons.add),
              ),
            ),
          ),
        ),
      ),
    );
    expect((await guideline.evaluate(tester)).passed, isFalse);
    semantics.dispose();
  });
}
