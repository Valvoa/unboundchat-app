// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_actions.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(initTestPreferences);

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('${brightness.name} ${formFactor.name} export sheet golden', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => Center(
                child: TextButton(
                  onPressed: () => showExportOptions(
                    context,
                    ref,
                    buildTestConversation(
                      title: 'Is 1,000,003 a prime number?',
                    ),
                    AppLocalizations.of(context)!,
                  ),
                  child: const Text('Open export'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open export'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile(
            'goldens/export_sheet_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });
    }
  }
}
