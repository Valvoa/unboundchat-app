// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_command_help_sheet.dart';

import '../../helpers/design_golden_harness.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('Hermes commands ${brightness.name} ${formFactor.name}', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          home: Scaffold(
            body: Center(
              child: HermesCommandHelpButton(
                onInsert: (_) => HermesCommandInsertionResult.stale,
              ),
            ),
          ),
        );
        await tester.tap(
          find.byKey(const ValueKey('hermes-command-help-button')),
        );
        await tester.pumpAndSettle();
        expect(find.byType(HermesCommandHelpSheet), findsOneWidget);
        await expectLater(
          find.byType(Overlay).first,
          matchesGoldenFile(
            'goldens/hermes_commands_sheet_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });
    }
  }
}
