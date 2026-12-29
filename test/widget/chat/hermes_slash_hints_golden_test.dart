// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/composer_card_frame.dart';

import '../../helpers/design_golden_harness.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);

  testWidgets('Hermes composer frame follows text focus', (tester) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      home: Scaffold(
        bottomNavigationBar: HermesChatInput(onSend: (_) async {}),
      ),
    );
    final card = find.byType(ComposerCardFrame);
    expect(tester.widget<ComposerCardFrame>(card).focused, isFalse);
    await tester.tap(find.byKey(const ValueKey('hermes-text-field')));
    await tester.pump();
    expect(tester.widget<ComposerCardFrame>(card).focused, isTrue);
  });

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('Hermes slash hints ${brightness.name} ${formFactor.name}', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          home: Scaffold(
            bottomNavigationBar: RepaintBoundary(
              key: const ValueKey('hermes-slash-hints-golden'),
              child: HermesChatInput(onSend: (_) async {}),
            ),
          ),
        );
        final field = find.byKey(const ValueKey('hermes-text-field'));
        await tester.tap(field);
        await tester.enterText(field, '/st');
        await tester.pump();

        final hints = find.byKey(const ValueKey('hermes-command-autocomplete'));
        final card = find.byType(ComposerCardFrame);
        expect(hints, findsOneWidget);
        expect(card, findsOneWidget);
        expect(
          tester.getRect(card).top - tester.getRect(hints).bottom,
          moreOrLessEquals(8, epsilon: 0.1),
        );
        await expectLater(
          find.byKey(const ValueKey('hermes-slash-hints-golden')),
          matchesGoldenFile(
            'goldens/hermes_slash_hints_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });
    }
  }
}
