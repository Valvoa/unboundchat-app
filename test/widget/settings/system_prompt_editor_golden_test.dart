// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/settings/presentation/widgets/system_prompt_editor_dialog.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

final _prompt = SystemPrompt(
  id: 1,
  name: 'Research partner',
  content: 'Summarize evidence before giving recommendations.',
  icon: 'book-open',
  isDefault: false,
  isBuiltIn: false,
  createdAt: DateTime(2026, 9, 20),
  updatedAt: DateTime(2026, 9, 20),
  localRevision: 0,
  pendingSync: false,
  isDeleted: false,
);

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(initTestPreferences);
  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('prompt editor ${brightness.name} ${formFactor.name}', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          tickerModeEnabled: true,
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () =>
                    showSystemPromptEditor(context, prompt: _prompt),
                child: const Text('open'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile(
            'goldens/system_prompt_editor_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });
    }
  }
  testWidgets('prompt icon picker preserves access to the full icon set', (
    tester,
  ) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      tickerModeEnabled: true,
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showSystemPromptEditor(context, prompt: _prompt),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Icon'));
    await tester.pumpAndSettle();
    expect(find.byIcon(PhosphorIconsRegular.heart), findsOneWidget);
    await tester.tap(find.byIcon(PhosphorIconsRegular.heart));
    await tester.pumpAndSettle();
    expect(find.byIcon(PhosphorIconsRegular.heart), findsOneWidget);
    expect(find.text('Research partner'), findsOneWidget);
  });
}
